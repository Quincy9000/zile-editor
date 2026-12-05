//! Draws find and replace across the project (`SPC c`; `<C-r>` in the grep
//! picker): the form, and each line to change as it will read.

const std = @import("std");
const rl = @import("raylib");
const Font = @import("Font.zig");
const Theme = @import("Theme.zig");
const render = @import("render.zig");
const gfx = @import("gfx.zig");
const Replace = @import("../editing/Replace.zig");
const LineInput = @import("../input/LineInput.zig");
const rect = render.rect;
const hits = @import("hits.zig");
const cells = render.cells;
const picker_view = @import("picker_view.zig");

/// One field of the form: its name, and its text with the cursor when it
/// is the one typed into.
fn drawField(font: *const Font, theme: *const Theme, name: []const u8, input: *const LineInput, focused: bool, x0: f32, y: f32, color: rl.Color) void {
    var x = font.drawText(name, x0, y, if (focused) theme.mode_picker else theme.status_dim);
    x = font.drawText(" › ", x, y, theme.status_dim);
    const text = input.items();
    const at = @min(input.cursor, text.len);
    x = font.drawText(text[0..at], x, y, color);
    _ = font.drawText(text[at..], x, y, color);
    if (!focused) return;
    if (gfx.grid == null) rect(x, y + 2, 2, font.cell_h - 4, theme.cursor);
    gfx.cursor(x, y, .bar);
}

/// The replace form: what to find and what to put there, over the lines
/// with matches, grouped by file, each as it is (matches in red) and as it
/// will be (replacements in green). Skipped lines are dimmed. Below: the
/// options (and, with regex on, what a regex can say), then the keys.
pub fn drawReplace(r: *Replace, font: *const Font, theme: *const Theme, l: render.Layout, replacement: *const LineInput) void {
    const cw = font.cell_w;
    const ch = font.cell_h;
    const d = picker_view.dock(font, l, picker_view.listRows(font, l) + 2);
    const box_cols = d.cols;
    const box_rows = d.rows;
    const bx = d.bx;
    const by = d.by;
    const bw = d.bw;
    const bh = d.bh;
    picker_view.drawPanel(theme, d);
    hits.scrollArea(bx, by, bw, bh, .replace);

    // Find    › needle                                  12 in 4 files
    // Replace › replacement
    drawField(font, theme, "Find   ", &r.find, r.field == .find, bx + cw, by, theme.diff_delete);
    drawField(font, theme, "Replace", replacement, r.field == .with, bx + cw, by + ch, theme.diff_add);
    var buf: [64]u8 = undefined;
    const rows = r.matches();
    const c = r.counts();
    const count = if (r.busy()) "searching…" else if (r.failed()) "rg failed" else if (r.find.items().len == 0) "" else std.fmt.bufPrint(&buf, "{d} in {d} file{s}{s}", .{
        c.matches, c.files, if (c.files == 1) "" else "s", if (r.truncated()) " (first 10000)" else "",
    }) catch "";
    _ = font.drawText(count, bx + @as(f32, @floatFromInt(box_cols -| (cells(count) + 1))) * cw, by, theme.status_dim);
    rect(bx, by + 2 * ch, bw, 1, theme.popup_border);

    // The options, and the keys.
    const max_cells = box_cols -| 2;
    drawReplaceKeys(r, font, theme, bx, by + bh - 2 * ch, max_cells);

    const visible = box_rows -| 5; // the fields, the list, options, keys
    const list_y = by + 2 * ch;
    if (rows.len == 0) {
        var eb: [256]u8 = undefined;
        drawMarked(font, replaceEmpty(r, &eb), &.{}, bx + cw, list_y, max_cells, theme.status_dim, theme.status_dim);
        return;
    }

    // Keep the selection on screen (rows: a header per file, two per line).
    if (r.selected < r.top) r.top = r.selected;
    while (r.top < r.selected and replaceRows(r, r.top, r.selected) > visible) r.top += 1;

    var y = list_y;
    const y_end = y + @as(f32, @floatFromInt(visible)) * ch;
    const text_cols = box_cols -| 9;
    var i = r.top;
    while (i < rows.len and y < y_end) : (i += 1) {
        const m = rows[i];
        if (i == r.top or !std.mem.eql(u8, rows[i - 1].path, m.path)) {
            _ = font.drawText(m.path, bx + cw, y, if (m.skip) theme.status_dim else theme.whichkey_group);
            y += ch;
            if (y >= y_end) break;
        }
        const n_rows: f32 = if (m.skip) 1 else 2;
        if (i == r.selected) {
            rect(bx, y, bw, ch * n_rows, theme.selection_bg);
            rect(bx, y, 2, ch * n_rows, theme.cursor);
        }
        var nb: [16]u8 = undefined;
        const num = std.fmt.bufPrint(&nb, "{d: >5}  ", .{m.line + 1}) catch "";
        const tx = font.drawText(num, bx + cw, y, theme.gutter_fg);
        if (m.skip) {
            drawMarked(font, m.text, &.{}, tx, y, text_cols, theme.status_dim, theme.status_dim);
            y += ch;
            continue;
        }
        // As it is: each match marked.
        var spans: [32][2]usize = undefined;
        const n = @min(m.subs.len, spans.len);
        for (m.subs[0..n], spans[0..n]) |sub, *sp| sp.* = .{ sub.start, sub.end };
        drawMarked(font, m.text, spans[0..n], tx, y, text_cols, theme.fg, theme.diff_delete);
        y += ch;
        if (y >= y_end) break;
        // As it will be: each replacement marked.
        var line_buf: [2048]u8 = undefined;
        var new_spans: [32][2]usize = undefined;
        const after = replacedLine(m.text, m.subs[0..n], &line_buf, &new_spans);
        drawMarked(font, after.text, after.spans, tx, y, text_cols, theme.fg, theme.diff_add);
        y += ch;
    }
}

/// The replace form's bottom two rows at `y`: regex and whole word on or
/// off (with what a regex can say, when on), then the keys.
fn drawReplaceKeys(r: *const Replace, font: *const Font, theme: *const Theme, bx: f32, y: f32, max_cells: usize) void {
    const cw = font.cell_w;
    var x = font.drawText("C-r regex ", bx + cw, y, theme.status_dim);
    x = font.drawText(if (r.options.regex) "on" else "off", x, y, if (r.options.regex) theme.diff_add else theme.status_dim);
    x = font.drawText(" · C-b whole word ", x, y, theme.status_dim);
    x = font.drawText(if (r.options.word) "on" else "off", x, y, if (r.options.word) theme.diff_add else theme.status_dim);
    const used: usize = @intFromFloat((x - bx) / cw);
    const help = if (r.options.regex)
        "· . any character · \\w+ a word · \\d+ a number · \\s a space · (…) a group, $1 in the replacement · a|b either · ^ $ the line's ends · \\. a real dot"
    else
        "· the text exactly as typed (a capital makes it case-sensitive)";
    drawMarked(font, help, &.{}, x + cw, y, max_cells -| (used + 1), theme.status_dim, theme.status_dim);
    const hint = if (r.field == .find)
        "Tab the replacement · Enter the replacement · ↑↓ move · C-x skip line · C-f skip file · Esc close"
    else
        "Tab what to find · Enter replace all · ↑↓ move · C-x skip line · C-f skip file · Esc close";
    drawMarked(font, hint, &.{}, bx + cw, y + font.cell_h, max_cells, theme.status_dim, theme.status_dim);
}

/// What the replace form's list says when it has no rows.
fn replaceEmpty(r: *const Replace, buf: []u8) []const u8 {
    return if (r.find.items().len == 0)
        "type what to find"
    else if (r.busy())
        ""
    else if (r.complaintOf()) |e|
        std.fmt.bufPrint(buf, "rg can't read that{s}: {s}", .{ if (r.options.regex) " regex yet" else "", e }) catch e
    else if (r.failed())
        "rg could not search here"
    else
        "no matches";
}

/// `text` with `subs` replaced, into `buf` (cut short when it doesn't fit),
/// and where each replacement is in it.
fn replacedLine(text: []const u8, subs: []const Replace.Sub, buf: []u8, spans: [][2]usize) struct { text: []const u8, spans: []const [2]usize } {
    var len: usize = 0;
    var from: usize = 0;
    var k: usize = 0;
    for (subs) |sub| {
        if (k == spans.len) break;
        const before = text[from..sub.start];
        if (len + before.len + sub.with.len > buf.len) break;
        @memcpy(buf[len..][0..before.len], before);
        len += before.len;
        @memcpy(buf[len..][0..sub.with.len], sub.with);
        spans[k] = .{ len, len + sub.with.len };
        k += 1;
        len += sub.with.len;
        from = sub.end;
    }
    const rest = text[@min(from, text.len)..];
    const take = @min(rest.len, buf.len - len);
    @memcpy(buf[len..][0..take], rest[0..take]);
    len += take;
    return .{ .text = buf[0..len], .spans = spans[0..k] };
}

/// Screen rows the list takes from line `from` through line `to`.
fn replaceRows(r: *const Replace, from: usize, to: usize) usize {
    var n: usize = 0;
    const rows = r.matches();
    for (from..to + 1) |i| {
        if (i == from or !std.mem.eql(u8, rows[i - 1].path, rows[i].path)) n += 1;
        n += if (rows[i].skip) 1 else 2;
    }
    return n;
}

/// A code line without its indentation, tabs as spaces, in at most
/// `max_cells`; the byte ranges `marks` (ascending) in `mark_color`.
fn drawMarked(font: *const Font, line: []const u8, marks: []const [2]usize, x: f32, y: f32, max_cells: usize, color: rl.Color, mark_color: rl.Color) void {
    var start: usize = 0;
    while (start < line.len and (line[start] == ' ' or line[start] == '\t')) start += 1;
    var it = Font.Utf8Lossy{ .bytes = line[start..] };
    var col: usize = 0;
    var mi: usize = 0;
    while (true) {
        const at = start + it.i;
        const cp = it.next() orelse break;
        if (col >= max_cells) break;
        while (mi < marks.len and marks[mi][1] <= at) mi += 1;
        const marked = mi < marks.len and marks[mi][0] <= at;
        if (cp == '\t') {
            col += 4;
            continue;
        }
        if (cp != ' ' and cp != '\r') font.drawCodepoint(cp, x + @as(f32, @floatFromInt(col)) * font.cell_w, y, if (marked) mark_color else color);
        col += 1;
    }
}
