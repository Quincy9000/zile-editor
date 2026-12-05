//! The start screen and the projects picker.

const std = @import("std");
const Io = std.Io;
const Editor = @import("../../Editor.zig");
const Engine = @import("../Engine.zig");
const Items = @import("../Items.zig");
const Item = Items.Item;
const commands = @import("../../commands.zig");
const state_files = @import("../../editor/state_files.zig");
const project_ops = @import("../../editor/project_ops.zig");

const sources = @import("../sources.zig");
const Action = sources.Action;
const Preview = sources.Preview;
const StartMode = sources.StartMode;
const command = sources.command;

const Files = @import("files.zig").Files;
const Recent = @import("files.zig").Recent;
const displayPath = @import("files.zig").displayPath;

/// The start screen (mini.starter), shown when zile opens without a file:
/// the files you were last in, then first steps.
pub const Start = struct {
    pub const title = "zile " ++ @import("../../version.zig").text;
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    const recent_count = 9;
    /// Ids at and above this are recent files (the visit's index added).
    pub const recent_base = 1000;

    /// Each with its key (a menu: the key runs the row; `q` quits, as on a
    /// dashboard).
    const actions = [_]struct { []const u8, []const u8, []const u8, []const u8 }{
        .{ "Find file", "f", "find_file", "The project's folder; type to search every file below it, and elsewhere." },
        .{ "Explore files", "e", "browse_files", "Walk through folders, one at a time." },
        .{ "Recent files", "r", "recent_files", "Every file opened before, the most recent first." },
        .{ "Search project", "/", "search_project", "Search the text of every file in the project." },
        .{ "Switch project", "p", "switch_project", "Projects opened before. One with a saved session comes back as you left it." },
        .{ "Restore session", "l", "load_session", "Reopen this project's files and splits as they were when you left." },
        .{ "Colour scheme", "c", "pick_theme", "Pick the editor's colours." },
        .{ "Quit", "q", "quit", "Leave zile." },
    };
    pub const row_keys: []const u8 = blk: {
        var k: [actions.len]u8 = undefined;
        for (actions, 0..) |a, i| k[i] = a[1][0];
        const r = k;
        break :blk &r;
    };

    pub fn fill(ed: *Editor, items: *Items) !void {
        const v = state_files.loadedVisits(ed);
        v.rankRecent();
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        var n: usize = 0;
        for (v.entries.items, 0..) |e, i| {
            if (n == recent_count) break;
            Io.Dir.cwd().access(ed.io, e.path, .{}) catch continue;
            try items.append(.{ .text = displayPath(ed, e.path, &buf), .detail = "recent", .id = @intCast(recent_base + i) });
            n += 1;
        }
        for (actions, 0..) |a, i| {
            if (std.mem.eql(u8, a[2], "load_session") and !Editor.Session.exists(ed, project_ops.projectRoot(ed))) continue;
            try items.append(.{ .text = a[0], .detail = a[1], .id = @intCast(i) });
        }
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        if (item.id >= recent_base) return Recent.accept(ed, .{ .text = item.text, .id = item.id - recent_base });
        if (item.id >= actions.len) return;
        try ed.runCommand(commands.find(actions[item.id][2]) orelse return);
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        if (item.id >= recent_base) return Files.previewPath(ed, Recent.pathOf(ed, item.id - recent_base) orelse return, out);
        if (item.id < actions.len) try out.text.print(ed.gpa, "{s}\n\n{s}", .{ actions[item.id][0], actions[item.id][3] });
    }
};

/// Whether item `id` of the start screen is a file (it gets a file icon).
pub fn startItemIsFile(id: u32) bool {
    return id >= Start.recent_base;
}

/// `SPC p p`: projects opened before, most recent first; picking one finds
/// a file in it.
/// The folders `Projects` scans, set from the editor's options when the
/// picker opens (the worker thread can't read editor state).
var project_dirs: []const []const u8 = &.{};

fn expandHome(buf: []u8, shown: []const u8) []const u8 {
    if (shown.len == 0 or shown[0] != '~') return shown;
    const home: []const u8 = if (std.c.getenv("HOME")) |h| std.mem.span(h) else return shown;
    return std.fmt.bufPrint(buf, "{s}{s}", .{ home, shown[1..] }) catch shown;
}

fn shortenHome(buf: []u8, path: []const u8) []const u8 {
    const home: []const u8 = if (std.c.getenv("HOME")) |h| std.mem.span(h) else "";
    if (home.len > 1 and std.mem.startsWith(u8, path, home)) return std.fmt.bufPrint(buf, "~{s}", .{path[home.len..]}) catch path;
    return path;
}

pub const Projects = struct {
    pub const title = "Switch project";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .insert;

    /// What makes a folder a project.
    const markers = [_][]const u8{ ".git", "build.zig", "Cargo.toml", "package.json", "go.mod", "Makefile" };
    const max_depth = 3;

    /// The ones opened before, most recent first.
    pub fn fill(ed: *Editor, items: *Items) !void {
        project_dirs = ed.options.project_dirs;
        // The one you're in last.
        const here = project_ops.projectRoot(ed);
        var current: ?[]const u8 = null;
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        for (project_ops.knownProjects(ed)) |root| {
            if (std.mem.eql(u8, root, here)) {
                current = root;
                continue;
            }
            try items.append(.{ .text = std.fs.path.basename(root), .detail = shortenHome(&buf, root) });
        }
        if (current) |root| try items.append(.{ .text = std.fs.path.basename(root), .detail = shortenHome(&buf, root) });
    }

    /// Then every project found under the project folders.
    pub fn produce(e: *Engine) anyerror!void {
        const known = e.items.count();
        for (project_dirs) |dir| try scan(e, known, dir, 0);
    }

    fn scan(e: *Engine, known: usize, path: []const u8, depth: usize) anyerror!void {
        var dir = Io.Dir.cwd().openDir(e.io, path, .{ .iterate = true }) catch return;
        defer dir.close(e.io);
        const is_project = for (markers) |m| {
            if (dir.access(e.io, m, .{})) |_| break true else |_| {}
        } else false;
        if (is_project and depth > 0) {
            var buf: [Io.Dir.max_path_bytes]u8 = undefined;
            const shown = shortenHome(&buf, path);
            for (0..known) |i| if (std.mem.eql(u8, e.items.get(i).detail, shown)) return;
            try e.items.append(.{ .text = std.fs.path.basename(path), .detail = shown });
            return; // not into a project for more
        }
        if (depth == max_depth) return;
        var it = dir.iterate();
        while (it.next(e.io) catch null) |entry| {
            if (entry.kind != .directory or entry.name[0] == '.' or Files.skip_dirs.has(entry.name)) continue;
            const child = try std.fs.path.join(e.gpa, &.{ path, entry.name });
            defer e.gpa.free(child);
            try scan(e, known, child, depth + 1);
        }
        try e.checkpoint();
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const root = try ed.gpa.dupe(u8, expandHome(&buf, item.detail));
        defer ed.gpa.free(root);
        try project_ops.switchProject(ed, root);
    }

    /// The row's project folder (owned).
    fn rootOf(ed: *Editor, item: ?Item) !?[]u8 {
        const it = item orelse return null;
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        return try ed.gpa.dupe(u8, expandHome(&buf, it.detail));
    }

    fn files(ed: *Editor, item: ?Item) anyerror!void {
        const root = try rootOf(ed, item) orelse return;
        defer ed.gpa.free(root);
        try project_ops.exploreProject(ed, root);
    }

    fn restore(ed: *Editor, item: ?Item) anyerror!void {
        const root = try rootOf(ed, item) orelse return;
        defer ed.gpa.free(root);
        if (!state_files.restoreSession(ed, root)) ed.setMessage(.info, "no session saved for it", .{});
    }

    fn grep(ed: *Editor, item: ?Item) anyerror!void {
        const root = try rootOf(ed, item) orelse return;
        defer ed.gpa.free(root);
        const f = @import("../../core/Project.zig").detect(ed.io, root) orelse @import("../../core/Project.zig").Found{ .root = root, .git = false };
        ed.next_picker_root = (project_ops.internProject(ed, f.root, f.git) orelse return).root;
        try command("search_project")(ed, item);
    }

    fn forget(ed: *Editor, item: ?Item) anyerror!void {
        const root = try rootOf(ed, item) orelse return;
        defer ed.gpa.free(root);
        project_ops.forgetProject(ed, root);
    }

    pub const item_actions = [_]Action{
        .{ .label = "files in it", .key = 'f', .run = files },
        .{ .label = "search in it", .key = 'g', .run = grep },
        .{ .label = "restore its session", .key = 'l', .run = restore },
        .{ .label = "save this session", .key = 's', .stay = true, .any = true, .run = command("save_session") },
        .{ .label = "forget it", .key = 'x', .ctrl = 'x', .stay = true, .run = forget },
    };

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        // Its top-level entries.
        var dir = Io.Dir.cwd().openDir(ed.io, expandHome(&buf, item.detail), .{ .iterate = true }) catch |err|
            return out.text.print(ed.gpa, "({s})", .{@errorName(err)});
        defer dir.close(ed.io);
        var it = dir.iterate();
        var n: usize = 0;
        while (it.next(ed.io) catch null) |e| : (n += 1) {
            if (n == 200) break;
            try out.text.print(ed.gpa, "{s}{s}\n", .{ e.name, if (e.kind == .directory) "/" else "" });
        }
    }
};
