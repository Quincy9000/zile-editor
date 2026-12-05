//! The terminal popup (`SPC r t`) and running commands (`SPC r`).

const std = @import("std");
const Io = std.Io;
const Buffer = @import("../core/Buffer.zig");
const motions = @import("../core/motions.zig");
const keys = @import("../input/keys.zig");
const KeyEvent = keys.KeyEvent;
const sources = @import("../picker/sources.zig");
const sql = @import("../sql/sql.zig");
const Windows = @import("../core/Windows.zig");
const Project = @import("../core/Project.zig");
const Terminal = @import("../terminal/Terminal.zig");
const Pty = @import("../terminal/Pty.zig");
const RunMemory = @import("../terminal/RunMemory.zig");
const Debugger = @import("../debug/Debugger.zig");
const debug_plan = @import("../debug/plan.zig");
const debugging = @import("../debug/debugging.zig");
const run_errors_mod = @import("../terminal/errors.zig");
const formatting = @import("formatting.zig");
const completion_ops = @import("completion_ops.zig");
const claude_panel = @import("claude_panel.zig");
const window_ops = @import("window_ops.zig");
const project_ops = @import("project_ops.zig");
const inlay = @import("inlay.zig");
const quickfix_list = @import("quickfix_list.zig");
const Editor = @import("../Editor.zig");
const code_motion = @import("code_motion.zig");
const prompts = @import("prompts.zig");
const git_ops = @import("git_ops.zig");
const after_typing = @import("after_typing.zig");
const sql_ops = @import("sql_ops.zig");
const lsp_ops = @import("lsp_ops.zig");
const PromptKind = Editor.PromptKind;

/// Starts `argv` in a terminal, in the current project's root.
/// Build files that mark the folder a command should run in.
pub const run_markers = Project.markers ++ [_][]const u8{ "makefile", "GNUmakefile" };
const claude_inline = @import("claude_inline.zig");

/// `run`: it runs. `runner`: it runs as a runner command (remembered).
/// `debug`: it runs under gdb, and is what its runner command debugs as.
/// `prompt`: a boxed prompt's answer (a file's new name, a commit
/// message), the prompt parked in `cmd.prompt` meanwhile.
pub const CommandPurpose = enum { run, runner, debug, claude, claude_inline, prompt };

/// Where commands (the runner, shells) start: the folder of the code you
/// are in. From the current file's folder up to its project's root, the
/// nearest folder with a build file (build.zig, Makefile, Cargo.toml, ...),
/// else the project root. A file in no project: its own folder (not some
/// other project you were in earlier). No file: the project root. The
/// caller frees it.
pub fn commandFolder(ed: *Editor) ![]u8 {
    const b = ed.buffer;
    const path = b.path orelse return ed.gpa.dupe(u8, project_ops.projectRoot(ed));
    const abs = try ed.absolutePath(path);
    defer ed.gpa.free(abs);
    const dir = std.fs.path.dirname(abs) orelse return ed.gpa.dupe(u8, project_ops.projectRoot(ed));
    const root = (b.project orelse return ed.gpa.dupe(u8, dir)).root;
    const inside = dir.len >= root.len and std.mem.startsWith(u8, dir, root) and (dir.len == root.len or dir[root.len] == '/');
    if (!inside) return ed.gpa.dupe(u8, dir);
    var d: []const u8 = dir;
    while (true) {
        for (run_markers) |m| {
            const candidate = try std.fs.path.join(ed.gpa, &.{ d, m });
            defer ed.gpa.free(candidate);
            if (formatting.fileExists(ed, candidate)) return ed.gpa.dupe(u8, d);
        }
        if (d.len <= root.len) break;
        d = std.fs.path.dirname(d) orelse break;
    }
    return ed.gpa.dupe(u8, root);
}

pub fn spawnTerminal(ed: *Editor, argv: []const []const u8) !*Terminal {
    const folder = try commandFolder(ed);
    defer ed.gpa.free(folder);
    return spawnTerminalIn(ed, argv, folder);
}

pub fn spawnTerminalIn(ed: *Editor, argv: []const []const u8, cwd: []const u8) !*Terminal {
    const sz = ed.term_size;
    return Terminal.create(ed.gpa, ed.io, .{
        .argv = argv,
        .cwd = cwd,
        .cols = sz.cols,
        .rows = sz.rows,
        .cell_w = sz.cell_w,
        .cell_h = sz.cell_h,
        .fg = ed.term_fg,
        .bg = ed.term_bg,
        .wake = ed.wake_fn,
    });
}

/// The terminal the popup shows.
pub fn popupTerminal(ed: *Editor) ?*Terminal {
    return switch (ed.popup orelse return null) {
        .shell => ed.shell,
        .run => ed.run,
    };
}

/// The popup shows the run with the shell under it (a run started with a
/// terminal, the shell still there).
pub fn splitShown(ed: *const Editor) bool {
    return ed.popup == .run and ed.runner.split and ed.shell != null and ed.run != null;
}

/// The terminal the popup's keys go to: in the split, the pane that has
/// them.
pub fn keyTerminal(ed: *Editor) ?*Terminal {
    if (splitShown(ed) and ed.runner.split_keys_shell) return ed.shell;
    return popupTerminal(ed);
}

/// The runner's `s` / Ctrl-s: runs `command` with the shell under its
/// output, which has the keys (to curl the server it starts, say).
pub fn runWithShell(ed: *Editor, command: []const u8) !void {
    if (std.mem.trim(u8, command, " \t").len == 0) return;
    if (ed.shell == null) ed.shell = try spawnTerminal(ed, &.{Pty.userShell()});
    try runFromRunner(ed, command);
    ed.runner.split = true;
    ed.runner.split_keys_shell = true;
}

/// `SPC r t` / <C-\>: shows or hides the shell (started on first use).
pub fn toggleShell(ed: *Editor) !void {
    if (ed.popup == .shell) {
        ed.popup = null;
        return;
    }
    if (ed.shell == null) ed.shell = try spawnTerminal(ed, &.{Pty.userShell()});
    ed.popup = .shell;
}

/// `SPC r o`: shows the last run's output again.
pub fn showRunOutput(ed: *Editor) void {
    if (ed.run == null) return ed.setMessage(.info, "nothing has been run yet (SPC r)", .{});
    ed.popup = .run;
}

/// Esc in a terminal: the first goes to the program at once (Claude's
/// interrupt, vim); a second within a third of a second means "leave",
/// and isn't sent. True for that second Esc.
pub fn doubleEsc(ed: *Editor, t: *Terminal, ev: KeyEvent) bool {
    if (ev.key != .special or ev.key.special != .escape or ev.mods.any()) return false;
    const now = Io.Timestamp.now(ed.io, .awake);
    const since = ed.last_term_esc.durationTo(now).nanoseconds;
    if (ed.last_term_esc.nanoseconds != 0 and since < 350 * std.time.ns_per_ms) {
        ed.last_term_esc = .zero;
        return true;
    }
    ed.last_term_esc = now;
    _ = t;
    return false;
}

/// A key in a terminal window's normal mode; false lets the keymap have it.
pub fn termNormalKey(ed: *Editor, t: *Terminal, ev: KeyEvent) bool {
    const half: isize = @intCast(@max(1, t.rows / 2));
    switch (ev.key) {
        .codepoint => |cp| if (ev.mods.ctrl) switch (cp) {
            'd' => t.scroll(half),
            'u' => t.scroll(-half),
            else => {},
        } else switch (cp) {
            ' ' => return false,
            'i', 'a', 'I', 'A' => ed.window.term_normal = false,
            'j' => t.scroll(1),
            'k' => t.scroll(-1),
            else => {},
        },
        .special => |sp| switch (sp) {
            // Out of the terminal altogether: back to the code.
            .escape => leaveTerminal(ed),
            .enter => ed.window.term_normal = false,
            .down => t.scroll(1),
            .up => t.scroll(-1),
            else => {},
        },
    }
    return true;
}

/// From a terminal window to the code window last used, leaving the
/// terminal open and typing again when it is come back to. With no code
/// window to go to (the shell took the only one), its normal mode.
pub fn leaveTerminal(ed: *Editor) void {
    const w = ed.window;
    window_ops.focusEditorWindow(ed);
    w.term_normal = ed.window == w;
    ed.mode = .normal;
}

fn isCtrlW(ev: KeyEvent) bool {
    return ev.mods.ctrl and !ev.mods.alt and !ev.mods.shift and ev.key == .codepoint and ev.key.codepoint == 'w';
}

pub fn isCtrlBackslash(ev: KeyEvent) bool {
    return ev.mods.ctrl and ev.key == .codepoint and ev.key.codepoint == '\\';
}

/// Keys while the popup is open (or <C-\> to open the shell). Returns
/// true when the key was used.
pub fn popupKey(ed: *Editor, ev: KeyEvent) bool {
    if (ed.popup == null) {
        // A terminal window (the Claude panel) has the keyboard, unless a
        // picker or a prompt opened over it (the leader menu from its normal
        // mode): their keys are theirs.
        const over = ed.picker != null or ed.search_prompt != null or ed.cmd.window != null;
        if (ed.window.term) |t| if (!over) {
            // Normal mode: SPC and what follows go to the keymap; i/a type
            // again, j/k and Ctrl-d/u scroll, Esc, Ctrl-w and Ctrl-\ go back
            // to the code, other keys do nothing.
            if (ed.window.term_normal) {
                if (isCtrlBackslash(ev) or isCtrlW(ev)) {
                    leaveTerminal(ed);
                    return true;
                }
                return ed.pending_len == 0 and termNormalKey(ed, t, ev);
            }
            // Ctrl-w in the Claude panel (Ctrl-\ in any terminal window): back
            // to the code, the panel staying open. (Claude still deletes a
            // word with Ctrl-Backspace or Alt-Backspace.) Esc Esc: its
            // normal mode (scrolling, SPC commands). Ctrl-C: close
            // the panel (it keeps running; SPC a a brings it back). Claude
            // interrupts with Esc; Ctrl-Shift-C sends it a real Ctrl-C.
            const ctrl_c = ev.mods.ctrl and !ev.mods.alt and ev.key == .codepoint and (ev.key.codepoint == 'c' or ev.key.codepoint == 'C');
            if (isCtrlBackslash(ev) or (isCtrlW(ev) and window_ops.isClaudeTerm(ed, t))) {
                leaveTerminal(ed);
            } else if (doubleEsc(ed, t, ev)) {
                ed.window.term_normal = true;
                ed.mode = .normal;
            } else if (ctrl_c and !ev.mods.shift and window_ops.isClaudeTerm(ed, t)) {
                window_ops.closeWindow(ed);
            } else if (ctrl_c and window_ops.isClaudeTerm(ed, t)) {
                t.sendKey(.{ .key = .{ .codepoint = 'c' }, .mods = .{ .ctrl = true } });
            } else termKey(ed, t, ev);
            return true;
        };
        if (isCtrlBackslash(ev) and ed.mode == .normal) {
            // To the terminal window if there is one, else the shell popup.
            for (ed.window_list.items) |w| if (w.term != null) {
                window_ops.focusWindow(ed, w);
                w.term_normal = false; // typing, as it was left
                return true;
            };
            toggleShell(ed) catch |err| ed.setMessage(.err, "could not start the shell: {s}", .{@errorName(err)});
            return true;
        }
        return false;
    }
    const shown = popupTerminal(ed) orelse {
        ed.popup = null;
        return false;
    };
    // A run with the shell under it: Ctrl-\ gives the keys to the other.
    if (splitShown(ed) and isCtrlBackslash(ev)) {
        ed.runner.split_keys_shell = !ed.runner.split_keys_shell;
        return true;
    }
    const t = keyTerminal(ed) orelse shown;
    const in_shell = t != shown;
    if (isCtrlBackslash(ev) or (t.isRunning() and doubleEsc(ed, t, ev))) {
        ed.popup = null;
        return true;
    }
    // Shift+PageUp/PageDown: scroll through the output.
    if (ev.mods.shift and ev.key == .special and (ev.key.special == .page_up or ev.key.special == .page_down)) {
        const page: isize = @intCast(@max(t.rows, 2) - 1);
        t.scroll(if (ev.key.special == .page_up) -page else page);
        return true;
    }
    // Ctrl+Shift+V pastes the clipboard.
    if (ev.mods.ctrl and ev.mods.shift and ev.key == .codepoint and (ev.key.codepoint == 'v' or ev.key.codepoint == 'V')) {
        if (ed.registers.clipboard) |cb| if (cb.get(ed.gpa)) |clip| {
            defer ed.gpa.free(clip);
            t.paste(clip);
        };
        return true;
    }
    if (ed.popup == .run and !in_shell and ed.dbg.session != null and ev.mods.ctrl and !ev.mods.alt and ev.key == .codepoint and ev.key.codepoint == 'c') {
        if (ed.dbg.session) |d| d.pause() catch |err| ed.failed("pause the program", err);
        return true;
    }
    if (!t.isRunning()) {
        // A finished run: q/<Esc> closes, r runs it again; scrolling still works.
        if (ev.key == .special and ev.key.special == .escape) {
            ed.popup = null;
        } else if (ev.key == .codepoint and !ev.mods.blocksText()) switch (ev.key.codepoint) {
            'q' => ed.popup = null,
            'r' => if (ed.popup == .run) rerun(ed) catch |err| ed.setMessage(.err, "could not run: {s}", .{@errorName(err)}),
            'e' => if (ed.popup == .run) {
                ed.popup = null;
                quickfix_list.showRunErrors(ed) catch |err| ed.setMessage(.err, "{s}", .{@errorName(err)});
            },
            'y' => yankRunOutput(ed, t, false),
            'Y' => yankRunOutput(ed, t, true),
            'k' => t.scroll(-1),
            'j' => t.scroll(1),
            else => {},
        };
        return true;
    }
    t.sendKey(ev);
    return true;
}

/// Keys for a terminal: scrolling and pasting are ours, the rest its.
pub fn termKey(ed: *Editor, t: *Terminal, ev: KeyEvent) void {
    if (ev.mods.shift and ev.key == .special and (ev.key.special == .page_up or ev.key.special == .page_down)) {
        const page: isize = @intCast(@max(t.rows, 2) - 1);
        return t.scroll(if (ev.key.special == .page_up) -page else page);
    }
    if (ev.mods.ctrl and ev.mods.shift and ev.key == .codepoint and (ev.key.codepoint == 'v' or ev.key.codepoint == 'V')) {
        if (ed.registers.clipboard) |cb| if (cb.get(ed.gpa)) |clip| {
            defer ed.gpa.free(clip);
            t.paste(clip);
        };
        return;
    }
    t.sendKey(ev);
}

/// `SPC ;` (`e` in `SPC r`): opens the command editor, a floating vim buffer for the
/// command (any number of lines). Insert mode first; in normal mode <CR>
/// runs it and <Esc> cancels.
pub fn openCommandEditor(ed: *Editor) !void {
    return editCommand(ed, "", .run, null);
}

/// The command editor on `cmd` (normal mode, to change it with vim's keys;
/// empty: insert mode). Enter does what `purpose` says.
pub fn editCommand(ed: *Editor, cmd: []const u8, purpose: CommandPurpose, from: ?[]const u8) !void {
    if (ed.cmd.window != null) return;
    const from_owned: ?[]u8 = if (from) |f| try ed.gpa.dupe(u8, f) else null;
    errdefer if (from_owned) |f| ed.gpa.free(f);
    const b = try ed.gpa.create(Buffer);
    errdefer ed.gpa.destroy(b);
    b.* = try Buffer.initEmpty(ed.gpa);
    errdefer b.deinit(ed.gpa);
    try b.text.insert(ed.gpa, 0, cmd);
    const w = try ed.gpa.create(Windows.Window);
    w.* = .{ .buffer = b, .view = .{ .rows = ed.view.rows, .cols = ed.view.cols }, .node = undefined };
    ed.cmd.window = w;
    ed.cmd.return_to = ed.window;
    ed.cmd.purpose = purpose;
    if (ed.cmd.from) |old| ed.gpa.free(old);
    ed.cmd.from = from_owned;
    // Keys are the editor's now, not a finished run's popup's.
    ed.popup = null;
    window_ops.focusWindow(ed, w);
    if (cmd.len == 0) ed.setMode(.insert);
}

/// The command editor's text, as one shell script. Caller frees.
pub fn commandEditorText(ed: *Editor) ![]u8 {
    const t = ed.text();
    return ed.gpa.dupe(u8, std.mem.trim(u8, t.slice(0, t.len()), " \t\n"));
}

/// Closes the command editor, back to the window it was opened from.
pub fn closeCommandEditor(ed: *Editor) void {
    const w = ed.cmd.window orelse return;
    if (ed.mode != .normal) ed.setMode(.normal);
    ed.cursors.clearRetainingCapacity();
    const back = ed.cmd.return_to.?;
    window_ops.focusWindow(ed, back);
    if (ed.held_visual) |h| {
        ed.held_visual = null;
        if (h.window == back) {
            ed.mode = .visual;
            ed.visual.line = h.line;
        }
    }
    // Its own text only: never a buffer of the list that ended up in it.
    if (@import("formatting.zig").listIndex(ed, w.buffer) == null) {
        inlay.forgetJumps(ed, w.buffer);
        w.buffer.deinit(ed.gpa);
        ed.gpa.destroy(w.buffer);
    }
    ed.gpa.destroy(w);
    ed.cmd.window = null;
    ed.cmd.return_to = null;
    ed.cmd.purpose = .run;
    // A prompt answered here, closed without Enter: given up.
    prompts.cancelParked(ed);
}

/// A one-line prompt's window stays one line: lines pasted or put into it
/// are joined with spaces.
pub fn keepPromptOneLine(ed: *Editor) void {
    const w = ed.cmd.window orelse return;
    if (ed.window != w) return;
    const sp = ed.cmd.prompt orelse return;
    if (!sp.kind.oneLine()) return;
    const t = ed.text();
    const all = t.slice(0, t.len());
    if (std.mem.indexOfScalar(u8, all, '\n') == null) return;
    const cursor = ed.view.cursor;
    var pos: usize = 0;
    while (std.mem.indexOfScalarPos(u8, ed.text().slice(0, ed.text().len()), pos, '\n')) |nl| : (pos = nl + 1) {
        ed.deleteRangeKeepCursor(nl, nl + 1) catch return;
        ed.insertAt(nl, " ") catch return;
    }
    ed.view.cursor = @min(cursor, ed.text().len());
}

/// In the command editor's normal mode: <CR> runs, <Esc> cancels.
pub fn cmdFloatKey(ed: *Editor, ev: KeyEvent) bool {
    if (ed.cmd.window == null or ed.window != ed.cmd.window.?) return false;
    // Telling Claude: Enter sends while typing too (Shift- or Alt-Enter is
    // a new line; Enter still takes a completion that is showing).
    // A `/` first in the box: Claude's slash commands, to pick from.
    if (ed.cmd.purpose == .claude and ed.mode == .insert and ed.pending_len == 0 and ed.text().len() == 0 and
        ev.key == .codepoint and ev.key.codepoint == '/' and !ev.mods.ctrl and !ev.mods.alt)
    {
        const claude_chat = @import("claude_chat.zig");
        const known = if (ed.chat) |c| c.commands.len > 0 else false;
        if (known) {
            closeCommandEditor(ed);
            claude_chat.menu(ed, .commands) catch |err| ed.failed("list Claude's commands", err);
            return true;
        }
    }
    // A one-line prompt (a name, a path): Enter answers while typing too.
    const one_line_prompt = if (ed.cmd.prompt) |sp| sp.kind.oneLine() else false;
    if (one_line_prompt and ed.mode == .insert and ed.pending_len == 0 and
        ev.key == .special and ev.key.special == .enter and !ev.mods.any())
    {
        if (completion_ops.completionShown(ed) != null) return false;
        ed.setMode(.normal);
    } else if ((ed.cmd.purpose == .claude or ed.cmd.purpose == .claude_inline) and ed.mode == .insert and ed.pending_len == 0 and
        ev.key == .special and ev.key.special == .enter and !ev.mods.ctrl)
    {
        if (ev.mods.shift or ev.mods.alt) {
            ed.processKey(.{ .key = ev.key, .mods = .{} });
            return true;
        }
        if (completion_ops.completionShown(ed) != null) return false;
        ed.setMode(.normal);
    } else if (ed.mode != .normal or !ed.isIdle()) return false;
    if (ed.cursors.items.len > 0) return false; // <Esc> first drops extra cursors
    if (ev.mods.any() or ev.key != .special) return false;
    switch (ev.key.special) {
        .escape => closeCommandEditor(ed),
        .enter => {
            const cmd = commandEditorText(ed) catch return true;
            defer ed.gpa.free(cmd);
            const purpose = ed.cmd.purpose;
            const from = ed.cmd.from;
            ed.cmd.from = null;
            defer if (from) |f| ed.gpa.free(f);
            // A prompt's answer (empty too: the prompt says what that means).
            const parked = ed.cmd.prompt;
            ed.cmd.prompt = null;
            closeCommandEditor(ed);
            if (parked) |sp| {
                prompts.answerParked(ed, sp, cmd) catch |err| ed.setMessage(.err, "{s}", .{@errorName(err)});
                return true;
            }
            if (cmd.len == 0) return true;
            const one_line = std.mem.indexOfScalar(u8, cmd, '\n') == null;
            (switch (purpose) {
                .claude => claude_panel.tellClaude(ed, cmd),
                .claude_inline => @import("claude_inline.zig").start(ed, cmd),
                .run => startRun(ed, cmd),
                // The history is a line per command.
                .runner => if (one_line) runFromRunner(ed, cmd) else startRun(ed, cmd),
                .debug => debugging.edited(ed, from orelse cmd, cmd),
                .prompt => {},
            }) catch |err| ed.setMessage(.err, "could not run: {s}", .{@errorName(err)});
        },
        else => return false,
    }
    return true;
}

/// The code runner.s prompt, prefilled with the last command.
/// `SPC r`: the runner, a picker of this project's commands, newest
/// first (Enter runs the last one again); typing a new one runs that.
/// Otherwise: the multi-line command editor.
pub fn runPrompt(ed: *Editor, runner: bool) !void {
    if (!runner) return openCommandEditor(ed);
    try ed.openPicker(.runner, "");
}

/// This project's runner commands, newest first. The caller frees each
/// and the slice.
pub fn runnerHistory(ed: *Editor) ![][]u8 {
    const path = runMemoryPath(ed) orelse return ed.gpa.alloc([]u8, 0);
    const key = try runKey(ed);
    defer ed.gpa.free(key);
    return RunMemory.history(ed.gpa, ed.io, path, key);
}

/// Runs `cmd` as the runner's command: it goes to the front of the history.
pub fn runFromRunner(ed: *Editor, command: []const u8) !void {
    const cmd = std.mem.trim(u8, command, " \t");
    if (cmd.len == 0) return;
    ed.runner.split = false; // (`runWithShell` sets it after)
    if (runMemoryPath(ed)) |path| {
        const key = try runKey(ed);
        defer ed.gpa.free(key);
        RunMemory.save(ed.gpa, ed.io, path, key, cmd);
    }
    try runOrDebug(ed, cmd);
}

/// Runs `cmd`, under gdb when this project has breakpoints (and they're on)
/// and gdb can run it; else as usual.
pub fn runOrDebug(ed: *Editor, cmd: []const u8) !void {
    if (!debugging.hasBreakpoints(ed) or !sources.onPath(ed.io, "gdb")) return startRun(ed, cmd);
    switch (try debug_plan.plan(ed.gpa, cmd)) {
        .plan => |p| p.deinit(ed.gpa),
        .unsupported => |why| {
            try startRun(ed, cmd);
            ed.setMessage(.info, "ran without gdb ({s})", .{why});
            return;
        },
    }
    try debugging.debug(ed, cmd);
}

/// `x` / `dd` in the runner: forgets the selected command.
pub fn pickerForgetCommand(ed: *Editor) !void {
    const p = ed.picker orelse return;
    if (p.kind != .runner) return;
    p.sync();
    const item = p.itemAt(p.selected) orelse return;
    const path = runMemoryPath(ed) orelse return;
    const key = try runKey(ed);
    defer ed.gpa.free(key);
    RunMemory.forget(ed.gpa, ed.io, path, key, item.text);
    try p.restart(null);
    ed.mode = .picker_normal;
}

/// `SPC ;`: a one-off shell command, in the command editor (empty, typing;
/// Esc then Enter runs it). What runs isn't remembered as the project's
/// runner command (`SPC r`).
pub fn shellPrompt(ed: *Editor) !void {
    try openCommandEditor(ed);
}

pub fn runMemoryPath(ed: *Editor) ?[]const u8 {
    if (ed.runner.memory_path == null) ed.runner.memory_path = RunMemory.defaultPath(ed.gpa);
    return ed.runner.memory_path;
}

/// What the runner's history is kept under: the current file's project,
/// else (a file in no project) its folder, so a file elsewhere doesn't
/// borrow the commands of whatever project you were in before. No file: the
/// current project. The caller frees it.
pub fn runKey(ed: *Editor) ![]u8 {
    return runKeyFor(ed, ed.buffer);
}

/// `runKey` for buffer `b`'s file. The caller frees it.
fn runKeyFor(ed: *Editor, b: *const Buffer) ![]u8 {
    if (b.project) |p| return ed.gpa.dupe(u8, p.root);
    if (b.path) |path| {
        const abs = try ed.absolutePath(path);
        defer ed.gpa.free(abs);
        return ed.gpa.dupe(u8, std.fs.path.dirname(abs) orelse abs);
    }
    return ed.gpa.dupe(u8, project_ops.projectRoot(ed));
}

/// The run on save: one command per project (kept like the runner's, in
/// `on-save-commands`) that runs in the popup each time you save a file of
/// that project. `w` in `SPC r` sets it, or turns it off.
fn onSavePath(ed: *Editor) ?[]u8 {
    const runs = runMemoryPath(ed) orelse return null;
    return std.fs.path.join(ed.gpa, &.{ std.fs.path.dirname(runs) orelse ".", "on-save-commands" }) catch null;
}

/// The command that runs when `b` is saved, if its project has one. Caller
/// frees.
pub fn onSaveCommand(ed: *Editor, b: *const Buffer) ?[]u8 {
    const path = onSavePath(ed) orelse return null;
    defer ed.gpa.free(path);
    const key = runKeyFor(ed, b) catch return null;
    defer ed.gpa.free(key);
    return RunMemory.load(ed.gpa, ed.io, path, key);
}

/// `c` in `SPC r`: asks for the command that runs after each save here,
/// the one there is now in the box.
pub fn askOnSave(ed: *Editor) void {
    const now = onSaveCommand(ed, ed.buffer);
    defer if (now) |c| ed.gpa.free(c);
    prompts.startSearch(ed, true, .run_on_save);
    if (now) |c| ed.search_prompt.?.input.set(ed.gpa, c) catch {};
}

/// The command was typed: it runs on each save in this project, replacing
/// the one that did; empty, nothing does.
pub fn finishOnSave(ed: *Editor) !void {
    const raw = try git_ops.takePromptText(ed) orelse return;
    defer ed.gpa.free(raw);
    try setOnSave(ed, std.mem.trim(u8, raw, " \t"));
}

/// `C` in `SPC r`: nothing runs on save here any more.
pub fn clearOnSave(ed: *Editor) !void {
    try setOnSave(ed, "");
}

/// This project's on-save command becomes `cmd` (empty: none).
fn setOnSave(ed: *Editor, cmd: []const u8) !void {
    const path = onSavePath(ed) orelse return ed.setMessage(.err, "no state folder ($HOME is not set)", .{});
    defer ed.gpa.free(path);
    const key = try runKeyFor(ed, ed.buffer);
    defer ed.gpa.free(key);
    if (RunMemory.load(ed.gpa, ed.io, path, key)) |old| {
        defer ed.gpa.free(old);
        RunMemory.forget(ed.gpa, ed.io, path, key, old);
    }
    if (cmd.len == 0) return ed.setMessage(.info, "nothing runs on save now", .{});
    RunMemory.save(ed.gpa, ed.io, path, key, cmd);
    ed.setMessage(.info, "on save: {s}", .{cmd});
}

/// After `b` is saved: its project's on-save command, in the popup.
pub fn runOnSave(ed: *Editor, b: *const Buffer) void {
    const cmd = onSaveCommand(ed, b) orelse return;
    defer ed.gpa.free(cmd);
    startRunThen(ed, cmd, false) catch |err| ed.setMessage(.err, "on save: could not run \"{s}\": {s}", .{ cmd, @errorName(err) });
}

/// The remembered runner command for here. Caller frees.
pub fn loadRunnerCommand(ed: *Editor) ?[]u8 {
    const path = runMemoryPath(ed) orelse return null;
    const key = runKey(ed) catch return null;
    defer ed.gpa.free(key);
    return RunMemory.load(ed.gpa, ed.io, path, key);
}

pub const libcSetenv = @extern(*const fn ([*:0]const u8, [*:0]const u8, c_int) callconv(.c) c_int, .{ .name = "setenv" });

/// Ctrl-Enter in a SQL file: the statement's rows in the results picker.
/// With `whole` (the command picker's "Run the whole SQL file") the file
/// as a script. SQL against the project's database,
/// the results in the run popup: the statement at the cursor, the selected
/// lines in visual mode, or the whole file.
pub fn runSql(ed: *Editor, whole: bool) !void {
    const lang = if (ed.buffer.syntax) |syn| syn.lang.name else "";
    if (!std.mem.eql(u8, lang, "sql")) return ed.setMessage(.info, "not a SQL file", .{});
    const t = ed.text();
    const all = t.slice(0, t.len());
    const statement: []const u8 = if (ed.mode == .visual) blk: {
        const first = t.lineOf(@min(ed.view.anchor, ed.view.cursor));
        const last = t.lineOf(@max(ed.view.anchor, ed.view.cursor));
        code_motion.exitVisual(ed);
        break :blk t.slice(t.lineStart(first), t.lineEnd(last));
    } else if (whole) all else blk: {
        const here = sql.statementAt(all, ed.view.cursor);
        if (std.mem.trim(u8, here, " \t\r\n;").len > 0) break :blk here;
        // Just after a statement's `;` (it was typed a moment ago, or the
        // cursor is at its line's end): that statement.
        var p = ed.view.cursor;
        while (p > 0 and std.ascii.isWhitespace(all[p - 1])) p -= 1;
        break :blk if (p > 0 and all[p - 1] == ';') sql.statementAt(all, p - 1) else here;
    };
    if (std.mem.trim(u8, statement, " \t\r\n;").len == 0) return ed.setMessage(.info, "no statement here", .{});
    const folder = try after_typing.fileFolder(ed);
    defer ed.gpa.free(folder);
    const found = sql.findUrl(ed.gpa, ed.io, folder, ed.cwd) orelse
        return ed.setMessage(.err, "no database: set ZILE_DATABASE_URL (environment, or a .env above the file)", .{});
    defer ed.gpa.free(found.url);
    defer ed.gpa.free(found.from);
    const shown = try sql.redact(ed.gpa, found.url);
    defer ed.gpa.free(shown);
    const client = sql.clientFor(found.url) orelse
        return ed.setMessage(.err, "can't run SQL on {s} (postgres:// or sqlite: URLs)", .{shown});
    // A statement: in the background, its rows in the results picker. (The
    // whole file is a script: its output scrolls by in the run popup.)
    if (!whole) return startSqlStatement(ed, found.url, statement, shown);
    // The database by the environment, so a password stays out of the
    // command line (and out of messages).
    const target = try ed.gpa.dupeSentinel(u8, client.target, 0);
    defer ed.gpa.free(target);
    _ = libcSetenv("ZILE_DB", target, 1);
    const cmd = try sql.command(ed.gpa, client.client, statement);
    defer ed.gpa.free(cmd);
    try startRun(ed, cmd);
    // Tables may change: completion reloads them once it has run.
    for ([_][]const u8{ "create", "alter", "drop", "rename" }) |w| {
        if (motions.indexOfFold(statement, 0, w) != null) {
            ed.db.reload = true;
            ed.db.fresh = false;
        }
    }
    ed.setMessage(.info, "{s} on {s} (from {s})", .{ @tagName(client.client), shown, found.from });
}

pub fn startSqlStatement(ed: *Editor, url: []const u8, statement: []const u8, shown: []const u8) !void {
    if (ed.db.results) |old| {
        if (!old.done.load(.acquire)) return ed.setMessage(.info, "the last statement is still running", .{});
        // It looks at these rows.
        sql_ops.closeGrid(ed);
        old.destroy(ed.gpa);
        ed.db.results = null;
    }
    ed.db.results = try sql.Results.start(ed.gpa, ed.io, url, statement, ed.wake_fn);
    ed.db.results_seen = false;
    ed.setMessage(.info, "running on {s}...", .{shown});
}

/// `SPC r .`: the runner's command again, without asking.
pub fn runAgain(ed: *Editor) !void {
    const cmd = loadRunnerCommand(ed) orelse return runPrompt(ed, true);
    defer ed.gpa.free(cmd);
    try splitShellAgain(ed);
    try runOrDebug(ed, cmd);
}

/// A run started with a terminal, run again, gets it again (leaving it
/// ended the run with it).
fn splitShellAgain(ed: *Editor) !void {
    if (ed.runner.split and ed.shell == null) ed.shell = try spawnTerminal(ed, &.{Pty.userShell()});
}

pub fn rerun(ed: *Editor) !void {
    // A debug run (or its build, which may have failed) again: all of it.
    if (ed.runner.debug) if (ed.dbg.command) |dc| {
        const cmd = try ed.gpa.dupe(u8, dc);
        defer ed.gpa.free(cmd);
        return if (ed.dbg.by_program) debugging.pickProgram(ed, cmd) else debugging.start(ed, cmd);
    };
    const cmd = try ed.gpa.dupe(u8, ed.runner.command orelse return);
    defer ed.gpa.free(cmd);
    try splitShellAgain(ed);
    try startRun(ed, cmd);
}

/// Saves open files, then runs `cmd` through the user's shell in the popup
/// (replacing the previous run, stopping it if it is still going).
pub fn startRun(ed: *Editor, cmd: []const u8) !void {
    return startRunThen(ed, cmd, true);
}

/// `startRun`, saving the open files first or not (the run on save: only
/// what you saved is saved).
fn startRunThen(ed: *Editor, cmd: []const u8, save_first: bool) !void {
    // A run replaces the debugging session (its terminal is the popup's).
    debugging.end(ed);
    debugging.cancelSearch(ed);
    if (ed.dbg.plan) |pl| pl.deinit(ed.gpa);
    ed.dbg.plan = null;
    if (save_first) for (ed.buffers.items) |b| if (b.modified and b.path != null) {
        // Not run on what isn't saved: it isn't what you see.
        _ = b.save(ed.gpa, ed.io) catch |err|
            return ed.setMessage(.err, "not run: could not save \"{s}\": {s}", .{ b.displayName(), @errorName(err) });
        if (lsp_ops.lspFor(ed, b)) |l| l.didSave(b);
    };
    const owned = try ed.gpa.dupe(u8, cmd);
    errdefer ed.gpa.free(owned);
    const folder = try commandFolder(ed);
    errdefer ed.gpa.free(folder);
    // The old run ends first, all of it: a server still running would hold
    // the port the new one wants (AddressInUse).
    if (ed.run) |old| {
        old.destroy();
        ed.run = null;
    }
    const t = try spawnTerminalIn(ed, &.{ Pty.userShell(), "-c", cmd }, folder);
    if (ed.runner.command) |old| ed.gpa.free(old);
    if (ed.runner.root_owned) |old| ed.gpa.free(old);
    ed.run = t;
    ed.runner.command = owned;
    // Paths in its output (errors) are relative to here.
    ed.runner.root_owned = folder;
    ed.runner.root = folder;
    ed.runner.started = Io.Timestamp.now(ed.io, .awake);
    ed.runner.reported = false;
    ed.runner.stopped = false;
    ed.runner.debug = false;
    ed.dbg.outcome = null;
    ed.popup = .run;
}

/// `y` / `Y` in a finished run: its errors (from the first `error:` line
/// on) or, with `all` or when there are none, the whole output, to the
/// clipboard.
pub fn yankRunOutput(ed: *Editor, t: *Terminal, all: bool) void {
    const out = t.copyOutput(ed.gpa) catch return;
    defer ed.gpa.free(out);
    var body: []const u8 = std.mem.trimEnd(u8, out, " \t\r\n");
    // Our own "exited" line at the end is not part of the output.
    if (std.mem.lastIndexOfScalar(u8, body, '\n')) |nl| {
        if (std.mem.indexOf(u8, body[nl..], "exited ") != null) body = std.mem.trimEnd(u8, body[0..nl], " \t\r\n");
    }
    var errors_only = false;
    // Zig/C/TS write `error:`, Rust `error[E0425]:`.
    const first_error: ?usize = blk: {
        const a = std.mem.indexOf(u8, body, "error:");
        const b = std.mem.indexOf(u8, body, "error[");
        if (a != null and b != null) break :blk @min(a.?, b.?);
        break :blk a orelse b;
    };
    if (!all) if (first_error) |at| {
        const line = if (std.mem.lastIndexOfScalar(u8, body[0..at], '\n')) |nl| nl + 1 else 0;
        body = body[line..];
        errors_only = true;
    };
    if (body.len == 0) return ed.setMessage(.info, "no output to yank", .{});
    ed.registers.store(null, .yank, body, false) catch return;
    ed.setMessage(.info, "yanked the run's {s} ({d} lines)", .{
        if (errors_only) "errors" else "output",
        std.mem.count(u8, body, "\n") + 1,
    });
}

/// Finds `path:line:col` errors in the finished run's output.
pub fn collectRunErrors(ed: *Editor, t: *Terminal) void {
    for (ed.runner.errors.items) |e| e.deinit(ed.gpa);
    ed.runner.errors.clearRetainingCapacity();
    const out = t.copyOutput(ed.gpa) catch return;
    defer ed.gpa.free(out);
    // Paths in the output are relative to where the command ran.
    const S = struct {
        fn exists(e: *Editor, path: []const u8) bool {
            if (std.fs.path.isAbsolute(path)) return formatting.fileExists(e, path);
            var buf: [Io.Dir.max_path_bytes]u8 = undefined;
            const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{ e.runner.root, path }) catch return false;
            return formatting.fileExists(e, full);
        }
    };
    run_errors_mod.parse(ed.gpa, out, ed, S.exists, &ed.runner.errors) catch {};
    for (ed.runner.errors.items) |*e| if (!std.fs.path.isAbsolute(e.path)) {
        const full = std.fs.path.join(ed.gpa, &.{ ed.runner.root, e.path }) catch continue;
        ed.gpa.free(e.path);
        e.path = full;
    };
}
