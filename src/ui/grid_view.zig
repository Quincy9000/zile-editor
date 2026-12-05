//! Draws the SQL results grid: a query's rows, columns cut to fit, the
//! cell under the cursor marked.

const std = @import("std");
const rl = @import("raylib");
const Font = @import("Font.zig");
const Theme = @import("Theme.zig");
const render = @import("render.zig");
const gfx = @import("gfx.zig");
const ResultGrid = @import("../sql/ResultGrid.zig");
const rect = render.rect;
const hits = @import("hits.zig");
const cells = render.cells;
const picker_view = @import("picker_view.zig");

/// `value` in at most `width` cells at `x`, a line break or tab as a space;
/// "…" where it is cut.
fn drawCell(font: *const Font, value: []const u8, x: f32, y: f32, width: usize, color: rl.Color) void {
    var it = Font.Utf8Lossy{ .bytes = value };
    var n: usize = 0;
    while (it.next()) |cp| {
        if (n + 1 == width and it.i < value.len) {
            font.drawCodepoint(0x2026, x + @as(f32, @floatFromInt(n)) * font.cell_w, y, color);
            return;
        }
        if (n == width) return;
        if (cp > ' ') font.drawCodepoint(cp, x + @as(f32, @floatFromInt(n)) * font.cell_w, y, color);
        n += 1;
    }
}

/// Docked at the bottom like a picker: a title line, the column names, the
/// rows, then the cell under the cursor in full and the keys.
pub fn drawGrid(g: *ResultGrid, font: *const Font, theme: *const Theme, l: render.Layout) void {
    const cw = font.cell_w;
    const ch = font.cell_h;
    const d = picker_view.dock(font, l, picker_view.listRows(font, l) + 4);
    picker_view.drawPanel(theme, d);
    hits.hit(d.bx, d.by, d.bw, d.bh, .inside);
    hits.scrollArea(d.bx, d.by, d.bw, d.bh, .grid);
    const x0 = d.bx + cw;
    const cols = d.cols -| 2;
    // Title, rows, column names, the value, the keys: 5 lines that aren't rows.
    const body = d.rows -| 5;
    g.scrollTo(@max(body, 1), cols);

    drawGridTitle(g, font, theme, x0, d.by);
    const last = gridEnd(g, cols);
    const header_y = d.by + ch;
    rect(d.bx, header_y + ch, d.bw, 1, theme.popup_border);
    {
        var cx = x0;
        for (g.left..last) |c| {
            if (c > g.left) {
                _ = font.drawText(" │ ", cx, header_y, theme.popup_border);
                cx += 3 * cw;
            }
            const w = g.widths[c];
            drawCell(font, g.columns[c], cx, header_y, w, if (c == g.col) theme.fg else theme.whichkey_group);
            cx += @as(f32, @floatFromInt(w)) * cw;
        }
    }
    const rows_y = header_y + ch;
    for (0..body) |i| {
        const r = g.top + i;
        if (r >= g.rows.len) break;
        const y = rows_y + @as(f32, @floatFromInt(i)) * ch;
        if (r == g.row) rect(d.bx, y, d.bw, ch, theme.cursorline_bg);
        drawGridRow(g, font, theme, r, x0, y, last);
    }
    var buf: [160]u8 = undefined;
    if (last < g.columns.len or g.left > 0) {
        const more = std.fmt.bufPrint(&buf, "{s}{d} more columns{s}", .{ if (g.left > 0) "‹ " else "", g.columns.len - (last - g.left), if (last < g.columns.len) " ›" else "" }) catch "";
        _ = font.drawText(more, d.bx + @as(f32, @floatFromInt(d.cols -| (cells(more) + 1))) * cw, header_y, theme.status_dim);
    }

    // The cell under the cursor, all of it (on one line).
    const value_y = d.by + @as(f32, @floatFromInt(d.rows - 2)) * ch;
    rect(d.bx, value_y, d.bw, 1, theme.popup_border);
    const name = if (g.col < g.columns.len) g.columns[g.col] else "";
    var x = font.drawText(name, x0, value_y, theme.whichkey_group);
    x = font.drawText(" = ", x, value_y, theme.status_dim);
    const room = cols -| (cells(name) + 3);
    drawCell(font, g.cell(g.row, g.col), x, value_y, room, theme.fg);

    const hint = "hjkl move · w/b next/prev cell · v cells · V rows · y yank · Y row · / search · o open as buffer · q close";
    _ = font.drawText(picker_view.clipCells(hint, cols), x0, value_y + ch, theme.status_dim);
}

/// The grid's title row at `y`: where the cursor is, the mode, the search.
fn drawGridTitle(g: *const ResultGrid, font: *const Font, theme: *const Theme, x0: f32, y: f32) void {
    var buf: [160]u8 = undefined;
    const mode: []const u8 = switch (g.visual) {
        .none => "",
        .cells => "  -- VISUAL --",
        .rows => "  -- VISUAL LINE --",
    };
    var x = font.drawText("SQL results", x0, y, theme.mode_picker);
    const where = std.fmt.bufPrint(&buf, "   row {d}/{d} · column {d}/{d}{s}", .{ g.row + 1, g.rows.len, g.col + 1, g.columns.len, mode }) catch "";
    x = font.drawText(where, x, y, theme.status_dim);
    if (g.typing) {
        x = font.drawText("   /", x, y, theme.fg);
        x = font.drawText(g.input.items, x, y, theme.fg);
        gfx.cursor(x, y, .bar);
        if (gfx.grid == null) rect(x, y + 2, 2, font.cell_h - 4, theme.cursor);
    } else if (g.search.items.len > 0) {
        const shown = std.fmt.bufPrint(&buf, "   /{s}", .{g.search.items}) catch "";
        _ = font.drawText(shown, x, y, theme.status_dim);
    }
}

/// The end of the columns that fit in `cols` cells, from `left`.
fn gridEnd(g: *const ResultGrid, cols: usize) usize {
    var last = g.left;
    var used: usize = 0;
    while (last < g.columns.len) : (last += 1) {
        const need = g.widths[last] + (if (last > g.left) @as(usize, 3) else 0);
        if (used + need > cols and last > g.left) break;
        used += need;
    }
    return last;
}

/// Row `r` of the results at `y`: its cells from `left` to `last`.
fn drawGridRow(g: *const ResultGrid, font: *const Font, theme: *const Theme, r: usize, x0: f32, y: f32, last: usize) void {
    const cw = font.cell_w;
    const ch = font.cell_h;
    var cx = x0;
    for (g.left..last) |c| {
        if (c > g.left) {
            _ = font.drawText(" │ ", cx, y, theme.popup_border);
            cx += 3 * cw;
        }
        const w = g.widths[c];
        const cell_w = @as(f32, @floatFromInt(w)) * cw;
        const here = r == g.row and c == g.col;
        hits.hit(cx, y, cell_w, ch, .{ .grid_cell = .{ .row = r, .col = c } });
        if (g.selected(r, c)) rect(cx, y, cell_w, ch, theme.selection_bg);
        if (g.matches(r, c) and !here) rect(cx, y, cell_w, ch, theme.search_match);
        // The cell under the cursor, all of it, is the cursor: in a
        // terminal its own cursor isn't put there too (drawn over a
        // cursor-coloured cell, it hides the letter it sits on).
        var color = theme.fg;
        if (here) {
            rect(cx, y, cell_w, ch, theme.cursor);
            color = theme.cursor_text;
        }
        drawCell(font, g.cell(r, c), cx, y, w, color);
        cx += cell_w;
    }
}

test "terminal mode: the results grid's cell is the cursor (no terminal cursor over its first letter)" {
    const Grid = @import("../tui/Grid.zig");
    const gpa = std.testing.allocator;
    const rows = [_][]const []const u8{ &.{ "52721", "Testeban" }, &.{ "52698", "Testeban" } };
    var g = try ResultGrid.init(gpa, &.{ "id", "Name" }, &rows);
    defer g.deinit();
    g.col = 1;
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 60, 16);
    grid.clear(.{ .r = 0, .g = 0, .b = 0, .a = 255 });
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const theme = Theme.get(0);
    const l: render.Layout = .{ .gutter_cols = 0, .text_x = 0, .rows = 16, .cols = 60, .status_y = 15 * Grid.cell_h, .width = 60 * Grid.cell_w, .x0 = 0, .y0 = 0 };
    drawGrid(&g, &font, theme, l);
    try std.testing.expectEqual(null, grid.cursor);
    // The selected cell's `T` is there, in the cursor's text colour.
    const at = for (grid.cells, 0..) |cell, i| {
        if (cell.cp == 'T' and std.meta.eql(cell.bg, theme.cursor)) break i;
    } else return error.TestUnexpectedResult;
    try std.testing.expect(std.meta.eql(grid.cells[at].fg, theme.cursor_text));
}
