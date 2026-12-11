//! The runner's commands, a run's errors, and the debugger.

const std = @import("std");
const debugging = @import("../../debug/debugging.zig");
const Io = std.Io;
const Editor = @import("../../Editor.zig");
const Items = @import("../Items.zig");
const Item = Items.Item;
const commands = @import("../../commands.zig");
const project_ops = @import("../../editor/project_ops.zig");
const picker_ops = @import("../../editor/picker_ops.zig");
const picker_query = @import("../../editor/picker_query.zig");
const run_popup = @import("../../editor/run_popup.zig");

const sources = @import("../sources.zig");
const Action = sources.Action;
const AltAccept = sources.AltAccept;
const Location = sources.Location;
const Preview = sources.Preview;
const StartMode = sources.StartMode;
const command = sources.command;

const Files = @import("files.zig").Files;

const shortPath = @import("history.zig").shortPath;

const previewAt = @import("search.zig").previewAt;

/// `E` in the runner: errors found in the last run's output.
pub const RunErrors = struct {
    pub const step = .quickfix;
    pub const title = "Errors from the last run";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    pub fn fill(ed: *Editor, items: *Items) !void {
        for (ed.runner.errors.items, 0..) |e, i| {
            var buf: [512]u8 = undefined;
            const detail = std.fmt.bufPrint(&buf, "{s}:{d}:{d}", .{ shortPath(ed.runner.root, e.path), e.line, e.col }) catch e.path;
            try items.append(.{ .text = e.message, .detail = detail, .id = @intCast(i) });
        }
    }

    pub const item_actions = sources.copyActions(@This());

    pub fn accept(ed: *Editor, item: Item) !void {
        if (item.id >= ed.runner.errors.items.len) return;
        const e = ed.runner.errors.items[item.id];
        try ed.jumpTo(e.path, e.line - 1, e.col - 1);
    }

    pub fn location(ed: *Editor, item: Item) !?Location {
        if (item.id >= ed.runner.errors.items.len) return null;
        const e = ed.runner.errors.items[item.id];
        return .{ .path = try ed.gpa.dupe(u8, e.path), .line = e.line - 1, .col = e.col - 1 };
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        if (item.id >= ed.runner.errors.items.len) return;
        const e = ed.runner.errors.items[item.id];
        try Files.previewPath(ed, e.path, out);
        out.focus_line = e.line - 1;
    }
};

/// `SPC r`: the code runner. This project's commands, newest first:
/// Enter on the list runs the last one again, any other can be picked, and
/// typed text is a new command (it stays the first row, so Enter runs what
/// you typed, not an old command it resembles). `x` forgets one.
/// Ctrl-Enter runs it under gdb instead (building it first if need be).
pub const Runner = struct {
    pub const title = "Run";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .insert;
    pub const create_first = true;
    pub const create_label = "Run ";

    /// On the last command (Enter runs it again); typing when there's none
    /// yet. (Enter with nothing there types one too: `acceptPickerAs`.)
    pub fn startMode(ed: *Editor) StartMode {
        const history = run_popup.runnerHistory(ed) catch return .insert;
        defer {
            for (history) |c| ed.gpa.free(c);
            ed.gpa.free(history);
        }
        return if (history.len > 0) .normal else .insert;
    }

    pub fn fill(ed: *Editor, items: *Items) !void {
        const history = try run_popup.runnerHistory(ed);
        defer {
            for (history) |c| ed.gpa.free(c);
            ed.gpa.free(history);
        }
        const on_save = run_popup.onSaveCommand(ed, ed.buffer);
        defer if (on_save) |c| ed.gpa.free(c);
        for (history, 0..) |c, i| {
            const saves = if (on_save) |o| std.mem.eql(u8, o, c) else false;
            const detail = if (saves) (if (i == 0) "last · on save" else "on save") else if (i == 0) "last" else "";
            try items.append(.{ .text = c, .detail = detail, .id = @intCast(i) });
        }
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        try run_popup.runFromRunner(ed, item.text);
    }

    pub fn create(ed: *Editor, query: []const u8) !void {
        try run_popup.runFromRunner(ed, query);
    }

    pub const alt_accept: AltAccept = .{ .label = "debug", .run = debugIt };

    fn debugIt(ed: *Editor, text: []const u8) anyerror!void {
        try debugging.fromRunner(ed, text);
    }

    fn openDebug(ed: *Editor, _: ?Item) anyerror!void {
        try debugging.open(ed);
    }

    /// The selected command, or the one typed (owned; null: neither). The
    /// picker is closed after: what it's for takes over.
    fn takeCommand(ed: *Editor) !?[]u8 {
        const p = ed.picker orelse return null;
        const choice = try p.choice();
        defer choice.deinit(ed.gpa);
        const cmd: ?[]u8 = switch (choice) {
            .none => null,
            .item => |c| try ed.gpa.dupe(u8, c.item.text),
            .create => |c| try ed.gpa.dupe(u8, c.query),
        };
        picker_query.closePicker(ed);
        return cmd;
    }

    /// `s` / Ctrl-s: the selected command (or the one typed), with the shell
    /// under its output, to try what it runs (curl the server) meanwhile.
    fn withShell(ed: *Editor, _: ?Item) anyerror!void {
        const cmd = try takeCommand(ed) orelse return;
        defer ed.gpa.free(cmd);
        try run_popup.runWithShell(ed, cmd);
    }

    /// `e` / Ctrl-e: the selected command (or the one typed so far) in the
    /// command editor, a vim buffer of any number of lines; Enter in its
    /// normal mode runs it. With neither, an empty one.
    fn edit(ed: *Editor, _: ?Item) anyerror!void {
        const cmd = try takeCommand(ed);
        defer if (cmd) |c| ed.gpa.free(c);
        try run_popup.editCommand(ed, cmd orelse "", .runner, null);
    }

    /// `c` / Ctrl-w: asks for the command that runs after each save in this
    /// project (the picker closes first).
    fn onSave(ed: *Editor, _: ?Item) anyerror!void {
        picker_query.closePicker(ed);
        run_popup.askOnSave(ed);
    }

    /// `C`: nothing runs after a save any more.
    fn clearOnSave(ed: *Editor, _: ?Item) anyerror!void {
        picker_query.closePicker(ed);
        try run_popup.clearOnSave(ed);
    }

    pub const item_actions = [_]Action{
        // (These stay: they read the typed command, then close the picker.)
        // `r`: as Enter, so `SPC r r` runs the last command again.
        .{ .label = "run", .key = 'r', .stay = true, .any = true, .run = command("picker_accept") },
        .{ .label = "run with a terminal", .key = 's', .ctrl = 's', .stay = true, .any = true, .run = withShell },
        .{ .label = "edit it (vim)", .key = 'e', .ctrl = 'e', .stay = true, .any = true, .run = edit },
        .{ .label = "run after save...", .key = 'c', .ctrl = 'w', .stay = true, .any = true, .run = onSave },
        .{ .label = "stop running after save", .key = 'C', .stay = true, .any = true, .run = clearOnSave },
        .{ .label = "forget it", .key = 'x', .ctrl = 'x', .stay = true, .run = command("picker_delete") },
        .{ .label = "debugger", .key = 'd', .any = true, .run = openDebug },
        .{ .label = "again", .key = '.', .any = true, .run = command("run_again") },
        .{ .label = "output", .key = 'o', .any = true, .run = command("run_output") },
        .{ .label = "errors", .key = 'E', .any = true, .run = command("run_errors") },
        .{ .label = "terminal", .key = 't', .any = true, .run = command("terminal_toggle") },
        .{ .label = "terminal in this window", .key = 'T', .any = true, .run = command("terminal_window") },
    };

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        const folder = run_popup.commandFolder(ed) catch return;
        defer ed.gpa.free(folder);
        const how = if (debugging.hasBreakpoints(ed)) "under gdb: this project has breakpoints\n(t in SPC d turns them off)" else "through your shell (C-Enter: under gdb)";
        try out.text.print(ed.gpa, "Runs in {s}\n{s}:\n\n{s}", .{ folder, how, item.text });
    }
};

/// `SPC d`: the debugger. Stopped, the rows are the stack (innermost first;
/// the preview shows a frame's arguments and locals, Enter goes to it),
/// then the breakpoints. The letters step: `n` next line, `s` into the call,
/// `f` finish the function, `c` continue, `p` pause, `x` stop. Breakpoints:
/// `b` on the cursor's line, `d` this one, `B` all, `t` all on/off (off:
/// kept, but runs run normally), `u` undo. `r` runs the project's command
/// (`SPC r Enter`: under gdb with breakpoints on), `R` under gdb always;
/// in `SPC r` that's Enter and Ctrl-Enter.
pub const Debug = struct {
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;
    pub const create_label = "Debug ";
    const Row = debugging.Row;

    pub const title = "Debug";

    /// The title, saying what the program is doing.
    pub fn liveTitle(ed: *Editor) []const u8 {
        if (ed.dbg.asking) return "Debug which program?";
        const d = ed.dbg.session orelse return if (ed.dbg.breakpoints_on) "Debug: breakpoints on (runs go through gdb)" else "Debug: breakpoints off (runs run normally)";
        return switch (d.state) {
            .starting => "Debug: starting",
            .running => "Debug: running (p pauses)",
            .stopped => "Debug: stopped",
            .exited => "Debug: ended",
        };
    }

    pub fn fill(ed: *Editor, items: *Items) !void {
        var detail: [Io.Dir.max_path_bytes + 32]u8 = undefined;
        // Asking which program a build made: only the programs found.
        if (ed.dbg.asking) {
            for (ed.dbg.found, 0..) |f, i| try items.append(.{ .text = f, .detail = "", .id = Row.id(.{ .program = @intCast(i) }) });
            return;
        }
        if (ed.dbg.session) |d| for (d.frames.items, 0..) |f, i| {
            const where = if (f.path) |p| std.fmt.bufPrint(&detail, "{s}:{d}", .{ std.fs.path.basename(p), f.line + 1 }) catch "" else "no source";
            try items.append(.{ .text = f.name, .detail = where, .id = Row.id(.{ .frame = @intCast(i) }) });
        };
        // Not debugging: the command Enter (or `R`) debugs.
        if (ed.dbg.session == null) if (try debugging.commandRow(ed)) |row| {
            defer ed.gpa.free(row.cmd);
            defer ed.gpa.free(row.from);
            try items.append(.{ .text = row.cmd, .detail = if (row.edited) "debug command" else "debug command (from the runner)", .id = Row.id(.command) });
        };
        for (ed.dbg.breakpoints.items, 0..) |b, i| {
            const dot = if (ed.dbg.breakpoints_on) "●" else "○";
            const shown = std.fmt.bufPrint(&detail, "{s} {s}:{d}", .{ dot, std.fs.path.basename(b.path), b.line + 1 }) catch continue;
            try items.append(.{ .text = shown, .detail = if (ed.dbg.breakpoints_on) "breakpoint" else "breakpoint (off)", .id = Row.id(.{ .breakpoint = @intCast(i) }) });
        }
    }

    /// Typed: a program and its arguments.
    pub fn create(ed: *Editor, query: []const u8) !void {
        try debugging.pickProgram(ed, query);
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        switch (Row.of(item.id)) {
            .command => try debugging.acceptCommandRow(ed),
            .program => try debugging.pickProgram(ed, item.text),
            .frame => |i| try debugging.showFrame(ed, i),
            .breakpoint => |i| {
                if (i >= ed.dbg.breakpoints.items.len) return;
                const b = ed.dbg.breakpoints.items[i];
                const path = try ed.gpa.dupe(u8, b.path);
                defer ed.gpa.free(path);
                try ed.jumpTo(path, b.line, 0);
                picker_ops.centerCursor(ed);
            },
        }
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        switch (Row.of(item.id)) {
            .command => {
                try out.text.print(ed.gpa, "Enter: runs under gdb\n\n  {s}\n\nin {s}\n\n", .{ item.text, project_ops.projectRoot(ed) });
                const programs = try debugging.pickedPrograms(ed);
                defer {
                    for (programs) |x| ed.gpa.free(x);
                    ed.gpa.free(programs);
                }
                if (programs.len > 0) try out.text.print(ed.gpa, "its program: {s}\n\n", .{programs[0]});
                try out.text.appendSlice(ed.gpa, "e: change it (a debug build, other arguments, or\n   `zig build && ./zig-out/bin/app` to name the program).\nIt holds for this session; the runner's command stays as it is.");
            },
            .program => try out.text.print(ed.gpa, "Enter: debugs\n\n  {s}\n\n(type after it to add arguments)", .{item.text}),
            .breakpoint => |i| {
                if (i >= ed.dbg.breakpoints.items.len) return;
                const b = ed.dbg.breakpoints.items[i];
                try previewAt(ed, b.path, b.line, out);
            },
            .frame => |i| {
                const d = ed.dbg.session orelse return;
                if (i >= d.frames.items.len) return;
                const f = d.frames.items[i];
                try out.text.print(ed.gpa, "{s}", .{f.name});
                if (f.path) |p| try out.text.print(ed.gpa, "  {s}:{d}", .{ p, f.line + 1 });
                try out.text.appendSlice(ed.gpa, "\n\n");
                // Looked at: what's inside its variables is wanted too.
                d.expand(i) catch {};
                if (f.vars.items.len > 0) {
                    try f.writeVars(ed.gpa, &out.text);
                } else if (f.vars_left > 0) {
                    try out.text.appendSlice(ed.gpa, "(asking gdb...)");
                } else if (i < debugging.frames_with_variables) {
                    try out.text.appendSlice(ed.gpa, "(no arguments or locals)");
                } else try out.text.appendSlice(ed.gpa, "(Enter goes there)");
            },
        }
    }

    fn stepper(comptime how: @import("../../debug/Debugger.zig").Step) *const fn (*Editor, ?Item) anyerror!void {
        return &struct {
            fn run(ed: *Editor, _: ?Item) anyerror!void {
                try debugging.step(ed, how);
            }
        }.run;
    }

    fn pause(ed: *Editor, _: ?Item) anyerror!void {
        try debugging.pause(ed);
    }

    fn stop(ed: *Editor, _: ?Item) anyerror!void {
        debugging.stop(ed);
    }

    fn breakpoint(ed: *Editor, _: ?Item) anyerror!void {
        try debugging.toggleBreakpoint(ed);
    }

    /// `d`: the row's breakpoint removed.
    fn removeRow(ed: *Editor, item: ?Item) anyerror!void {
        switch (Row.of((item orelse return).id)) {
            .breakpoint => |i| try debugging.removeBreakpoint(ed, i),
            else => ed.setMessage(.info, "d removes a breakpoint row", .{}),
        }
    }

    /// `e`: the debugger's command, in the command editor.
    fn editRow(ed: *Editor, _: ?Item) anyerror!void {
        try debugging.editCommandRow(ed);
    }

    fn clearAll(ed: *Editor, _: ?Item) anyerror!void {
        try debugging.clearBreakpoints(ed);
    }

    fn onOff(ed: *Editor, _: ?Item) anyerror!void {
        try debugging.toggleBreakpointsOn(ed);
    }

    fn undo(ed: *Editor, _: ?Item) anyerror!void {
        try debugging.undoBreakpoints(ed);
    }

    /// `r`: the project's runner command (`SPC r Enter`): under gdb with
    /// breakpoints on, else a plain run. With none yet, the runner opens.
    fn run(ed: *Editor, _: ?Item) anyerror!void {
        try run_popup.runAgain(ed);
    }

    /// `R`: the runner command under gdb, breakpoints or not.
    fn runDebug(ed: *Editor, _: ?Item) anyerror!void {
        try debugging.again(ed);
    }

    /// `C-j` / `C-k`: the editor's cursor down / up, the picker staying
    /// open (to put a breakpoint on another line with `b`).
    fn cursorBy(comptime name: []const u8) *const fn (*Editor, ?Item) anyerror!void {
        return &struct {
            fn run(ed: *Editor, _: ?Item) anyerror!void {
                const c = commands.find(name) orelse return;
                try c.run(.{ .ed = ed, .count = 1, .has_count = false });
            }
        }.run;
    }

    pub const item_actions = [_]Action{
        .{ .label = "cursor down", .ctrl = 'j', .stay = true, .any = true, .keep_rows = true, .run = cursorBy("move_down") },
        .{ .label = "cursor up", .ctrl = 'k', .stay = true, .any = true, .keep_rows = true, .run = cursorBy("move_up") },
        .{ .label = "next", .key = 'n', .stay = true, .any = true, .run = stepper(.next) },
        .{ .label = "step in", .key = 's', .stay = true, .any = true, .run = stepper(.step_in) },
        .{ .label = "finish", .key = 'f', .stay = true, .any = true, .run = stepper(.step_out) },
        .{ .label = "continue", .key = 'c', .any = true, .run = stepper(.cont) },
        .{ .label = "pause", .key = 'p', .stay = true, .any = true, .run = pause },
        .{ .label = "breakpoint here", .key = 'b', .stay = true, .any = true, .run = breakpoint },
        .{ .label = "remove breakpoint", .key = 'd', .stay = true, .run = removeRow },
        .{ .label = "edit the command", .key = 'e', .any = true, .run = editRow },
        .{ .label = "breakpoints on/off", .key = 't', .stay = true, .any = true, .run = onOff },
        .{ .label = "remove all breakpoints", .key = 'B', .stay = true, .any = true, .run = clearAll },
        .{ .label = "undo (breakpoints)", .key = 'u', .stay = true, .any = true, .run = undo },
        .{ .label = "output", .key = 'o', .any = true, .run = command("run_output") },
        .{ .label = "run", .key = 'r', .any = true, .run = run },
        .{ .label = "run under gdb", .key = 'R', .any = true, .run = runDebug },
        .{ .label = "stop", .key = 'x', .stay = true, .any = true, .run = stop },
    };
};
