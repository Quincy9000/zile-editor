//! Git in the text: the sign column, old lines shown where they were, and
//! the changed lines of a side-by-side compare.

const char_width = @import("../../core/width.zig");
const Editor = @import("../../Editor.zig");
const motions = @import("../../core/motions.zig");
const Font = @import("../Font.zig");
const Theme = @import("../Theme.zig");
const row_model = @import("../../editor/row_model.zig");

const render = @import("../render.zig");
const Layout = render.Layout;
const rect = render.rect;

const drawMatchesIn = @import("selections.zig").drawMatchesIn;

const scrollPx = @import("text.zig").scrollPx;

/// A ghost line: an old HEAD line of a git hunk, shown inline (read-only).
pub fn drawGhostRow(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, line: usize, k: u32, y: f32) void {
    // Side by side: a blank row where the other side has a line.
    if (ed.buffer.compare != .none) {
        // (From the second cell: the first is the window's left border.)
        rect(font.cell_w, y, l.width - font.cell_w, font.cell_h, theme.fold_bg);
        if (ed.ghost) |g| if (g.line == line and g.k == k) rect(font.cell_w, y, l.width - font.cell_w, font.cell_h, theme.cursorline_bg);
        return;
    }
    rect(0, y, l.width, font.cell_h, theme.ghost_bg);
    if (ed.ghost) |g| {
        // A visual selection of ghost lines.
        if (ed.mode == .visual and g.line == line) if (g.anchor) |a| {
            if (k >= @min(a, g.k) and k <= @max(a, g.k)) rect(l.text_x, y, l.width - l.text_x, font.cell_h, theme.selection_bg);
        };
        if (g.line == line and g.k == k and ed.mode != .visual) rect(0, y, l.width, font.cell_h, theme.ghost_current_bg);
    }
    const sign_x = @as(f32, @floatFromInt(l.gutter_cols - 2)) * font.cell_w;
    _ = font.drawText("-", sign_x, y, theme.ghost_fg);
    if (ed.search_highlight) {
        const on_it: ?usize = if (ed.ghost) |g| (if (g.line == line and g.k == k) g.col else null) else null;
        drawMatchesIn(ed, font, theme, l, row_model.ghostText(ed, line, k), on_it, y);
    }
    rect(0, y, 3, font.cell_h, theme.diff_delete);
    const text = row_model.ghostText(ed, line, k);
    var it = Font.Utf8Lossy{ .bytes = text };
    var col: usize = 0;
    const left = ed.view.left;
    while (it.next()) |cp| {
        const next_col = if (cp == '\t') motions.nextTabStop(col, ed.options.tab_width) else col + char_width.of(cp);
        defer col = next_col;
        if (next_col <= left) continue;
        if (col >= left + l.cols) break;
        if (cp == '\t' or cp == ' ') continue;
        font.drawCodepoint(cp, l.text_x + @as(f32, @floatFromInt(col - left)) * font.cell_w, y, theme.ghost_fg);
    }
}

pub fn drawGhostCursor(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, g: Editor.GhostCursor) void {
    const row = row_model.rowOnScreen(ed, .{ .line = g.line, .ghost = g.k }) orelse return;
    const text = row_model.ghostText(ed, g.line, g.k);
    const col = motions.displayCol(text, @min(g.col, text.len), ed.options.tab_width);
    if (col < ed.view.left or col >= ed.view.left + l.cols) return;
    const x = l.text_x + @as(f32, @floatFromInt(col - ed.view.left)) * font.cell_w;
    const y = @as(f32, @floatFromInt(row)) * font.cell_h + scrollPx(ed, font);
    rect(x, y, font.cell_w, font.cell_h, theme.cursor);
    if (g.col < text.len) {
        var it = Font.Utf8Lossy{ .bytes = text[g.col..] };
        if (it.next()) |cp| if (cp != ' ' and cp != '\t') font.drawCodepoint(cp, x, y, theme.cursor_text);
    }
}

/// Whether `line` is one of a change's (of the buffer's diff).
pub fn changedLine(ed: *const Editor, line: usize) bool {
    const g = ed.buffer.git orelse return false;
    for (g.hunks.items) |hunk| {
        if (hunk.new_start > line) break;
        if (line < hunk.new_start + hunk.new_count) return true;
    }
    return false;
}

/// Gutter bar for git changes: green added, yellow changed; with ghost lines
/// off, a red tick where lines were deleted. (Side by side: the old side's
/// lines are red, the new side's green.)
pub fn drawGitSign(ed: *Editor, theme: *const Theme, line: usize, y: f32, h: f32) void {
    const g = ed.buffer.git orelse return;
    if (ed.buffer.compare != .none) {
        if (changedLine(ed, line)) rect(0, y, 3, h, if (ed.buffer.compare == .old) theme.diff_delete else theme.diff_add);
        return;
    }
    for (g.hunks.items) |hunk| {
        if (hunk.new_start > line + 1) break;
        if (hunk.new_count > 0 and line >= hunk.new_start and line < hunk.new_start + hunk.new_count) {
            rect(0, y, 3, h, if (hunk.old_count == 0) theme.diff_add else theme.diff_change);
            return;
        }
        if (hunk.new_count == 0 and !ed.options.ghost_lines and hunk.new_start == line) {
            rect(0, y, 8, 3, theme.diff_delete);
            return;
        }
    }
}
