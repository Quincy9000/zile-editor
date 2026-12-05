//! The file explorer (`SPC e`) and its Yes/No confirmations.

const std = @import("std");
const Io = std.Io;
const Editor = @import("../../Editor.zig");
const Engine = @import("../Engine.zig");
const Items = @import("../Items.zig");
const Item = Items.Item;
const state_files = @import("../../editor/state_files.zig");
const file_ops = @import("../../editor/file_ops.zig");
const project_ops = @import("../../editor/project_ops.zig");
const browser = @import("../../editor/browser.zig");

const sources = @import("../sources.zig");
const Action = sources.Action;
const Preview = sources.Preview;
const StartMode = sources.StartMode;

const Files = @import("files.zig").Files;

/// `SPC .`: one folder's contents (folders first, as "name/"). Enter or `/`
/// goes into a folder, <BS> on an empty query goes up (see `browser.browse*`).
pub const Browse = struct {
    pub const title = "Browse";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .insert;

    const Entry = struct {
        name: []const u8,
        is_dir: bool,

        fn lessThan(_: void, a: Entry, b: Entry) bool {
            if (a.is_dir != b.is_dir) return a.is_dir;
            // Hidden entries after the rest.
            const ah = a.name[0] == '.';
            const bh = b.name[0] == '.';
            if (ah != bh) return bh;
            return std.ascii.lessThanIgnoreCase(a.name, b.name);
        }
    };

    pub fn fill(ed: *Editor, items: *Items) !void {
        var arena: std.heap.ArenaAllocator = .init(ed.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var dir = Io.Dir.cwd().openDir(ed.io, ed.browse.dir.items, .{ .iterate = true }) catch return;
        defer dir.close(ed.io);
        var entries: std.ArrayList(Entry) = .empty;
        var it = dir.iterate();
        while (it.next(ed.io) catch null) |e| {
            const is_dir = switch (e.kind) {
                .directory => true,
                // A link counts as what it points to.
                .sym_link => if (dir.statFile(ed.io, e.name, .{})) |st| st.kind == .directory else |_| false,
                else => false,
            };
            try entries.append(a, .{ .name = try a.dupe(u8, e.name), .is_dir = is_dir });
        }
        std.mem.sort(Entry, entries.items, {}, Entry.lessThan);
        for (entries.items) |e| {
            const text = if (e.is_dir) try std.fmt.allocPrint(a, "{s}/", .{e.name}) else e.name;
            try items.append(.{ .text = text });
        }
    }

    /// Typing searches below the folder too (`main.c` finds `src/main.c`):
    /// the visited files there first, then every file from `rg --files`;
    /// in a folder that is in no project, `Files.levels_down` folders down
    /// (so `~` or `/` aren't crawled to the bottom).
    pub fn fillTyped(ed: *Editor, e: *Engine) !void {
        const dir = ed.browse.dir.items;
        e.root = try e.items.arena.allocator().dupe(u8, dir);
        e.home_filter = ed.options.home_filter;
        e.path_rank = true;
        const v = state_files.loadedVisits(ed);
        v.rank(state_files.unixNow(ed));
        var n: usize = 0;
        for (v.entries.items) |entry| {
            if (n == 30) break;
            const p = entry.path;
            if (!under(p, dir)) continue;
            const rel = p[dir.len + 1 ..];
            // Its own entries are listed already.
            if (std.mem.indexOfScalar(u8, rel, '/') == null) continue;
            Io.Dir.cwd().access(ed.io, p, .{}) catch continue;
            try e.items.append(.{ .text = rel });
            n += 1;
        }
    }

    pub fn under(path: []const u8, dir: []const u8) bool {
        return path.len > dir.len + 1 and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/';
    }

    /// `/home/you/x` as `~/x`.
    pub fn homeShort(buf: []u8, path: []const u8) []const u8 {
        const home = std.mem.span(std.c.getenv("HOME") orelse return path);
        if (!under(path, home)) return path;
        return std.fmt.bufPrint(buf, "~{s}", .{path[home.len..]}) catch path;
    }

    /// Files under the folder, more than this are not listed.
    const max_below = 200_000;

    /// Elsewhere, as you type: everything under your home folder (`$HOME`),
    /// as `rg --files --hidden` lists it; with `home_filter` (a toggle, on by
    /// default) not these, which are never what you open by name.
    const max_home = 1_000_000;
    const home_filter = [_][]const u8{
        "!.git/",   "!node_modules/", "!*cache*/", "!*Cache*/",
        "!target/", "!build/",        "!dist/",    "!zig-out/",
    };

    pub fn produce(e: *Engine) anyerror!void {
        // The folder's files below it: all of them in a project, else a few
        // folders down (not all of `~` or `/`).
        if (@import("../../core/Project.zig").detect(e.io, e.root) != null)
            try Files.eachProjectFile(e, e.items.count(), addBelow)
        else
            try Files.eachFileDown(e, e.items.count(), addBelow);
    }

    pub const Elsewhere = struct {
        seeded: usize,
        pub fn add(c: Elsewhere, e: *Engine, path: []const u8) !bool {
            // Already listed as the folder's own (we're inside it).
            if (under(path, e.root)) return true;
            if (e.items.count() >= max_home) return false;
            var buf: [Io.Dir.max_path_bytes]u8 = undefined;
            const shown = homeShort(&buf, path);
            for (e.empty_limit..c.seeded) |i| if (std.mem.eql(u8, e.items.get(i).text, shown)) return true;
            try e.items.append(.{ .text = shown });
            return true;
        }
    };

    fn addBelow(seeded: usize, e: *Engine, path: []const u8, n: usize) !void {
        // The folder's own files are its entries; visited ones are there.
        if (std.mem.indexOfScalar(u8, path, '/') == null) return;
        for (e.empty_limit..seeded) |i| if (std.mem.eql(u8, e.items.get(i).text, path)) return;
        if (e.items.count() >= max_below) return error.Canceled;
        try e.items.append(.{ .text = path });
        if (n % 2048 == 0) try e.checkpoint();
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        if (std.mem.endsWith(u8, item.text, "/")) return browser.browseInto(ed, item.text);
        const path = try browser.browsePath(ed, item.text);
        defer ed.gpa.free(path);
        try ed.openFile(path);
    }

    /// A new file in this folder ("sub/name" makes the folder on save).
    /// A name ending in `/` is a new folder (made now, and entered);
    /// anything else is a new file.
    /// `c`: work in the folder shown (a cd: Files, search, the runner and
    /// the terminal start there).
    fn workHere(ed: *Editor, _: ?Item) anyerror!void {
        const dir = try ed.gpa.dupe(u8, ed.browse.dir.items);
        defer ed.gpa.free(dir);
        try project_ops.workIn(ed, dir);
    }

    pub const item_actions = [_]Action{
        .{ .label = "work here (cd)", .key = 'c', .stay = true, .any = true, .run = workHere },
    };

    pub fn create(ed: *Editor, query: []const u8) !void {
        // A folder typed out (`~/code/x`, `/etc`): into it, not a new file.
        {
            const typed = try browser.browsePath(ed, query);
            defer ed.gpa.free(typed);
            if (Io.Dir.cwd().openDir(ed.io, typed, .{})) |d| {
                var dir = d;
                dir.close(ed.io);
                return browser.browseInto(ed, query);
            } else |_| {}
        }
        const path = try browser.browsePath(ed, query);
        defer ed.gpa.free(path);
        if (std.mem.endsWith(u8, query, "/")) {
            Io.Dir.cwd().createDirPath(ed.io, path) catch |err|
                return ed.setMessage(.err, "could not make the folder: {s}", .{@errorName(err)});
            try browser.browseInto(ed, query);
            return ed.setMessage(.info, "made folder \"{s}\"", .{query});
        }
        try ed.openFile(path);
        ed.setMessage(.info, "new file \"{s}\" (SPC s to create it on disk)", .{ed.buffer.displayName()});
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        const path = try browser.browsePath(ed, item.text);
        defer ed.gpa.free(path);
        if (std.mem.endsWith(u8, item.text, "/")) {
            // A folder: its first entries.
            var dir = Io.Dir.cwd().openDir(ed.io, path, .{ .iterate = true }) catch |err|
                return out.text.print(ed.gpa, "({s})", .{@errorName(err)});
            defer dir.close(ed.io);
            var it = dir.iterate();
            var n: usize = 0;
            while (it.next(ed.io) catch null) |e| : (n += 1) {
                if (n == 200) {
                    try out.text.appendSlice(ed.gpa, "...\n");
                    break;
                }
                try out.text.print(ed.gpa, "{s}{s}\n", .{ e.name, if (e.kind == .directory) "/" else "" });
            }
            if (n == 0) try out.text.appendSlice(ed.gpa, "(empty folder)");
            return;
        }
        try Files.previewPath(ed, path, out);
    }
};

/// `SPC b x`: delete `ed.confirm_target`'s file?
pub const ConfirmDelete = struct {
    pub const title = "Delete file?";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    pub fn fill(ed: *Editor, items: *Items) !void {
        const b = ed.confirm_target orelse return;
        try items.append(.{ .text = "No, keep it", .detail = "", .id = 0 });
        try items.append(.{ .text = "Yes, delete it", .detail = b.displayName(), .id = 1 });
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        const b = ed.confirm_target orelse return;
        ed.confirm_target = null;
        if (item.id != 1) return ed.setMessage(.info, "kept \"{s}\"", .{b.displayName()});
        // The buffer may have been closed while the picker was open.
        for (ed.buffers.items) |o| if (o == b) return file_ops.deleteFile(ed, b);
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        const b = ed.confirm_target orelse return;
        if (item.id == 1) {
            try out.text.print(ed.gpa, "Removes \"{s}\" from disk and closes it.\nThis cannot be undone.", .{b.displayName()});
        } else try out.text.appendSlice(ed.gpa, "Leaves the file alone.");
    }
};

/// `x` / `dd` in the file browser: delete `ed.browse.target`?
pub const ConfirmRemove = struct {
    pub const title = "Delete?";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    pub fn fill(ed: *Editor, items: *Items) !void {
        const target = ed.browse.target orelse return;
        try items.append(.{ .text = "No, keep it", .detail = "", .id = 0 });
        try items.append(.{ .text = "Yes, delete it", .detail = std.fs.path.basename(target), .id = 1 });
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        try browser.browseRemove(ed, item.id == 1);
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        const target = ed.browse.target orelse return;
        if (item.id != 1) return out.text.appendSlice(ed.gpa, "Leaves it alone.");
        const st = Io.Dir.cwd().statFile(ed.io, target, .{}) catch null;
        const what: []const u8 = if (st != null and st.?.kind == .directory) "the folder and everything in it" else "the file";
        try out.text.print(ed.gpa, "Removes {s} from disk:\n{s}\n\nThis cannot be undone.", .{ what, target });
    }
};
