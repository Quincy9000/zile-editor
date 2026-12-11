//! Text storage: UTF-8 bytes, held in chunks, with an index of line starts.
//!
//! The text is a list of chunks of some tens of kilobytes, each cut after
//! the end of a line, each with the places of its own newlines. An edit
//! changes one chunk (and the two short lists of running totals over the
//! chunks), whatever the size of the whole: typing in a file of a gigabyte
//! moves kilobytes, not the gigabyte. Finding a byte or a line is a binary
//! search over the chunks and then one inside the chunk.
//!
//! The API is the one a single array of bytes had, slices included. A line,
//! or any range inside one chunk, is handed out as it lies in memory. A range
//! that crosses chunks is served from a copy of the whole text, made the
//! first time one is asked for and thrown away at the next change: in a huge
//! file that copy is the slow part (as slow as an edit used to be), so what
//! works through the whole text regularly should go chunk by chunk
//! (`pieces`). Callers must not rely on `slice`/`lineSlice` beyond the next
//! mutation.
//!
//! Lines are separated by '\n'. The text never stores the file's final newline
//! (Buffer strips it on load and restores it on save), so `lineCount() >= 1`
//! and an empty text is one empty line, matching vim's model.
//!
//! Only the thread that owns the text may use it, reading included (reading
//! keeps a note of the last chunk used, and makes the copy above). Another
//! thread reads a `Snapshot`: the text as it was at one moment, which costs
//! a list of the chunks and no copy of their bytes. A chunk that is changed
//! while a snapshot still reads it is copied first, that one chunk.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Text = @This();

/// How large a chunk is cut, and how large one may grow before it is cut
/// again. Variables so the tests can make them tiny.
pub var target_chunk: usize = 64 * 1024;
pub var max_chunk: usize = 128 * 1024;

/// A chunk's bytes, counted: the chunk holds them, and so does a snapshot
/// taken while they were the chunk's. Counted on the text's thread only.
const Data = struct {
    refs: usize = 1,
    bytes: std.ArrayList(u8) = .empty,

    fn unref(d: *Data, gpa: Allocator) void {
        d.refs -= 1;
        if (d.refs > 0) return;
        d.bytes.deinit(gpa);
        gpa.destroy(d);
    }
};

const Chunk = struct {
    data: *Data,
    /// Where each '\n' of the bytes is, ascending.
    nl: std.ArrayList(usize) = .empty,

    fn deinit(c: *Chunk, gpa: Allocator) void {
        c.data.unref(gpa);
        c.nl.deinit(gpa);
    }

    /// A chunk holding a copy of `content`.
    fn from(gpa: Allocator, content: []const u8) Allocator.Error!Chunk {
        const data = try gpa.create(Data);
        data.* = .{};
        var c: Chunk = .{ .data = data };
        errdefer c.deinit(gpa);
        try data.bytes.appendSlice(gpa, content);
        // One plain pass: this is all of opening a large file.
        for (content, 0..) |b, i| {
            if (b == '\n') try c.nl.append(gpa, i);
        }
        return c;
    }

    fn bytes(c: *const Chunk) []u8 {
        return c.data.bytes.items;
    }

    /// How many of its newlines are before `local`.
    fn newlinesBefore(c: *const Chunk, local: usize) usize {
        var lo: usize = 0;
        var hi: usize = c.nl.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (c.nl.items[mid] < local) lo = mid + 1 else hi = mid;
        }
        return lo;
    }
};

/// What reading may change: kept apart so a `*const Text` can.
const Lazy = struct {
    gpa: Allocator,
    /// The chunk last looked in: the next look is most often there too.
    hint: usize = 0,
    /// The whole text in one piece, while `flat_valid` (see the top).
    flat: std.ArrayList(u8) = .empty,
    flat_valid: bool = false,
    /// The snapshot not yet released, if there is one: whether its reader
    /// is still reading (`Snapshot.reading`).
    reader: ?*const std.atomic.Value(bool) = null,
};

/// A whole-text copy larger than this is freed at the next change rather
/// than kept for the next copy.
const keep_flat: usize = 16 * 1024 * 1024;

/// Never empty: an empty text is one empty chunk. Otherwise no chunk is.
chunks: std.ArrayList(Chunk) = .empty,
/// `byte_end[i]` / `line_end[i]`: the bytes / newlines of chunks `0..=i`.
byte_end: std.ArrayList(usize) = .empty,
line_end: std.ArrayList(usize) = .empty,
lazy: *Lazy,

pub fn init(gpa: Allocator, content: []const u8) Allocator.Error!Text {
    const lazy = try gpa.create(Lazy);
    lazy.* = .{ .gpa = gpa };
    var t: Text = .{ .lazy = lazy };
    errdefer t.deinit(gpa);
    var at: usize = 0;
    while (true) {
        const end = cutAfter(content, at);
        try t.chunks.ensureUnusedCapacity(gpa, 1);
        t.chunks.appendAssumeCapacity(try .from(gpa, content[at..end]));
        at = end;
        if (at == content.len) break;
    }
    try t.byte_end.resize(gpa, t.chunks.items.len);
    try t.line_end.resize(gpa, t.chunks.items.len);
    t.reindex(0);
    return t;
}

pub fn deinit(t: *Text, gpa: Allocator) void {
    for (t.chunks.items) |*c| c.deinit(gpa);
    t.chunks.deinit(gpa);
    t.byte_end.deinit(gpa);
    t.line_end.deinit(gpa);
    t.lazy.flat.deinit(gpa);
    gpa.destroy(t.lazy);
    t.* = undefined;
}

/// Where the chunk that starts at `start` of `bytes` should end: after the
/// last line that ends within `target_chunk`, else after the line that is
/// there (a line is never cut, however long), else at the end. What is left
/// when it fits in `max_chunk` is one chunk.
fn cutAfter(bytes: []const u8, start: usize) usize {
    if (bytes.len - start <= max_chunk) return bytes.len;
    const window = bytes[start .. start + target_chunk];
    if (std.mem.lastIndexOfScalar(u8, window, '\n')) |i| return start + i + 1;
    if (std.mem.indexOfScalarPos(u8, bytes, start + target_chunk, '\n')) |i| return i + 1;
    return bytes.len;
}

/// The running totals, from chunk `from` on.
fn reindex(t: *Text, from: usize) void {
    var bytes: usize = if (from == 0) 0 else t.byte_end.items[from - 1];
    var lines: usize = if (from == 0) 0 else t.line_end.items[from - 1];
    for (t.chunks.items[from..], from..) |*c, i| {
        bytes += c.bytes().len;
        lines += c.nl.items.len;
        t.byte_end.items[i] = bytes;
        t.line_end.items[i] = lines;
    }
}

/// Before any change: the whole-text copy is no longer the text.
fn changing(t: *Text) void {
    const lz = t.lazy;
    lz.flat_valid = false;
    if (lz.flat.capacity > keep_flat) lz.flat.clearAndFree(lz.gpa);
}

fn byteStart(t: *const Text, chunk: usize) usize {
    return if (chunk == 0) 0 else t.byte_end.items[chunk - 1];
}

fn lineBase(t: *const Text, chunk: usize) usize {
    return if (chunk == 0) 0 else t.line_end.items[chunk - 1];
}

/// The chunk byte `pos` is in; the last one for the end of the text.
fn chunkOf(t: *const Text, pos: usize) usize {
    const ends = t.byte_end.items;
    const h = t.lazy.hint;
    if (h < ends.len and pos < ends[h] and pos >= t.byteStart(h)) return h;
    var lo: usize = 0;
    var hi: usize = ends.len - 1;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (ends[mid] > pos) hi = mid else lo = mid + 1;
    }
    t.lazy.hint = lo;
    return lo;
}

/// The whole text in one piece (see the top).
fn flat(t: *const Text) []const u8 {
    if (t.chunks.items.len == 1) return t.chunks.items[0].bytes();
    const lz = t.lazy;
    if (!lz.flat_valid) {
        lz.flat.clearRetainingCapacity();
        // A slice can't fail, and there is nothing to hand out without it.
        lz.flat.ensureTotalCapacityPrecise(lz.gpa, t.len()) catch @panic("out of memory: the text in one piece");
        for (t.chunks.items) |*c| lz.flat.appendSliceAssumeCapacity(c.bytes());
        lz.flat_valid = true;
    }
    return lz.flat.items;
}

pub fn len(t: *const Text) usize {
    return t.byte_end.items[t.byte_end.items.len - 1];
}

pub fn lineCount(t: *const Text) usize {
    return t.line_end.items[t.line_end.items.len - 1] + 1;
}

pub fn lineStart(t: *const Text, line: usize) usize {
    if (line == 0) return 0;
    // After the `line`th newline: the chunk it is in, then which of its own.
    const ends = t.line_end.items;
    var c = t.lazy.hint;
    if (!(c < ends.len and line <= ends[c] and line > t.lineBase(c))) {
        var lo: usize = 0;
        var hi: usize = ends.len - 1;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (ends[mid] >= line) hi = mid else lo = mid + 1;
        }
        c = lo;
        t.lazy.hint = c;
    }
    return t.byteStart(c) + t.chunks.items[c].nl.items[line - t.lineBase(c) - 1] + 1;
}

/// Byte offset of the line's terminating '\n', or `len()` for the last line.
pub fn lineEnd(t: *const Text, line: usize) usize {
    if (line + 1 < t.lineCount()) return t.lineStart(line + 1) - 1;
    return t.len();
}

/// Line contents without the newline.
pub fn lineSlice(t: *const Text, line: usize) []const u8 {
    return t.slice(t.lineStart(line), t.lineEnd(line));
}

pub fn lineLen(t: *const Text, line: usize) usize {
    return t.lineEnd(line) - t.lineStart(line);
}

/// The line containing byte offset `pos` (a '\n' belongs to the line it ends).
pub fn lineOf(t: *const Text, pos: usize) usize {
    std.debug.assert(pos <= t.len());
    const c = t.chunkOf(pos);
    return t.lineBase(c) + t.chunks.items[c].newlinesBefore(pos - t.byteStart(c));
}

pub fn byteAt(t: *const Text, pos: usize) u8 {
    const c = t.chunkOf(pos);
    return t.chunks.items[c].bytes()[pos - t.byteStart(c)];
}

pub fn slice(t: *const Text, start: usize, end: usize) []const u8 {
    std.debug.assert(start <= end and end <= t.len());
    const c = t.chunkOf(start);
    if (end <= t.byte_end.items[c]) {
        const base = t.byteStart(c);
        return t.chunks.items[c].bytes()[start - base .. end - base];
    }
    return t.flat()[start..end];
}

/// The text piece by piece, in order, with no copy made: for what goes
/// through all of it (writing it out). Not across a mutation.
pub fn pieces(t: *const Text) Pieces {
    return .{ .chunks = t.chunks.items };
}

pub const Pieces = struct {
    chunks: []const Chunk,
    at: usize = 0,

    pub fn next(p: *Pieces) ?[]const u8 {
        while (p.at < p.chunks.len) {
            const bytes = p.chunks[p.at].bytes();
            p.at += 1;
            if (bytes.len > 0) return bytes;
        }
        return null;
    }
};

/// Before the bytes of chunk `c` are changed: if a snapshot holds them and
/// its reader isn't done, they are left to it and the chunk gets its own
/// copy.
fn own(t: *Text, gpa: Allocator, c: *Chunk) Allocator.Error!void {
    if (c.data.refs == 1) return;
    // Read to the end: nobody looks at them through the snapshot again.
    if (t.lazy.reader) |reading| if (!reading.load(.acquire)) return;
    const data = try gpa.create(Data);
    errdefer gpa.destroy(data);
    data.* = .{};
    try data.bytes.appendSlice(gpa, c.bytes());
    c.data.refs -= 1;
    c.data = data;
}

/// The text as it is now, for another thread to read while this one goes on
/// changing the text: its pieces in order, from `next`. One at a time
/// (`error.Busy` while the last isn't released).
pub fn snapshot(t: *Text, gpa: Allocator) error{ OutOfMemory, Busy }!*Snapshot {
    if (t.lazy.reader != null) return error.Busy;
    const s = try gpa.create(Snapshot);
    errdefer gpa.destroy(s);
    const datas = try gpa.alloc(*Data, t.chunks.items.len);
    for (t.chunks.items, datas) |*c, *d| {
        c.data.refs += 1;
        d.* = c.data;
    }
    s.* = .{ .datas = datas };
    t.lazy.reader = &s.reading;
    return s;
}

pub const Snapshot = struct {
    datas: []*Data,
    at: usize = 0,
    /// The reader sets this false when it has read all it will. Until then
    /// the text keeps its hands off the bytes the snapshot holds.
    reading: std.atomic.Value(bool) = .init(true),

    /// The next piece (the reader's thread).
    pub fn next(s: *Snapshot) ?[]const u8 {
        while (s.at < s.datas.len) {
            const bytes = s.datas[s.at].bytes.items;
            s.at += 1;
            if (bytes.len > 0) return bytes;
        }
        return null;
    }

    /// Done with: on the thread of `t`, the text it was taken of, once the
    /// reader has finished.
    pub fn release(s: *Snapshot, gpa: Allocator, t: *Text) void {
        std.debug.assert(!s.reading.load(.acquire));
        t.lazy.reader = null;
        for (s.datas) |d| d.unref(gpa);
        gpa.free(s.datas);
        gpa.destroy(s);
    }
};

pub fn insert(t: *Text, gpa: Allocator, pos: usize, new: []const u8) Allocator.Error!void {
    std.debug.assert(pos <= t.len());
    if (new.len == 0) return;
    const c = t.chunkOf(pos);
    const chunk = &t.chunks.items[c];
    const local = pos - t.byteStart(c);
    var newlines: usize = 0;
    for (new) |b| newlines += @intFromBool(b == '\n');

    // Everything that can fail first: nothing has changed if it does.
    try t.own(gpa, chunk);
    try chunk.nl.ensureUnusedCapacity(gpa, newlines);
    try chunk.data.bytes.insertSlice(gpa, local, new);
    t.changing();

    const first = chunk.newlinesBefore(local);
    for (chunk.nl.items[first..]) |*n| n.* += new.len;
    if (newlines > 0) {
        var at = first;
        var from: usize = 0;
        while (std.mem.indexOfScalarPos(u8, new, from, '\n')) |i| : (from = i + 1) {
            chunk.nl.insertAssumeCapacity(at, local + i);
            at += 1;
        }
    }
    t.reindex(c);
    // The text is right as it is; cutting an overgrown chunk can wait for
    // memory.
    if (chunk.bytes().len > max_chunk) t.recut(gpa, c) catch {};
}

/// Cuts chunk `c`, grown past `max_chunk`, into chunks of the usual size.
/// (The chunk is the text's own: see `own`.)
fn recut(t: *Text, gpa: Allocator, c: usize) Allocator.Error!void {
    const bytes = t.chunks.items[c].bytes();
    const keep = cutAfter(bytes, 0);
    if (keep == bytes.len) return; // one long line
    var made: std.ArrayList(Chunk) = .empty;
    defer {
        for (made.items) |*m| m.deinit(gpa);
        made.deinit(gpa);
    }
    var at = keep;
    while (at < bytes.len) {
        const end = cutAfter(bytes, at);
        try made.ensureUnusedCapacity(gpa, 1);
        made.appendAssumeCapacity(try .from(gpa, bytes[at..end]));
        at = end;
    }
    const count = t.chunks.items.len + made.items.len;
    try t.chunks.ensureTotalCapacity(gpa, count);
    try t.byte_end.ensureTotalCapacity(gpa, count);
    try t.line_end.ensureTotalCapacity(gpa, count);
    // Nothing fails from here.
    const chunk = &t.chunks.items[c];
    chunk.nl.shrinkRetainingCapacity(chunk.newlinesBefore(keep));
    chunk.data.bytes.shrinkAndFree(gpa, keep);
    t.chunks.insertSliceAssumeCapacity(c + 1, made.items);
    made.clearRetainingCapacity(); // they are the text's now
    t.byte_end.items.len = count;
    t.line_end.items.len = count;
    t.reindex(c);
}

/// Removes bytes `[start, end)`.
pub fn delete(t: *Text, start: usize, end: usize) void {
    std.debug.assert(start <= end and end <= t.len());
    if (start == end) return;
    t.changing();
    const gpa = t.lazy.gpa;
    const a = t.chunkOf(start);
    const b = t.chunkOf(end - 1);
    const from = start - t.byteStart(a);
    const to = end - t.byteStart(b);
    if (a == b) {
        t.removeFromChunk(&t.chunks.items[a], from, to);
    } else {
        // The end of the first, the start of the last, all of those between.
        const first = &t.chunks.items[a];
        t.removeFromChunk(first, from, first.bytes().len);
        t.removeFromChunk(&t.chunks.items[b], 0, to);
        for (t.chunks.items[a + 1 .. b]) |*c| c.deinit(gpa);
        t.chunks.replaceRangeAssumeCapacity(a + 1, b - a - 1, &.{});
    }
    // Chunks left with nothing go (one stays, for an empty text): `a`, and
    // the one after it if the range went on into it.
    var i: usize = @min(a + 1, t.chunks.items.len - 1);
    while (true) : (i -= 1) {
        if (t.chunks.items[i].bytes().len == 0 and t.chunks.items.len > 1) {
            t.chunks.items[i].deinit(gpa);
            _ = t.chunks.orderedRemove(i);
        }
        if (i == 0 or i <= a) break;
    }
    t.byte_end.items.len = t.chunks.items.len;
    t.line_end.items.len = t.chunks.items.len;
    t.lazy.hint = 0;
    t.reindex(0);
    // A chunk ends where a line does, so that a line lies in one chunk: if
    // `a` lost its line end, the chunk after it joins it. For speed only,
    // so it can wait for memory.
    if (a + 1 < t.chunks.items.len) {
        const bytes = t.chunks.items[a].bytes();
        if (bytes[bytes.len - 1] != '\n') t.join(gpa, a) catch {};
    }
}

/// Takes `[from, to)` out of a chunk.
fn removeFromChunk(t: *Text, c: *Chunk, from: usize, to: usize) void {
    if (from == to) return;
    // A delete can't fail. With no memory for the chunk's own copy of bytes
    // a snapshot still reads, it waits for the reader to be done with them.
    t.own(t.lazy.gpa, c) catch {
        if (t.lazy.reader) |reading| while (reading.load(.acquire)) std.Thread.yield() catch {};
    };
    const first = c.newlinesBefore(from);
    const last = c.newlinesBefore(to);
    c.nl.replaceRangeAssumeCapacity(first, last - first, &.{});
    for (c.nl.items[first..]) |*n| n.* -= to - from;
    c.data.bytes.replaceRangeAssumeCapacity(from, to - from, &.{});
}

/// Chunk `c + 1` becomes the end of chunk `c`.
fn join(t: *Text, gpa: Allocator, c: usize) Allocator.Error!void {
    const into = &t.chunks.items[c];
    const next = &t.chunks.items[c + 1];
    try t.own(gpa, into);
    try into.data.bytes.ensureUnusedCapacity(gpa, next.bytes().len);
    try into.nl.ensureUnusedCapacity(gpa, next.nl.items.len);
    const base = into.bytes().len;
    into.data.bytes.appendSliceAssumeCapacity(next.bytes());
    for (next.nl.items) |n| into.nl.appendAssumeCapacity(base + n);
    next.deinit(gpa);
    _ = t.chunks.orderedRemove(c + 1);
    t.byte_end.items.len = t.chunks.items.len;
    t.line_end.items.len = t.chunks.items.len;
    t.reindex(c);
    if (t.chunks.items[c].bytes().len > max_chunk) t.recut(gpa, c) catch {};
}

const testing = std.testing;

fn expectLines(t: *const Text, expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, t.lineCount());
    for (expected, 0..) |line, i| try testing.expectEqualStrings(line, t.lineSlice(i));
}

test "line index" {
    var t = try Text.init(testing.allocator, "ab\ncd\n\nef");
    defer t.deinit(testing.allocator);
    try expectLines(&t, &.{ "ab", "cd", "", "ef" });
    try testing.expectEqual(0, t.lineOf(0));
    try testing.expectEqual(0, t.lineOf(2)); // the '\n'
    try testing.expectEqual(1, t.lineOf(3));
    try testing.expectEqual(2, t.lineOf(6));
    try testing.expectEqual(3, t.lineOf(9)); // end of text
}

test "empty text is one empty line" {
    var t = try Text.init(testing.allocator, "");
    defer t.deinit(testing.allocator);
    try expectLines(&t, &.{""});
}

test "insert and delete keep the index in sync" {
    const gpa = testing.allocator;
    var t = try Text.init(gpa, "hello\nworld");
    defer t.deinit(gpa);

    try t.insert(gpa, 5, ",\nthere");
    try expectLines(&t, &.{ "hello,", "there", "world" });

    try t.insert(gpa, 0, "\n");
    try expectLines(&t, &.{ "", "hello,", "there", "world" });

    t.delete(0, 1);
    try expectLines(&t, &.{ "hello,", "there", "world" });

    // Delete across two newlines: "o,\nthere\nw" -> ""
    t.delete(4, 4 + "o,\nthere\nw".len);
    try expectLines(&t, &.{"hellorld"});

    try t.insert(gpa, t.len(), "\n\n");
    try expectLines(&t, &.{ "hellorld", "", "" });
    t.delete(t.lineEnd(0), t.len());
    try expectLines(&t, &.{"hellorld"});
}

/// Checks every reading of `t` against `model`, the same text in one array.
fn expectSame(t: *const Text, model: []const u8) !void {
    try testing.expectEqual(model.len, t.len());
    try testing.expectEqual(std.mem.count(u8, model, "\n") + 1, t.lineCount());
    var line: usize = 0;
    var start: usize = 0;
    for (model, 0..) |b, i| {
        try testing.expectEqual(b, t.byteAt(i));
        try testing.expectEqual(line, t.lineOf(i));
        if (b == '\n') {
            try testing.expectEqual(start, t.lineStart(line));
            try testing.expectEqual(i, t.lineEnd(line));
            try testing.expectEqualStrings(model[start..i], t.lineSlice(line));
            line += 1;
            start = i + 1;
        }
    }
    try testing.expectEqual(line, t.lineOf(model.len));
    try testing.expectEqual(start, t.lineStart(line));
    try testing.expectEqual(model.len, t.lineEnd(line));
    try testing.expectEqualStrings(model[start..], t.lineSlice(line));
    try testing.expectEqualStrings(model, t.slice(0, t.len()));
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(testing.allocator);
    var it = t.pieces();
    while (it.next()) |piece| try joined.appendSlice(testing.allocator, piece);
    try testing.expectEqualStrings(model, joined.items);
    // Chunks are never empty (but for an empty text), and the totals add up.
    for (t.chunks.items) |c| try testing.expect(c.bytes().len > 0 or t.chunks.items.len == 1);
}

test "chunks: random edits read the same as one array" {
    const gpa = testing.allocator;
    const saved = .{ target_chunk, max_chunk };
    defer {
        target_chunk, max_chunk = saved;
    }

    // Chunk sizes from "every line its own chunk" up, and text with short
    // lines, long lines and none.
    for ([_][2]usize{ .{ 4, 8 }, .{ 16, 32 }, .{ 64, 128 } }) |sizes| {
        target_chunk, max_chunk = sizes;
        for ([_]u8{ 3, 12, 60, 0 }) |newline_every| {
            var prng: std.Random.DefaultPrng = .init(@as(u64, sizes[0]) * 131 + newline_every);
            const rand = prng.random();
            var model: std.ArrayList(u8) = .empty;
            defer model.deinit(gpa);
            var buf: [200]u8 = undefined;
            const fill = struct {
                fn f(r: std.Random, out: []u8, every: u8) void {
                    for (out) |*b| b.* = if (every != 0 and r.uintLessThan(u8, every) == 0) '\n' else r.intRangeAtMost(u8, 'a', 'z');
                }
            }.f;

            fill(rand, &buf, newline_every);
            try model.appendSlice(gpa, &buf);
            var t = try Text.init(gpa, model.items);
            defer t.deinit(gpa);
            try expectSame(&t, model.items);

            for (0..400) |step| {
                const grow = model.items.len < 40 or (model.items.len < 600 and rand.boolean());
                if (grow) {
                    const n = rand.uintAtMost(usize, if (step % 37 == 0) buf.len else 12);
                    fill(rand, buf[0..n], newline_every);
                    const pos = rand.uintAtMost(usize, model.items.len);
                    try model.insertSlice(gpa, pos, buf[0..n]);
                    try t.insert(gpa, pos, buf[0..n]);
                } else {
                    const start = rand.uintAtMost(usize, model.items.len);
                    const most = if (step % 29 == 0) model.items.len - start else @min(model.items.len - start, 20);
                    const end = start + rand.uintAtMost(usize, most);
                    model.replaceRangeAssumeCapacity(start, end - start, &.{});
                    t.delete(start, end);
                }
                try expectSame(&t, model.items);
                // Slices held together stay good until the next change.
                if (model.items.len >= 2) {
                    const mid = model.items.len / 2;
                    const left = t.slice(0, mid);
                    const right = t.slice(mid, model.items.len);
                    const all = t.slice(0, model.items.len);
                    try testing.expectEqualStrings(model.items[0..mid], left);
                    try testing.expectEqualStrings(model.items[mid..], right);
                    try testing.expectEqualStrings(model.items, all);
                }
            }
            t.delete(0, t.len());
            try expectSame(&t, "");
            try t.insert(gpa, 0, "back\nagain");
            try expectSame(&t, "back\nagain");
        }
    }
}

test "snapshot: reads the text as it was, whatever is done to the text meanwhile" {
    const gpa = testing.allocator;
    const saved = .{ target_chunk, max_chunk };
    defer {
        target_chunk, max_chunk = saved;
    }
    target_chunk, max_chunk = .{ 16, 32 };

    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    for (0..200) |i| try src.print(gpa, "row {d}\n", .{i});
    var t = try Text.init(gpa, src.items);
    defer t.deinit(gpa);
    var model: std.ArrayList(u8) = .empty;
    defer model.deinit(gpa);
    try model.appendSlice(gpa, src.items);

    const snap = try t.snapshot(gpa);
    try testing.expectError(error.Busy, t.snapshot(gpa));

    // Every kind of change, all over the text, with the snapshot unread.
    var prng: std.Random.DefaultPrng = .init(7);
    const rand = prng.random();
    for (0..300) |step| {
        if (step % 3 != 0 and model.items.len > 0) {
            const start = rand.uintAtMost(usize, model.items.len);
            const most: usize = if (step % 50 == 1) 400 else 30;
            const end = start + rand.uintAtMost(usize, @min(model.items.len - start, most));
            model.replaceRangeAssumeCapacity(start, end - start, &.{});
            t.delete(start, end);
        } else {
            const pos = rand.uintAtMost(usize, model.items.len);
            const new: []const u8 = if (step % 4 == 0) "put\nin\n" else "xy";
            try model.insertSlice(gpa, pos, new);
            try t.insert(gpa, pos, new);
        }
    }
    try expectSame(&t, model.items);

    var read: std.ArrayList(u8) = .empty;
    defer read.deinit(gpa);
    while (snap.next()) |piece| try read.appendSlice(gpa, piece);
    try testing.expectEqualStrings(src.items, read.items);

    snap.reading.store(false, .release);
    // Read to the end but not released: changes go on, in place now.
    try t.insert(gpa, 0, "more\n");
    try model.insertSlice(gpa, 0, "more\n");
    t.delete(3, 9);
    model.replaceRangeAssumeCapacity(3, 6, &.{});
    snap.release(gpa, &t);
    try expectSame(&t, model.items);

    // And another can be taken.
    const again = try t.snapshot(gpa);
    again.reading.store(false, .release);
    again.release(gpa, &t);
}

test "chunks: a large text is cut at line ends, and an edit changes one chunk" {
    const gpa = testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    for (0..40_000) |i| try src.print(gpa, "line {d} of the file\n", .{i});
    var t = try Text.init(gpa, src.items);
    defer t.deinit(gpa);
    try testing.expect(t.chunks.items.len > 8);
    for (t.chunks.items[0 .. t.chunks.items.len - 1]) |c| {
        try testing.expectEqual('\n', c.bytes()[c.bytes().len - 1]);
        try testing.expect(c.bytes().len <= max_chunk);
    }
    // A line is handed out where it lies: no copy of the whole is made.
    try testing.expectEqualStrings("line 39999 of the file", t.lineSlice(39_999));
    try testing.expectEqualStrings("line 20000 of the file", t.lineSlice(20_000));
    try testing.expect(!t.lazy.flat_valid);
    const before = t.chunks.items.len;
    try t.insert(gpa, t.lineStart(20_000), "new ");
    try testing.expectEqualStrings("new line 20000 of the file", t.lineSlice(20_000));
    try testing.expectEqual(before, t.chunks.items.len);
    try testing.expect(!t.lazy.flat_valid);
}
