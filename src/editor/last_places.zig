//! Back to where you were working in this buffer: the last selection
//! (`gv`), where insert mode was left (`gi`), the changes (`g;` / `g,`).
//! The buffer keeps the places in step with its text (`core/Places.zig`).

const std = @import("std");
const Editor = @import("../Editor.zig");
const Places = @import("../core/Places.zig");
const row_model = @import("row_model.zig");
const jumplist = @import("jumplist.zig");

/// The selection is about to end: kept for `gv`.
pub fn rememberSelection(ed: *Editor) void {
    if (ed.mode != .visual or ed.ghost != null or ed.multi.replaying) return;
    const t = ed.text();
    ed.buffer.places.selection = .{
        .anchor = Places.endOf(t, ed.view.anchor),
        .cursor = Places.endOf(t, ed.view.cursor),
        .line = ed.visual.line,
        .block = ed.visual.block,
        .anchor_col = ed.visual.block_anchor_col,
        .want_col = ed.view.want_col,
    };
}

/// `gv`: the last selection again, of its kind, its ends the way round
/// they were. In visual mode it trades places with the one there is.
pub fn reselect(ed: *Editor) void {
    const s = ed.buffer.places.selection orelse return ed.setMessage(.info, "nothing selected here yet", .{});
    rememberSelection(ed);
    const t = ed.text();
    const cursor = Places.place(t, s.cursor);
    if (ed.mode != .visual) ed.enterVisual(s.line);
    ed.visual.line = s.line;
    ed.visual.block = s.block;
    ed.visual.block_anchor_col = s.anchor_col;
    row_model.revealLine(ed, t.lineOf(cursor));
    ed.view.anchor = Places.place(t, s.anchor);
    ed.view.cursor = cursor;
    ed.view.want_col = s.want_col;
}

/// `gi`: insert mode where it was last left.
pub fn insertAgain(ed: *Editor) void {
    const at = ed.buffer.places.insert orelse ed.view.cursor;
    const pos = @min(at, ed.text().len());
    if (ed.text().lineOf(pos) != ed.cursorLine()) jumplist.pushJump(ed);
    row_model.revealLine(ed, ed.text().lineOf(pos));
    ed.setMode(.insert);
    ed.setCursor(pos);
}

/// `g;` (`older`) / `g,`: to the last change, then to the ones before it,
/// and back. One on the line the cursor is on is passed over.
pub fn goToChange(ed: *Editor, older: bool, count: usize) void {
    const p = &ed.buffer.places;
    const t = ed.text();
    const list = p.changes();
    if (list.len == 0) return ed.setMessage(.info, "nothing changed here yet", .{});
    const here = ed.cursorLine();
    var at = @min(p.at, list.len);
    var to: ?usize = null;
    var left = count;
    while (left > 0) {
        if (older) {
            if (at == 0) break;
            at -= 1;
        } else {
            at += 1;
            if (at >= list.len) break;
        }
        const pos = @min(list[at], t.len());
        if (t.lineOf(pos) == here and to == null) continue;
        to = at;
        left -= 1;
    }
    const i = to orelse return ed.setMessage(.info, "at the {s} change", .{if (older) "oldest" else "newest"});
    const pos = @min(list[i], t.len());
    jumplist.pushJump(ed);
    p.at = i;
    row_model.revealLine(ed, t.lineOf(pos));
    ed.setCursor(pos);
}
