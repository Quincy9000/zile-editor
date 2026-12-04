//! The one edit that turns a document's old text into its new text: what
//! lies between the part they start with and the part they end with. A
//! language server is sent just that on a change, not the whole file: a
//! keystroke in a 6 MB file is a few bytes, not 6 MB through its pipe. A
//! syntax tree parsed from an older copy of the text is moved on by it.
//!
//! The common start and end are found 16 or 32 bytes at a time (whatever
//! the CPU's vectors hold), as the texts are mostly the same and can be big.

const std = @import("std");

/// Where in a text, as the protocol counts it: the line, and the byte
/// within it (the servers are asked for UTF-8 positions).
pub const Position = struct { line: usize, character: usize };
pub const Range = struct { start: Position, end: Position };

/// The `contentChanges` entry for `old` becoming `new`: `range` in `old`
/// is replaced with `text` (a slice of `new`).
pub const Change = struct { range: Range, text: []const u8 };

pub fn between(old: []const u8, new: []const u8) Change {
    const s = span(old, new);
    const at = position(old, s.start);
    return .{
        .range = .{ .start = at, .end = advance(at, old[s.start..s.old_end]) },
        .text = new[s.start..s.new_end],
    };
}

/// The same edit in bytes: `old[start..old_end]` became `new[start..new_end]`.
pub const Span = struct { start: usize, old_end: usize, new_end: usize };

pub fn span(old: []const u8, new: []const u8) Span {
    const start = commonPrefix(old, new);
    const tail = commonSuffix(old[start..], new[start..]);
    return .{ .start = start, .old_end = old.len - tail, .new_end = new.len - tail };
}

const vector_len = std.simd.suggestVectorLength(u8);

/// How many bytes `a` and `b` start with in common.
pub fn commonPrefix(a: []const u8, b: []const u8) usize {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    if (vector_len) |len| {
        const V = @Vector(len, u8);
        while (i + len <= n) : (i += len) {
            const va: V = a[i..][0..len].*;
            const vb: V = b[i..][0..len].*;
            if (!@reduce(.And, va == vb)) break;
        }
    }
    while (i < n and a[i] == b[i]) i += 1;
    return i;
}

/// How many bytes `a` and `b` end with in common.
pub fn commonSuffix(a: []const u8, b: []const u8) usize {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    if (vector_len) |len| {
        const V = @Vector(len, u8);
        while (i + len <= n) : (i += len) {
            const va: V = a[a.len - i - len ..][0..len].*;
            const vb: V = b[b.len - i - len ..][0..len].*;
            if (!@reduce(.And, va == vb)) break;
        }
    }
    while (i < n and a[a.len - 1 - i] == b[b.len - 1 - i]) i += 1;
    return i;
}

/// Where byte `offset` of `text` is.
pub fn position(text: []const u8, offset: usize) Position {
    return advance(.{ .line = 0, .character = 0 }, text[0..offset]);
}

/// Where `text`, starting at `from`, ends.
fn advance(from: Position, text: []const u8) Position {
    const last_newline = std.mem.lastIndexOfScalar(u8, text, '\n') orelse
        return .{ .line = from.line, .character = from.character + text.len };
    return .{
        .line = from.line + std.mem.countScalar(u8, text, '\n'),
        .character = text.len - last_newline - 1,
    };
}

const testing = std.testing;

/// `old` with `c` applied, as a server does it.
fn apply(gpa: std.mem.Allocator, old: []const u8, c: Change) ![]u8 {
    const offset = struct {
        fn f(text: []const u8, p: Position) usize {
            var line_start: usize = 0;
            for (0..p.line) |_| line_start = std.mem.indexOfScalarPos(u8, text, line_start, '\n').? + 1;
            return line_start + p.character;
        }
    }.f;
    return std.mem.concat(gpa, u8, &.{ old[0..offset(old, c.range.start)], c.text, old[offset(old, c.range.end)..] });
}

test "the change is just what was typed, deleted or replaced" {
    const typed = between("const a = 1;\nconst b = 2;\n", "const a = 1;\nconst bc = 2;\n");
    try testing.expectEqual(Range{ .start = .{ .line = 1, .character = 7 }, .end = .{ .line = 1, .character = 7 } }, typed.range);
    try testing.expectEqualStrings("c", typed.text);

    const joined = between("one\ntwo\nthree", "one two\nthree");
    try testing.expectEqual(Range{ .start = .{ .line = 0, .character = 3 }, .end = .{ .line = 1, .character = 0 } }, joined.range);
    try testing.expectEqualStrings(" ", joined.text);

    const same = between("same", "same");
    try testing.expectEqual(Range{ .start = .{ .line = 0, .character = 4 }, .end = .{ .line = 0, .character = 4 } }, same.range);
    try testing.expectEqualStrings("", same.text);

    // A repeated letter: the common start and end don't overlap.
    const doubled = between("aaaa", "aaaaa");
    try testing.expectEqualStrings("a", doubled.text);
    try testing.expectEqual(4, doubled.range.start.character);
}

test "random edits: the server ends up with the new text, the fast scans agree with a plain loop" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    const alphabet = "ab\n";
    for (0..500) |_| {
        // Long enough for several vectors, few letters so the texts share a lot.
        const old = try gpa.alloc(u8, random.uintLessThan(usize, 200));
        defer gpa.free(old);
        for (old) |*ch| ch.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        const at = random.uintAtMost(usize, old.len);
        const cut = random.uintAtMost(usize, old.len - at);
        const put = try gpa.alloc(u8, random.uintLessThan(usize, 70));
        defer gpa.free(put);
        for (put) |*ch| ch.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        const new = try std.mem.concat(gpa, u8, &.{ old[0..at], put, old[at + cut ..] });
        defer gpa.free(new);

        var prefix: usize = 0;
        while (prefix < @min(old.len, new.len) and old[prefix] == new[prefix]) prefix += 1;
        try testing.expectEqual(prefix, commonPrefix(old, new));
        var suffix: usize = 0;
        while (suffix < @min(old.len, new.len) and old[old.len - 1 - suffix] == new[new.len - 1 - suffix]) suffix += 1;
        try testing.expectEqual(suffix, commonSuffix(old, new));

        const applied = try apply(gpa, old, between(old, new));
        defer gpa.free(applied);
        try testing.expectEqualStrings(new, applied);
    }
}
