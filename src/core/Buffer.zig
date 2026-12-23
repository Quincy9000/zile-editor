//! A text buffer: contents plus its file association.
//! Undo history, syntax tree and LSP document version will live here too.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Text = @import("Text.zig");
const History = @import("History.zig");
const Syntax = @import("../syntax/Syntax.zig");
const Project = @import("Project.zig");
const Folds = @import("Folds.zig");
const Places = @import("Places.zig");
const diff = @import("../git/diff.zig");
const indent = @import("indent.zig");
const hexdump = @import("hex.zig");

const Buffer = @This();

/// A label to draw before the text at byte offset `pos`; `text` is owned
/// (padding included).
pub const Hint = struct {
    pos: usize,
    text: []u8,
};

text: Text,
history: History,
/// Null for files without a known language.
syntax: ?Syntax = null,
/// The project the file belongs to (owned by the editor), if any.
project: ?*const Project = null,
/// A name for buffers without a file (owned), e.g. a proposed edit.
label: ?[]u8 = null,
/// Not to be changed by the user (Claude's conversation): commands that
/// edit are refused, yanking and moving work.
read_only: bool = false,
/// A side of a side-by-side comparison (`editor/compare.zig`): its diff is
/// against the other side, its changed lines are tinted (`old`: as removed,
/// `new`: as added), and where it is the shorter side it shows blank rows
/// instead of the other side's lines.
compare: enum { none, old, new } = .none,
/// Its lines are never wrapped, whatever the option says (a table: rows
/// that are cut into pieces can't be read down a column).
no_wrap: bool = false,
/// The file's modification time when last read or written (to notice
/// changes made by other programs).
disk_mtime: ?Io.Timestamp = null,
/// Bumped on every edit (for syncing with the language server).
edit_version: u64 = 0,
/// Closed folds.
folds: Folds = .{},
/// Where it was changed, typed in and selected last (`g;` `gi` `gv`).
places: Places = .{},
/// Inlay hints from the language server (type and parameter labels drawn
/// inside the code): sorted by position, kept in place through edits until
/// the server's next answer replaces them.
hints: std.ArrayList(Hint) = .empty,
/// The `edit_version` the hints were asked for (max: never), the lines they
/// cover, whether a request is out, and when the text last changed (hints
/// are asked for again once it has been still for a moment).
hint_version: u64 = std.math.maxInt(u64),
hint_range: [2]usize = .{ 1, 0 },
hint_pending: bool = false,
hint_seen: u64 = 0,
hint_changed: Io.Timestamp = .zero,
/// How the file is indented, worked out when it was read (null: nothing in
/// it is indented, so the editor's defaults apply).
indent_style: ?indent.Style = null,
/// Diff against the file's git HEAD version (null outside a repo or for
/// untracked files).
git: ?diff.State = null,
/// Owned. Relative to the cwd or absolute; null for a scratch buffer.
path: ?[]u8 = null,
modified: bool = false,
/// A binary file, shown as a hex dump (`core/hex.zig`): saving writes the
/// bytes the hex stands for.
hex: bool = false,
/// The file ended with a newline (vim's 'eol'); restored on save. New files get one.
final_newline: bool = true,
/// The file used CRLF line endings; stored as LF, restored on save.
crlf: bool = false,
/// View state while this buffer is not shown.
saved: struct { cursor: usize = 0, top: usize = 0, left: usize = 0 } = .{},
/// Just opened: the first time it is shown its cursor's line is centred
/// (the window's height is known only then).
center_on_show: bool = false,
/// Times written to disk; the editor keeps the undo history on disk in
/// step (`undo_kept` is the count it last did that for).
saves: u64 = 0,
/// A save of the text as it was a moment ago, being written by a thread
/// of its own (`saveInBackground`), until `finishSave` takes its result.
saving: ?*SaveJob = null,
/// The `edit_version` the last finished background save wrote.
saved_version: u64 = 0,
/// A save asked for by hand that went to the background: the
/// `edit_version` it was asked at, until a save of that text (or a later
/// one) has ended and been reported.
save_asked: ?u64 = null,
undo_kept: u64 = 0,
/// Code lens: a line of the server's notes (`3 references`) shown above a
/// line, sorted by line. Kept until the next answer replaces them.
lenses: std.ArrayList(Lens) = .empty,
/// The text version lenses were last asked for, and whether an answer is due.
lens_version: u64 = std.math.maxInt(u64),
lens_pending: bool = false,
/// Told when lines are added or removed, so marks kept by line number
/// outside the buffer (breakpoints) stay on their lines.
line_listener: ?LineListener = null,
/// The save count the last compile check (standalone Zig) was for.
checked: u64 = std.math.maxInt(u64),
/// Editor.use_counter when last shown, for most-recently-used ordering.
last_used: u64 = 0,

/// Binary files larger than this aren't opened as hex (the dump is four
/// times the size).
const max_hex_size = 16 * 1024 * 1024;

pub fn initEmpty(gpa: Allocator) Allocator.Error!Buffer {
    var text = try Text.init(gpa, "");
    errdefer text.deinit(gpa);
    return .{ .text = text, .history = try .init(gpa) };
}

/// Opens `path`. A missing file gives an empty buffer that will create it on save.
/// There is no limit on its size: the text is held whole in memory, and a
/// very large file is only slower to work in.
pub fn load(gpa: Allocator, io: Io, path: []const u8) !Buffer {
    const owned_path = try gpa.dupe(u8, path);
    errdefer gpa.free(owned_path);

    const raw = Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited) catch |err| switch (err) {
        error.FileNotFound => {
            var b = try initEmpty(gpa);
            b.path = owned_path;
            b.syntax = Syntax.forPath(path);
            return b;
        },
        else => return err,
    };
    defer gpa.free(raw);

    // A binary file: its hex dump to edit.
    if (hexdump.isBinary(raw)) {
        if (raw.len > max_hex_size) return error.TooBigForHexView;
        const d = try hexdump.dump(gpa, raw);
        defer gpa.free(d);
        var text = try Text.init(gpa, d);
        errdefer text.deinit(gpa);
        const mtime: ?Io.Timestamp = if (Io.Dir.cwd().statFile(io, path, .{})) |st| st.mtime else |_| null;
        return .{ .disk_mtime = mtime, .text = text, .history = try .init(gpa), .path = owned_path, .final_newline = false, .hex = true };
    }

    var content: []const u8 = raw;
    var crlf = false;
    var normalized: ?[]u8 = null;
    defer if (normalized) |n| gpa.free(n);
    if (std.mem.indexOfScalar(u8, raw, '\n')) |first_nl| {
        if (first_nl > 0 and raw[first_nl - 1] == '\r') {
            crlf = true;
            normalized = try stripCr(gpa, raw);
            content = normalized.?;
        }
    }

    const final_newline = content.len > 0 and content[content.len - 1] == '\n';
    if (final_newline) content = content[0 .. content.len - 1];

    var text = try Text.init(gpa, content);
    errdefer text.deinit(gpa);
    const mtime: ?Io.Timestamp = if (Io.Dir.cwd().statFile(io, path, .{})) |st| st.mtime else |_| null;
    return .{
        .disk_mtime = mtime,
        .indent_style = indent.detect(&text),
        .text = text,
        .history = try .init(gpa),
        .syntax = Syntax.forFile(path, content),
        .path = owned_path,
        // An empty file has no final newline, but saving it after adding text
        // should produce one, as vim's 'fixeol' does.
        .final_newline = final_newline or content.len == 0,
        .crlf = crlf,
    };
}

fn stripCr(gpa: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = try .initCapacity(gpa, raw.len);
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\r' and i + 1 < raw.len and raw[i + 1] == '\n') continue;
        out.appendAssumeCapacity(raw[i]);
    }
    return out.toOwnedSlice(gpa);
}

/// `stale`: the previous answer's title, kept while the new one is resolved
/// (so the row doesn't vanish and come back).
/// `gone`: its line was deleted (not shown; dropped at the next answer).
pub const Lens = struct { line: u32, text: []u8, stale: bool = false, gone: bool = false };

pub fn clearLenses(b: *Buffer, gpa: Allocator) void {
    for (b.lenses.items) |l| gpa.free(l.text);
    b.lenses.clearRetainingCapacity();
}

pub fn deinit(b: *Buffer, gpa: Allocator) void {
    // (Its thread reads the text's chunks: it ends first.)
    _ = b.finishSave(gpa);
    b.clearLenses(gpa);
    b.lenses.deinit(gpa);
    b.text.deinit(gpa);
    b.history.deinit(gpa);
    if (b.syntax) |*s| s.deinit(gpa);
    b.folds.deinit(gpa);
    for (b.hints.items) |h| gpa.free(h.text);
    b.hints.deinit(gpa);
    if (b.git) |*g| g.deinit(gpa);
    if (b.path) |p| gpa.free(p);
    if (b.label) |l| gpa.free(l);
    b.* = undefined;
}

/// `b` becomes `new` (a reload, a file in place of the scratch buffer),
/// at a later version than it had: whatever was worked out for its old
/// text (hover positions, hints, lenses) is seen to be stale, even when
/// neither was ever edited (both at version 0).
pub fn replaceWith(b: *Buffer, gpa: Allocator, new: Buffer) void {
    const version = b.edit_version;
    b.deinit(gpa);
    b.* = new;
    b.edit_version = version + 1;
}

/// Inserts text, keeping the syntax tree in step. (Undo recording is the
/// editor's job; History replays through these too.)
pub fn insert(b: *Buffer, gpa: Allocator, pos: usize, bytes: []const u8) Allocator.Error!void {
    if (b.syntax) |*s| s.noteInsert(&b.text, pos, bytes);
    b.folds.noteInsert(pos, bytes.len);
    b.places.noteInsert(&b.text, pos, bytes);
    // A hint belongs to the text after it: typing in front of it moves it on.
    for (b.hints.items) |*h| if (h.pos >= pos) {
        h.pos += bytes.len;
    };
    b.shiftLensesForInsert(pos, bytes);
    try b.text.insert(gpa, pos, bytes);
    b.edit_version += 1;
}

pub fn delete(b: *Buffer, start: usize, end: usize) void {
    if (b.syntax) |*s| s.noteDelete(&b.text, start, end);
    b.folds.noteDelete(start, end);
    b.places.noteDelete(&b.text, start, end);
    for (b.hints.items) |*h| {
        if (h.pos >= end) h.pos -= end - start else if (h.pos > start) h.pos = start;
    }
    b.shiftLensesForDelete(start, end);
    b.text.delete(start, end);
    b.edit_version += 1;
}

/// A change in which line is which.
pub const LineEdit = union(enum) {
    /// `added` lines after `line` (before it, with `at_start`: a newline at
    /// the very start of a line moves that line down).
    insert: struct { line: u32, at_start: bool, added: u32 },
    /// Lines `first + 1 ..= last` are gone, joined into `first`.
    delete: struct { first: u32, last: u32 },

    /// Where a mark on `line` is after the edit (on `first`, if its line
    /// was deleted).
    pub fn apply(e: LineEdit, line: u32) u32 {
        return switch (e) {
            .insert => |i| if (line > i.line or (line == i.line and i.at_start)) line + i.added else line,
            .delete => |d| if (line > d.last) line - (d.last - d.first) else if (line > d.first) d.first else line,
        };
    }
};

pub const LineListener = struct {
    ctx: *anyopaque,
    /// Called before the text changes.
    changed: *const fn (ctx: *anyopaque, b: *const Buffer, edit: LineEdit) void,
};

/// Lenses (and the listener's marks) stay on their lines as lines are added
/// above them.
fn shiftLensesForInsert(b: *Buffer, pos: usize, bytes: []const u8) void {
    if (b.lenses.items.len == 0 and b.line_listener == null) return;
    const added: u32 = @intCast(std.mem.count(u8, bytes, "\n"));
    if (added == 0) return;
    const line = b.text.lineOf(pos);
    const edit: LineEdit = .{ .insert = .{ .line = @intCast(line), .at_start = pos == b.text.lineStart(line), .added = added } };
    for (b.lenses.items) |*l| l.line = edit.apply(l.line);
    if (b.line_listener) |l| l.changed(l.ctx, b, edit);
}

/// And as lines are deleted; a lens on a deleted line goes with it.
fn shiftLensesForDelete(b: *Buffer, start: usize, end: usize) void {
    if (b.lenses.items.len == 0 and b.line_listener == null) return;
    const first = b.text.lineOf(start);
    const last = b.text.lineOf(end);
    if (last == first) return;
    const edit: LineEdit = .{ .delete = .{ .first = @intCast(first), .last = @intCast(last) } };
    for (b.lenses.items) |*l| {
        if (l.line > first and l.line <= last) l.gone = true;
        l.line = edit.apply(l.line);
    }
    if (b.line_listener) |l| l.changed(l.ctx, b, edit);
}

pub fn displayName(b: *const Buffer) []const u8 {
    return b.path orelse b.label orelse "[scratch]";
}

pub const SaveError = error{ NoPath, InvalidHex } || Allocator.Error || Io.Dir.CreateFileAtomicError ||
    Io.File.Writer.Error || Io.File.Atomic.ReplaceError;

/// Writes `pieces` (anything with `next() ?[]const u8`) to `path`
/// atomically (temp file + rename), keeping the file's permissions; line
/// ends as CRLF if `crlf`, and a last one added if `final_newline`. Returns
/// the number of bytes written. Any thread.
fn writeOut(gpa: Allocator, io: Io, path: []const u8, pieces: anytype, crlf: bool, final_newline: bool) SaveError!usize {
    const dir = Io.Dir.cwd();
    const permissions: Io.File.Permissions = if (dir.statFile(io, path, .{})) |st|
        st.permissions
    else |_|
        .default_file;

    var af = try dir.createFileAtomic(io, path, .{
        .permissions = permissions,
        .make_path = true,
        .replace = true,
    });
    defer af.deinit(io);

    // Piece by piece as the text holds it: no second copy of a large file
    // is made to write it.
    var written: usize = 0;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    while (pieces.next()) |piece| {
        var bytes = piece;
        if (crlf) {
            out.clearRetainingCapacity();
            try out.ensureTotalCapacity(gpa, piece.len * 2);
            for (piece) |c| {
                if (c == '\n') out.appendAssumeCapacity('\r');
                out.appendAssumeCapacity(c);
            }
            bytes = out.items;
        }
        try af.file.writeStreamingAll(io, bytes);
        written += bytes.len;
    }
    if (final_newline) {
        const end: []const u8 = if (crlf) "\r\n" else "\n";
        try af.file.writeStreamingAll(io, end);
        written += end.len;
    }
    try af.replace(io);
    return written;
}

/// One piece: bytes already in one place.
const Whole = struct {
    bytes: ?[]const u8,

    fn next(w: *Whole) ?[]const u8 {
        defer w.bytes = null;
        return w.bytes;
    }
};

/// Writes the buffer atomically (temp file + rename), keeping the file's
/// permissions. Returns the number of bytes written.
pub fn save(b: *Buffer, gpa: Allocator, io: Io) SaveError!usize {
    const path = b.path orelse return error.NoPath;
    // A background save still writing wrote an older text: it ends first,
    // so this one is the file's last word.
    _ = b.finishSave(gpa);
    defer b.saves += 1;

    var written: usize = 0;
    if (b.hex) {
        // The bytes the hex stands for.
        const bytes = try hexdump.parse(gpa, b.text.slice(0, b.text.len()));
        defer gpa.free(bytes);
        var whole: Whole = .{ .bytes = bytes };
        written = try writeOut(gpa, io, path, &whole, false, false);
    } else {
        var pieces = b.text.pieces();
        written = try writeOut(gpa, io, path, &pieces, b.crlf, b.final_newline and b.text.len() > 0);
    }

    b.modified = false;
    b.history.markSaved();
    b.disk_mtime = if (Io.Dir.cwd().statFile(io, path, .{})) |st| st.mtime else |_| null;
    return written;
}

/// A save on a thread of its own: the text as it was when it began
/// (`Text.Snapshot`), written while the buffer goes on being edited.
pub const SaveJob = struct {
    gpa: Allocator,
    io: Io,
    path: []u8,
    snapshot: *Text.Snapshot,
    crlf: bool,
    final_newline: bool,
    /// What the snapshot is of: the undo step and the edit count then.
    node: u32,
    version: u64,
    wake: *const fn () void,
    thread: std.Thread = undefined,
    /// Set by the thread: `result` is in.
    done: std.atomic.Value(bool) = .init(false),
    result: SaveError!usize = 0,

    fn run(job: *SaveJob) void {
        job.result = writeOut(job.gpa, job.io, job.path, job.snapshot, job.crlf, job.final_newline);
        job.snapshot.reading.store(false, .release);
        job.done.store(true, .release);
        job.wake();
    }
};

pub const BackgroundSaveError = error{ NoPath, HexBuffer } || Allocator.Error || std.Thread.SpawnError;

/// Starts writing the buffer as it is now on a thread of its own and
/// returns at once: for a file large enough that writing it is felt. The
/// buffer can be edited meanwhile (it stays `modified` until `finishSave`
/// has the result; `wake` is called, on that thread, when there is one).
/// Nothing new is started while one is still being written.
pub fn saveInBackground(b: *Buffer, gpa: Allocator, io: Io, wake: *const fn () void) BackgroundSaveError!void {
    if (b.saving != null) return;
    const path = b.path orelse return error.NoPath;
    if (b.hex) return error.HexBuffer;

    const job = try gpa.create(SaveJob);
    errdefer gpa.destroy(job);
    const owned_path = try gpa.dupe(u8, path);
    errdefer gpa.free(owned_path);
    const snapshot = b.text.snapshot(gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Busy => unreachable, // only a save takes one, and none is running
    };
    errdefer {
        snapshot.reading.store(false, .release);
        snapshot.release(gpa, &b.text);
    }
    job.* = .{
        .gpa = gpa,
        .io = io,
        .path = owned_path,
        .snapshot = snapshot,
        .crlf = b.crlf,
        .final_newline = b.final_newline and b.text.len() > 0,
        .node = b.history.current,
        .version = b.edit_version,
        .wake = wake,
    };
    job.thread = try std.Thread.spawn(.{}, SaveJob.run, .{job});
    b.saving = job;
}

/// Whether a background save has its result ready for `finishSave`.
pub fn saveDone(b: *const Buffer) bool {
    const job = b.saving orelse return false;
    return job.done.load(.acquire);
}

/// Takes the result of the background save, waiting for it if it is still
/// writing: the bytes written, or why not; null if none was running. What
/// was written is the text of when it began, so the buffer is unmodified
/// only if nothing was changed since.
pub fn finishSave(b: *Buffer, gpa: Allocator) ?(SaveError!usize) {
    const job = b.saving orelse return null;
    b.saving = null;
    job.thread.join();
    job.snapshot.release(gpa, &b.text);
    defer {
        gpa.free(job.path);
        gpa.destroy(job);
    }
    const written = job.result catch |err| return err;
    b.saves += 1;
    b.saved_version = job.version;
    b.history.saved = job.node;
    if (b.edit_version == job.version) b.modified = false;
    b.disk_mtime = if (Io.Dir.cwd().statFile(job.io, job.path, .{})) |st| st.mtime else |_| null;
    return written;
}

const testing = std.testing;

test "load strips final newline and CRLF, save restores them" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\r\ntwo\r\n" });
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const path = try std.fmt.allocPrint(gpa, "{s}/a.txt", .{path_buf[0..dir_len]});
    defer gpa.free(path);

    var b = try load(gpa, io, path);
    defer b.deinit(gpa);
    try testing.expect(b.crlf);
    try testing.expect(b.final_newline);
    try testing.expectEqual(2, b.text.lineCount());
    try testing.expectEqualStrings("two", b.text.lineSlice(1));

    try b.text.insert(gpa, b.text.len(), "\nthree");
    _ = try b.save(gpa, io);

    const saved = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(1024));
    defer gpa.free(saved);
    try testing.expectEqualStrings("one\r\ntwo\r\nthree\r\n", saved);
}

test "background save: writes the text as it was, and edits go on meanwhile" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const saved_sizes = .{ Text.target_chunk, Text.max_chunk };
    defer {
        Text.target_chunk, Text.max_chunk = saved_sizes;
    }
    Text.target_chunk, Text.max_chunk = .{ 64, 128 };

    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    for (0..2000) |i| try src.print(gpa, "row {d}\n", .{i});
    try tmp.dir.writeFile(io, .{ .sub_path = "big.txt", .data = src.items });
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const path = try std.fmt.allocPrint(gpa, "{s}/big.txt", .{path_buf[0..dir_len]});
    defer gpa.free(path);

    var b = try load(gpa, io, path);
    defer b.deinit(gpa);
    const nothing = struct {
        fn wake() void {}
    }.wake;

    // Nothing running: nothing to finish.
    try testing.expectEqual(null, b.finishSave(gpa));

    try b.insert(gpa, 0, "first\n");
    b.modified = true;
    try b.saveInBackground(gpa, io, nothing);
    // Edited while it is written (or after: the file is the same either way).
    try b.insert(gpa, 0, "second\n");
    b.delete(b.text.len() - 9, b.text.len());
    try b.saveInBackground(gpa, io, nothing); // one at a time: not a second
    const written = try b.finishSave(gpa).?;
    try testing.expectEqual("first\n".len + src.items.len, written);
    {
        const on_disk = try tmp.dir.readFileAlloc(io, "big.txt", gpa, .limited(1 << 20));
        defer gpa.free(on_disk);
        try testing.expect(std.mem.startsWith(u8, on_disk, "first\nrow 0\n"));
        try testing.expect(std.mem.endsWith(u8, on_disk, "row 1999\n"));
        try testing.expectEqual(written, on_disk.len);
    }
    // Changed since: still to be saved.
    try testing.expect(b.modified);
    try testing.expect(b.saved_version != b.edit_version);

    // Nothing changed since this one began: clean when it ends.
    try b.saveInBackground(gpa, io, nothing);
    _ = try b.finishSave(gpa).?;
    try testing.expectEqual(b.edit_version, b.saved_version);
    {
        const on_disk = try tmp.dir.readFileAlloc(io, "big.txt", gpa, .limited(1 << 20));
        defer gpa.free(on_disk);
        try testing.expect(std.mem.startsWith(u8, on_disk, "second\nfirst\nrow 0\n"));
        try testing.expect(std.mem.endsWith(u8, on_disk, "row 1998\n"));
    }

    // A plain save waits for one still writing, and has the last word.
    try b.insert(gpa, 0, "third\n");
    try b.saveInBackground(gpa, io, nothing);
    try b.insert(gpa, 0, "fourth\n");
    _ = try b.save(gpa, io);
    try testing.expectEqual(null, b.saving);
    const on_disk = try tmp.dir.readFileAlloc(io, "big.txt", gpa, .limited(1 << 20));
    defer gpa.free(on_disk);
    try testing.expect(std.mem.startsWith(u8, on_disk, "fourth\nthird\nsecond\n"));
}

test "missing file opens empty" {
    const gpa = testing.allocator;
    var b = try load(gpa, testing.io, "/nonexistent-dir-for-edit-test/new.txt");
    defer b.deinit(gpa);
    try testing.expectEqual(1, b.text.lineCount());
    try testing.expectEqual(0, b.text.len());
}
