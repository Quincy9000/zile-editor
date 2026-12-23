//! Committing some of the changes: `s` in the lists of `SPC g` marks one
//! (or a whole file), and `c` then commits the marked ones and leaves the
//! rest as they are. The marks are the editor's own: git's index isn't
//! touched until the commit, which is made in an index of its own.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Editor = @import("../Editor.zig");
const Git = @import("../git/Git.zig");
const patch = @import("../git/patch.zig");
const project_ops = @import("project_ops.zig");
const git_ops = @import("git_ops.zig");
const git_view = @import("git_view.zig");

const Mark = struct {
    /// From the repository's top.
    path: []u8,
    /// One change of the file: where it is in HEAD and its lines. Null: the
    /// whole file.
    change: ?struct { old_start: u32, old_len: u32, body: []u8 } = null,

    fn is(m: Mark, diff: []const u8, c: patch.Change) bool {
        const own = m.change orelse return false;
        return own.old_start == c.old_start and own.old_len == c.old_len and
            std.mem.eql(u8, m.path, c.path) and std.mem.eql(u8, own.body, patch.body(diff, c));
    }

    fn free(m: Mark, gpa: Allocator) void {
        gpa.free(m.path);
        if (m.change) |c| gpa.free(c.body);
    }
};

pub const Marked = enum(u2) { none, part, all };

pub const State = struct {
    list: std.ArrayList(Mark) = .empty,
    /// The repository they are in.
    root: []u8 = &.{},
    /// Its git folder, while a commit of them is being made.
    git_dir: ?[]u8 = null,

    pub fn deinit(s: *State, gpa: Allocator) void {
        s.clear(gpa);
        s.list.deinit(gpa);
        gpa.free(s.root);
        if (s.git_dir) |d| gpa.free(d);
        s.* = .{};
    }

    fn clear(s: *State, gpa: Allocator) void {
        for (s.list.items) |m| m.free(gpa);
        s.list.clearRetainingCapacity();
    }

    fn drop(s: *State, gpa: Allocator, i: usize) void {
        s.list.orderedRemove(i).free(gpa);
    }

    fn wholeFile(s: *const State, path: []const u8) ?usize {
        for (s.list.items, 0..) |m, i| if (m.change == null and std.mem.eql(u8, m.path, path)) return i;
        return null;
    }
};

/// The marks are of the repository we are in (those of another one are
/// forgotten: a commit is of one).
fn here(ed: *Editor) !*State {
    const s = &ed.to_commit;
    const root = project_ops.gitRoot(ed) orelse return error.NotInARepository;
    if (!std.mem.eql(u8, s.root, root)) {
        const own = try ed.gpa.dupe(u8, root);
        s.clear(ed.gpa);
        ed.gpa.free(s.root);
        s.root = own;
    }
    return s;
}

pub fn any(ed: *Editor) bool {
    const s = here(ed) catch return false;
    return s.list.items.len > 0;
}

/// How much of the file `path` is marked.
pub fn ofFile(ed: *Editor, path: []const u8) Marked {
    const s = here(ed) catch return .none;
    if (s.wholeFile(path) != null) return .all;
    for (s.list.items) |m| if (std.mem.eql(u8, m.path, path)) return .part;
    return .none;
}

/// Whether `c` (one of `ed.git_lists.rows`) is.
pub fn ofChange(ed: *Editor, c: patch.Change) bool {
    const s = here(ed) catch return false;
    if (s.wholeFile(c.path) != null) return true;
    for (s.list.items) |m| if (m.is(ed.git_lists.rows_diff, c)) return true;
    return false;
}

fn add(ed: *Editor, s: *State, c: patch.Change) !void {
    const gpa = ed.gpa;
    const path = try gpa.dupe(u8, c.path);
    errdefer gpa.free(path);
    const body = try gpa.dupe(u8, patch.body(ed.git_lists.rows_diff, c));
    errdefer gpa.free(body);
    try s.list.append(gpa, .{ .path = path, .change = .{ .old_start = c.old_start, .old_len = c.old_len, .body = body } });
}

/// `s` on a change (a row of `ed.git_lists`).
pub fn toggleChange(ed: *Editor, id: usize) !void {
    const s = try here(ed);
    const rows = ed.git_lists.rows.items;
    if (id >= rows.len) return;
    const c = rows[id];
    if (s.wholeFile(c.path)) |i| {
        // The whole file was: now all of it but this one.
        for (rows, 0..) |o, n| if (n != id and std.mem.eql(u8, o.path, c.path)) try add(ed, s, o);
        s.drop(ed.gpa, i);
        return say(ed);
    }
    for (s.list.items, 0..) |m, i| if (m.is(ed.git_lists.rows_diff, c)) {
        s.drop(ed.gpa, i);
        return say(ed);
    };
    try add(ed, s, c);
    say(ed);
}

/// `s` on a file: all of it, or (when it was) none.
pub fn toggleFile(ed: *Editor, path: []const u8) !void {
    const s = try here(ed);
    const was = s.wholeFile(path) != null;
    const own = try ed.gpa.dupe(u8, path);
    errdefer ed.gpa.free(own);
    try s.list.ensureUnusedCapacity(ed.gpa, 1);
    var i = s.list.items.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, s.list.items[i].path, path)) s.drop(ed.gpa, i);
    }
    if (was) ed.gpa.free(own) else s.list.appendAssumeCapacity(.{ .path = own });
    say(ed);
}

fn say(ed: *Editor) void {
    const n = ed.to_commit.list.items.len;
    if (n == 0) ed.setMessage(.info, "nothing marked: c commits everything", .{}) else ed.setMessage(.info, "{d} marked: c commits only {s}", .{ n, if (n == 1) "that" else "those" });
}

/// What a commit of the marks takes.
const Plan = struct {
    patch: std.ArrayList(u8) = .empty,
    /// Files committed whole, and every file touched (a renamed one by both
    /// of its names). Slices of `status` and of the marks.
    whole: std.ArrayList([]const u8) = .empty,
    touched: std.ArrayList([]const u8) = .empty,
    status: []u8 = &.{},

    fn deinit(p: *Plan, gpa: Allocator) void {
        p.patch.deinit(gpa);
        p.whole.deinit(gpa);
        p.touched.deinit(gpa);
        gpa.free(p.status);
    }
};

/// Finds the marked changes in the files as they are now. Null: one isn't
/// as it was when it was marked (said, and its mark taken off: what is
/// committed is what was looked at).
fn plan(ed: *Editor, s: *State) !?Plan {
    const gpa = ed.gpa;
    var p: Plan = .{};
    errdefer p.deinit(gpa);
    p.status = Git.status(gpa, ed.io, s.root) orelse return error.GitFailed;
    try git_view.loadChanges(ed, s.root);
    const rows = ed.git_lists.rows.items;
    const diff = ed.git_lists.rows_diff;
    const chosen = try gpa.alloc(bool, rows.len);
    defer gpa.free(chosen);
    @memset(chosen, false);

    var i = s.list.items.len;
    var changed: usize = 0;
    while (i > 0) {
        i -= 1;
        const m = s.list.items[i];
        const st: ?Git.StatusLine = blk: {
            var it = std.mem.splitScalar(u8, p.status, '\n');
            while (it.next()) |line| {
                const st = Git.StatusLine.parse(line) orelse continue;
                if (std.mem.eql(u8, st.path, m.path)) break :blk st;
            }
            break :blk null;
        };
        const found = if (m.change == null) st != null else for (rows, chosen) |c, *yes| {
            if (!m.is(diff, c)) continue;
            yes.* = true;
            break true;
        } else false;
        if (!found) {
            changed += 1;
            s.drop(gpa, i);
            continue;
        }
        for ([_]?[]const u8{ m.path, if (st) |x| x.old else null }) |name| if (name) |n| {
            try p.touched.append(gpa, n);
            if (m.change == null) try p.whole.append(gpa, n);
        };
    }
    if (changed > 0) {
        p.deinit(gpa);
        ed.setMessage(.err, "not committed: {d} of the marked changed since (mark {s} again in SPC g)", .{ changed, if (changed == 1) "it" else "them" });
        return null;
    }
    try patch.pick(gpa, diff, rows, chosen, &p.patch);
    return p;
}

/// Before the message is asked for: false (and said) if the marked changes
/// can't be committed. (Nothing marked: true.)
pub fn ready(ed: *Editor) bool {
    if (!any(ed)) return true;
    var p = (plan(ed, &ed.to_commit) catch |err| {
        ed.setMessage(.err, "not committed: {s}", .{@errorName(err)});
        return false;
    }) orelse return false;
    p.deinit(ed.gpa);
    return true;
}

const index_name = "zile-commit-index";
const patch_name = "zile-commit-patch";

/// Commits the marked changes, as they are on disk (as the lists show
/// them; nothing is saved first).
pub fn commit(ed: *Editor, message: []const u8) !void {
    const gpa = ed.gpa;
    const io = ed.io;
    const s = try here(ed);
    if (ed.git_job != null) return ed.setMessage(.info, "git is still busy...", .{});
    var p = try plan(ed, s) orelse return;
    defer p.deinit(gpa);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const git_dir = try ask(ed, a, &.{ "git", "-C", s.root, "rev-parse", "--absolute-git-dir" }) orelse return error.GitFailed;
    const cwd = Io.Dir.cwd();
    for ([_][]const u8{ "MERGE_HEAD", "CHERRY_PICK_HEAD" }) |name| {
        cwd.access(io, try std.fs.path.join(a, &.{ git_dir, name }), .{}) catch continue;
        return ed.setMessage(.err, "not committed: a merge is under way, which takes all changes (unmark them)", .{});
    }
    const has_head = try ask(ed, a, &.{ "git", "-C", s.root, "rev-parse", "-q", "--verify", "HEAD" }) != null;

    // The index's copy knows which files are as they were: git needn't read
    // all of them again.
    const index = try std.fs.path.join(a, &.{ git_dir, index_name });
    const patch_path = try std.fs.path.join(a, &.{ git_dir, patch_name });
    cwd.deleteFile(io, index) catch {};
    cwd.copyFile(try std.fs.path.join(a, &.{ git_dir, "index" }), cwd, index, io, .{}) catch {};
    try cwd.writeFile(io, .{ .sub_path = patch_path, .data = p.patch.items });

    const own_index = [_][]const u8{ "env", try std.fmt.allocPrint(a, "GIT_INDEX_FILE={s}", .{index}), "git" };
    var steps: std.ArrayList([]const []const u8) = .empty;
    try steps.append(a, try std.mem.concat(a, []const u8, &.{ &own_index, &.{ "read-tree", if (has_head) "--reset" else "--empty" }, if (has_head) &.{"HEAD"} else &.{} }));
    if (p.patch.items.len > 0) try steps.append(a, try std.mem.concat(a, []const u8, &.{ &own_index, &.{ "apply", "--cached", "--unidiff-zero", "--whitespace=nowarn", patch_path } }));
    if (p.whole.items.len > 0) try steps.append(a, try std.mem.concat(a, []const u8, &.{ &own_index, &.{ "--literal-pathspecs", "add", "-A", "--" }, p.whole.items }));
    try steps.append(a, try std.mem.concat(a, []const u8, &.{ &own_index, &.{ "commit", "-m", message } }));
    // The real index: those files as they are committed now.
    try steps.append(a, try std.mem.concat(a, []const u8, &.{ &.{ "git", "--literal-pathspecs", "reset", "-q", "--" }, p.touched.items }));

    if (s.git_dir) |d| gpa.free(d);
    s.git_dir = try gpa.dupe(u8, git_dir);
    try git_ops.startGitJob(ed, .commit, "committing the marked changes", steps.items);
}

/// The commit is made, or git refused it (the marks stay, to try again).
pub fn finished(ed: *Editor, ok: bool) void {
    const s = &ed.to_commit;
    const dir = s.git_dir orelse return; // a commit of everything
    s.git_dir = null;
    defer ed.gpa.free(dir);
    for ([_][]const u8{ index_name, patch_name }) |name| {
        const path = std.fs.path.join(ed.gpa, &.{ dir, name }) catch continue;
        defer ed.gpa.free(path);
        Io.Dir.cwd().deleteFile(ed.io, path) catch {};
    }
    if (ok) s.clear(ed.gpa);
}

/// What `argv` prints, trimmed; null if it fails.
fn ask(ed: *Editor, a: Allocator, argv: []const []const u8) !?[]const u8 {
    const r = std.process.run(a, ed.io, .{ .argv = argv }) catch return null;
    if (!r.term.success()) return null;
    return std.mem.trimEnd(u8, r.stdout, "\n");
}
