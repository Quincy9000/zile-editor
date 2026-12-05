//! The conversations had with the `claude` CLI before, as it keeps them
//! (a `.jsonl` file each under its folder): listed for `SPC a` to resume,
//! each with what was said first.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Chat = @import("Chat.zig");
const member = Chat.member;
const string = Chat.string;
const oneLine = Chat.oneLine;

/// A conversation of before, as the CLI keeps it.
pub const Session = struct {
    /// What `--resume` takes, and its file (in the list's arena).
    id: []const u8,
    path: []const u8,
    /// What was said first, on one line.
    first: []const u8,
    /// When it was last added to (seconds since 1970).
    modified: i64,
};

/// Where the CLI keeps the conversations had in `root`
/// (`<its folder>/projects/<root, every other character a ->/`). Caller frees.
pub fn sessionsDir(gpa: Allocator, root: []const u8) ?[]u8 {
    const slug = gpa.dupe(u8, root) catch return null;
    defer gpa.free(slug);
    for (slug) |*b| if (!std.ascii.isAlphanumeric(b.*)) {
        b.* = '-';
    };
    if (std.c.getenv("CLAUDE_CONFIG_DIR")) |d| if (std.mem.span(d).len > 0) return std.fs.path.join(gpa, &.{ std.mem.span(d), "projects", slug }) catch null;
    const home = std.mem.span(std.c.getenv("HOME") orelse return null);
    return std.fs.path.join(gpa, &.{ home, ".claude", "projects", slug }) catch null;
}

/// The conversations had in `root`, the latest first (in `a`): those of
/// the CLI's own interface too.
pub fn sessions(a: Allocator, io: Io, root: []const u8) ![]Session {
    const max = 100;
    var list: std.ArrayList(Session) = .empty;
    const dir_path = sessionsDir(a, root) orelse return list.items;
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return list.items;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
        const st = dir.statFile(io, entry.name, .{}) catch continue;
        try list.append(a, .{
            .id = try a.dupe(u8, entry.name[0 .. entry.name.len - ".jsonl".len]),
            .path = try std.fs.path.join(a, &.{ dir_path, entry.name }),
            .first = "",
            .modified = st.mtime.toSeconds(),
        });
    }
    std.mem.sort(Session, list.items, {}, struct {
        fn later(_: void, x: Session, y: Session) bool {
            return x.modified > y.modified;
        }
    }.later);
    if (list.items.len > max) list.items.len = max;
    // What each began with: in the start of its file.
    var kept: usize = 0;
    for (list.items) |sn| {
        var file = Io.Dir.cwd().openFile(io, sn.path, .{}) catch continue;
        defer file.close(io);
        const head = try a.alloc(u8, 256 * 1024);
        const n = file.readPositionalAll(io, head, 0) catch continue;
        var one = sn;
        one.first = try firstSaid(a, head[0..n]) orelse continue; // (nothing said: not a conversation)
        list.items[kept] = one;
        kept += 1;
    }
    return list.items[0..kept];
}

/// What the user said in a line of a session's file (in `a`): the text of
/// a `user` line that isn't a tool's result, a subagent's, or something the
/// CLI or the editor put there (`<ide_selection>…`, `<command-name>…`).
pub fn saidIn(a: Allocator, v: std.json.Value) ?[]const u8 {
    if (!std.mem.eql(u8, string(v, "type") orelse return null, "user")) return null;
    if (member(v, "isSidechain")) |sc| if (sc == .bool and sc.bool) return null;
    if (member(v, "isMeta")) |meta| if (meta == .bool and meta.bool) return null;
    const content = member(member(v, "message") orelse return null, "content") orelse return null;
    var out: std.ArrayList(u8) = .empty;
    switch (content) {
        .string => |text| out.appendSlice(a, text) catch return null,
        .array => |parts| for (parts.items) |part| {
            if (!std.mem.eql(u8, string(part, "type") orelse "", "text")) continue;
            const text = std.mem.trim(u8, string(part, "text") orelse "", " \t\r\n");
            if (text.len == 0 or text[0] == '<') continue;
            if (out.items.len > 0) out.append(a, '\n') catch return null;
            out.appendSlice(a, text) catch return null;
        },
        else => return null,
    }
    const said = std.mem.trim(u8, out.items, " \t\r\n");
    return if (said.len == 0 or said[0] == '<') null else said;
}

fn firstSaid(a: Allocator, head: []const u8) !?[]const u8 {
    var lines = std.mem.splitScalar(u8, head, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch continue;
        if (saidIn(a, v)) |said| return try a.dupe(u8, oneLine(said));
    }
    return null;
}
