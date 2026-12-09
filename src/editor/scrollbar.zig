//! The scroll bar on the right of each window: where its thumb is, and
//! dragging it with the mouse. Shown only where there is something to scroll.

const std = @import("std");
const Editor = @import("../Editor.zig");
const Windows = @import("../core/Windows.zig");
const folding = @import("folding.zig");
const row_model = @import("row_model.zig");
const run_popup = @import("run_popup.zig");
const window_ops = @import("window_ops.zig");

/// A drag: the window whose thumb is held, and how far below the thumb's
/// top.
pub const Drag = struct { window: *Windows.Window, grab: f32 };

/// The bar's column (a cell wide) and the thumb in it, in screen pixels.
pub const Bar = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    thumb_y: f32,
    thumb_h: f32,
    /// What the thumb at the bottom shows: the end of the text (or of a
    /// terminal's output) at the window's bottom.
    end: union(enum) { text: Editor.Row, term: usize },

    fn has(b: Bar, x: f32, y: f32) bool {
        // Its last pixels are left to the border beside it.
        return x >= b.x and x < b.x + b.w - 2 and y >= b.y and y < b.y + b.h;
    }
};

/// Whether `w` keeps a column for a bar: not in zen mode, with nothing
/// beside the code.
pub fn hasColumn(ed: *const Editor, w: *const Windows.Window) bool {
    return w.term != null or !ed.options.zen or window_ops.textWindowCount(ed) != 1;
}

/// `w`'s bar; null when all of it is in view.
pub fn barOf(ed: *Editor, w: *Windows.Window) ?Bar {
    if (!hasColumn(ed, w)) return null;
    const cw, const ch = ed.windows.cell;
    const r = w.rect;
    const header: f32 = if (w.term != null or ed.window_list.items.len > 1) ch else 0;
    var b: Bar = .{ .x = r.x + r.w - cw, .y = r.y + header, .w = cw, .h = r.h - header, .thumb_y = 0, .thumb_h = 0, .end = undefined };
    if (b.h < 2 * ch or r.w < 4 * cw) return null;
    var at: f32 = 0; // how far down, of `most`
    var most: f32 = 0;
    var seen: f32 = 0;
    if (w.term) |t| {
        const s = t.scrollPlace();
        if (s.total <= s.rows) return null;
        b.end = .{ .term = s.total - s.rows };
        at = @floatFromInt(s.top);
        most = @floatFromInt(s.total - s.rows);
        seen = @floatFromInt(s.rows);
    } else {
        const peek: ?Editor.Peek = if (w == ed.window) null else ed.peekWindow(w);
        defer if (peek) |p| ed.unpeekWindow(p);
        // By lines (a fold or a wrapped line counts as its lines): counting
        // the rows of a big file each frame would take too long.
        const last = row_model.lastRowOf(ed, folding.visibleLine(ed, ed.text().lineCount() - 1));
        const end = row_model.stepRows(ed, last, -@as(isize, @intCast(ed.view.rows -| 1)));
        if (end.line == 0) return null;
        b.end = .{ .text = end };
        at = @floatFromInt(ed.view.top);
        most = @floatFromInt(end.line);
        seen = @floatFromInt(ed.view.rows);
    }
    b.thumb_h = @max(b.h * seen / (most + seen), ch);
    b.thumb_y = b.y + (b.h - b.thumb_h) * @min(at / most, 1);
    return b;
}

/// The window whose bar is at screen point (`x`, `y`), unless something is
/// open over the windows.
pub fn under(ed: *Editor, x: f32, y: f32) ?*Windows.Window {
    if (ed.cmd.window != null or run_popup.popupTerminal(ed) != null or ed.picker != null or ed.mouse_drag != null) return null;
    const w = ed.windows.at(x, y) orelse return null;
    const b = barOf(ed, w) orelse return null;
    return if (b.has(x, y)) w else null;
}

/// A press at (`x`, `y`): true if it took a bar. On the thumb it is held
/// where it was pressed; above or below, it comes to the pointer first.
pub fn press(ed: *Editor, x: f32, y: f32) bool {
    ed.scroll_drag = null;
    const w = under(ed, x, y) orelse return false;
    window_ops.focusWindow(ed, w);
    const b = barOf(ed, w) orelse return false;
    ed.mouse_hover = null;
    const on_thumb = y >= b.thumb_y and y < b.thumb_y + b.thumb_h;
    ed.scroll_drag = .{ .window = w, .grab = if (on_thumb) y - b.thumb_y else b.thumb_h / 2 };
    if (!on_thumb) _ = drag(ed, y);
    return true;
}

/// The pointer moved to height `y` with the button down: true while it
/// drags a bar.
pub fn drag(ed: *Editor, y: f32) bool {
    const d = ed.scroll_drag orelse return false;
    // Its window may have closed, or another taken over, meanwhile.
    if (ed.window != d.window) {
        ed.scroll_drag = null;
        return false;
    }
    const b = barOf(ed, d.window) orelse return true;
    const room = b.h - b.thumb_h;
    if (room <= 0) return true;
    const share = std.math.clamp((y - d.grab - b.y) / room, 0, 1);
    switch (b.end) {
        .term => |end| d.window.term.?.scrollTo(@intFromFloat(@round(share * @as(f32, @floatFromInt(end))))),
        .text => |end| {
            const line: usize = @intFromFloat(@round(share * @as(f32, @floatFromInt(end.line))));
            row_model.setTop(ed, if (line >= end.line) end else .{ .line = folding.visibleLine(ed, line) });
            ed.view.scroll_frac = 0;
            ed.scrollLines(0); // the cursor comes along, as with the wheel
        },
    }
    return true;
}

/// The button was let go: true if it was dragging a bar.
pub fn release(ed: *Editor) bool {
    defer ed.scroll_drag = null;
    return ed.scroll_drag != null;
}
