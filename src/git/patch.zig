//! A unified diff (`git diff`, `git show`) read as its changes: one for each
//! `@@` hunk, with the file it is in and where its first changed line is.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Change = struct {
    /// The file, from the repository's top (a slice of the diff).
    path: []const u8,
    /// The first changed line, as the file is now (1-based).
    line: u32,
    added: u32 = 0,
    removed: u32 = 0,
    /// The lines of the file as it is now that the hunk is of (1-based,
    /// from its `@@` line).
    new_start: u32 = 0,
    new_len: u32 = 0,
    /// The same of the file as it was. An edit elsewhere in the file
    /// doesn't move these.
    old_start: u32 = 0,
    old_len: u32 = 0,
    /// The hunk in the diff: from its `@@` line to its last line.
    start: usize,
    end: usize,
    /// The file is gone (there is nothing to go to).
    deleted_file: bool = false,
};

/// The path of a `--- a/x` / `+++ b/x` line (after the marker), or null for
/// `/dev/null`.
fn pathOf(rest: []const u8) ?[]const u8 {
    const p = std.mem.trimEnd(u8, rest, "\t\r");
    if (std.mem.eql(u8, p, "/dev/null")) return null;
    return if (p.len > 2 and (p[0] == 'a' or p[0] == 'b') and p[1] == '/') p[2..] else p;
}

/// The changes of `text`, appended to `out` (their paths are slices of it).
pub fn changes(gpa: Allocator, text: []const u8, out: *std.ArrayList(Change)) !void {
    var old_path: ?[]const u8 = null;
    var path: ?[]const u8 = null;
    var deleted = false;
    var open: ?usize = null; // the index in `out` of the hunk being read
    var new_line: u32 = 0;
    var seen_change = false;
    var at: usize = 0;
    while (at < text.len) {
        const eol = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
        const line = text[at..eol];
        defer at = eol + 1;
        const in_hunk = open != null;
        if (std.mem.startsWith(u8, line, "diff --git ")) {
            open = null;
            old_path = null;
            path = null;
            deleted = false;
        } else if (!in_hunk and std.mem.startsWith(u8, line, "--- ")) {
            old_path = pathOf(line[4..]);
        } else if (!in_hunk and std.mem.startsWith(u8, line, "+++ ")) {
            path = pathOf(line[4..]);
            deleted = path == null;
            if (deleted) path = old_path;
        } else if (std.mem.startsWith(u8, line, "@@ ")) {
            open = null;
            const p = path orelse continue;
            // "@@ -a,b +c,d @@"
            const plus = std.mem.indexOfScalarPos(u8, line, 3, '+') orelse continue;
            var e = plus + 1;
            while (e < line.len and std.ascii.isDigit(line[e])) e += 1;
            new_line = std.fmt.parseInt(u32, line[plus + 1 .. e], 10) catch continue;
            const len = countAt(line, e);
            const old_at: usize = @min(4, line.len);
            var o = old_at;
            while (o < line.len and std.ascii.isDigit(line[o])) o += 1;
            const old_start = std.fmt.parseInt(u32, line[old_at..o], 10) catch continue;
            seen_change = false;
            try out.append(gpa, .{ .path = p, .line = @max(new_line, 1), .new_start = new_line, .new_len = len, .old_start = old_start, .old_len = countAt(line, o), .start = at, .end = eol, .deleted_file = deleted });
            open = out.items.len - 1;
        } else if (open) |i| {
            const c = &out.items[i];
            if (line.len == 0 or line[0] == ' ') {
                new_line += 1;
            } else if (line[0] == '+' or line[0] == '-') {
                if (!seen_change) c.line = @max(new_line, 1);
                seen_change = true;
                if (line[0] == '+') {
                    c.added += 1;
                    new_line += 1;
                } else c.removed += 1;
            } else if (line[0] != '\\') {
                // Not a diff line: the hunk is over.
                open = null;
                continue;
            }
            c.end = eol;
        }
    }
}

/// The `,count` at `at` of an `@@` line (none: one line).
fn countAt(line: []const u8, at: usize) u32 {
    if (at >= line.len or line[at] != ',') return 1;
    var e = at + 1;
    while (e < line.len and std.ascii.isDigit(line[e])) e += 1;
    return std.fmt.parseInt(u32, line[at + 1 .. e], 10) catch 1;
}

/// A hunk's lines, without its `@@` line.
pub fn body(text: []const u8, c: Change) []const u8 {
    const hunk = text[c.start..c.end];
    return hunk[if (std.mem.indexOfScalar(u8, hunk, '\n')) |nl| nl + 1 else hunk.len..];
}

/// The diff of only the `chosen` of `list` (the changes of `text`, made
/// with no lines around them): what is left out no longer moves the lines
/// after it. A change of a file's mode is left out.
pub fn pick(gpa: Allocator, text: []const u8, list: []const Change, chosen: []const bool, out: *std.ArrayList(u8)) !void {
    var header: []const u8 = "";
    var written = false;
    var left_out: i64 = 0; // lines the changes left out so far would have added
    for (list, chosen, 0..) |c, yes, i| {
        const from = if (i == 0) 0 else list[i - 1].end;
        const between = text[from..c.start];
        const start: ?usize = if (std.mem.lastIndexOf(u8, between, "\ndiff --git ")) |at| at + 1 else if (std.mem.startsWith(u8, between, "diff --git ")) 0 else null;
        if (start) |s| {
            header = between[s..];
            written = false;
            left_out = 0;
        }
        if (!yes) {
            left_out += @as(i64, c.new_len) - c.old_len;
            continue;
        }
        if (!written) {
            var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, header, "\n"), '\n');
            while (it.next()) |line| {
                if (std.mem.startsWith(u8, line, "old mode ") or std.mem.startsWith(u8, line, "new mode ")) continue;
                try out.print(gpa, "{s}\n", .{line});
            }
            written = true;
        }
        try out.print(gpa, "@@ -{d},{d} +{d},{d} @@\n{s}\n", .{ c.old_start, c.old_len, @max(@as(i64, c.new_start) - left_out, 0), c.new_len, body(text, c) });
    }
}

test "a diff of only some of its changes: the lines after one left out move back" {
    const gpa = std.testing.allocator;
    const text =
        \\diff --git a/a b/a
        \\old mode 100644
        \\new mode 100755
        \\index 1..2
        \\--- a/a
        \\+++ b/a
        \\@@ -1,0 +2,2 @@ f
        \\+x
        \\+y
        \\@@ -5 +7 @@
        \\-b
        \\+c
        \\diff --git a/b b/b
        \\index 3..4 100644
        \\--- a/b
        \\+++ b/b
        \\@@ -12345 +12344,0 @@
        \\-z
        \\
    ;
    var list: std.ArrayList(Change) = .empty;
    defer list.deinit(gpa);
    try changes(gpa, text, &list);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try pick(gpa, text, list.items, &.{ false, true, false }, &out);
    try std.testing.expectEqualStrings("diff --git a/a b/a\nindex 1..2\n--- a/a\n+++ b/a\n@@ -5,1 +5,1 @@\n-b\n+c\n", out.items);
    try std.testing.expectEqual(12345, list.items[2].old_start);
}

test "a diff's changes: the file, the first changed line, how much" {
    const gpa = std.testing.allocator;
    const text =
        \\diff --git a/src/a.zig b/src/a.zig
        \\index 111..222 100644
        \\--- a/src/a.zig
        \\+++ b/src/a.zig
        \\@@ -10,7 +10,8 @@ fn main() void {
        \\ one
        \\ two
        \\ three
        \\-old
        \\+new
        \\+more
        \\ four
        \\@@ -40,3 +41,2 @@
        \\ x
        \\-gone
        \\ y
        \\diff --git a/old.txt b/old.txt
        \\deleted file mode 100644
        \\--- a/old.txt
        \\+++ /dev/null
        \\@@ -1,2 +0,0 @@
        \\-a
        \\-b
        \\
    ;
    var list: std.ArrayList(Change) = .empty;
    defer list.deinit(gpa);
    try changes(gpa, text, &list);
    try std.testing.expectEqual(3, list.items.len);
    try std.testing.expectEqualStrings("src/a.zig", list.items[0].path);
    try std.testing.expectEqual(13, list.items[0].line);
    try std.testing.expectEqual(2, list.items[0].added);
    try std.testing.expectEqual(1, list.items[0].removed);
    try std.testing.expect(std.mem.startsWith(u8, text[list.items[0].start..list.items[0].end], "@@ -10,7"));
    try std.testing.expect(std.mem.endsWith(u8, text[list.items[0].start..list.items[0].end], " four"));
    try std.testing.expectEqual(42, list.items[1].line);
    try std.testing.expectEqual(1, list.items[1].removed);
    try std.testing.expectEqualStrings("old.txt", list.items[2].path);
    try std.testing.expect(list.items[2].deleted_file);
    try std.testing.expectEqual(2, list.items[2].removed);
}
