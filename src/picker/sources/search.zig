//! Searching text: lines of the file, grep over the project (rg), TODOs;
//! and running a search command for a picker.

const std = @import("std");
const Io = std.Io;
const Editor = @import("../../Editor.zig");
const Engine = @import("../Engine.zig");
const Items = @import("../Items.zig");
const Item = Items.Item;
const motions = @import("../../core/motions.zig");
const hipatterns = @import("../../core/hipatterns.zig");
const project_ops = @import("../../editor/project_ops.zig");
const inlay = @import("../../editor/inlay.zig");

const sources = @import("../sources.zig");
const Location = sources.Location;
const Preview = sources.Preview;
const StartMode = sources.StartMode;

const Files = @import("files.zig").Files;

/// `SPC f t`: todo comments (`TODO`, `FIXME`, `HACK`, `NOTE`, ...) in the
/// project (mini.hipatterns' words).
pub const Todos = struct {
    /// Enter on a row: `n` / `N` go on through the rows after and before it.
    pub const step = .rows;
    pub const title = "Todo comments";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .insert;

    pub fn produce(e: *Engine) anyerror!void {
        if (!haveRg(e.io)) return Files.eachProjectFile(e, {}, addLines);
        _ = try streamCommand(e, &.{
            "rg",               "--null",            "--line-number",         "--no-heading", "--color=never",
            "--no-require-git", "--max-columns=300", "--max-columns-preview", "-e",           hipatterns.words_regex,
        }, '\n', {}, addRgMatch);
    }

    /// Where the first todo word of `line` starts, if it has one.
    fn todoStart(line: []const u8) ?usize {
        for (line, 0..) |b, i| if (std.ascii.isUpper(b) and hipatterns.todoAt(line, i) != null) return i;
        return null;
    }

    /// "path\0line:text" from rg; the row shows the line from its todo word on.
    fn addRgMatch(_: void, e: *Engine, record: []const u8) !bool {
        if (e.items.count() >= Grep.max_matches) return false;
        const nul = std.mem.indexOfScalar(u8, record, 0) orelse return true;
        const rest = record[nul + 1 ..];
        const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return true;
        var detail: [std.fs.max_path_bytes + 16]u8 = undefined;
        const where = std.fmt.bufPrint(&detail, "{s}:{s}", .{ record[0..nul], rest[0..colon] }) catch return true;
        const line = rest[colon + 1 ..];
        const text = std.mem.trim(u8, line[todoStart(line) orelse 0 ..], " \t\r");
        try e.items.append(.{ .text = text, .detail = where });
        return true;
    }

    fn addLines(_: void, e: *Engine, path: []const u8, _: usize) !void {
        var full_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const full = std.fmt.bufPrint(&full_buf, "{s}/{s}", .{ e.root, path }) catch return;
        const data = Io.Dir.cwd().readFileAlloc(e.io, full, e.gpa, .limited(Grep.max_file)) catch return;
        defer e.gpa.free(data);
        if (std.mem.indexOfScalar(u8, data[0..@min(data.len, 8192)], 0) != null) return; // binary
        var detail: [std.fs.max_path_bytes + 16]u8 = undefined;
        var lines = std.mem.splitScalar(u8, data, '\n');
        var n: usize = 0;
        while (lines.next()) |line| {
            n += 1;
            const start = todoStart(line) orelse continue;
            const text = std.mem.trim(u8, line[start..], " \t\r");
            const where = std.fmt.bufPrint(&detail, "{s}:{d}", .{ path, n }) catch continue;
            try e.items.append(.{ .text = text[0..@min(text.len, Grep.max_line)], .detail = where });
        }
    }

    pub const location = Grep.location;
    pub const accept = Grep.accept;
    pub const preview = Grep.preview;
};

/// `SPC l t` (normal mode: `<C-t>`): a todo tag to write as a comment here.
pub const TodoTags = struct {
    pub const title = "Todo tag";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    /// A tag, what it is for, and its key: a menu, each row run by its key.
    const tags = [_][3][]const u8{
        .{ "TODO", "something to do", "t" }, .{ "FIXME", "something broken", "f" }, .{ "HACK", "a workaround to revisit", "h" },
        .{ "BUG", "a known bug", "b" },      .{ "NOTE", "worth knowing", "n" },     .{ "WARN", "careful here", "w" },
        .{ "PERF", "could be faster", "p" },
    };
    pub const row_keys: []const u8 = blk: {
        var k: [tags.len]u8 = undefined;
        for (tags, 0..) |t, i| k[i] = t[2][0];
        const r = k;
        break :blk &r;
    };

    pub fn fill(_: *Editor, items: *Items) !void {
        inline for (tags, 0..) |t, i| try items.append(.{ .text = std.fmt.comptimePrint("{s: <7}{s}", .{ t[0], t[1] }), .detail = t[2], .id = i });
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        if (item.id < tags.len) try inlay.writeTodoTag(ed, tags[item.id][0]);
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        if (item.id >= tags.len) return;
        try out.text.print(ed.gpa, "Writes a comment on this line:\n\n{s}: \n\nand leaves you typing after it.\nSPC f t lists them all.", .{tags[item.id][0]});
    }
};

/// `SPC f l`: the current buffer's lines (Doom's swiper / consult-line).
pub const Lines = struct {
    /// Enter on a row: `n` / `N` go on through the rows after and before it.
    pub const step = .rows;
    pub const title = "Search buffer";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .insert;

    pub fn fill(ed: *Editor, items: *Items) !void {
        const t = ed.text();
        var num: [16]u8 = undefined;
        for (0..t.lineCount()) |line| {
            const text = std.mem.trim(u8, t.lineSlice(line), " \t");
            if (text.len == 0) continue;
            const label = std.fmt.bufPrint(&num, "{d}", .{line + 1}) catch unreachable;
            try items.append(.{ .text = text, .detail = label, .id = @intCast(line) });
        }
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        const t = ed.text();
        ed.setCursor(motions.firstNonBlank(t, @min(item.id, t.lineCount() - 1)));
    }

    pub fn location(ed: *Editor, item: Item) !?Location {
        const path = ed.buffer.path orelse return null;
        return .{ .path = try ed.gpa.dupe(u8, path), .line = item.id, .col = 0 };
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        const b = ed.buffer;
        try out.setCode(ed.gpa, b.text.slice(0, b.text.len()), b.path);
        out.focus_line = item.id;
    }
};

/// Parses a "path:line" or "path:line:col" detail (1-based) into 0-based parts.
pub fn parseLocation(detail: []const u8) ?struct { path: []const u8, line: usize, col: usize } {
    const last = std.mem.lastIndexOfScalar(u8, detail, ':') orelse return null;
    const n1 = std.fmt.parseInt(usize, detail[last + 1 ..], 10) catch return null;
    if (std.mem.lastIndexOfScalar(u8, detail[0..last], ':')) |prev| {
        if (std.fmt.parseInt(usize, detail[prev + 1 .. last], 10)) |line| {
            return .{ .path = detail[0..prev], .line = line -| 1, .col = n1 -| 1 };
        } else |_| {}
    }
    return .{ .path = detail[0..last], .line = n1 -| 1, .col = 0 };
}

pub fn jumpToDetail(ed: *Editor, item: Item) !void {
    const loc = parseLocation(item.detail) orelse return;
    try ed.jumpTo(loc.path, loc.line, loc.col);
}

/// Previews `path` around `line`, from its buffer if open (unsaved edits
/// included), else from disk.
pub fn previewAt(ed: *Editor, path: []const u8, line: usize, out: *Preview) !void {
    for (ed.buffers.items) |b| {
        if (b.path) |bp| if (std.mem.eql(u8, bp, path)) {
            try out.setCode(ed.gpa, b.text.slice(0, b.text.len()), path);
            out.focus_line = line;
            return;
        };
    }
    const data = Io.Dir.cwd().readFileAlloc(ed.io, path, ed.gpa, .limited(Files.preview_limit)) catch |err| {
        try out.text.print(ed.gpa, "({s})", .{@errorName(err)});
        return;
    };
    defer ed.gpa.free(data);
    try out.setCode(ed.gpa, data, path);
    out.focus_line = line;
}

pub fn previewDetail(ed: *Editor, item: *const Item, out: *Preview) !void {
    const loc = parseLocation(item.detail) orelse return;
    try previewAt(ed, loc.path, loc.line, out);
}

/// `SPC /`: search every line of the project, fuzzily.
///
/// With ripgrep, each query runs `rg` with a subsequence regex built from it
/// (`abc` -> `a.*?b.*?c`), streaming matches in, and the engine ranks them
/// fuzzily. Without it, every line of every file is loaded once and filtered
/// in memory.
pub const Grep = struct {
    /// Enter on a row: `n` / `N` go on through the rows after and before it.
    pub const step = .rows;
    pub const title = "Search project";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .insert;

    /// Files larger than this are skipped, and lines are capped at `max_line`.
    const max_file = 1024 * 1024;
    const max_line = 300;
    /// rg results kept per query.
    const max_matches = 20_000;

    pub fn produce(e: *Engine) anyerror!void {
        if (!haveRg(e.io)) return Files.eachProjectFile(e, {}, addLines);
        const query = e.producerQuery();
        if (std.mem.trim(u8, query, " ").len == 0) return;
        const pattern = try fuzzyRegex(e.gpa, query);
        defer e.gpa.free(pattern);
        const max_cols = std.fmt.comptimePrint("--max-columns={d}", .{max_line});
        _ = try streamCommand(e, &.{
            "rg", "--null", "--line-number", "--no-heading", "--color=never", "--smart-case",
            "--no-require-git", // honor .gitignore outside git repos too
            max_cols,
            "--max-columns-preview",
            "-e",
            pattern,
        }, '\n', {}, addRgMatch);
    }

    /// "path\0line:text" from `rg --null --line-number`.
    fn addRgMatch(_: void, e: *Engine, record: []const u8) !bool {
        if (e.items.count() >= max_matches) return false;
        const nul = std.mem.indexOfScalar(u8, record, 0) orelse return true;
        const rest = record[nul + 1 ..];
        const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return true;
        var detail: [std.fs.max_path_bytes + 16]u8 = undefined;
        const where = std.fmt.bufPrint(&detail, "{s}:{s}", .{ record[0..nul], rest[0..colon] }) catch return true;
        const text = std.mem.trim(u8, rest[colon + 1 ..], " \t\r");
        try e.items.append(.{ .text = text, .detail = where });
        return true;
    }

    /// `wake fn` -> `w.*?a.*?k.*?e.*?f.*?n`: the characters in order, spaces ignored.
    fn fuzzyRegex(gpa: std.mem.Allocator, query: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var it = std.unicode.Utf8View.initUnchecked(query).iterator();
        while (it.nextCodepointSlice()) |cp| {
            if (cp.len == 1 and cp[0] == ' ') continue;
            if (out.items.len > 0) try out.appendSlice(gpa, ".*?");
            if (cp.len == 1 and std.mem.indexOfScalar(u8, "\\.+*?()|[]{}^$#&-~", cp[0]) != null) try out.append(gpa, '\\');
            try out.appendSlice(gpa, cp);
        }
        return out.toOwnedSlice(gpa);
    }

    fn addLines(_: void, e: *Engine, path: []const u8, _: usize) !void {
        var full_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const full = std.fmt.bufPrint(&full_buf, "{s}/{s}", .{ e.root, path }) catch return;
        const data = Io.Dir.cwd().readFileAlloc(e.io, full, e.gpa, .limited(max_file)) catch return;
        defer e.gpa.free(data);
        if (std.mem.indexOfScalar(u8, data[0..@min(data.len, 8192)], 0) != null) return; // binary
        var detail: [std.fs.max_path_bytes + 16]u8 = undefined;
        var lines = std.mem.splitScalar(u8, data, '\n');
        var n: usize = 0;
        while (lines.next()) |line| {
            n += 1;
            const text = std.mem.trim(u8, line, " \t\r");
            if (text.len < 2) continue;
            const where = std.fmt.bufPrint(&detail, "{s}:{d}", .{ path, n }) catch continue;
            try e.items.append(.{ .text = text[0..@min(text.len, max_line)], .detail = where });
            if (e.items.count() % 4096 == 0) try e.checkpoint();
        }
    }

    pub fn location(ed: *Editor, item: Item) !?Location {
        const loc = parseLocation(item.detail) orelse return null;
        return .{ .path = try project_ops.pickerPath(ed, loc.path), .line = loc.line, .col = loc.col };
    }

    // Paths are relative to the project searched.
    pub fn accept(ed: *Editor, item: Item) !void {
        const loc = parseLocation(item.detail) orelse return;
        const path = try project_ops.pickerPath(ed, loc.path);
        defer ed.gpa.free(path);
        try ed.jumpTo(path, loc.line, loc.col);
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        const loc = parseLocation(item.detail) orelse return;
        const path = try project_ops.pickerPath(ed, loc.path);
        defer ed.gpa.free(path);
        try previewAt(ed, path, loc.line, out);
    }
};

test "location details" {
    const a = parseLocation("src/main.zig:12:5").?;
    try std.testing.expectEqualStrings("src/main.zig", a.path);
    try std.testing.expectEqual(11, a.line);
    try std.testing.expectEqual(4, a.col);
    const b = parseLocation("build.zig:3").?;
    try std.testing.expectEqualStrings("build.zig", b.path);
    try std.testing.expectEqual(2, b.line);
}

var rg_state: std.atomic.Value(u8) = .init(0); // 0 unknown, 1 yes, 2 no

/// Whether ripgrep is on PATH (checked once).
pub fn haveRg(io: Io) bool {
    const state = rg_state.load(.acquire);
    if (state != 0) return state == 1;
    const found = onPath(io, "rg");
    rg_state.store(if (found) 1 else 2, .release);
    return found;
}

pub fn onPath(io: Io, name: []const u8) bool {
    const path = std.c.getenv("PATH") orelse return false;
    var dirs = std.mem.splitScalar(u8, std.mem.span(path), ':');
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    while (dirs.next()) |dir| {
        const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch continue;
        if (Io.Dir.accessAbsolute(io, full, .{})) |_| return true else |_| {}
    }
    return false;
}

/// Runs `argv` and calls `onRecord(ctx, engine, record)` for every
/// `sep`-terminated record of its output as it streams in (`onRecord` returns
/// false to stop early). The process is registered with the engine so closing
/// or re-querying the picker kills it. Returns false if it could not start.
pub fn streamCommand(e: *Engine, argv: []const []const u8, sep: u8, ctx: anytype, comptime onRecord: anytype) !bool {
    var child = std.process.spawn(e.io, .{ .argv = argv, .cwd = .{ .path = e.root }, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore }) catch return false;
    defer child.kill(e.io);
    // Typed on already: stop before reading a single record.
    try e.setChild(child.id.?);
    defer e.clearChild();
    const out = child.stdout.?;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(e.gpa);
    var chunk: [64 * 1024]u8 = undefined;
    var records: usize = 0;
    reading: while (true) {
        const n = out.readStreaming(e.io, &.{&chunk}) catch break;
        try buf.appendSlice(e.gpa, chunk[0..n]);
        var start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, buf.items, start, sep)) |end| {
            const keep_going = try onRecord(ctx, e, buf.items[start..end]);
            start = end + 1;
            records += 1;
            if (!keep_going) break :reading;
            if (records % 1024 == 0) try e.checkpoint();
        }
        buf.replaceRangeAssumeCapacity(0, start, &.{});
    }
    return true;
}

test "a picker closed as its command starts kills the command, not waits for it" {
    // Typing on in the explorer replaces its home search per key, often
    // while the old search is still starting `fd`: it must stop at once.
    const testing = std.testing;
    const T = struct {
        var running: std.atomic.Value(bool) = .init(false);
        fn produce(e: *Engine) anyerror!void {
            // Start the command only once the picker is closing.
            running.store(true, .release);
            while (!stopping(e)) std.Thread.yield() catch {};
            _ = try streamCommand(e, &.{ "sleep", "3" }, '\n', {}, record);
        }
        fn stopping(e: *Engine) bool {
            e.mutex.lockUncancelable(e.io);
            defer e.mutex.unlock(e.io);
            return e.stop;
        }
        fn record(_: void, _: *Engine, _: []const u8) !bool {
            return true;
        }
        fn wake() void {}
    };
    const e = try Engine.create(testing.allocator, testing.io, T.wake);
    try e.start(T.produce);
    while (!T.running.load(.acquire)) std.Thread.yield() catch {};
    const start = Io.Timestamp.now(testing.io, .awake);
    e.destroy();
    const took = start.durationTo(Io.Timestamp.now(testing.io, .awake));
    try testing.expect(took.toNanoseconds() < std.time.ns_per_s);
}

test "fuzzy regex for rg" {
    const gpa = std.testing.allocator;
    const r = try Grep.fuzzyRegex(gpa, "a.b c");
    defer gpa.free(r);
    try std.testing.expectEqualStrings("a.*?\\..*?b.*?c", r);
}
