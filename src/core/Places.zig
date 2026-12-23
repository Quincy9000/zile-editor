//! The places a buffer remembers: where it was changed (`g;` / `g,`), where
//! insert mode was last left (`gi`) and what was last selected (`gv`). Told
//! of every edit (undo's too), so they stay on their text.

const std = @import("std");
const Text = @import("Text.zig");

const Places = @This();

/// Where the text was changed, oldest first: one for each line changed,
/// not one for each letter typed.
list: [max_changes]usize = undefined,
len: usize = 0,
/// The change `g;` went to last (`len`: none yet).
at: usize = 0,
/// Where the cursor was when insert mode was last left.
insert: ?usize = null,
/// The last selection.
selection: ?Selection = null,
/// Edits aren't noted as changes now (a formatter's, on a save).
quiet: bool = false,

const max_changes = 100;

pub const End = struct { line: usize, col: usize };

/// A selection by line and column (as vim keeps `'<` and `'>`): an edit
/// inside it (`>`, `U`) leaves it on the same lines.
pub const Selection = struct {
    anchor: End,
    cursor: End,
    line: bool,
    block: bool,
    /// A block's edges past the end of a line (`Visual.block_anchor_col`,
    /// the cursor's sticky column).
    anchor_col: ?usize,
    want_col: ?usize,
    /// All of it was just deleted, from here, and it was this many line
    /// breaks: text put back in the same place (`U`, undo) is what it was of.
    gone: ?struct { pos: usize, lines: usize } = null,

    fn first(s: *const Selection) *const End {
        return if (before(s.anchor, s.cursor)) &s.anchor else &s.cursor;
    }

    fn before(a: End, b: End) bool {
        return a.line < b.line or (a.line == b.line and a.col <= b.col);
    }

    fn shiftDown(s: *Selection, from: usize, n: usize) void {
        if (s.anchor.line >= from) s.anchor.line += n;
        if (s.cursor.line >= from) s.cursor.line += n;
    }
};

pub fn changes(p: *const Places) []const usize {
    return p.list[0..p.len];
}

/// `bytes` are about to go in at `pos` of `t`.
pub fn noteInsert(p: *Places, t: *const Text, pos: usize, bytes: []const u8) void {
    if (p.selection) |*s| {
        const lines = std.mem.count(u8, bytes, "\n");
        const line = t.lineOf(pos);
        const gone = s.gone;
        s.gone = null;
        if (gone != null and gone.?.pos == pos) {
            // What replaces it: as many lines more or less.
            const top = s.first().line;
            const last = if (s.first() == &s.anchor) &s.cursor else &s.anchor;
            last.line = @max(top, (last.line + lines) -| gone.?.lines);
        } else {
            const at_start = t.lineStart(line) == pos;
            if (lines > 0) s.shiftDown(if (at_start) line else line + 1, lines);
        }
    }
    const same = p.onLast(t, pos);
    for (p.list[0..p.len]) |*c| if (c.* >= pos) {
        c.* += bytes.len;
    };
    if (p.insert) |*i| if (i.* >= pos) {
        i.* += bytes.len;
    };
    p.note(pos, same);
}

/// `[start, end)` of `t` is about to be deleted.
pub fn noteDelete(p: *Places, t: *const Text, start: usize, end: usize) void {
    if (start >= end) return;
    if (p.selection) |*s| {
        const l0 = t.lineOf(start);
        const l1 = t.lineOf(end);
        s.gone = null;
        const top = s.first().*;
        const bottom = if (s.first() == &s.anchor) s.cursor else s.anchor;
        const top_pos = place(t, top);
        // Whole lines are selected to their ends, whatever the columns.
        const from = if (s.line) t.lineStart(@min(top.line, t.lineCount() - 1)) else top_pos;
        const to = if (s.line) t.lineEnd(@min(bottom.line, t.lineCount() - 1)) else place(t, bottom);
        if (start <= from and end >= to and l0 + 1 >= top.line and l1 <= bottom.line + 1) {
            s.gone = .{ .pos = start, .lines = l1 - l0 };
        } else if (l1 > l0) for ([_]*End{ &s.anchor, &s.cursor }) |e| {
            if (e.line > l1 or (e.line == l1 and end == t.lineStart(l1))) e.line -= l1 - l0 else if (e.line > l0) e.line = l0;
        };
    }
    const same = p.onLast(t, start);
    for (p.list[0..p.len]) |*c| shiftBack(c, start, end);
    if (p.insert) |*i| shiftBack(i, start, end);
    p.note(start, same);
}

fn shiftBack(x: *usize, start: usize, end: usize) void {
    if (x.* >= end) x.* -= end - start else if (x.* > start) x.* = start;
}

/// Whether `pos` is on the line of the last change (`t`: before this one).
fn onLast(p: *const Places, t: *const Text, pos: usize) bool {
    if (p.len == 0) return false;
    return t.lineOf(@min(pos, t.len())) == t.lineOf(@min(p.list[p.len - 1], t.len()));
}

/// A change at `pos`; `same`: on the line of the last one, so it is that
/// one still.
fn note(p: *Places, pos: usize, same: bool) void {
    if (p.quiet) return;
    if (!same) {
        if (p.len == max_changes) {
            std.mem.copyForwards(usize, p.list[0 .. max_changes - 1], p.list[1..]);
            p.len -= 1;
        }
        p.len += 1;
    }
    p.list[p.len - 1] = pos;
    p.at = p.len;
}

/// The byte `e` is at in `t`, as near as it can be.
pub fn place(t: *const Text, e: End) usize {
    const line = @min(e.line, t.lineCount() - 1);
    return t.lineStart(line) + @min(e.col, t.lineLen(line));
}

/// `pos` as a line and a column.
pub fn endOf(t: *const Text, pos: usize) End {
    const p = @min(pos, t.len());
    const line = t.lineOf(p);
    return .{ .line = line, .col = p - t.lineStart(line) };
}
