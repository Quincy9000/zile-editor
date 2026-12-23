//! `!`: lines through a shell command (`!ip` then `sort -u`, `!!` for the
//! line): they are its input, and what it writes takes their place. It
//! runs beside the editor; when it fails, or the text changed meanwhile,
//! the text stays as it is.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Editor = @import("../Editor.zig");
const Buffer = @import("../core/Buffer.zig");
const Text = @import("../core/Text.zig");
const operators = @import("../editing/operators.zig");
const motions = @import("../core/motions.zig");
const git_ops = @import("git_ops.zig");
const notifications = @import("notifications.zig");
const project_ops = @import("project_ops.zig");
const prompts = @import("prompts.zig");
const state_files = @import("state_files.zig");
const code_motion = @import("code_motion.zig");

pub const State = struct {
    /// The lines asked about (0-based, both included), and their buffer as
    /// it was then.
    buffer: ?*Buffer = null,
    lines: [2]usize = .{ 0, 0 },
    version: u64 = 0,
    job: ?*Job = null,

    pub fn deinit(s: *State) void {
        if (s.job) |j| j.destroy();
        s.* = .{};
    }
};

const Job = struct {
    gpa: Allocator,
    io: Io,
    wake: *const fn () void,
    /// Owned.
    command: []u8,
    root: []u8,
    input: []u8,
    thread: std.Thread = undefined,
    stop: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    /// Valid once `done` (owned).
    out: []u8 = &.{},
    failed: bool = false,
    /// Why, in a line.
    why: []u8 = &.{},

    fn run(j: *Job) void {
        defer {
            j.done.store(true, .release);
            j.wake();
        }
        j.filter() catch |err| {
            j.failed = true;
            if (j.why.len == 0) j.why = j.gpa.dupe(u8, @errorName(err)) catch &.{};
        };
    }

    fn filter(j: *Job) !void {
        // The input in a file of its own (in memory): a command that writes
        // before it has read everything can't then wait on us forever.
        const fd = std.c.memfd_create("zile-filter", 0);
        if (fd < 0) return error.NoMemory;
        const in: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        defer in.close(j.io);
        try in.writePositionalAll(j.io, j.input, 0);
        var child = try std.process.spawn(j.io, .{
            .argv = &.{ "/bin/sh", "-c", j.command },
            .cwd = .{ .path = j.root },
            .stdin = .{ .file = in },
            .stdout = .pipe,
            .stderr = .pipe,
        });
        defer child.kill(j.io);
        var buffer: Io.File.MultiReader.Buffer(2) = undefined;
        var reader: Io.File.MultiReader = undefined;
        reader.init(j.gpa, j.io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer reader.deinit();
        while (true) {
            // (Looks up now and then to see whether to go on.)
            reader.fill(64, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch |err| switch (err) {
                error.EndOfStream => break,
                error.Timeout => if (j.stop.load(.acquire)) return error.Stopped,
                else => |e| return e,
            };
            if (j.stop.load(.acquire)) return error.Stopped;
        }
        try reader.checkAnyError();
        const term = try child.wait(j.io);
        const said = try reader.toOwnedSlice(1);
        defer j.gpa.free(said);
        if (!term.success()) {
            const line = std.mem.trim(u8, said, " \t\r\n");
            j.why = if (line.len > 0)
                try j.gpa.dupe(u8, std.mem.sliceTo(line, '\n'))
            else switch (term) {
                .exited => |code| try std.fmt.allocPrint(j.gpa, "exit {d}", .{code}),
                else => try j.gpa.dupe(u8, "it was ended"),
            };
            return error.Failed;
        }
        j.out = try reader.toOwnedSlice(0);
    }

    fn destroy(j: *Job) void {
        j.stop.store(true, .release);
        j.thread.join();
        for ([_][]u8{ j.command, j.root, j.input, j.out, j.why }) |x| j.gpa.free(x);
        j.gpa.destroy(j);
    }
};

/// The operator has its lines: the command is asked for in a box. A
/// selection stays while it is open, and is there again if it is given up.
pub fn ask(ed: *Editor, r: operators.Range) void {
    if (ed.cmd.window != null or ed.multi.replaying) return;
    const t = ed.text();
    const s = &ed.filter;
    if (s.job) |j| {
        j.destroy();
        s.job = null;
        ed.setMessage(.info, "stopped the last command", .{});
    }
    s.buffer = ed.buffer;
    s.lines = .{ t.lineOf(r.start), operators.lastLine(t, r) };
    s.version = ed.buffer.edit_version;
    const held: @TypeOf(ed.held_visual) = if (ed.mode == .visual) .{ .window = ed.window, .line = ed.visual.line } else null;
    prompts.startSearch(ed, true, .filter);
    if (held) |h| ed.held_visual = h;
}

/// The command typed: it runs.
pub fn finish(ed: *Editor) !void {
    const command = try git_ops.takePromptText(ed) orelse return;
    defer ed.gpa.free(command);
    if (ed.mode == .visual) code_motion.exitVisual(ed);
    const s = &ed.filter;
    if (std.mem.trim(u8, command, " \t").len == 0) return;
    if (s.buffer != ed.buffer or s.version != ed.buffer.edit_version) return ed.setMessage(.err, "the text changed: nothing was run", .{});
    const t = ed.text();
    const gpa = ed.gpa;
    const j = try gpa.create(Job);
    j.* = .{ .gpa = gpa, .io = ed.io, .wake = ed.wake_fn, .command = &.{}, .root = &.{}, .input = &.{} };
    errdefer {
        for ([_][]u8{ j.command, j.root, j.input }) |x| gpa.free(x);
        gpa.destroy(j);
    }
    j.command = try gpa.dupe(u8, command);
    j.root = try gpa.dupe(u8, project_ops.projectRoot(ed));
    j.input = try std.mem.concat(gpa, u8, &.{ t.slice(t.lineStart(s.lines[0]), t.lineEnd(s.lines[1])), "\n" });
    j.thread = try std.Thread.spawn(.{}, Job.run, .{j});
    s.job = j;
    ed.setMessage(.info, "running {s}...", .{command});
}

/// Each tick: what the command wrote, in the lines' place (one undo step).
pub fn poll(ed: *Editor) void {
    const s = &ed.filter;
    const j = s.job orelse return;
    if (!j.done.load(.acquire)) return;
    const alive = s.buffer != null and state_files.bufferAlive(ed, s.buffer.?);
    const as_it_was = alive and s.buffer.?.edit_version == s.version;
    // Busy with something else, the text untouched: when you are done.
    if (!j.failed and as_it_was and (s.buffer != ed.buffer or ed.mode != .normal or !ed.isIdle())) return;
    s.job = null;
    defer j.destroy();
    if (j.failed) return notifications.notify(ed, .err, "{s}: {s} (the text is as it was)", .{ j.command, j.why });
    if (!as_it_was) return notifications.notify(ed, .err, "{s}: not put in, the text changed meanwhile", .{j.command});
    replace(ed, j) catch |err| ed.failed("put in what the command wrote", err);
}

fn replace(ed: *Editor, j: *Job) !void {
    const first, const last = ed.filter.lines;
    // (Lines as the buffer keeps them: LF alone, and the last one unended.)
    var out = std.mem.replaceOwned(u8, ed.gpa, j.out, "\r\n", "\n") catch return error.OutOfMemory;
    defer ed.gpa.free(out);
    const body = if (std.mem.endsWith(u8, out, "\n")) out[0 .. out.len - 1] else out;
    if (!std.unicode.utf8ValidateSlice(body)) return ed.setMessage(.err, "{s} wrote something that isn't text", .{j.command});
    const t = ed.text();
    const start = t.lineStart(first);
    var end = t.lineEnd(last);
    if (std.mem.eql(u8, body, t.slice(start, end))) return ed.setMessage(.info, "{s}: no change", .{j.command});
    // Nothing written: the lines go, with their line break.
    if (j.out.len == 0 and end < t.len()) end += 1;
    try ed.deleteRange(start, end);
    try ed.insertAt(start, body);
    ed.setCursor(motions.firstNonBlank(t, @min(first, t.lineCount() - 1)));
    try ed.buffer.history.commit(ed.gpa);
    ed.buffer.modified = ed.buffer.history.isModified();
    ed.scrollToCursor();
    const n = if (j.out.len == 0) 0 else std.mem.count(u8, body, "\n") + 1;
    ed.setMessage(.info, "{d} line(s) from {s}", .{ n, j.command });
}
