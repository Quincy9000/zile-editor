//! Over the text: cursors, selections, search matches and the yank flash.

const std = @import("std");
const rl = @import("raylib");
const Editor = @import("../../Editor.zig");
const Font = @import("../Font.zig");
const Theme = @import("../Theme.zig");
const gfx = @import("../gfx.zig");
const operators = @import("../../editing/operators.zig");
const inlay = @import("../../editor/inlay.zig");
const row_model = @import("../../editor/row_model.zig");
const folding = @import("../../editor/folding.zig");
const block_visual = @import("../../editor/block_visual.zig");
const row_search = @import("../../editor/row_search.zig");

const render = @import("../render.zig");
const Layout = render.Layout;
const colX = render.colX;
const dcol = render.dcol;
const dcolEnd = render.dcolEnd;
const draw = render.draw;
const prepare = render.prepare;
const rect = render.rect;
const unwrappedWindow = render.unwrappedWindow;
const winEnd = render.winEnd;

const scrollPx = @import("text.zig").scrollPx;

/// The screen row of text position `pos` and its visual column, with the
/// column window set to the row it is on (a wrapped line's piece).
pub fn posRow(ed: *Editor, pos: usize) ?struct { row: usize, col: usize } {
    const t = ed.text();
    const line = t.lineOf(pos);
    const col = row_model.visualCol(ed, line, pos - t.lineStart(line));
    if (!row_model.layered(ed)) {
        unwrappedWindow(ed);
        return .{ .row = row_model.screenRow(ed, line) orelse return null, .col = col };
    }
    var seg_buf: [Editor.max_segments]Editor.Seg = undefined;
    const vis = folding.visibleLine(ed, line);
    const segs = row_model.segments(ed, vis, &seg_buf);
    const k = if (vis == line) row_model.segmentIndex(segs, col) else 0;
    if (inlay.wraps(ed)) {
        render.win_left = segs[k].start;
        render.win_right = segs[k].end;
        render.win_indent = segs[k].indent;
    } else unwrappedWindow(ed);
    const row = row_model.rowOnScreen(ed, .{ .line = vis, .sub = @intCast(row_model.lensRows(ed, vis) + k) }) orelse return null;
    return .{ .row = row, .col = col };
}

pub fn drawCursorAt(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, pos: usize, color: rl.Color) void {
    const at = posRow(ed, pos) orelse return;
    const row = at.row;
    const col = at.col + if (pos == ed.view.cursor) block_visual.cursorShift(ed) else 0;
    // At the end of a wrapped row the cursor sits at its last cell.
    if (col < render.win_left or col > winEnd(l) or (col == winEnd(l) and render.win_right == std.math.maxInt(usize))) return;
    const x = colX(font, l, @min(col, winEnd(l)));
    const y = @as(f32, @floatFromInt(row)) * font.cell_h + scrollPx(ed, font);
    // The terminal's own cursor goes on the focused one (a no-op in a window).
    if (color.a == 255) gfx.cursor(x, y, switch (ed.mode) {
        .insert => if (ed.insert.over.on) .underline else .bar,
        .operator => .underline,
        else => .block,
    });
    // In a terminal the real cursor is the focused one, drawn over the cell
    // as it is: painting our block under it too would hand the terminal a
    // cursor-colored cell, and a terminal whose cursor text is "the cell's
    // background" (kitty's `cursor_text_color background`) would then draw
    // the letter in the cursor's own color.
    if (gfx.grid != null and color.a == 255) return;
    switch (ed.mode) {
        // (`R`, typing over: a line under what is next.)
        .insert => if (ed.insert.over.on) rect(x, y + font.cell_h - 3, font.cell_w, 3, color) else rect(x, y, 2, font.cell_h, color),
        // Half block: an operator is waiting for its motion.
        .operator => rect(x, y + font.cell_h / 2, font.cell_w, font.cell_h / 2, color),
        .normal, .picker, .picker_normal, .visual, .search => {
            rect(x, y, font.cell_w, font.cell_h, color);
            // Redraw the character under the block in the contrasting color.
            const t = ed.text();
            if (pos < t.lineEnd(t.lineOf(pos)) and col == at.col) {
                var it = Font.Utf8Lossy{ .bytes = t.slice(pos, @min(pos + 4, t.len())) };
                if (it.next()) |cp| {
                    if (cp != '\t' and cp != ' ') font.drawCodepoint(cp, x, y, theme.cursor_text);
                }
            }
        },
    }
}

/// Highlights the part of `line` inside the visual selection.
pub fn drawSelection(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, sel: operators.Range, line: usize, y: f32) void {
    drawRange(ed, font, l, sel, line, y, theme.selection_bg);
}

/// The block's columns on `line`, past the end of a short line too: the
/// rectangle keeps its shape (`$` blocks stop at each line's end).
pub fn drawBlockRow(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, b: block_visual.Block, line: usize, y: f32) void {
    const bytes = ed.text().lineSlice(line);
    const end_of_line = dcol(bytes, bytes.len, ed.options.tab_width) + 1;
    const c1 = if (b.right == std.math.maxInt(usize)) end_of_line else b.right;
    if (c1 <= b.left) return;
    const end = @min(c1, winEnd(l));
    const start = @max(b.left, render.win_left);
    if (end <= start) return;
    rect(colX(font, l, start), y, @as(f32, @floatFromInt(end - start)) * font.cell_w, font.cell_h, theme.selection_bg);
}

/// Colors the part of `line` inside `sel`.
pub fn drawRange(ed: *Editor, font: *const Font, l: Layout, sel: operators.Range, line: usize, y: f32, color: rl.Color) void {
    const t = ed.text();
    const ls = t.lineStart(line);
    const le = t.lineEnd(line);
    // Linewise ranges stop before the last line's break; still highlight it.
    const sel_end = if (sel.linewise) t.lineEnd(t.lineOf(sel.end)) + 1 else sel.end;
    if (sel_end <= ls or sel.start > le) return;
    const tab = ed.options.tab_width;
    const bytes = t.lineSlice(line);
    const c0 = dcol(bytes, @max(sel.start, ls) - ls, tab);
    // Selecting past the end of the line covers one extra cell for the break.
    const c1 = if (sel_end > le) dcol(bytes, bytes.len, tab) + 1 else dcolEnd(bytes, sel_end - ls, tab);
    // On a wrapped line's row: the part of the range on that row (the line
    // break's extra cell goes on its last row).
    const end = @min(c1, winEnd(l));
    if (end <= render.win_left or c0 >= winEnd(l)) return;
    const x0 = colX(font, l, @max(c0, render.win_left));
    const w = @as(f32, @floatFromInt(end - @max(c0, render.win_left))) * font.cell_w;
    rect(x0, y, w, font.cell_h, color);
}

/// Background for every match of the active search on `line`; the match
/// under the cursor is brighter.
pub fn drawSearchMatches(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, line: usize, y: f32) void {
    const t = ed.text();
    const ls = t.lineStart(line);
    const at_cursor: ?usize = if (ed.ghost == null and ed.view.cursor >= ls) ed.view.cursor - ls else null;
    drawMatchesIn(ed, font, theme, l, t.lineSlice(line), at_cursor, y);
}

/// Search match backgrounds in `bytes` (a text or ghost line); the match
/// starting at `cursor_col` is brighter.
pub fn drawMatchesIn(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, bytes: []const u8, cursor_col: ?usize, y: f32) void {
    const pattern = row_search.searchPattern(ed) orelse return;
    if (pattern.needle.len == 0) return;
    const tab = ed.options.tab_width;
    var i: usize = 0;
    while (pattern.forward(bytes, i)) |m| : (i = m + 1) {
        const c0 = dcol(bytes, m, tab);
        const c1 = dcolEnd(bytes, m + (pattern.matchLen(bytes, m) orelse continue), tab);
        if (c1 <= render.win_left or c0 >= winEnd(l)) continue;
        const start = @max(c0, render.win_left);
        const x = colX(font, l, start);
        const w = @as(f32, @floatFromInt(@min(c1, winEnd(l)) - start)) * font.cell_w;
        const current = cursor_col != null and cursor_col.? == m;
        rect(x, y, w, font.cell_h, if (current) theme.search_current else theme.search_match);
    }
}

/// The text just yanked, lit and fading.
pub fn drawYankFlash(ed: *Editor, font: *const Font, _: *const Theme, l: Layout, line: usize, y: f32) void {
    const f = ed.yank_flash orelse return;
    if (f.buffer != ed.buffer) return;
    const t = ed.text();
    const ls = t.lineStart(line);
    const le = t.lineEnd(line);
    if (f.end < ls or f.start > le or f.start >= t.len() and !f.linewise) return;
    const bytes = t.lineSlice(line);
    const tab = ed.options.tab_width;
    const from = if (f.linewise) 0 else (if (f.start > ls) f.start - ls else 0);
    const to = if (f.linewise) bytes.len else @min(f.end -| ls, bytes.len);
    const c0 = dcol(bytes, from, tab);
    // An empty line, or one whose break is yanked, still shows a cell.
    const c1 = @max(dcolEnd(bytes, to, tab), c0 + 1);
    if (c1 <= render.win_left or c0 >= winEnd(l)) return;
    const start = @max(c0, render.win_left);
    const x = colX(font, l, start);
    const w = @as(f32, @floatFromInt(@min(c1, winEnd(l)) - start)) * font.cell_w;
    // Yellow on any theme, see-through enough to read the text under it.
    const alpha: u8 = @intFromFloat(140 * f.strength(ed.now));
    rect(x, y, w, font.cell_h, .{ .r = 255, .g = 214, .b = 51, .a = alpha });
}

test "terminal mode: the focused cursor's cell keeps its colors" {
    // The terminal draws its own cursor over the cell; a cursor-colored
    // cell under it turns `cursor_text_color background` into blue on blue.
    const Grid = @import("../../tui/Grid.zig");
    const gpa = std.testing.allocator;
    var ed = try Editor.init(gpa, std.testing.io);
    defer ed.deinit();
    try ed.text().insert(gpa, 0, "hello\n");
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 40, 10);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const theme = Theme.get(ed.theme.index);
    const l = prepare(&ed, &font, 40 * Grid.cell_w, 10 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    const cur = grid.cursor orelse return error.NoCursor;
    const cell = grid.cells[cur.row * grid.cols + cur.col];
    try std.testing.expectEqual('h', cell.cp);
    try std.testing.expect(!std.meta.eql(cell.bg, theme.cursor));
    try std.testing.expect(!std.meta.eql(cell.fg, cell.bg));
}
