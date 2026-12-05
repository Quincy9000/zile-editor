//! Debugging with gdb, through its Debug Adapter Protocol mode (`gdb -i dap`).
//!
//! The program runs on the run popup's terminal (gdb's `inferior-tty`), so
//! its output, colours and input work as in a plain run, while gdb's own
//! stdin/stdout carry the protocol. When the program stops (a breakpoint, a
//! step, a crash) the stack is fetched, then each frame's arguments and
//! locals, and what is inside them (structs, slices, what pointers point
//! at) a few levels down, for the frames you look at.
//!
//! gdb doesn't know Zig: `gdb_setup.py` (sent to it at the start) teaches it
//! slices, optionals, error unions and tagged unions.
//!
//! What to build first and which program to start under gdb, from a runner
//! command, is worked out in `plan.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Client = @import("../lsp/Client.zig");

const Debugger = @This();

gpa: Allocator,
io: Io,
client: *Client,
seq: i64 = 1,
state: State = .starting,
/// Why it stopped ("breakpoint", "step", "signal SIGSEGV"). Owned.
reason: []u8 = &.{},
thread: i64 = 1,
/// The stack while stopped, innermost first.
frames: std.ArrayList(Frame) = .empty,
/// Requests waiting for their answer, by sequence number.
waiting: std.AutoHashMapUnmanaged(i64, Waiting) = .empty,
/// Bumped on every stop and resume: answers about an older stop are dropped.
gen: u32 = 0,
exit_code: ?i64 = null,
/// The program's process id, once it has started.
pid: ?i64 = null,
/// gdb's word on something that failed (owned), for the editor to show.
note: ?[]u8 = null,
/// The last `Var.id` given out.
var_id: u32 = 0,

pub const State = enum { starting, running, stopped, exited };

const max_frames = 64;
/// Frames whose variables are fetched on a stop (the ones you'd look at).
pub const max_var_frames = 16;
const max_value = 240;
/// A value with its insides listed under it is cut to this.
const max_parent_value = 60;
/// How far into a value its insides are listed.
const max_depth = 3;
/// Of one value's insides (a slice's items, a struct's fields).
const max_children = 32;
/// Of one frame.
const max_vars = 400;

/// `python exec(...)` of `gdb_setup.py`, as one gdb command (so no file has
/// to be written for gdb to `source`).
const printers_command = blk: {
    const script = @embedFile("gdb_setup.py");
    @setEvalBranchQuota(script.len * 20);
    break :blk "python exec(bytes.fromhex('" ++ std.fmt.bytesToHex(script[0..script.len].*, .lower) ++ "').decode())";
};

/// An argument or a local, or something inside one.
pub const Var = struct {
    name: []u8,
    value: []u8,
    /// 0: of the frame itself.
    depth: u8,
    id: u32,
    /// gdb's handle for what is inside it; 0: nothing.
    ref: i64,
    /// Its insides were asked for.
    asked: bool = false,
};

pub const Frame = struct {
    name: []u8,
    /// The source file (absolute), if gdb knows it.
    path: ?[]u8,
    /// 0-based.
    line: u32,
    id: i64,
    /// The arguments, then the locals, each followed by what is inside it.
    vars: std.ArrayList(Var) = .empty,
    /// Answers still to come for `vars`.
    vars_left: u32 = 0,
    /// What is inside its variables is fetched too (`expand`).
    expanded: bool = false,

    fn deinit(f: *Frame, gpa: Allocator) void {
        gpa.free(f.name);
        if (f.path) |p| gpa.free(p);
        for (f.vars.items) |v| {
            gpa.free(v.name);
            gpa.free(v.value);
        }
        f.vars.deinit(gpa);
    }

    /// `name = value` lines, what is inside a value indented under it.
    pub fn writeVars(f: *const Frame, gpa: Allocator, out: *std.ArrayList(u8)) !void {
        for (f.vars.items, 0..) |v, i| {
            try out.appendNTimes(gpa, ' ', @as(usize, v.depth) * 2);
            try out.appendSlice(gpa, v.name);
            const parent = i + 1 < f.vars.items.len and f.vars.items[i + 1].depth > v.depth;
            // A struct's own value is its fields again, on one line.
            if (v.value.len > 0 and !(parent and v.value[0] == '{')) {
                try out.appendSlice(gpa, " = ");
                const end = if (parent) cut(v.value, max_parent_value) else v.value.len;
                try out.appendSlice(gpa, v.value[0..end]);
                if (end < v.value.len) try out.appendSlice(gpa, "…");
            }
            try out.append(gpa, '\n');
        }
    }
};

/// At most `max` bytes of `value`, not through the middle of a character.
fn cut(value: []const u8, max: usize) usize {
    var end = @min(value.len, max);
    while (end < value.len and end > 0 and value[end] & 0xC0 == 0x80) end -= 1;
    return end;
}

const Waiting = union(enum) {
    stack: u32,
    scopes: struct { gen: u32, frame: u32 },
    /// `parent`: the variable these are inside (its id); null: the frame's.
    variables: struct { gen: u32, frame: u32, parent: ?u32 = null },
    launch,
    other,
    /// Nothing is said when it fails.
    quiet,
};

/// What changed in a `poll`, for the editor to show.
pub const Update = struct {
    /// Stopped, and the stack is in `frames`.
    stopped: bool = false,
    /// More of the frames' variables arrived.
    vars: bool = false,
    /// The program (or gdb) is gone.
    ended: bool = false,
    /// `note` is new.
    note: bool = false,
};

pub const Options = struct {
    program: []const u8,
    args: []const []const u8,
    cwd: []const u8,
    /// The terminal the program gets (its stdin, stdout and stderr).
    tty: ?[]const u8 = null,
    breakpoints: []const Breakpoints = &.{},
    /// gdb's stderr goes here.
    log: ?[]const u8 = null,
    wake: *const fn () void,
};

/// A file's breakpoints, 0-based lines.
pub const Breakpoints = struct { path: []const u8, lines: []const u32 };

pub const Step = enum {
    next,
    step_in,
    step_out,
    cont,

    fn command(s: Step) []const u8 {
        return switch (s) {
            .next => "next",
            .step_in => "stepIn",
            .step_out => "stepOut",
            .cont => "continue",
        };
    }
};

/// Starts gdb and the program in it; it runs once the breakpoints are set.
pub fn start(gpa: Allocator, io: Io, opts: Options) !*Debugger {
    // In a session of its own: gdb on zile's terminal (terminal mode) takes
    // it over for job control, and the program never starts.
    const client = try Client.start(gpa, io, &.{ "setsid", "gdb", "-q", "-nx", "-i", "dap" }, opts.wake, opts.log, null);
    errdefer stopGdb(client);
    const d = try gpa.create(Debugger);
    errdefer gpa.destroy(d);
    d.* = .{ .gpa = gpa, .io = io, .client = client };
    errdefer d.waiting.deinit(gpa);
    try d.send("initialize", .{
        .clientID = "zile",
        .adapterID = "gdb",
        .linesStartAt1 = true,
        .columnsStartAt1 = true,
        .pathFormat = "path",
    }, .other);
    try d.send("evaluate", .{ .expression = printers_command, .context = "repl" }, .quiet);
    if (opts.tty) |tty| {
        const cmd = try std.fmt.allocPrint(gpa, "set inferior-tty {s}", .{tty});
        defer gpa.free(cmd);
        try d.send("evaluate", .{ .expression = cmd, .context = "repl" }, .other);
    }
    try d.send("launch", .{ .program = opts.program, .args = opts.args, .cwd = opts.cwd }, .launch);
    for (opts.breakpoints) |b| try d.setBreakpoints(b.path, b.lines);
    // `.{}` would be written as `[]`; DAP wants an object.
    try d.send("configurationDone", struct {}{}, .other);
    return d;
}

/// Ends the session: the program is killed, then gdb.
pub fn deinit(d: *Debugger) void {
    if (d.state != .exited) d.send("disconnect", .{ .terminateDebuggee = true }, .other) catch {};
    // gdb going away may leave the program running, detached: make sure.
    if (d.state != .exited) if (d.pid) |pid| if (std.math.cast(c_int, pid)) |p| {
        _ = killProcess(p, 9);
    };
    stopGdb(d.client);
    d.clearFrames();
    d.frames.deinit(d.gpa);
    d.waiting.deinit(d.gpa);
    d.gpa.free(d.reason);
    if (d.note) |n| d.gpa.free(n);
    d.gpa.destroy(d);
}

/// gdb ignores SIGTERM, which is what the client's cleanup sends before
/// waiting for it: that wait would never end (the editor would hang).
fn stopGdb(client: *Client) void {
    if (client.child.id) |pid| _ = killProcess(pid, 9);
    client.deinit();
}

const killProcess = @extern(*const fn (c_int, c_int) callconv(.c) c_int, .{ .name = "kill" });

/// Replaces the breakpoints in `path`.
pub fn setBreakpoints(d: *Debugger, path: []const u8, lines: []const u32) !void {
    const Line = struct { line: u32 };
    const list = try d.gpa.alloc(Line, lines.len);
    defer d.gpa.free(list);
    for (lines, list) |l, *out| out.* = .{ .line = l + 1 };
    try d.send("setBreakpoints", .{ .source = .{ .path = path }, .breakpoints = list }, .other);
}

/// `n` / `s` / `f` / `c`: on from a stop.
pub fn step(d: *Debugger, how: Step) !void {
    if (d.state != .stopped) return;
    try d.send(how.command(), .{ .threadId = d.thread }, .other);
    d.resumed();
}

/// Stops the running program where it is.
pub fn pause(d: *Debugger) !void {
    if (d.state != .running) return;
    try d.send("pause", .{ .threadId = d.thread }, .other);
}

fn resumed(d: *Debugger) void {
    d.state = .running;
    d.gen += 1;
    d.clearFrames();
}

fn clearFrames(d: *Debugger) void {
    for (d.frames.items) |*f| f.deinit(d.gpa);
    d.frames.clearRetainingCapacity();
}

fn send(d: *Debugger, command: []const u8, arguments: anytype, why: Waiting) !void {
    const seq = d.seq;
    d.seq += 1;
    try d.waiting.put(d.gpa, seq, why);
    errdefer _ = d.waiting.remove(seq);
    try d.client.send(.{ .seq = seq, .type = "request", .command = command, .arguments = arguments });
}

/// Handles what gdb sent since the last call.
pub fn poll(d: *Debugger) Update {
    var msgs: std.ArrayList([]u8) = .empty;
    defer msgs.deinit(d.gpa);
    const alive = d.client.takeMessages(&msgs);
    var up: Update = .{};
    for (msgs.items) |body| {
        defer d.gpa.free(body);
        var parsed = std.json.parseFromSlice(std.json.Value, d.gpa, body, .{}) catch continue;
        defer parsed.deinit();
        d.handle(parsed.value, &up) catch {};
    }
    if (!alive and d.state != .exited) {
        d.state = .exited;
        up.ended = true;
    }
    return up;
}

fn handle(d: *Debugger, msg: std.json.Value, up: *Update) !void {
    const kind = str(field(msg, "type")) orelse return;
    if (std.mem.eql(u8, kind, "response")) return d.onResponse(msg, up);
    if (!std.mem.eql(u8, kind, "event")) return;
    const event = str(field(msg, "event")) orelse return;
    const body = field(msg, "body");
    if (std.mem.eql(u8, event, "stopped")) {
        d.clearFrames();
        d.gen += 1;
        d.state = .stopped;
        const reason = str(field(body, "reason")) orelse "stopped";
        const desc = str(field(body, "description")) orelse str(field(body, "text"));
        d.gpa.free(d.reason);
        d.reason = &.{};
        d.reason = if (desc) |x| (if (!std.mem.eql(u8, x, reason)) try std.fmt.allocPrint(d.gpa, "{s}: {s}", .{ reason, x }) else try d.gpa.dupe(u8, reason)) else try d.gpa.dupe(u8, reason);
        if (int(field(body, "threadId"))) |t| d.thread = t;
        try d.send("stackTrace", .{ .threadId = d.thread, .startFrame = 0, .levels = max_frames }, .{ .stack = d.gen });
    } else if (std.mem.eql(u8, event, "continued")) {
        if (d.state == .stopped) d.resumed();
    } else if (std.mem.eql(u8, event, "process")) {
        d.pid = int(field(body, "systemProcessId"));
    } else if (std.mem.eql(u8, event, "exited")) {
        d.exit_code = int(field(body, "exitCode"));
        // Its process id may be another's from here on.
        d.pid = null;
    } else if (std.mem.eql(u8, event, "terminated")) {
        d.state = .exited;
        up.ended = true;
    } else if (std.mem.eql(u8, event, "output")) {
        // gdb's own chatter is "stdout"/"console"; the program has its terminal.
        const category = str(field(body, "category")) orelse return;
        if (!std.mem.eql(u8, category, "important")) return;
        try d.setNote(std.mem.trim(u8, str(field(body, "output")) orelse return, " \r\n"));
        up.note = true;
    }
}

fn onResponse(d: *Debugger, msg: std.json.Value, up: *Update) !void {
    const rseq = int(field(msg, "request_seq")) orelse return;
    const why = (d.waiting.fetchRemove(rseq) orelse return).value;
    const ok = if (field(msg, "success")) |s| s == .bool and s.bool else false;
    const body = field(msg, "body");
    if (!ok) return d.onFailure(why, msg, up);
    switch (why) {
        .launch => if (d.state == .starting) {
            d.state = .running;
        },
        .stack => |gen| try d.onStack(gen, body, up),
        .scopes => |s| try d.onScopes(s, body, up),
        .variables => |v| try d.onVariables(v, body, up),
        .other, .quiet => {},
    }
}

/// A request that failed: said in the note (unless it is one that may
/// fail), and counted as answered.
fn onFailure(d: *Debugger, why: Waiting, msg: std.json.Value, up: *Update) !void {
    // An answer that won't come still counts as one.
    switch (why) {
        .scopes => |s| d.varsAnswered(s.gen, s.frame, up),
        .variables => |v| {
            d.varsAnswered(v.gen, v.frame, up);
            // Inside a value there's often nothing to read (a dangling pointer).
            if (v.parent != null) return;
        },
        .quiet => return,
        else => {},
    }
    const command = str(field(msg, "command")) orelse "";
    const text = try std.fmt.allocPrint(d.gpa, "{s}: {s}", .{ command, str(field(msg, "message")) orelse "failed" });
    defer d.gpa.free(text);
    try d.setNote(text);
    up.note = true;
    if (why == .launch) {
        d.state = .exited;
        up.ended = true;
    }
}

/// The stopped thread's frames: kept, and the first few asked for their scopes.
fn onStack(d: *Debugger, gen: u32, body: ?std.json.Value, up: *Update) !void {
    if (gen != d.gen) return;
    const list = field(body, "stackFrames") orelse return;
    if (list != .array) return;
    for (list.array.items) |f| {
        const name = try d.gpa.dupe(u8, str(field(f, "name")) orelse "??");
        errdefer d.gpa.free(name);
        const path: ?[]u8 = if (str(field(field(f, "source"), "path"))) |p| try d.gpa.dupe(u8, p) else null;
        errdefer if (path) |p| d.gpa.free(p);
        const line: u32 = @intCast(std.math.clamp(int(field(f, "line")) orelse 1, 1, std.math.maxInt(u32)) - 1);
        try d.frames.append(d.gpa, .{ .name = name, .path = path, .line = line, .id = int(field(f, "id")) orelse 0 });
    }
    for (d.frames.items[0..@min(d.frames.items.len, max_var_frames)], 0..) |*f, i| {
        // Where it stopped is looked at first; the others when shown.
        f.expanded = i == 0;
        f.vars_left = 1;
        try d.send("scopes", .{ .frameId = f.id }, .{ .scopes = .{ .gen = d.gen, .frame = @intCast(i) } });
    }
    up.stopped = true;
}

/// A frame's scopes: its arguments and locals asked for their variables.
fn onScopes(d: *Debugger, s: @FieldType(Waiting, "scopes"), body: ?std.json.Value, up: *Update) !void {
    if (s.gen != d.gen or s.frame >= d.frames.items.len) return;
    const f = &d.frames.items[s.frame];
    f.vars_left -|= 1;
    const list = field(body, "scopes") orelse return;
    if (list == .array) for (list.array.items) |scope| {
        // Arguments and locals; not the registers.
        const hint = str(field(scope, "presentationHint")) orelse str(field(scope, "name")) orelse continue;
        if (!std.ascii.eqlIgnoreCase(hint, "arguments") and !std.ascii.eqlIgnoreCase(hint, "locals")) continue;
        const ref = int(field(scope, "variablesReference")) orelse continue;
        if (ref <= 0) continue;
        f.vars_left += 1;
        try d.send("variables", .{ .variablesReference = ref }, .{ .variables = .{ .gen = d.gen, .frame = s.frame } });
    };
    if (f.vars_left == 0) up.vars = true;
}

/// Variables (a frame's, or those inside one): added to the frame's list,
/// under their parent.
fn onVariables(d: *Debugger, v: @FieldType(Waiting, "variables"), body: ?std.json.Value, up: *Update) !void {
    if (v.gen != d.gen or v.frame >= d.frames.items.len) return;
    const f = &d.frames.items[v.frame];
    f.vars_left -|= 1;
    up.vars = true;
    // After the variable they're inside (and what's inside it so far).
    var at = f.vars.items.len;
    var depth: u8 = 0;
    if (v.parent) |id| {
        const p = for (f.vars.items, 0..) |x, i| {
            if (x.id == id) break i;
        } else return;
        depth = f.vars.items[p].depth + 1;
        at = p + 1;
        while (at < f.vars.items.len and f.vars.items[at].depth >= depth) at += 1;
    }
    const list = field(body, "variables") orelse return;
    if (list != .array) return;
    // gdb puts what a pointer points at in a `value` of its own:
    // a level that says nothing, so its insides go under the pointer.
    const pointee = v.parent != null and list.array.items.len == 1 and
        std.mem.eql(u8, str(field(list.array.items[0], "name")) orelse "", "value");
    if (pointee) if (int(field(list.array.items[0], "variablesReference"))) |ref| if (ref > 0) {
        f.vars_left += 1;
        return d.send("variables", .{ .variablesReference = ref }, .{ .variables = v });
    };
    for (list.array.items, 0..) |x, n| {
        if (n == max_children or f.vars.items.len >= max_vars) {
            const name = try std.fmt.allocPrint(d.gpa, "… {d} more", .{list.array.items.len - n});
            errdefer d.gpa.free(name);
            try d.addVar(f, at, .{ .name = name, .value = &.{}, .depth = depth, .id = 0, .ref = 0 });
            break;
        }
        const value = str(field(x, "value")) orelse "";
        const name = try d.gpa.dupe(u8, if (pointee) "*" else str(field(x, "name")) orelse continue);
        errdefer d.gpa.free(name);
        // One line each, cut short when long.
        const end = cut(value, max_value);
        const shown = try std.mem.concat(d.gpa, u8, &.{ value[0..end], if (end < value.len) "…" else "" });
        errdefer d.gpa.free(shown);
        for (shown) |*b| if (b.* == '\n' or b.* == '\r') {
            b.* = ' ';
        };
        try d.addVar(f, at, .{ .name = name, .value = shown, .depth = depth, .id = 0, .ref = int(field(x, "variablesReference")) orelse 0 });
        at += 1;
    }
    if (f.expanded) try d.askInside(v.frame);
}

fn varsAnswered(d: *Debugger, gen: u32, frame: u32, up: *Update) void {
    if (gen != d.gen or frame >= d.frames.items.len) return;
    d.frames.items[frame].vars_left -|= 1;
    up.vars = true;
}

fn addVar(d: *Debugger, f: *Frame, at: usize, v: Var) !void {
    var x = v;
    d.var_id += 1;
    x.id = d.var_id;
    try f.vars.insert(d.gpa, at, x);
}

/// What is inside frame `index`'s variables is fetched too (it's being
/// looked at). Again is fine.
pub fn expand(d: *Debugger, index: usize) !void {
    if (d.state != .stopped or index >= d.frames.items.len or index >= max_var_frames) return;
    d.frames.items[index].expanded = true;
    try d.askInside(@intCast(index));
}

fn askInside(d: *Debugger, index: u32) !void {
    const f = &d.frames.items[index];
    for (f.vars.items) |*v| {
        if (v.asked or v.ref <= 0 or v.depth >= max_depth) continue;
        if (f.vars.items.len + f.vars_left >= max_vars) break;
        v.asked = true;
        // Text is all there already; a null pointer points at nothing.
        if (v.value.len > 0 and v.value[0] == '"') continue;
        if (std.mem.eql(u8, v.value, "0x0")) continue;
        f.vars_left += 1;
        try d.send("variables", .{ .variablesReference = v.ref }, .{ .variables = .{ .gen = d.gen, .frame = index, .parent = v.id } });
    }
}

fn setNote(d: *Debugger, text: []const u8) !void {
    if (d.note) |n| d.gpa.free(n);
    d.note = null;
    d.note = try d.gpa.dupe(u8, text);
}

/// Takes `note` (caller frees).
pub fn takeNote(d: *Debugger) ?[]u8 {
    defer d.note = null;
    return d.note;
}

pub fn field(v: ?std.json.Value, name: []const u8) ?std.json.Value {
    const val = v orelse return null;
    if (val != .object) return null;
    return val.object.get(name);
}

pub fn str(v: ?std.json.Value) ?[]const u8 {
    const val = v orelse return null;
    return if (val == .string) val.string else null;
}

fn int(v: ?std.json.Value) ?i64 {
    const val = v orelse return null;
    return if (val == .integer) val.integer else null;
}
