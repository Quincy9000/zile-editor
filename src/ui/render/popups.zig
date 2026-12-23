//! Popups at the cursor: hover, a diagnostic's, signature help, completion
//! and its docs.

const std = @import("std");
const Editor = @import("../../Editor.zig");
const Completion = @import("../../lsp/Completion.zig");
const Font = @import("../Font.zig");
const Theme = @import("../Theme.zig");
const gfx = @import("../gfx.zig");
const hits = @import("../hits.zig");
const Lsp = @import("../../lsp/Lsp.zig");
const borders = @import("../../editor/borders.zig");
const row_model = @import("../../editor/row_model.zig");
const completion_ops = @import("../../editor/completion_ops.zig");

const render = @import("../render.zig");
const Layout = render.Layout;
const cells = render.cells;
const clip = render.clip;
const colX = render.colX;
const draw = render.draw;
const prepare = render.prepare;
const rect = render.rect;
const winEnd = render.winEnd;

const diagColor = @import("diagnostics.zig").diagColor;

const posRow = @import("selections.zig").posRow;

/// Screen position of a text position, if visible.
pub fn cellPos(ed: *Editor, font: *const Font, l: Layout, pos: usize) ?struct { x: f32, y: f32 } {
    const at = posRow(ed, pos) orelse return null;
    if (at.row >= l.rows or at.col < render.win_left) return null;
    return .{
        .x = colX(font, l, @min(at.col, winEnd(l))),
        .y = @as(f32, @floatFromInt(at.row)) * font.cell_h,
    };
}

/// A bordered box of `rows` x `cols` cells next to the line at `anchor_y`:
/// below it if there is room, else above. Returns its top-left.
const BoxAt = struct { x: f32, y: f32 };

pub fn popupBox(font: *const Font, theme: *const Theme, l: Layout, x0: f32, anchor_y: f32, cols: usize, rows: usize) BoxAt {
    return popupBoxUnder(font, theme, l, x0, anchor_y, 0, cols, rows);
}

/// `popupBox`, below the line at `anchor_y` and `gap` more (room for
/// another popup there), else above the line.
fn popupBoxUnder(font: *const Font, theme: *const Theme, l: Layout, x0: f32, anchor_y: f32, gap: f32, cols: usize, rows: usize) BoxAt {
    const w = @as(f32, @floatFromInt(cols)) * font.cell_w;
    const h = @as(f32, @floatFromInt(rows)) * font.cell_h;
    const below = anchor_y + font.cell_h + gap;
    const y = if (below + h <= l.status_y) below else @max(anchor_y - h, 0);
    const x = @max(@min(x0, l.width - w - 1), 0);
    rect(x - 1, y - 1, w + 2, h + 2, theme.popup_border);
    rect(x, y, w, h, theme.popup_bg);
    return .{ .x = x, .y = y };
}

pub fn drawHover(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout) void {
    const text = ed.hover orelse return;
    const at = cellPos(ed, font, l, ed.view.cursor) orelse return;
    // Markdown fences are noise in a plain-text box.
    var lines: [24][]const u8 = undefined;
    var n: usize = 0;
    var width: usize = 1;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "```")) continue;
        if (n == lines.len) break;
        lines[n] = line;
        n += 1;
        width = @max(width, cells(line));
    }
    while (n > 0 and std.mem.trim(u8, lines[n - 1], " ").len == 0) n -= 1;
    if (n == 0) return;
    const cols = @min(width + 2, 80);
    const box = popupBox(font, theme, l, at.x, at.y, cols, n);
    for (lines[0..n], 0..) |line, i| {
        _ = font.drawText(clip(line, cols - 2), box.x + font.cell_w, box.y + @as(f32, @floatFromInt(i)) * font.cell_h, theme.fg);
    }
}

/// The diagnostics the mouse rests on, whole, in a box by it.
pub fn drawDiagHover(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout) void {
    if (ed.hover != null) return;
    var found: [4]*const Lsp.Diagnostic = undefined;
    // The mouse's (the cursor line's are rows under it: row_model.diagText).
    const diags = borders.hoveredDiagnostics(ed, &found);
    if (diags.len == 0) return;
    const x0 = l.text_x + @as(f32, @floatFromInt(ed.mouse_hover.?.col)) * font.cell_w;
    const y0 = @as(f32, @floatFromInt(ed.mouse_hover.?.row)) * font.cell_h;
    // Rows: each message word-wrapped, a bullet in its colour first.
    const max_cols: usize = @max(@min(l.cols -| 4, 80), 20);
    const Piece = struct { text: []const u8, diag: usize, first: bool };
    var pieces: [32]Piece = undefined;
    var n: usize = 0;
    var width: usize = 1;
    for (diags, 0..) |d, di| {
        var rest = std.mem.trim(u8, d.message, " \t\r\n");
        var first = true;
        while (rest.len > 0 and n < pieces.len) {
            const p = row_model.wrapPiece(rest, max_cols - 2);
            pieces[n] = .{ .text = p[0], .diag = di, .first = first };
            width = @max(width, cells(p[0]));
            n += 1;
            rest = p[1];
            first = false;
        }
    }
    if (n == 0) return;
    const cols = width + 4;
    const box = popupBox(font, theme, l, x0, y0, cols, n);
    for (pieces[0..n], 0..) |p, i| {
        const y = box.y + @as(f32, @floatFromInt(i)) * font.cell_h;
        if (p.first) _ = font.drawText("●", box.x + font.cell_w, y, diagColor(theme, diags[p.diag].severity));
        _ = font.drawText(p.text, box.x + 3 * font.cell_w, y, theme.fg);
    }
}

/// The rows signature help takes under the cursor line: its signature,
/// and its documentation's first line.
pub fn signatureRows(ed: *const Editor) usize {
    const sig = ed.signature orelse return 0;
    return if (sig.doc.len > 0) 2 else 1;
}

/// Signature help, as virtual lines under the cursor line (the text below
/// moves down for them, so nothing is covered): the call's signature with
/// the current parameter highlighted, then its documentation's first line.
/// `x`: where the call is; `y`: the first row's.
pub fn drawSignatureRows(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, x0: f32, y: f32) void {
    const sig = ed.signature orelse return;
    const max_cols: usize = @min(@as(usize, @intFromFloat(l.width / font.cell_w)) -| 4, 100);
    const label_cells = cells(sig.label);
    // Long signatures: show the window around the current parameter.
    var skip: usize = 0;
    if (label_cells > max_cols) {
        const param_end_cells = cells(sig.label[0..sig.param_end]);
        if (param_end_cells + 2 > max_cols) skip = param_end_cells + 2 - max_cols;
    }
    const shown_cells = @min(label_cells - skip, max_cols);
    const doc_cells = @min(cells(sig.doc), max_cols);
    const cols = @max(shown_cells, doc_cells) + 2;
    const w = @as(f32, @floatFromInt(cols)) * font.cell_w;
    const h = @as(f32, @floatFromInt(signatureRows(ed))) * font.cell_h;
    const x = @max(@min(x0, l.width - w - 1), l.text_x);
    rect(x, y, w, h, theme.popup_bg);

    var cx = x + font.cell_w;
    var it = Font.Utf8Lossy{ .bytes = sig.label };
    var n: usize = 0;
    while (true) : (n += 1) {
        const offset = it.i;
        const cp = it.next() orelse break;
        if (n < skip) continue;
        if (n - skip >= shown_cells) break;
        const in_param = offset >= sig.param_start and offset < sig.param_end;
        if (in_param) rect(cx, y + font.cell_h - 2, font.cell_w, 1, theme.whichkey_key);
        if (cp != ' ') font.drawCodepoint(cp, cx, y, if (in_param) theme.whichkey_key else theme.fg);
        cx += font.cell_w;
    }
    if (sig.doc.len > 0) _ = font.drawText(clip(sig.doc, max_cols), x + font.cell_w, y + font.cell_h, theme.status_dim);
}

/// `sig_below`: the height signature help takes under the cursor line (the
/// list goes below it).
pub fn drawCompletion(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, sig_below: f32) void {
    const c = completion_ops.completionShown(ed) orelse return;
    // Under the name being typed (not the `.` before it, when the server's
    // edit starts there).
    const at = cellPos(ed, font, l, @min(c.word_start + c.lead, ed.view.cursor)) orelse return;
    const max_rows = 10;
    const rows = @min(c.shown.items.len, max_rows);
    // Scrolled only as far as keeps the selection in view.
    const first = c.scrollTo(max_rows);
    var label_w: usize = 1;
    var detail_w: usize = 0;
    // What each one is (fn, var, type...), in a column of its own before
    // the names, which stay under the word being typed.
    var tag_w: usize = 0;
    for (c.shown.items[first .. first + rows]) |i| {
        label_w = @max(label_w, cells(c.items[i].label));
        detail_w = @max(detail_w, cells(c.items[i].detail));
        tag_w = @max(tag_w, Completion.kindTag(c.items[i]).len);
    }
    label_w = @min(label_w, 40);
    detail_w = @min(detail_w, 40);
    const tag_cols = if (tag_w > 0) tag_w + 1 else 0;
    const cols = tag_cols + label_w + (if (detail_w > 0) detail_w + 2 else 0) + 2;
    const box = popupBoxUnder(font, theme, l, at.x - font.cell_w * @as(f32, @floatFromInt(tag_cols + 1)), at.y, sig_below, cols, rows);
    const label_x = box.x + font.cell_w * @as(f32, @floatFromInt(tag_cols + 1));
    hits.scrollArea(box.x, box.y, @as(f32, @floatFromInt(cols)) * font.cell_w, @as(f32, @floatFromInt(rows)) * font.cell_h, .completion);
    for (c.shown.items[first .. first + rows], first..) |i, row| {
        const item = c.items[i];
        const y = box.y + @as(f32, @floatFromInt(row - first)) * font.cell_h;
        hits.hit(box.x, y, @as(f32, @floatFromInt(cols)) * font.cell_w, font.cell_h, .{ .completion = row });
        if (row == c.selected) {
            rect(box.x, y, @as(f32, @floatFromInt(cols)) * font.cell_w, font.cell_h, theme.selection_bg);
        }
        const tag = Completion.kindTag(item);
        if (tag.len > 0) _ = font.drawText(tag, box.x + font.cell_w, y, kindColor(theme, item));
        _ = font.drawText(clip(item.label, label_w), label_x, y, theme.fg);
        if (item.detail.len > 0) {
            const dx = label_x + @as(f32, @floatFromInt(label_w + 2)) * font.cell_w;
            _ = font.drawText(clip(item.detail, detail_w), dx, y, theme.status_dim);
        }
    }
    drawCompletionDoc(c, font, theme, l, box.x, box.y, cols);
}

/// The selected suggestion's documentation, beside the list (on the side
/// with room for it; none when neither has).
/// The color of an item's kind tag: that of such a thing in the code.
fn kindColor(theme: *const Theme, item: Completion.Item) Theme.Color {
    if (item.user_snippet or item.markup or item.from_buffer) return theme.status_dim;
    return theme.syntax.get(switch (item.kind) {
        2, 3, 4 => .function,
        5, 10 => .property,
        7, 8, 13, 22, 25 => .type,
        9 => .module,
        14 => .keyword,
        11, 12, 20, 21 => .constant,
        6 => .parameter,
        else => return theme.status_dim,
    });
}

fn drawCompletionDoc(c: *Completion, font: *const Font, theme: *const Theme, l: Layout, list_x: f32, list_y: f32, list_cols: usize) void {
    const text = c.docText();
    if (text.len == 0) return;
    const max_rows = 16;
    var lines: [max_rows][]const u8 = undefined;
    var n: usize = 0;
    var width: usize = 1;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (n == lines.len) {
            lines[n - 1] = "…";
            break;
        }
        lines[n] = line;
        n += 1;
        width = @max(width, cells(line));
    }
    const cols = @min(width, Completion.doc_cols) + 2;
    const w = @as(f32, @floatFromInt(cols)) * font.cell_w;
    const h = @as(f32, @floatFromInt(n)) * font.cell_h;
    const list_w = @as(f32, @floatFromInt(list_cols)) * font.cell_w;
    const right = list_x + list_w + 2;
    const x = if (right + w + 1 <= l.width) right else if (list_x - w - 2 >= 0) list_x - w - 2 else return;
    // Kept on the screen when the list is near the bottom.
    const y = @max(@min(list_y, l.status_y - h - 1), 0);
    rect(x - 1, y - 1, w + 2, h + 2, theme.popup_border);
    rect(x, y, w, h, theme.popup_bg);
    for (lines[0..n], 0..) |line, i| {
        _ = font.drawText(clip(line, cols - 2), x + font.cell_w, y + @as(f32, @floatFromInt(i)) * font.cell_h, theme.fg);
    }
}

test "terminal mode: a popup over the cursor hides the terminal's cursor" {
    const Grid = @import("../../tui/Grid.zig");
    const gpa = std.testing.allocator;
    var ed = try Editor.init(gpa, std.testing.io);
    defer ed.deinit();
    try ed.text().insert(gpa, 0, "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n");
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 60, 12);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const theme = Theme.get(ed.theme.index);
    try ed.feed("9G");
    var l = prepare(&ed, &font, 60 * Grid.cell_w, 12 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    try std.testing.expect(grid.cursor != null);
    // SPC: which-key fills the rows above the status line, over line 9.
    try ed.feed("<Space>");
    l = prepare(&ed, &font, 60 * Grid.cell_w, 12 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    try std.testing.expect(grid.cursor == null);
    try ed.feed("<Esc>");
    l = prepare(&ed, &font, 60 * Grid.cell_w, 12 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    try std.testing.expect(grid.cursor != null);
}

test "terminal mode: signature help is two rows under the line being typed; the code below moves down for them" {
    const Grid = @import("../../tui/Grid.zig");
    const gpa = std.testing.allocator;
    var ed = try Editor.init(gpa, std.testing.io);
    defer ed.deinit();
    try ed.text().insert(gpa, 0, "top\nf(\nbelow\n");
    try ed.feed("jA");
    ed.signature = .{ .label = try gpa.dupe(u8, "fn f(a: u8) void"), .param_start = 5, .param_end = 10, .doc = try gpa.dupe(u8, "Does f.") };
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 80, 20);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const theme = Theme.get(ed.theme.index);
    const l = prepare(&ed, &font, 80 * Grid.cell_w, 20 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    const call = gridRow(&grid, "f(").?;
    try std.testing.expectEqual(call + 1, gridRow(&grid, "fn f(a: u8) void").?);
    try std.testing.expectEqual(call + 2, gridRow(&grid, "Does f.").?);
    try std.testing.expectEqual(call + 3, gridRow(&grid, "below").?);
}

test "terminal mode: signature help comes before a suggestion's further lines" {
    const Grid = @import("../../tui/Grid.zig");
    const gpa = std.testing.allocator;
    var ed = try Editor.init(gpa, std.testing.io);
    defer ed.deinit();
    try ed.text().insert(gpa, 0, "top\nf(\nbelow\n");
    try ed.feed("jA");
    ed.signature = .{ .label = try gpa.dupe(u8, "fn f(a: u8) void"), .param_start = 5, .param_end = 10, .doc = try gpa.dupe(u8, "Does f.") };
    ed.ai.suggestion = .{ .buffer = ed.buffer, .pos = ed.view.cursor, .text = try gpa.dupe(u8, "one);\ng(two);\nh(three);") };
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 80, 20);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const theme = Theme.get(ed.theme.index);
    const l = prepare(&ed, &font, 80 * Grid.cell_w, 20 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    // The suggestion's first line is on the call's own; the signature is
    // right under the call, the rest of the suggestion after it.
    const call = gridRow(&grid, "f(one);").?;
    try std.testing.expectEqual(call + 1, gridRow(&grid, "fn f(a: u8) void").?);
    try std.testing.expectEqual(call + 2, gridRow(&grid, "Does f.").?);
    try std.testing.expectEqual(call + 3, gridRow(&grid, "g(two);").?);
    try std.testing.expectEqual(call + 4, gridRow(&grid, "h(three);").?);
    try std.testing.expectEqual(call + 5, gridRow(&grid, "below").?);
}

/// The first row of the grid with `needle` on it.
fn gridRow(g: *const @import("../../tui/Grid.zig"), needle: []const u8) ?usize {
    for (0..g.rows) |r| {
        var line: [160]u8 = undefined;
        var n: usize = 0;
        for (g.cells[r * g.cols ..][0..g.cols]) |cell| {
            n += std.unicode.utf8Encode(if (cell.cp == 0 or cell.cp > 0x10FFFF) ' ' else cell.cp, line[n..]) catch 0;
            if (n + 4 > line.len) break;
        }
        if (std.mem.indexOf(u8, line[0..n], needle) != null) return r;
    }
    return null;
}
