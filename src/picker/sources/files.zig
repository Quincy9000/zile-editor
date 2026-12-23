//! Files: the project's (`SPC f f`), the open ones, the recent and the
//! frequent ones, and files anywhere on disk.

const std = @import("std");
const Io = std.Io;
const Editor = @import("../../Editor.zig");
const Engine = @import("../Engine.zig");
const Items = @import("../Items.zig");
const Item = Items.Item;
const state_files = @import("../../editor/state_files.zig");
const formatting = @import("../../editor/formatting.zig");
const jumplist = @import("../../editor/jumplist.zig");
const file_ops = @import("../../editor/file_ops.zig");
const project_ops = @import("../../editor/project_ops.zig");

const sources = @import("../sources.zig");
const Action = sources.Action;
const Preview = sources.Preview;
const StartMode = sources.StartMode;
const command = sources.command;

const CloseAgain = @import("../../editor/notifications.zig").CloseAgain;
const Browse = @import("browse.zig").Browse;

const haveRg = @import("search.zig").haveRg;
const onPath = @import("search.zig").onPath;
const streamCommand = @import("search.zig").streamCommand;

pub const Files = struct {
    pub const title = "Files";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .insert;

    /// Directories never worth listing when walking without git.
    pub const skip_dirs = std.StaticStringMap(void).initComptime(.{
        .{"zig-out"}, .{"zig-pkg"}, .{"node_modules"}, .{"target"}, .{"__pycache__"},
    });

    /// `skip_dirs` for rg: `-g !zig-out/` and so on.
    const skip_globs = blk: {
        const dirs = skip_dirs.keys();
        var args: [dirs.len * 2][]const u8 = undefined;
        for (dirs, 0..) |k, i| {
            args[2 * i] = "-g";
            args[2 * i + 1] = "!" ++ k ++ "/";
        }
        const final = args;
        break :blk final;
    };

    /// How many folders down typing looks below a folder that isn't in a
    /// project (in one, it is all of the project's files).
    pub const levels_down = 5;

    /// How many visited files go first.
    const max_seeded = 30;

    /// The project's files you open most (mini.visits) come first, so an
    /// empty query already lists where you are likely going.
    pub fn fill(ed: *Editor, items: *Items) !void {
        // Open buffers first, then the files you visit most.
        try OpenRows.fill(ed, items, true);
        const opened = items.count();
        const root = ed.picker_root;
        const v = state_files.loadedVisits(ed);
        v.rank(state_files.unixNow(ed));
        const current = if (ed.buffer.path) |p| try ed.absolutePath(p) else null;
        defer if (current) |c| ed.gpa.free(c);
        var n: usize = 0;
        for (v.entries.items) |entry| {
            if (n == max_seeded) break;
            const p = entry.path;
            if (!(p.len > root.len + 1 and std.mem.startsWith(u8, p, root) and p[root.len] == '/')) continue;
            // Not the file you are already in; not files that are gone.
            if (current) |c| if (std.mem.eql(u8, c, p)) continue;
            Io.Dir.cwd().access(ed.io, p, .{}) catch continue;
            const rel = p[root.len + 1 ..];
            const dup = for (0..opened) |i| {
                if (std.mem.eql(u8, items.get(i).text, rel)) break true;
            } else false;
            if (dup) continue;
            try items.append(.{ .text = rel });
            n += 1;
        }
    }

    pub fn produce(e: *Engine) anyerror!void {
        // Items already there are the visited files `fill` put first.
        try eachProjectFile(e, e.items.count(), addPath);
    }

    fn addPath(seeded: usize, e: *Engine, path: []const u8, n: usize) !void {
        for (0..seeded) |i| if (std.mem.eql(u8, e.items.get(i).text, path)) return;
        try e.items.append(.{ .text = path });
        if (n % 2048 == 0) try e.checkpoint();
    }

    /// Calls `onFile(ctx, engine, path, index)` for every file in the project:
    /// from ripgrep or git when available (so .gitignore applies), else by
    /// walking the directory.
    pub fn eachProjectFile(e: *Engine, ctx: anytype, comptime onFile: fn (@TypeOf(ctx), *Engine, []const u8, usize) anyerror!void) !void {
        // Hidden files too (`.env`, `.github/`), not the repository's.
        if (try rgFiles(e, &.{ "rg", "--files", "--null", "--no-require-git", "--hidden", "-g", "!.git/" }, ctx, onFile)) return;
        if (try gitFiles(e, ctx, onFile)) return;
        try walk(e, ctx, onFile, null);
    }

    /// `eachProjectFile` for a folder in no project: its files at most
    /// `levels_down` folders below it, not hidden ones or `skip_dirs` (a
    /// `.gitignore` there still counts).
    pub fn eachFileDown(e: *Engine, ctx: anytype, comptime onFile: fn (@TypeOf(ctx), *Engine, []const u8, usize) anyerror!void) !void {
        const depth = std.fmt.comptimePrint("{d}", .{levels_down + 1});
        if (try rgFiles(e, &([_][]const u8{ "rg", "--files", "--null", "--no-require-git", "--max-depth", depth } ++ skip_globs), ctx, onFile)) return;
        try walk(e, ctx, onFile, levels_down);
    }

    /// The files `argv` (an `rg --files --null`) lists; false without rg.
    fn rgFiles(e: *Engine, argv: []const []const u8, ctx: anytype, comptime onFile: fn (@TypeOf(ctx), *Engine, []const u8, usize) anyerror!void) !bool {
        if (!haveRg(e.io)) return false;
        const Adapter = struct {
            inner: @TypeOf(ctx),
            n: usize = 0,
            fn record(a: *@This(), eng: *Engine, path: []const u8) !bool {
                a.n += 1;
                try onFile(a.inner, eng, path, a.n);
                return true;
            }
        };
        var adapter: Adapter = .{ .inner = ctx };
        return streamCommand(e, argv, 0, &adapter, Adapter.record);
    }

    /// Inside a git repo, git knows exactly which files matter (.gitignore etc).
    fn gitFiles(e: *Engine, ctx: anytype, comptime onFile: anytype) !bool {
        const result = std.process.run(e.gpa, e.io, .{
            .cwd = .{ .path = e.root },
            .argv = &.{ "git", "ls-files", "-z", "--cached", "--others", "--exclude-standard" },
        }) catch return false;
        defer e.gpa.free(result.stdout);
        defer e.gpa.free(result.stderr);
        if (!result.term.success()) return false;
        var it = std.mem.splitScalar(u8, result.stdout, 0);
        var n: usize = 0;
        while (it.next()) |path| {
            if (path.len == 0) continue;
            n += 1;
            try onFile(ctx, e, path, n);
        }
        return true;
    }

    /// Every file below `e.root`; with `levels`, at most that many folders
    /// down.
    fn walk(e: *Engine, ctx: anytype, comptime onFile: anytype, levels: ?usize) !void {
        const io = e.io;
        var root = try Io.Dir.cwd().openDir(io, e.root, .{ .iterate = true });
        defer root.close(io);
        var w = try root.walkSelectively(e.gpa);
        defer {
            // Close directories still open if we stop early.
            while (w.stack.items.len > 0) w.leave(io);
            w.deinit();
        }
        var n: usize = 0;
        while (true) {
            // An unreadable directory is skipped; the walker moves on.
            const entry = (w.next(io) catch continue) orelse break;
            // Hidden files and directories are skipped, like fd does.
            if (entry.basename[0] == '.') continue;
            switch (entry.kind) {
                .directory => {
                    if (skip_dirs.has(entry.basename)) continue;
                    if (levels) |l| if (entry.depth() > l) continue;
                    w.enter(io, entry) catch {};
                },
                .file, .sym_link => {
                    n += 1;
                    try onFile(ctx, e, entry.path, n);
                },
                else => {},
            }
        }
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        try OpenRows.accept(ed, item);
    }

    pub const item_actions = OpenRows.actions;

    pub fn create(ed: *Editor, query: []const u8) !void {
        const path = try project_ops.pickerPath(ed, query);
        defer ed.gpa.free(path);
        try ed.openFile(path);
        ed.setMessage(.info, "new file \"{s}\" (SPC s to create it on disk)", .{ed.buffer.displayName()});
    }

    pub const preview_limit = 1024 * 1024;

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        if (OpenRows.isOpen(item.*)) return OpenRows.preview(ed, item, out);
        const path = try project_ops.pickerPath(ed, item.text);
        defer ed.gpa.free(path);
        try previewPath(ed, path, out);
    }

    pub fn previewPath(ed: *Editor, path: []const u8, out: *Preview) !void {
        const data = Io.Dir.cwd().readFileAlloc(ed.io, path, ed.gpa, .limited(preview_limit)) catch |err| {
            const why = switch (err) {
                error.StreamTooLong => "file too large to preview",
                error.IsDir => "directory",
                else => @errorName(err),
            };
            try out.text.print(ed.gpa, "({s})", .{why});
            return;
        };
        defer ed.gpa.free(data);
        if (std.mem.indexOfScalar(u8, data[0..@min(data.len, 8192)], 0) != null) {
            try out.text.appendSlice(ed.gpa, "(binary file)");
            return;
        }
        try out.setCode(ed.gpa, data, path);
    }
};

/// A file's path for a list: inside the current project, relative to it;
/// under the home folder, with `~`; else as it is.
pub fn displayPath(ed: *Editor, abs: []const u8, buf: []u8) []const u8 {
    const root = project_ops.projectRoot(ed);
    if (abs.len > root.len + 1 and std.mem.startsWith(u8, abs, root) and abs[root.len] == '/') return abs[root.len + 1 ..];
    const home: []const u8 = if (std.c.getenv("HOME")) |h| std.mem.span(h) else "";
    if (home.len > 1 and std.mem.startsWith(u8, abs, home)) return std.fmt.bufPrint(buf, "~{s}", .{abs[home.len..]}) catch abs;
    return abs;
}

/// Files opened before, in any session (mini.visits).
///   `SPC f r` recent: the most recently opened first.
///   `SPC f v` frecent: the ones you keep going back to first (how often,
///   weighted by how lately), each with its number of visits.
pub const Recent = Visited(false);
pub const Frecent = Visited(true);

fn Visited(comptime by_frecency: bool) type {
    return struct {
        pub const title = if (by_frecency) "Frecent files" else "Recent files";
        pub const prefix: ?u8 = null;
        pub const start_mode: StartMode = .insert;

        pub fn fill(ed: *Editor, items: *Items) !void {
            const v = state_files.loadedVisits(ed);
            if (by_frecency) v.rank(state_files.unixNow(ed)) else v.rankRecent();
            var buf: [Io.Dir.max_path_bytes]u8 = undefined;
            var count_buf: [24]u8 = undefined;
            // The file you're in last.
            const here = if (ed.buffer.path) |p| ed.absolutePath(p) catch null else null;
            defer if (here) |h| ed.gpa.free(h);
            var current: ?usize = null;
            for (v.entries.items, 0..) |e, i| {
                if (i == 300) break;
                if (here) |h| if (std.mem.eql(u8, h, e.path)) {
                    current = i;
                    continue;
                };
                const visits = if (by_frecency) std.fmt.bufPrint(&count_buf, "{d}\u{d7}", .{e.count}) catch "" else "";
                try items.append(.{ .text = displayPath(ed, e.path, &buf), .detail = visits, .id = @intCast(i) });
            }
            if (current) |i| try items.append(.{ .text = displayPath(ed, v.entries.items[i].path, &buf), .detail = "here", .id = @intCast(i) });
        }

        pub const pathOf = visitedPath;
        pub const accept = visitedAccept;
        pub const preview = visitedPreview;
    };
}

fn visitedPath(ed: *Editor, id: u32) ?[]const u8 {
    const entries = ed.visits.entries.items;
    return if (id < entries.len) entries[id].path else null;
}

fn visitedAccept(ed: *Editor, item: Item) !void {
    const p = try ed.gpa.dupe(u8, visitedPath(ed, item.id) orelse return);
    defer ed.gpa.free(p);
    try ed.openFile(p);
}

fn visitedPreview(ed: *Editor, item: *const Item, out: *Preview) !void {
    try Files.previewPath(ed, visitedPath(ed, item.id) orelse return, out);
}

/// The explorer's second list, under its own rows: files elsewhere whose
/// names match, searched for each query: the ones you opened anywhere
/// (another project), then your home folder (`fd --fixed-strings`, or `rg`
/// without fd), skipping `.git`, `node_modules`, caches and build output
/// with the `home_filter` toggle. A query of one letter searches nothing.
pub const GlobalFiles = struct {
    pub const title = "Elsewhere";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .insert;

    pub fn fillTyped(ed: *Editor, e: *Engine) !void {
        e.root = try e.items.arena.allocator().dupe(u8, ed.browse.dir.items);
        e.home_filter = ed.options.home_filter;
        e.path_rank = true;
        e.strict_from = 0; // matched by file name (unless the query has a /)
        if (@import("builtin").is_test) return;
        const v = state_files.loadedVisits(ed);
        v.rank(state_files.unixNow(ed));
        var n: usize = 0;
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        for (v.entries.items) |entry| {
            if (n == 100) break;
            if (Browse.under(entry.path, e.root)) continue;
            Io.Dir.cwd().access(ed.io, entry.path, .{}) catch continue;
            try e.items.append(.{ .text = Browse.homeShort(&buf, entry.path) });
            n += 1;
        }
    }

    const skip = [_][]const u8{ ".git", "node_modules", "*cache*", "*Cache*", "target", "build", "dist", "zig-out" };

    pub fn produce(e: *Engine) anyerror!void {
        if (@import("builtin").is_test) return;
        const q = std.mem.trim(u8, e.producerQuery(), " ");
        if (q.len < 2) return;
        const home = std.mem.span(std.c.getenv("HOME") orelse return);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(e.gpa);
        const by_path = std.mem.indexOfScalar(u8, q, '/') != null;
        if (haveFd(e.io)) {
            try argv.appendSlice(e.gpa, &.{ "fd", "--hidden", "--type", "f", "--fixed-strings", "--print0" });
            if (by_path) try argv.append(e.gpa, "--full-path");
            if (e.home_filter) for (skip) |x| try argv.appendSlice(e.gpa, &.{ "--exclude", x });
            try argv.appendSlice(e.gpa, &.{ "--", q, home });
        } else if (haveRg(e.io)) {
            const glob = try std.fmt.allocPrint(e.gpa, "*{s}*", .{q});
            defer e.gpa.free(glob);
            try argv.appendSlice(e.gpa, &.{ "rg", "--files", "--null", "--hidden", "--iglob", glob });
            if (e.home_filter) for (skip) |x| try argv.appendSlice(e.gpa, &.{ "-g", try std.fmt.allocPrint(e.items.arena.allocator(), "!{s}/", .{x}) });
            try argv.append(e.gpa, home);
        } else return;
        const ctx: Browse.Elsewhere = .{ .seeded = e.items.count() };
        _ = try streamCommand(e, argv.items, 0, ctx, Browse.Elsewhere.add);
    }

    pub const accept = Browse.accept;
    pub const preview = Browse.preview;
};

/// `SPC b`: the buffers (`C-t` in Files: its "buffers" scope).
pub const Buffers = struct {
    pub const title = "Buffers";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    pub fn fill(ed: *Editor, items: *Items) !void {
        try OpenRows.fill(ed, items, false);
    }

    /// Enter with no row gone to (the list opens on the buffer you're in,
    /// the first row, as the windows do): the buffer you were in before.
    pub fn acceptUnchosen(ed: *Editor, _: ?Item) anyerror!void {
        const order = try formatting.buffersByRecency(ed, ed.gpa);
        defer ed.gpa.free(order);
        for (order) |b| if (b != ed.buffer) {
            jumplist.pushJump(ed);
            return ed.switchTo(b);
        };
    }

    pub const accept = OpenRows.accept;
    pub const preview = OpenRows.preview;
    pub const item_actions = OpenRows.actions;
};

/// Rows for open buffers, shared by Files (where they come first) and
/// Buffers: their id is `flag | buffer index`, so a row knows whether it is
/// an open buffer or just a file.
pub const OpenRows = struct {
    const flag: u32 = 1 << 31;

    pub fn idOf(ed: *Editor, b: *@import("../../core/Buffer.zig")) u32 {
        return flag | @as(u32, @intCast(formatting.bufferIndex(ed, b)));
    }

    fn isOpen(item: Item) bool {
        return item.id & flag != 0;
    }

    /// The open buffers, most recently used first. The one you're in:
    /// first in Buffers (as your window is in the windows; `x` is on it,
    /// Enter with no row gone to is the one after it), last among Files'
    /// rows. `relative`: paths relative to the picker's project, as Files
    /// lists them (so the project's own row for the file is dropped).
    fn fill(ed: *Editor, items: *Items, relative: bool) !void {
        const order = try formatting.buffersByRecency(ed, ed.gpa);
        defer ed.gpa.free(order);
        if (!relative) try append(ed, items, ed.buffer, relative);
        for (order) |b| {
            if (b != ed.buffer) try append(ed, items, b, relative);
        }
        if (relative) try append(ed, items, ed.buffer, relative);
    }

    fn append(ed: *Editor, items: *Items, b: *@import("../../core/Buffer.zig"), relative: bool) !void {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        var text = b.displayName();
        if (relative) if (b.path) |p| {
            const abs = ed.absolutePath(p) catch return;
            defer ed.gpa.free(abs);
            const root = ed.picker_root;
            if (abs.len > root.len + 1 and std.mem.startsWith(u8, abs, root) and abs[root.len] == '/') {
                const rel = abs[root.len + 1 ..];
                @memcpy(buf[0..rel.len], rel);
                text = buf[0..rel.len];
            }
        };
        const detail: []const u8 = if (b == ed.buffer) "here" else if (b.modified) "[+]" else "";
        try items.append(.{ .text = text, .detail = detail, .id = idOf(ed, b) });
    }

    fn bufferOf(ed: *Editor, item: ?Item) ?*@import("../../core/Buffer.zig") {
        const it = item orelse return null;
        if (!isOpen(it)) return null;
        const i = it.id & ~flag;
        if (i >= ed.buffers.items.len) return null;
        return ed.buffers.items[i];
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        if (bufferOf(ed, item)) |b| return ed.switchTo(b);
        // A file row (Files): open it.
        const path = try project_ops.pickerPath(ed, item.text);
        defer ed.gpa.free(path);
        try ed.openFile(path);
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        const b = bufferOf(ed, item.*) orelse {
            const path = try project_ops.pickerPath(ed, item.text);
            defer ed.gpa.free(path);
            return Files.previewPath(ed, path, out);
        };
        try out.setCode(ed.gpa, b.text.slice(0, b.text.len()), b.path);
        out.focus_line = b.text.lineOf(formatting.cursorOf(ed, b));
    }

    /// The row's buffer, opening its file first if it's a file row.
    fn openRow(ed: *Editor, item: ?Item) !?*@import("../../core/Buffer.zig") {
        if (bufferOf(ed, item)) |b| return b;
        const it = item orelse return null;
        const path = try project_ops.pickerPath(ed, it.text);
        defer ed.gpa.free(path);
        try ed.openFile(path);
        return ed.buffer;
    }

    /// Goes to the row's buffer (opening a file row), then runs `name`.
    fn onBuffer(comptime name: []const u8) *const fn (*Editor, ?Item) anyerror!void {
        return &struct {
            fn run(ed: *Editor, item: ?Item) anyerror!void {
                const b = try openRow(ed, item) orelse return;
                ed.switchTo(b);
                try command(name)(ed, item);
            }
        }.run;
    }

    /// Whether the key was pressed for `what` just before, and said that
    /// again closes what isn't saved.
    fn askedBefore(ed: *Editor, what: CloseAgain) bool {
        return std.meta.eql(ed.message.again, what);
    }

    /// `x`: closes the row's buffer; one with unsaved changes the second
    /// time.
    fn close(ed: *Editor, item: ?Item) anyerror!void {
        const b = bufferOf(ed, item) orelse return ed.setMessage(.info, "not open", .{});
        const this: CloseAgain = .{ .what = .one, .buffer = b };
        if (!b.modified) return ed.killBuffer(b);
        if (!askedBefore(ed, this)) {
            if (ed.mode == .picker)
                ed.setMessage(.err, "\"{s}\" has unsaved changes: C-x again closes it without saving", .{b.displayName()})
            else
                ed.setMessage(.err, "\"{s}\" has unsaved changes: {s} saves it, x again closes it without saving", .{ b.displayName(), if (b.path == null) "w" else "s" });
            ed.message.again = this;
            return;
        }
        const name = try ed.gpa.dupe(u8, b.displayName());
        defer ed.gpa.free(name);
        try ed.discardBuffer(b);
        ed.setMessage(.info, "closed \"{s}\" without saving", .{name});
    }

    /// `o`: every buffer but the row's.
    fn closeOthers(ed: *Editor, item: ?Item) anyerror!void {
        try closeMany(ed, .{ .what = .others, .buffer = bufferOf(ed, item) }, "o");
    }

    /// `X`: every buffer (an empty one is left when all have gone).
    fn closeAll(ed: *Editor, _: ?Item) anyerror!void {
        try closeMany(ed, .{ .what = .all }, "X");
    }

    /// Closes every buffer but `which.buffer`; those with unsaved changes
    /// when `key` is pressed a second time.
    fn closeMany(ed: *Editor, which: CloseAgain, key: []const u8) !void {
        const again = askedBefore(ed, which);
        var closed: usize = 0;
        var kept: usize = 0;
        // (Closing the last one leaves a new empty buffer: once round only.)
        var i = ed.buffers.items.len;
        while (i > 0) {
            i -= 1;
            if (i >= ed.buffers.items.len) continue;
            const b = ed.buffers.items[i];
            if (b == which.buffer) continue;
            if (b.modified and !again) {
                kept += 1;
                continue;
            }
            // Already the empty one that is left.
            if (ed.buffers.items.len == 1 and !b.modified and b.path == null and b.label == null and b.text.len() == 0) continue;
            try ed.discardBuffer(b);
            closed += 1;
        }
        if (kept == 0) return ed.setMessage(.info, "closed {d} buffer{s}", .{ closed, if (closed == 1) "" else "s" });
        ed.setMessage(.info, "closed {d}; {d} with unsaved changes kept (S saves all, {s} again closes without saving)", .{ closed, kept, key });
        ed.message.again = which;
    }

    fn save(ed: *Editor, item: ?Item) anyerror!void {
        const b = bufferOf(ed, item) orelse return ed.setMessage(.info, "not open: nothing to save", .{});
        if (b.path == null) return ed.setMessage(.err, "no file name: save it as (w)", .{});
        file_ops.saveBufferNow(ed, b);
    }

    fn copyPath(comptime absolute: bool) *const fn (*Editor, ?Item) anyerror!void {
        return &struct {
            fn run(ed: *Editor, item: ?Item) anyerror!void {
                const it = item orelse return;
                const path: []const u8 = if (bufferOf(ed, item)) |b| (b.path orelse return ed.setMessage(.info, "no file", .{})) else it.text;
                const full = try project_ops.pickerPath(ed, path);
                defer ed.gpa.free(full);
                const shown = if (absolute) try ed.absolutePath(full) else try ed.gpa.dupe(u8, path);
                defer ed.gpa.free(shown);
                try ed.registers.store('+', .yank, shown, false);
                ed.setMessage(.info, "copied {s}", .{shown});
            }
        }.run;
    }

    const actions = [_]Action{
        .{ .label = "close", .key = 'x', .ctrl = 'x', .stay = true, .run = close },
        .{ .label = "new", .key = 'n', .any = true, .run = command("new_buffer") },
        .{ .label = "save", .key = 's', .stay = true, .run = save },
        .{ .label = "save all", .key = 'S', .stay = true, .any = true, .run = command("save_all") },
        .{ .label = "rename / move...", .key = 'r', .run = onBuffer("rename_file") },
        .{ .label = "save as...", .key = 'w', .run = onBuffer("save_file_as") },
        .{ .label = "copy file to...", .key = 'c', .run = onBuffer("copy_file") },
        .{ .label = "revert from disk", .key = 'R', .run = onBuffer("revert_buffer") },
        .{ .label = "delete the file...", .key = 'D', .run = onBuffer("delete_file") },
        .{ .label = "close the others", .key = 'o', .stay = true, .any = true, .run = closeOthers },
        .{ .label = "close all", .key = 'X', .stay = true, .any = true, .run = closeAll },
        .{ .label = "copy path", .key = 'y', .stay = true, .run = copyPath(false) },
        .{ .label = "copy absolute path", .key = 'Y', .stay = true, .run = copyPath(true) },
    };
};

var fd_state: std.atomic.Value(u8) = .init(0); // 0 unknown, 1 yes, 2 no

fn haveFd(io: Io) bool {
    const state = fd_state.load(.acquire);
    if (state != 0) return state == 1;
    const found = onPath(io, "fd");
    fd_state.store(if (found) 1 else 2, .release);
    return found;
}

/// `SPC f a` / `SPC f d`: files or folders anywhere on disk, by name. The
/// disk is searched for each query with `fd` (hidden and ignored files
/// included; system and cache folders left out), from three characters on.
/// A folder becomes the project to work in.
pub fn Anywhere(comptime folders: bool) type {
    return struct {
        pub const title = if (folders) "Find folder (anywhere)" else "Find file (anywhere)";
        pub const prefix: ?u8 = null;
        pub const start_mode: StartMode = .insert;

        const min_query = 3;
        const max_results = 5000;
        const skip = [_][]const u8{ "/proc", "/sys", "/dev", "/run", ".git", "node_modules", "target", "__pycache__", ".cache", ".cargo", ".rustup", ".zig-cache", "zig-pkg" };

        pub fn produce(e: *Engine) anyerror!void {
            const query = std.mem.trim(u8, e.producerQuery(), " ");
            if (query.len < min_query or !haveFd(e.io)) return;
            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(e.gpa);
            try argv.appendSlice(e.gpa, &.{ "fd", "--absolute-path", "--fixed-strings", "--hidden", "--no-ignore", "--type", if (folders) "d" else "f", "--color", "never" });
            for (skip) |s| try argv.appendSlice(e.gpa, &.{ "--exclude", s });
            // fd matches names; a query with a slash is about the path.
            if (std.mem.indexOfScalar(u8, query, '/') != null) try argv.append(e.gpa, "--full-path");
            try argv.appendSlice(e.gpa, &.{ "--", query, "/" });
            _ = try streamCommand(e, argv.items, '\n', {}, add);
        }

        fn add(_: void, e: *Engine, record: []const u8) !bool {
            if (e.items.count() >= max_results) return false;
            const path = std.mem.trimEnd(u8, record, "/");
            if (path.len == 0) return true;
            // Folders show with a trailing slash, like the browser's.
            var buf: [Io.Dir.max_path_bytes + 1]u8 = undefined;
            const text = if (folders) std.fmt.bufPrint(&buf, "{s}/", .{path}) catch path else path;
            try e.items.append(.{ .text = text });
            return true;
        }

        pub fn accept(ed: *Editor, item: Item) !void {
            if (!folders) return ed.openFile(item.text);
            try project_ops.switchProject(ed, std.mem.trimEnd(u8, item.text, "/"));
        }

        pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
            if (!folders) return Files.previewPath(ed, item.text, out);
            var dir = Io.Dir.cwd().openDir(ed.io, item.text, .{ .iterate = true }) catch |err|
                return out.text.print(ed.gpa, "({s})", .{@errorName(err)});
            defer dir.close(ed.io);
            var it = dir.iterate();
            var n: usize = 0;
            while (it.next(ed.io) catch null) |entry| : (n += 1) {
                if (n == 200) break;
                try out.text.print(ed.gpa, "{s}{s}\n", .{ entry.name, if (entry.kind == .directory) "/" else "" });
            }
        }
    };
}
