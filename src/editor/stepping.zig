//! `n` / `N`: the next / previous of whatever was stepped through last. A
//! search (`/`, `*`, the snipe) is where it starts; an error gone to
//! (`SPC x n`, Enter in the errors list), a window (`SPC w n`), a change,
//! a find (`f`), a row picked from a list of places... takes it over, until
//! the next one does. For this session only.
//!
//! The interface: a pair of commands in `pairs` (running either one, or one
//! of its `starts`, makes the pair what `n` / `N` do), and for a picker a
//! `pub const step` in its source, taken when a row of it is accepted.

const std = @import("std");
const Editor = @import("../Editor.zig");
const commands = @import("../commands.zig");
const Picker = @import("../picker/Picker.zig");
const sources = @import("../picker/sources.zig");
const jumplist = @import("jumplist.zig");
const code_motion = @import("code_motion.zig");
const picker_ops = @import("picker_ops.zig");

pub const Kind = enum { search, find, errors, quickfix, buffers, changes, comments, conflicts, siblings, functions, windows, rows };

const Pair = struct {
    kind: Kind,
    next: []const u8,
    prev: []const u8,
    /// Commands that begin it without being its next or previous.
    starts: []const []const u8 = &.{},
};

pub const pairs = [_]Pair{
    // (`/`, `?` and the snipe set it where they finish: `finishSearch`,
    // `finishSearchRow`.)
    .{ .kind = .search, .next = "search_next", .prev = "search_previous", .starts = &.{ "search_word_forward", "search_word_backward" } },
    .{ .kind = .find, .next = "repeat_find", .prev = "repeat_find_reverse", .starts = &.{ "find_char", "find_char_backward", "till_char_backward" } },
    .{ .kind = .errors, .next = "next_diagnostic", .prev = "previous_diagnostic" },
    .{ .kind = .quickfix, .next = "quickfix_next", .prev = "quickfix_previous" },
    .{ .kind = .buffers, .next = "next_buffer", .prev = "previous_buffer" },
    .{ .kind = .changes, .next = "git_next_hunk", .prev = "git_previous_hunk" },
    .{ .kind = .comments, .next = "next_comment", .prev = "previous_comment" },
    .{ .kind = .conflicts, .next = "next_conflict", .prev = "previous_conflict" },
    .{ .kind = .siblings, .next = "next_sibling", .prev = "previous_sibling" },
    .{ .kind = .functions, .next = "next_function", .prev = "previous_function" },
    .{ .kind = .windows, .next = "window_next", .prev = "window_previous" },
    .{ .kind = .rows, .next = "picked_row_next", .prev = "picked_row_previous" },
};

/// Which pair a command belongs to, by its name.
const by_name = std.StaticStringMap(Kind).initComptime(blk: {
    var n: usize = 0;
    for (pairs) |p| n += 2 + p.starts.len;
    var out: [n]struct { []const u8, Kind } = undefined;
    var i: usize = 0;
    for (pairs) |p| {
        for ([_][]const u8{ p.next, p.prev } ++ p.starts) |name| {
            out[i] = .{ name, p.kind };
            i += 1;
        }
    }
    break :blk out;
});

fn pairOf(kind: Kind) Pair {
    for (pairs) |p| if (p.kind == kind) return p;
    unreachable;
}

/// `cmd` is about to run: if it steps through something, `n` / `N` are
/// that from now on. (Not after an operator: `dfx` is one delete.)
pub fn note(ed: *Editor, cmd: *const commands.Command) void {
    if (ed.multi.replaying or ed.mode == .operator) return;
    if (by_name.get(cmd.name)) |k| ed.step.kind = k;
}

/// `n` (`reverse`: `N`): the last thing stepped through, its next one.
pub fn run(c: commands.Context, comptime reverse: bool) !void {
    const ed = c.ed;
    const pair = pairOf(ed.step.kind);
    const cmd = commands.find(if (reverse) pair.prev else pair.next) orelse return;
    if (ed.toolMissing(cmd)) return;
    // What the key dispatch does for a command run by its own key.
    if (ed.ghost != null and !cmd.ghost) {
        ed.ghost = null;
        if (ed.mode == .visual) code_motion.exitVisual(ed);
    }
    if (cmd.jump and !ed.multi.replaying and (ed.mode == .normal or ed.mode == .visual)) {
        jumplist.pushJump(ed);
        if (cmd.in_view) ed.center_from = null;
    }
    if (cmd.once) {
        if (ed.multi.replaying) return;
        ed.multi.once = true;
    }
    try cmd.run(c);
}

// The rows of the list a place was last picked from (a search of the
// project, the references, the symbols...): `n` goes on to the next row.

pub const Row = struct { path: []u8, line: usize, col: usize };

pub const State = struct {
    kind: Kind = .search,
    rows: std.ArrayList(Row) = .empty,
    /// The row gone to last.
    at: usize = 0,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.clearRows(gpa);
        s.rows.deinit(gpa);
    }

    fn clearRows(s: *State, gpa: std.mem.Allocator) void {
        for (s.rows.items) |r| gpa.free(r.path);
        s.rows.clearRetainingCapacity();
    }
};

/// As many rows around the picked one as are kept.
const max_rows = 2000;

/// A row of `p` is being accepted (it is still open): what its source
/// says `n` goes through from here, if anything.
pub fn accepting(ed: *Editor, p: *Picker) void {
    const kind = sources.stepKind(p.kind) orelse return;
    if (p.itemAt(p.selected) == null) return;
    if (kind == .rows) {
        const found = p.snap.slice();
        if (p.selected >= found.len) return;
        const s = &ed.step;
        s.clearRows(ed.gpa);
        const first = p.selected -| max_rows / 2;
        s.at = 0;
        for (found[first..@min(found.len, first + max_rows)], first..) |r, i| {
            const loc = (sources.location(p.kind, ed, p.shown.items.get(r.index).*) catch continue) orelse continue;
            if (i == p.selected) s.at = s.rows.items.len;
            s.rows.append(ed.gpa, .{ .path = loc.path, .line = loc.line, .col = loc.col }) catch {
                ed.gpa.free(loc.path);
                return;
            };
        }
        if (s.rows.items.len == 0) return;
    }
    ed.step.kind = kind;
}

/// `picked_row_next` / `picked_row_previous`.
pub fn row(ed: *Editor, count: usize, comptime reverse: bool) !void {
    const s = &ed.step;
    const n = s.rows.items.len;
    if (n == 0) return ed.setMessage(.info, "no list picked from yet", .{});
    const to = if (reverse) s.at -| count else @min(s.at + count, n - 1);
    if (to == s.at) return ed.setMessage(.info, "the {s} row of {d}", .{ if (reverse) "first" else "last", n });
    s.at = to;
    const r = s.rows.items[to];
    try ed.moveTo(r.path, r.line, r.col);
    picker_ops.centerCursor(ed);
    ed.setMessage(.info, "{d}/{d}", .{ to + 1, n });
}
