//! Diagnostics: after their line, or in rows under it pointing at their column.

const std = @import("std");
const rl = @import("raylib");
const Editor = @import("../../Editor.zig");
const Font = @import("../Font.zig");
const Theme = @import("../Theme.zig");
const gfx = @import("../gfx.zig");
const Lsp = @import("../../lsp/Lsp.zig");
const notifications = @import("../../editor/notifications.zig");
const resting = @import("../../editor/resting.zig");
const row_model = @import("../../editor/row_model.zig");

const render = @import("../render.zig");
const Layout = render.Layout;
const clip = render.clip;
const colX = render.colX;
const dcol = render.dcol;
const dcolEnd = render.dcolEnd;
const draw = render.draw;
const hoverCell = render.hoverCell;
const prepare = render.prepare;
const winEnd = render.winEnd;

pub fn diagColor(theme: *const Theme, sev: Lsp.Severity) rl.Color {
    return switch (sev) {
        .err => theme.diag_error,
        .warning => theme.diag_warning,
        .info => theme.diag_info,
        .hint => theme.diag_hint,
    };
}

/// Underlines each diagnostic's range on `line` and shows the first message
/// after the end of the line.
pub fn drawDiagnostics(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, line: usize, y: f32, last_piece: bool) void {
    const t = ed.text();
    const bytes = t.lineSlice(line);
    const tab = ed.options.tab_width;
    var on_buf: [16]*const Lsp.Diagnostic = undefined;
    for (row_model.diagnosticsOn(ed, line, null, &on_buf)) |d| {
        const end_byte = if (d.end_line == d.line) @max(d.end_col, d.col + 1) else bytes.len;
        const c0 = dcol(bytes, @min(d.col, bytes.len), tab);
        const c1 = @min(@max(dcolEnd(bytes, @min(end_byte, bytes.len), tab), c0 + 1), winEnd(l));
        if (c1 <= render.win_left or c0 >= winEnd(l)) continue;
        const x = colX(font, l, @max(c0, render.win_left));
        const w = @as(f32, @floatFromInt(c1 - @max(c0, render.win_left))) * font.cell_w;
        gfx.squiggle(x, y + font.cell_h, w, diagColor(theme, d.severity));
    }
    // Virtual text: the most severe message, after the line (and on rows
    // under it, for what doesn't fit).
    if (!last_piece) return;
    var seg_buf: [Editor.max_segments]Editor.Seg = undefined;
    const d = row_model.diagText(ed, line, row_model.segments(ed, line, &seg_buf)) orelse return;
    drawDiagPiece(font, theme, l, d, 0, y);
}

/// Piece `k` of a diagnostic message: 0 after the line's text, then a row
/// each under it.
pub fn drawDiagPiece(font: *const Font, theme: *const Theme, l: Layout, d: row_model.DiagText, k: usize, y: f32) void {
    if (d.pointer and k > 0) return drawPointerPiece(font, theme, l, d, k, y);
    const piece = d.pieces[k];
    if (piece.len == 0) return;
    const col = if (k == 0) d.first_col else d.col;
    if (col >= l.cols) return;
    var color = diagColor(theme, d.severity);
    color.a = 200;
    _ = font.drawText(clip(piece, l.cols - col), l.text_x + @as(f32, @floatFromInt(col)) * font.cell_w, y, color);
}

/// Row `k` under the cursor's line: `│` for each diagnostic still to come
/// (left of this one), then this one's `└─` (on its first row) and text.
fn drawPointerPiece(font: *const Font, theme: *const Theme, l: Layout, d: row_model.DiagText, k: usize, y: f32) void {
    const mine = d.row_of[k];
    const shade = struct {
        fn f(t: *const Theme, s: Lsp.Severity) rl.Color {
            var c = diagColor(t, s);
            c.a = 200;
            return c;
        }
    }.f;
    for (mine + 1..d.ndiags) |j| {
        if (d.cols[j] < l.cols) _ = font.drawText("│", l.text_x + @as(f32, @floatFromInt(d.cols[j])) * font.cell_w, y, shade(theme, d.sevs[j]));
    }
    const col = d.cols[mine];
    if (col >= l.cols) return;
    const color = shade(theme, d.sevs[mine]);
    if (d.first_of[k]) _ = font.drawText(clip("└─", l.cols - col), l.text_x + @as(f32, @floatFromInt(col)) * font.cell_w, y, color);
    if (col + 3 >= l.cols) return;
    _ = font.drawText(clip(d.pieces[k], l.cols - col - 3), l.text_x + @as(f32, @floatFromInt(col + 3)) * font.cell_w, y, color);
}

test "terminal mode: a long diagnostic wraps under its line; resting the mouse on it pops it up" {
    const Grid = @import("../../tui/Grid.zig");
    const gpa = std.testing.allocator;
    var ed = try Editor.init(gpa, std.testing.io);
    defer ed.deinit();
    ed.options.diagnostic_text = true;
    try ed.text().insert(gpa, 0, "    const a = 1;\nnext\n");
    const diags = try gpa.alloc(Lsp.Diagnostic, 1);
    diags[0] = .{ .line = 0, .col = 10, .end_line = 0, .end_col = 11, .severity = .err, .message = try gpa.dupe(u8, "expected type 'u8', found 'comptime_int' because of reasons") };
    try ed.check_results.append(gpa, .{ .buffer = ed.buffer, .diags = diags, .libc = false });
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 51, 12);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const theme = Theme.get(ed.theme.index);
    var l = prepare(&ed, &font, 51 * Grid.cell_w, 12 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    const row = struct {
        fn f(g: *const Grid, r: usize, out: []u8) []const u8 {
            for (0..g.cols) |c| out[c] = std.math.cast(u8, g.cells[r * g.cols + c].cp) orelse '?';
            return std.mem.trimEnd(u8, out[0..g.cols], " \x00");
        }
    }.f;
    var buf: [64]u8 = undefined;
    // The gutter is 5 cells, the scroll bar's column one: 45 for text.
    try std.testing.expect(std.mem.endsWith(u8, row(&grid, 0, &buf), "const a = 1;   expected type 'u8', found"));
    try std.testing.expect(std.mem.endsWith(u8, row(&grid, 1, &buf), "    'comptime_int' because of reasons"));
    try std.testing.expect(std.mem.endsWith(u8, row(&grid, 2, &buf), "next"));
    // The `a` is underlined in the error's colour.
    try std.testing.expect(grid.cells[15].ul != null);
    try std.testing.expect(grid.cells[14].ul == null);
    // The mouse on the `a`, a moment: the whole message in a box.
    resting.mouseHover(&ed, .{ 0, 10 });
    ed.now = notifications.timeAfter(&ed, 500);
    l = prepare(&ed, &font, 51 * Grid.cell_w, 12 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    try std.testing.expect(std.mem.indexOf(u8, row(&grid, 1, &buf), "expected type 'u8', found") != null);
}

test "terminal mode: the cursor's line shows its diagnostic under it, pointing at it" {
    const Grid = @import("../../tui/Grid.zig");
    const gpa = std.testing.allocator;
    var ed = try Editor.init(gpa, std.testing.io);
    defer ed.deinit();
    try ed.text().insert(gpa, 0, "const a = 1;\nnext\nmore\n");
    const diags = try gpa.alloc(Lsp.Diagnostic, 1);
    diags[0] = .{ .line = 0, .col = 6, .end_line = 0, .end_col = 7, .severity = .err, .message = try gpa.dupe(u8, "unused local constant") };
    try ed.check_results.append(gpa, .{ .buffer = ed.buffer, .diags = diags, .libc = false });
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 50, 12);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const theme = Theme.get(ed.theme.index);
    // Where on the grid `needle` is (row, column), as ASCII ('?' for others).
    const find = struct {
        fn f(g: *const Grid, needle: []const u8) ?[2]usize {
            var buf: [64]u8 = undefined;
            for (0..g.rows) |r| {
                for (0..g.cols) |c| buf[c] = std.math.cast(u8, g.cells[r * g.cols + c].cp) orelse '?';
                if (std.mem.indexOf(u8, buf[0..g.cols], needle)) |c| return .{ r, c };
            }
            return null;
        }
    }.f;
    ed.setCursor(0); // the line's start: anywhere on it will do
    var l = prepare(&ed, &font, 50 * Grid.cell_w, 12 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    const msg = find(&grid, "unused local") orelse return error.TestExpectedMessage;
    const code = find(&grid, "const a").?;
    const next = find(&grid, "next").?;
    try std.testing.expectEqual(code[0] + 1, msg[0]); // the row under it
    try std.testing.expectEqual(code[0] + 2, next[0]); // pushing the text down
    try std.testing.expectEqual('└', grid.cells[msg[0] * grid.cols + code[1] + 6].cp); // under the `a`
    // On another line: gone.
    ed.setCursor(14);
    l = prepare(&ed, &font, 50 * Grid.cell_w, 12 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    try std.testing.expect(find(&grid, "unused local") == null);
}

test "terminal mode: every diagnostic on the cursor's line, the rightmost first, the others' pointers running down" {
    const Grid = @import("../../tui/Grid.zig");
    const gpa = std.testing.allocator;
    var ed = try Editor.init(gpa, std.testing.io);
    defer ed.deinit();
    try ed.text().insert(gpa, 0, "const a = b;\nnext\n");
    const diags = try gpa.alloc(Lsp.Diagnostic, 2);
    diags[0] = .{ .line = 0, .col = 6, .end_line = 0, .end_col = 7, .severity = .err, .message = try gpa.dupe(u8, "unused a") };
    diags[1] = .{ .line = 0, .col = 10, .end_line = 0, .end_col = 11, .severity = .warning, .message = try gpa.dupe(u8, "unknown b") };
    try ed.check_results.append(gpa, .{ .buffer = ed.buffer, .diags = diags, .libc = false });
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 50, 12);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const find = struct {
        fn f(g: *const Grid, needle: []const u8) ?[2]usize {
            var buf: [64]u8 = undefined;
            for (0..g.rows) |r| {
                for (0..g.cols) |c| buf[c] = std.math.cast(u8, g.cells[r * g.cols + c].cp) orelse '?';
                if (std.mem.indexOf(u8, buf[0..g.cols], needle)) |c| return .{ r, c };
            }
            return null;
        }
    }.f;
    ed.setCursor(0);
    const l = prepare(&ed, &font, 50 * Grid.cell_w, 12 * Grid.cell_h);
    draw(&ed, &font, Theme.get(ed.theme.index), l);
    const code = find(&grid, "const a").?;
    const b_msg = find(&grid, "unknown b").?;
    const a_msg = find(&grid, "unused a").?;
    try std.testing.expectEqual(code[0] + 1, b_msg[0]);
    try std.testing.expectEqual(code[0] + 2, a_msg[0]);
    try std.testing.expectEqual(code[0] + 3, find(&grid, "next").?[0]);
    const at = struct {
        fn f(g: *const Grid, r: usize, c: usize) u21 {
            return g.cells[r * g.cols + c].cp;
        }
    }.f;
    try std.testing.expectEqual('│', at(&grid, b_msg[0], code[1] + 6)); // a's, on its way down
    try std.testing.expectEqual('└', at(&grid, b_msg[0], code[1] + 10));
    try std.testing.expectEqual('└', at(&grid, a_msg[0], code[1] + 6));
}

test "terminal mode: the mouse resting on a diagnostic pops it up" {
    const Grid = @import("../../tui/Grid.zig");
    const gpa = std.testing.allocator;
    var ed = try Editor.init(gpa, std.testing.io);
    defer ed.deinit();
    try ed.text().insert(gpa, 0, "const a = 1;\nnext\nmore\n");
    const diags = try gpa.alloc(Lsp.Diagnostic, 1);
    diags[0] = .{ .line = 0, .col = 6, .end_line = 0, .end_col = 7, .severity = .err, .message = try gpa.dupe(u8, "unused local constant") };
    try ed.check_results.append(gpa, .{ .buffer = ed.buffer, .diags = diags, .libc = false });
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 50, 12);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const theme = Theme.get(ed.theme.index);
    const l = prepare(&ed, &font, 50 * Grid.cell_w, 12 * Grid.cell_h);
    // The pointer over the `a` (the gutter is 5 cells), the cursor elsewhere.
    const cell = hoverCell(&ed, &font, (5 + 6 + 0.5) * Grid.cell_w, 0.5 * Grid.cell_h).?;
    try std.testing.expectEqual([2]usize{ 0, 6 }, cell);
    try std.testing.expectEqual(null, hoverCell(&ed, &font, 2 * Grid.cell_w, 0.5 * Grid.cell_h)); // the gutter
    resting.mouseHover(&ed, cell);
    ed.now = notifications.timeAfter(&ed, 500);
    draw(&ed, &font, theme, l);
    var found = false;
    for (0..grid.rows) |r| {
        var buf: [64]u8 = undefined;
        for (0..grid.cols) |c| buf[c] = std.math.cast(u8, grid.cells[r * grid.cols + c].cp) orelse '?';
        if (std.mem.indexOf(u8, buf[0..grid.cols], "unused local") != null) found = true;
    }
    try std.testing.expect(found);
}
