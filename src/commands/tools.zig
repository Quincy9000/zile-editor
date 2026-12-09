//! Tools: terminals and the runner, the debugger, SQL, scratch pads, the
//! colour wheel and the stored data.

const std = @import("std");
const debugging = @import("../debug/debugging.zig");
const color_wheel = @import("../editor/color_wheel.zig");
const window_ops = @import("../editor/window_ops.zig");
const quickfix_list = @import("../editor/quickfix_list.zig");
const run_popup = @import("../editor/run_popup.zig");
const python_ops = @import("../editor/python_ops.zig");
const sql_ops = @import("../editor/sql_ops.zig");

const cmds = @import("../commands.zig");
const Command = cmds.Command;
const Context = cmds.Context;
const Handler = cmds.Handler;
const find = cmds.find;

const toggle = @import("settings.zig").toggle;

pub const commands = [_]Command{
    .{ .name = "toggle_scratch", .doc = "Scratch pads (notes)", .run = toggleScratch, .once = true },

    // Terminals and the runner
    .{ .name = "terminal_window", .doc = "Terminal here (in this window)", .run = termCmd(.window), .once = true },
    .{ .name = "terminal_toggle", .doc = "Terminal popup", .run = termCmd(.toggle), .once = true },
    .{ .name = "run_runner", .doc = "Code runner (commands run here)", .run = termCmd(.runner), .once = true },
    .{ .name = "run_shell", .doc = "Run a shell command (one-off)", .run = termCmd(.shell), .once = true },
    .{ .name = "run_command", .doc = "Run a command (multi-line editor)", .run = termCmd(.command), .once = true },
    .{ .name = "run_again", .doc = "Run the runner command again", .run = termCmd(.again), .once = true },
    .{ .name = "run_sql", .doc = "Run the SQL statement (or selection)", .run = runSql(false), .once = true },
    .{ .name = "run_python", .doc = "Run the Python script (in a SQL string: the SQL)", .run = runPython, .once = true },
    .{ .name = "run_here", .doc = "Run the SQL statement or the Python script", .run = runHere, .once = true, .hidden = true },
    .{ .name = "run_here_or_newline", .doc = "Run the SQL statement or the Python script; elsewhere a new line", .run = runHereOrNewline, .once = true, .hidden = true },
    .{ .name = "stored_data", .doc = "Stored data: see and clear what zile remembers", .run = storedData, .once = true },
    .{ .name = "sql_results", .doc = "SQL results: the last statement's rows", .run = sqlResults, .once = true },
    .{ .name = "run_sql_file", .doc = "Run the whole SQL file", .run = runSql(true), .once = true },
    .{ .name = "run_output", .doc = "Show run output", .run = termCmd(.output), .once = true },
    .{ .name = "run_errors", .doc = "Errors from the last run", .run = termCmd(.errors), .once = true },

    // The debugger
    .{ .name = "debug_menu", .doc = "Debugger: stack, stepping, breakpoints", .run = debugCmd(.menu), .once = true },
    .{ .name = "debug_breakpoint", .doc = "Breakpoint on this line (toggle)", .run = debugCmd(.breakpoint), .once = true },
    .{ .name = "debug_next", .doc = "Debugger: next line", .run = debugCmd(.next), .once = true, .needs = "gdb" },
    .{ .name = "debug_step_in", .doc = "Debugger: step into the call", .run = debugCmd(.step_in), .once = true, .needs = "gdb" },
    .{ .name = "debug_finish", .doc = "Debugger: finish the function", .run = debugCmd(.step_out), .once = true, .needs = "gdb" },
    .{ .name = "debug_continue", .doc = "Debugger: continue", .run = debugCmd(.cont), .once = true, .needs = "gdb" },
    .{ .name = "debug_stop", .doc = "Debugger: stop the program", .run = debugCmd(.stop), .once = true },
    .{ .name = "pick_color", .doc = "Colour wheel (edit the colour here)", .run = pickColor, .once = true },
};

fn pickColor(c: Context) !void {
    color_wheel.openColorPicker(c.ed);
}

fn termCmd(comptime action: enum { toggle, window, runner, command, again, output, errors, shell }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            switch (action) {
                .toggle => try run_popup.toggleShell(ed),
                .window => window_ops.openTermWindow(ed) catch |err| ed.setMessage(.err, "could not start the shell: {s}", .{@errorName(err)}),
                .runner => try run_popup.runPrompt(ed, true),
                .shell => try run_popup.shellPrompt(ed),
                .command => try run_popup.runPrompt(ed, false),
                .again => try run_popup.runAgain(ed),
                .output => run_popup.showRunOutput(ed),
                .errors => try quickfix_list.showRunErrors(ed),
            }
        }
    }.run;
}

fn debugCmd(comptime action: enum { menu, breakpoint, next, step_in, step_out, cont, stop }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            switch (action) {
                .menu => try debugging.open(ed),
                .breakpoint => try debugging.toggleBreakpoint(ed),
                .next => try debugging.step(ed, .next),
                .step_in => try debugging.step(ed, .step_in),
                .step_out => try debugging.step(ed, .step_out),
                .cont => try debugging.step(ed, .cont),
                .stop => debugging.stop(ed),
            }
        }
    }.run;
}

fn storedData(c: Context) anyerror!void {
    try c.ed.openPicker(.stored_data, "");
}

fn sqlResults(c: Context) anyerror!void {
    try sql_ops.showSqlResults(c.ed);
}

fn runPython(c: Context) anyerror!void {
    if (!python_ops.isPython(c.ed)) return c.ed.setMessage(.info, "not a Python file", .{});
    try python_ops.runHere(c.ed);
}

/// Ctrl-Enter: a SQL file's statement (or selected lines); a Python file's
/// SQL string at the cursor, else the script.
fn runHere(c: Context) anyerror!void {
    if (python_ops.isPython(c.ed)) return python_ops.runHere(c.ed);
    if (sql_ops.isSql(c.ed)) return run_popup.runSql(c.ed, false);
    c.ed.setMessage(.info, "nothing to run here (Ctrl-Enter runs SQL and Python files)", .{});
}

/// Insert-mode Ctrl-Enter: the same (you stay typing); in any other file it
/// is Enter.
fn runHereOrNewline(c: Context) anyerror!void {
    if (python_ops.isPython(c.ed) or sql_ops.isSql(c.ed)) return runHere(c);
    const enter = find("completion_accept_or_newline") orelse return;
    try enter.run(c);
}

fn runSql(comptime whole: bool) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            try run_popup.runSql(c.ed, whole);
        }
    }.run;
}

fn toggleScratch(c: Context) !void {
    try @import("../editor/pads.zig").toggle(c.ed);
}
