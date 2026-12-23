//! Git: actions, branches, changes, hunks, the log and a commit's files.

const std = @import("std");
const Editor = @import("../../Editor.zig");
const Items = @import("../Items.zig");
const Item = Items.Item;
const commands = @import("../../commands.zig");
const Git = @import("../../git/Git.zig");
const project_ops = @import("../../editor/project_ops.zig");
const git_ops = @import("../../editor/git_ops.zig");
const git_view = @import("../../editor/git_view.zig");
const commit_marks = @import("../../editor/commit_marks.zig");

const sources = @import("../sources.zig");
const Action = sources.Action;
const Preview = sources.Preview;
const StartMode = sources.StartMode;
const command = sources.command;

const parseLocation = @import("search.zig").parseLocation;
const previewAt = @import("search.zig").previewAt;

/// `SPC g g`: everything git, in words.
pub const GitActions = struct {
    pub const title = "Git";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    const actions = [_]struct { []const u8, []const u8 }{
        .{ "Commit all changes (or the marked)...", "" },
        .{ "Push", "" },
        .{ "Pull", "" },
        .{ "Switch branch / new branch...", "" },
        .{ "Changed files", "" },
        .{ "Set remote URL...", "" },
        .{ "Restore change at cursor", "" },
        .{ "Reload HEAD", "" },
        .{ "Make this a git repository (git init)", "" },
        .{ "Commit that changed this line", "" },
    };
    pub const row_keys: []const u8 = "cpPbsRruil";

    pub fn fill(_: *Editor, items: *Items) !void {
        for (actions, 0..) |a, i| try items.append(.{ .text = a[0], .detail = row_keys[i .. i + 1], .id = @intCast(i) });
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        switch (item.id) {
            0 => git_ops.gitCommitPrompt(ed),
            1 => try git_ops.gitPush(ed),
            2 => try git_ops.gitPull(ed),
            3 => try ed.openPicker(.git_branches, ""),
            4 => try ed.openPicker(.git_changes, ""),
            5 => try git_ops.gitRemotePrompt(ed),
            6 => if (git_ops.hunkAtCursor(ed)) |h| try git_ops.restoreHunk(ed, h) else ed.setMessage(.info, "no change here", .{}),
            7 => git_ops.reloadGit(ed),
            8 => try git_ops.gitInit(ed),
            9 => if (commands.find("git_line_commit")) |c| try ed.runCommand(c),
            else => {},
        }
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        const help = [_][]const u8{
            "Saves your open files, asks for a message,\nthen stages everything and commits.\nWith changes marked (s in the lists), only those.",
            "Sends your commits to the remote (origin).\nThe first push sets up tracking automatically.",
            "Gets new commits from the remote.\nOnly fast-forwards, so it never makes a surprise merge.",
            "Lists your branches. Type a new name to create one.",
            "Lists files with uncommitted changes.",
            "Sets where Push and Pull go (the 'origin' remote).",
            "Puts the HEAD version of the change under the cursor back.",
            "Re-reads HEAD (after committing outside the editor).",
            "Runs git init in this project's folder (the working folder if there is no project), so commits, the gutter and ghost lines work here.",
        };
        if (item.id < help.len) try out.text.appendSlice(ed.gpa, help[item.id]);
    }
};

/// Branches; typing a new name offers to create it.
pub const GitBranches = struct {
    pub const title = "Branches";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .insert;

    pub fn fill(ed: *Editor, items: *Items) !void {
        if (!git_ops.inRepo(ed)) return;
        const list = Git.branches(ed.gpa, ed.io, project_ops.gitRoot(ed).?) orelse return;
        defer list.deinit(ed.gpa);
        var it = list.iterator();
        var current: ?[]const u8 = null;
        while (it.next()) |line| {
            if (line.len < 2) continue;
            // The one you're on last.
            if (line[0] == '*') {
                current = line[1..];
                continue;
            }
            try items.append(.{ .text = line[1..], .detail = "" });
        }
        if (current) |name| try items.append(.{ .text = name, .detail = "current" });
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        if (std.mem.eql(u8, item.detail, "current")) return ed.setMessage(.info, "already on {s}", .{item.text});
        try git_ops.gitSwitch(ed, item.text, false);
    }

    pub fn create(ed: *Editor, name: []const u8) !void {
        try git_ops.gitSwitch(ed, name, true);
    }

    /// The branch's last commits.
    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        const root = project_ops.gitRoot(ed) orelse return;
        const log = Git.log(ed.gpa, ed.io, root, item.text, "40") orelse return;
        defer ed.gpa.free(log);
        var it = std.mem.splitScalar(u8, log, '\n');
        while (it.next()) |line| {
            const c = GitLog.parse(line) orelse continue;
            try out.text.print(ed.gpa, "{s}  {s}  ({s}, {s})\n", .{ c.hash, c.subject, c.when, c.who });
        }
    }
};

/// Files with uncommitted changes (`git status`).
/// `SPC g`: git, as a picker of what changed (Enter opens the file), with
/// everything else git does as its actions.
pub const GitChanges = struct {
    pub const title = "Git: changed files";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    pub fn fill(ed: *Editor, items: *Items) !void {
        if (!git_ops.inRepo(ed)) return;
        const out = Git.status(ed.gpa, ed.io, project_ops.gitRoot(ed).?) orelse return;
        defer ed.gpa.free(out);
        var it = std.mem.splitScalar(u8, out, '\n');
        while (it.next()) |line| {
            const st = Git.StatusLine.parse(line) orelse continue;
            const abs = try std.fs.path.join(ed.gpa, &.{ project_ops.gitRoot(ed).?, st.path });
            defer ed.gpa.free(abs);
            const rel = try ed.relativePath(abs);
            defer ed.gpa.free(rel);
            try items.append(.{ .text = rel, .detail = Git.describeStatus(st.code), .id = @backingInt(commit_marks.ofFile(ed, st.path)) });
        }
        if (items.count() == 0) ed.setMessage(.info, "no changes", .{});
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        if (std.mem.eql(u8, item.detail, "deleted")) return ed.setMessage(.info, "{s} was deleted", .{item.text});
        try git_view.openAtFirstChange(ed, item.text);
    }

    /// What changed in the file (a new one: the file).
    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        if (project_ops.gitRoot(ed)) |root| if (!std.mem.eql(u8, item.detail, "new")) {
            if (git_view.repoRel(ed, root, item.text)) |rel| {
                defer ed.gpa.free(rel);
                if (Git.diffHead(ed.gpa, ed.io, root, rel)) |d| {
                    defer ed.gpa.free(d);
                    // From its first `@@`: the lines before say only which file.
                    const from = std.mem.indexOf(u8, d, "\n@@ ") orelse 0;
                    if (d.len > 0) return out.setDiff(ed.gpa, d[if (from > 0) from + 1 else 0..]);
                }
            }
        };
        try previewAt(ed, item.text, 0, out);
    }

    fn restore(ed: *Editor, item: ?Item) anyerror!void {
        const it = item orelse return;
        try git_view.restoreFile(ed, it.text, it.detail);
    }

    pub fn marked(id: u32) commit_marks.Marked {
        return @fromBackingInt(@as(u2, @intCast(id)));
    }

    /// The whole file, to be committed without the rest.
    fn mark(ed: *Editor, item: ?Item) anyerror!void {
        const it = item orelse return;
        const root = project_ops.gitRoot(ed) orelse return;
        const rel = git_view.repoRel(ed, root, it.text) orelse return;
        defer ed.gpa.free(rel);
        try commit_marks.toggleFile(ed, rel);
    }

    fn sideBySide(ed: *Editor, item: ?Item) anyerror!void {
        const it = item orelse return;
        if (std.mem.eql(u8, it.detail, "deleted")) return ed.setMessage(.info, "{s} was deleted: r puts it back", .{it.text});
        try git_view.sideBySideFile(ed, it.text);
    }

    fn run(comptime f: anytype) *const fn (*Editor, ?Item) anyerror!void {
        return &struct {
            fn go(ed: *Editor, _: ?Item) anyerror!void {
                const R = @typeInfo(@TypeOf(f)).@"fn".return_type.?;
                if (@typeInfo(R) == .error_union) try f(ed) else f(ed);
            }
        }.go;
    }

    pub const item_actions = [_]Action{
        .{ .label = "commit (all, or the marked)...", .key = 'c', .any = true, .run = run(git_ops.gitCommitPrompt) },
        .{ .label = "mark for commit", .key = 's', .stay = true, .run = mark },
        .{ .label = "push", .key = 'p', .any = true, .run = run(git_ops.gitPush) },
        .{ .label = "pull", .key = 'P', .any = true, .run = run(git_ops.gitPull) },
        .{ .label = "restore the file from HEAD", .key = 'r', .run = restore },
        .{ .label = "side by side with HEAD", .key = 'd', .run = sideBySide },
        .{ .label = "branches", .key = 'b', .any = true, .run = command("git_branches") },
        .{ .label = "this line's commit", .key = 'l', .any = true, .run = command("git_line_commit") },
        .{ .label = "remote URL...", .key = 'R', .any = true, .run = run(git_ops.gitRemotePrompt) },
        .{ .label = "reload HEAD", .key = 'u', .stay = true, .any = true, .run = run(git_ops.reloadGit) },
        .{ .label = "git init", .key = 'i', .any = true, .run = run(git_ops.gitInit) },
    };
};

/// `SPC g`: git, as a picker of what isn't committed yet, a row for each
/// change (what the gutter marks), its preview the change itself. Enter
/// goes to it; `C-t` goes on to the changed files, the history, the
/// branches; everything else git does is an action.
pub const GitHunks = struct {
    pub const step = .changes;
    pub const title = "Git: changes";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    /// A row that is a whole new file, not one change of a file.
    const new_file: u32 = marked_bit - 1;
    /// In a row's `id`: it is marked to be committed.
    const marked_bit: u32 = 1 << 31;

    fn isNew(item: Item) bool {
        return item.id & ~marked_bit == new_file;
    }

    pub fn marked(id: u32) commit_marks.Marked {
        return if (id & marked_bit != 0) .all else .none;
    }

    pub fn fill(ed: *Editor, items: *Items) !void {
        if (!git_ops.inRepo(ed)) return;
        const root = project_ops.gitRoot(ed).?;
        try git_view.loadChanges(ed, root);
        for (ed.git_lists.rows.items, 0..) |c, i| {
            const rel = try shownPath(ed, root, c.path);
            defer ed.gpa.free(rel);
            var tb: [std.fs.max_path_bytes + 16]u8 = undefined;
            var db: [48]u8 = undefined;
            const text = std.fmt.bufPrint(&tb, "{s}:{d}", .{ rel, c.line }) catch continue;
            var w: std.Io.Writer = .fixed(&db);
            if (c.deleted_file) w.writeAll("deleted") catch {} else {
                if (c.added > 0) w.print("+{d}", .{c.added}) catch {};
                if (c.added > 0 and c.removed > 0) w.writeAll(" ") catch {};
                if (c.removed > 0) w.print("-{d}", .{c.removed}) catch {};
            }
            try items.append(.{ .text = text, .detail = w.buffered(), .id = @as(u32, @intCast(i)) | if (commit_marks.ofChange(ed, c)) marked_bit else 0 });
        }
        // Files git doesn't have yet: a row each (they are all change).
        if (Git.status(ed.gpa, ed.io, root)) |out| {
            defer ed.gpa.free(out);
            var it = std.mem.splitScalar(u8, out, '\n');
            while (it.next()) |line| {
                const st = Git.StatusLine.parse(line) orelse continue;
                if (!std.mem.eql(u8, st.code, "??")) continue;
                const rel = try shownPath(ed, root, st.path);
                defer ed.gpa.free(rel);
                try items.append(.{ .text = rel, .detail = "new file", .id = new_file | if (commit_marks.ofFile(ed, st.path) == .all) marked_bit else 0 });
            }
        }
        if (items.count() == 0) ed.setMessage(.info, "no changes (C-t: files, history, branches)", .{});
    }

    /// A path from the repository's top as the editor names files. Caller frees.
    fn shownPath(ed: *Editor, root: []const u8, path: []const u8) ![]u8 {
        const abs = try std.fs.path.join(ed.gpa, &.{ root, path });
        defer ed.gpa.free(abs);
        return ed.relativePath(abs);
    }

    /// The file and line (0-based) a row is of.
    fn place(item: Item) struct { path: []const u8, line: usize } {
        if (isNew(item)) return .{ .path = item.text, .line = 0 };
        const loc = parseLocation(item.text) orelse return .{ .path = item.text, .line = 0 };
        return .{ .path = loc.path, .line = loc.line };
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        if (std.mem.eql(u8, item.detail, "deleted")) return ed.setMessage(.info, "{s} was deleted (C-t, then r on it, puts it back)", .{place(item).path});
        const at = place(item);
        try ed.jumpTo(at.path, at.line, 0);
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        if (isNew(item.*)) return previewAt(ed, item.text, 0, out);
        const c = git_view.changeText(ed, item.id & ~marked_bit) orelse return;
        try out.setDiff(ed.gpa, c.text);
        out.focus_line = c.focus;
    }

    fn restore(ed: *Editor, item: ?Item) anyerror!void {
        const it = item orelse return;
        if (isNew(it)) return ed.setMessage(.info, "{s} is new: HEAD has nothing to put back", .{it.text});
        const at = place(it);
        if (std.mem.eql(u8, it.detail, "deleted")) return git_view.restoreFile(ed, at.path, "deleted");
        // Undone where it stands: the list stays, without that row.
        _ = try git_view.undoChange(ed, at.path, at.line);
    }

    fn sideBySide(ed: *Editor, item: ?Item) anyerror!void {
        const it = item orelse return;
        if (isNew(it)) return ed.setMessage(.info, "{s} is new: there is nothing to put beside it", .{it.text});
        if (std.mem.eql(u8, it.detail, "deleted")) return ed.setMessage(.info, "the file was deleted: r puts it back", .{});
        const at = place(it);
        try git_view.sideBySide(ed, at.path, at.line);
    }

    /// This change, to be committed without the rest.
    fn mark(ed: *Editor, item: ?Item) anyerror!void {
        const it = item orelse return;
        if (isNew(it)) return GitChanges.mark(ed, it);
        try commit_marks.toggleChange(ed, it.id & ~marked_bit);
    }

    pub const item_actions = [_]Action{
        .{ .label = "mark for commit", .key = 's', .stay = true, .run = mark },
        .{ .label = "undo this change", .key = 'r', .stay = true, .run = restore },
        .{ .label = "side by side with HEAD", .key = 'd', .run = sideBySide },
        .{ .label = "commit (all, or the marked)...", .key = 'c', .any = true, .run = GitChanges.run(git_ops.gitCommitPrompt) },
        .{ .label = "push", .key = 'p', .any = true, .run = GitChanges.run(git_ops.gitPush) },
        .{ .label = "pull", .key = 'P', .any = true, .run = GitChanges.run(git_ops.gitPull) },
        .{ .label = "this line's commit", .key = 'l', .any = true, .run = command("git_line_commit") },
        .{ .label = "reload HEAD", .key = 'u', .stay = true, .any = true, .run = GitChanges.run(git_ops.reloadGit) },
    };
};

/// The history: a row for each commit, its preview what it changed. Enter
/// lists its files (to see one side by side with how it was before).
pub const GitLog = struct {
    pub const title = "Git: history";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    const Commit = struct { hash: []const u8, when: []const u8, who: []const u8, subject: []const u8 };

    /// A line of `Git.log`.
    fn parse(line: []const u8) ?Commit {
        var it = std.mem.splitScalar(u8, line, '\t');
        const hash = it.next() orelse return null;
        const when = it.next() orelse return null;
        const who = it.next() orelse return null;
        if (hash.len == 0) return null;
        return .{ .hash = hash, .when = when, .who = who, .subject = it.rest() };
    }

    pub fn fill(ed: *Editor, items: *Items) !void {
        if (!git_ops.inRepo(ed)) return;
        const log = Git.log(ed.gpa, ed.io, project_ops.gitRoot(ed).?, null, "1000") orelse
            return ed.setMessage(.info, "no commits yet", .{});
        defer ed.gpa.free(log);
        var it = std.mem.splitScalar(u8, log, '\n');
        var line_buf: std.ArrayList(u8) = .empty;
        defer line_buf.deinit(ed.gpa);
        while (it.next()) |line| {
            const c = parse(line) orelse continue;
            line_buf.clearRetainingCapacity();
            try line_buf.print(ed.gpa, "{s} {s}", .{ c.hash, c.subject });
            var db: [96]u8 = undefined;
            const detail = std.fmt.bufPrint(&db, "{s}, {s}", .{ c.when, c.who[0..@min(c.who.len, 40)] }) catch c.when;
            try items.append(.{ .text = line_buf.items, .detail = detail });
        }
    }

    /// The hash a row starts with.
    fn hashOf(item: Item) []const u8 {
        return item.text[0 .. std.mem.indexOfScalar(u8, item.text, ' ') orelse item.text.len];
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        ed.git_lists.setCommit(hashOf(item));
        try ed.openPicker(.git_commit_files, "");
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        const root = project_ops.gitRoot(ed) orelse return;
        const shown = Git.show(ed.gpa, ed.io, root, hashOf(item.*), null) orelse return;
        defer ed.gpa.free(shown);
        try out.setDiff(ed.gpa, shown);
    }

    fn copyHash(ed: *Editor, item: ?Item) anyerror!void {
        const it = item orelse return;
        try ed.registers.store(null, .yank, hashOf(it), false);
        ed.setMessage(.info, "yanked {s}", .{hashOf(it)});
    }

    pub const item_actions = [_]Action{
        .{ .label = "copy the hash", .key = 'y', .stay = true, .keep_rows = true, .run = copyHash },
        .{ .label = "commit (all, or the marked)...", .key = 'c', .any = true, .run = GitChanges.run(git_ops.gitCommitPrompt) },
        .{ .label = "push", .key = 'p', .any = true, .run = GitChanges.run(git_ops.gitPush) },
        .{ .label = "pull", .key = 'P', .any = true, .run = GitChanges.run(git_ops.gitPull) },
    };
};

/// The files a commit changed (Enter on a row of the history): each one's
/// preview is what the commit did to it; Enter shows it side by side with
/// how it was before.
pub const GitCommitFiles = struct {
    pub const title = "Git: the commit's files";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    pub fn fill(ed: *Editor, items: *Items) !void {
        const root = project_ops.gitRoot(ed) orelse return;
        const rev = ed.git_lists.commit();
        if (rev.len == 0) return;
        const out = Git.commitFiles(ed.gpa, ed.io, root, rev) orelse return;
        defer ed.gpa.free(out);
        var it = std.mem.splitScalar(u8, out, '\n');
        while (it.next()) |line| {
            var parts = std.mem.splitScalar(u8, line, '\t');
            const status = parts.next() orelse continue;
            var path = parts.next() orelse continue;
            // A rename: the name it has after.
            if (parts.next()) |renamed| path = renamed;
            if (status.len == 0 or path.len == 0) continue;
            try items.append(.{ .text = path, .detail = Git.describeStatus(status[0..1]) });
        }
        if (items.count() == 0) ed.setMessage(.info, "{s} changed no files (a merge)", .{rev});
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        const root = project_ops.gitRoot(ed) orelse return;
        try Editor.compare.showCommit(ed, root, ed.git_lists.commit(), item.text);
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        const root = project_ops.gitRoot(ed) orelse return;
        const shown = Git.show(ed.gpa, ed.io, root, ed.git_lists.commit(), item.text) orelse return;
        defer ed.gpa.free(shown);
        const from = std.mem.indexOf(u8, shown, "\n@@ ") orelse 0;
        try out.setDiff(ed.gpa, shown[if (from > 0) from + 1 else 0..]);
    }
};
