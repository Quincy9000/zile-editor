//! Where a key goes: the panels and popups that take keys first, then the
//! keymap (counts, registers, pending keys, `.` capture, macros), then the
//! text of insert mode and the prompts. Key notation (`feed`, tests and
//! macros) comes in here too. `Editor` re-exports what is called on it.

const std = @import("std");
const Editor = @import("../Editor.zig");
const KeyEvent = Editor.KeyEvent;
const Registers = @import("../editing/Registers.zig");
const after_typing = @import("after_typing.zig");
const ai_fill = @import("ai_fill.zig");
const ai_ghost = @import("ai_ghost.zig");
const claude_chat = @import("claude_chat.zig");
const claude_panel = @import("claude_panel.zig");
const code_motion = @import("code_motion.zig");
const color_wheel = @import("color_wheel.zig");
const commands = @import("../commands.zig");
const compare = @import("compare.zig");
const completion_ops = @import("completion_ops.zig");
const git_ops = @import("git_ops.zig");
const indenting = @import("indenting.zig");
const insert_keys = @import("insert_keys.zig");
const jumplist = @import("jumplist.zig");
const keys = @import("../input/keys.zig");
const multicursor = @import("multicursor.zig");
const pads = @import("pads.zig");
const pairs = @import("../editing/pairs.zig");
const picker_query = @import("picker_query.zig");
const prompts = @import("prompts.zig");
const row_model = @import("row_model.zig");
const run_popup = @import("run_popup.zig");
const side_float = @import("side_float.zig");
const signature_help = @import("signature_help.zig");
const snippet_ops = @import("snippet_ops.zig");
const sql_ops = @import("sql_ops.zig");
const state_files = @import("state_files.zig");
const tags = @import("../editing/tags.zig");

pub fn handleKey(ed: *Editor, ev: KeyEvent) void {
    rememberKey(ed, ev);
    routeKey(ed, ev);
    picker_query.selectionAfterPicker(ed);
    run_popup.keepPromptOneLine(ed);
    // A boxed prompt the key opened (wherever it went: the scratch pads,
    // a picker) is answered in a vim window, before the next key.
    prompts.promptToEditor(ed);
}

fn routeKey(ed: *Editor, ev: KeyEvent) void {
    if (color_wheel.colorKey(ed, ev)) return;
    if (run_popup.popupKey(ed, ev)) return;
    if (sql_ops.gridKey(ed, ev)) return;
    if (run_popup.cmdFloatKey(ed, ev)) return;
    if (side_float.key(ed, ev)) return;
    if (ed.macro.register == null and compare.key(ed, ev)) return;
    if (panelKey(ed, claude_chat.key, ev)) return;
    if (panelKey(ed, pads.key, ev)) return;
    if (ed.macro.register != null) ed.macro.keys.append(ed.gpa, ev) catch {};
    ed.processKey(ev);
    // Macro playback and `.` queue keys; a runaway macro (one that calls
    // itself) is cut off.
    var budget: usize = 100_000;
    while (ed.queue.items.len > 0) : (budget -= 1) {
        if (budget == 0) {
            ed.queue.clearRetainingCapacity();
            ed.setMessage(.err, "macro stopped: too many keys (recursive macro?)", .{});
            break;
        }
        ed.processKey(ed.queue.orderedRemove(0));
    }
}

/// A side panel's key (true: it was the panel's). What failed is said.
fn panelKey(ed: *Editor, comptime key: fn (*Editor, KeyEvent) anyerror!bool, ev: KeyEvent) bool {
    return key(ed, ev) catch |err| {
        ed.setMessage(.err, "error: {s}", .{@errorName(err)});
        return true;
    };
}

fn rememberKey(ed: *Editor, ev: KeyEvent) void {
    if (ed.recent_len == ed.recent_keys.len) {
        std.mem.copyForwards(KeyEvent, ed.recent_keys[0 .. ed.recent_len - 1], ed.recent_keys[1..ed.recent_len]);
        ed.recent_len -= 1;
    }
    ed.recent_keys[ed.recent_len] = ev;
    ed.recent_len += 1;
}

/// Feeds a key notation string, e.g. "ihello<Esc>". For tests and scripting.
/// `<cmd:name>` runs command `name` (tests: commands that have no key of
/// their own, being a row or an action in a picker).
pub fn feed(ed: *Editor, notation: []const u8) keys.ParseError!void {
    var i: usize = 0;
    while (i < notation.len) {
        if (std.mem.startsWith(u8, notation[i..], "<cmd:")) {
            const close = std.mem.indexOfScalarPos(u8, notation, i, '>') orelse return error.InvalidNotation;
            const cmd = commands.find(notation[i + 5 .. close]) orelse return error.InvalidNotation;
            ed.runCommand(cmd) catch |err| ed.setMessage(.err, "error: {s}", .{@errorName(err)});
            prompts.promptToEditor(ed);
            // As a key would end: the undo step closes, the view follows.
            ed.afterKey();
            ed.scrollToCursor();
            i = close + 1;
            continue;
        }
        const end = try notationKeyEnd(notation, i);
        var buf: [1]KeyEvent = undefined;
        const seq = try keys.parseSequence(notation[i..end], &buf);
        ed.handleKey(seq[0]);
        i = end;
    }
}

/// End of the single key notation starting at `i` ("x", "<C-w>", "é").
fn notationKeyEnd(notation: []const u8, i: usize) keys.ParseError!usize {
    if (notation[i] == '<') {
        if (std.mem.indexOfScalarPos(u8, notation, i, '>')) |close| return close + 1;
        return error.InvalidNotation;
    }
    const n = std.unicode.utf8ByteSequenceLength(notation[i]) catch return error.InvalidNotation;
    return @min(i + n, notation.len);
}

/// Queues key notation to run before new input (`count` times), ahead of
/// anything already queued so nested macros run in order.
pub fn queueNotation(ed: *Editor, notation: []const u8, count: usize) !void {
    var parsed: std.ArrayList(KeyEvent) = .empty;
    defer parsed.deinit(ed.gpa);
    for (0..count) |_| {
        var i: usize = 0;
        while (i < notation.len) {
            const end = try notationKeyEnd(notation, i);
            var buf: [1]KeyEvent = undefined;
            const seq = try keys.parseSequence(notation[i..end], &buf);
            try parsed.append(ed.gpa, seq[0]);
            i = end;
        }
    }
    try ed.queue.insertSlice(ed.gpa, 0, parsed.items);
}

pub fn processKey(ed: *Editor, ev: KeyEvent) void {
    // Ghost rows must reflect the latest edits (macros and `.` replay many
    // keys between frames). Cheap when nothing changed.
    git_ops.updateGit(ed);
    // Hover text disappears on the next key.
    if (ed.hover) |h| {
        ed.gpa.free(h);
        ed.hover = null;
    }
    if (ed.mode != .insert and ed.mode != .picker and ed.mode != .picker_normal and ed.mode != .search and ed.showcmd_len < ed.showcmd.len) {
        ed.showcmd[ed.showcmd_len] = ev;
        ed.showcmd_len += 1;
    }
    // To notice a deletion in insert mode (completion follows it).
    const buffer_before = ed.buffer;
    const len_before = ed.text().len();
    const multi = ed.cursors.items.len > 0;
    if (multi) {
        if (ed.multi.keys.items.len == 0) {
            ed.multi.start = .{ .mode = ed.mode, .visual_line = ed.visual.line, .version = ed.buffer.edit_version };
            ed.multi.once = false;
        }
        ed.multi.keys.append(ed.gpa, ev) catch {};
    }
    const typing = ed.mode == .insert;
    ed.handleKeyInner(ev) catch |err| {
        ed.setMessage(.err, "error: {s}", .{@errorName(err)});
        ed.resetCommand();
    };
    if (multi) multicursor.multiAfterKey(ed);
    // (After the other cursors had the key too: they are matches until then.)
    if (ed.mode != .visual) ed.multi.matches_selected = false;
    // A boxed prompt it opened is answered in a vim window.
    prompts.promptToEditor(ed);
    ed.afterKey();
    // Autosave: what was just typed is written when insert mode is left
    // (after the undo step is closed, so the file isn't "modified" still).
    if (typing and ed.mode == .normal and ed.buffer == buffer_before) state_files.autosave(ed, ed.buffer);
    row_model.clampToFolds(ed);
    // Typing text (insert mode, a prompt) isn't a pending command.
    if (ed.mode == .insert or ed.mode == .search) ed.showcmd_len = 0;
    if (ed.completion != null) completion_ops.refreshCompletion(ed) catch after_typing.closeCompletion(ed);
    if (ed.mode == .insert and ed.buffer == buffer_before and ed.text().len() < len_before) completion_ops.afterDeleted(ed);
    if (ed.mode != .insert) {
        ed.completion_asked = null;
        signature_help.closeSignature(ed);
        snippet_ops.endSnippet(ed);
    }
    ai_fill.afterKey(ed);
    ai_ghost.updateAi(ed);
    ed.scrollToCursor();
}

/// Nothing half-typed: no pending keys, count, register, operator or argument.
pub fn isIdle(ed: *const Editor) bool {
    return ed.mode != .insert and ed.mode != .operator and ed.mode != .search and ed.pending_len == 0 and ed.count == 0 and
        ed.register == null and !ed.awaiting_register and ed.awaiting_char == null;
}

/// Ends a command: commits the undo group and finishes dot-repeat capture.
pub fn afterKey(ed: *Editor) void {
    // A renamed tag's partner follows as you type, in the same undo step.
    tags.sync(ed);
    if (!ed.isIdle()) return;
    ed.command_seq +%= 1;
    const b = ed.buffer;
    b.history.commit(ed.gpa) catch {};
    b.modified = b.history.isModified();
    if (ed.dot.capturing) {
        if (ed.dot.repeatable) {
            ed.dot.last.clearRetainingCapacity();
            ed.dot.last.appendSlice(ed.gpa, ed.dot.keys.items) catch {};
            ed.dot.last_count = ed.dot.count;
            ed.find.dot = false;
            ed.snipe.dot = false;
        }
        ed.dot.capturing = false;
    }
    ed.showcmd_len = 0;
}

/// Abandons a half-typed command (after an error or <Esc>).
pub fn resetCommand(ed: *Editor) void {
    ed.pending_len = 0;
    ed.count = 0;
    ed.register = null;
    ed.awaiting_register = false;
    ed.awaiting_char = null;
    ed.dot.repeatable = false;
    if (ed.mode == .operator) ed.setMode(.normal);
    ed.op = null;
}

pub fn handleKeyInner(ed: *Editor, ev: KeyEvent) !void {
    // A message stays up until the next command starts.
    if (ed.isIdle() and ed.mode != .picker and ed.mode != .picker_normal) ed.clearMessage();

    // `"x`: the register for the next command.
    if (ed.awaiting_register) {
        ed.awaiting_register = false;
        if (ev.text()) |cp| if (Registers.isValidName(cp)) {
            ed.register = @intCast(cp);
            return;
        };
        return ed.resetCommand();
    }

    // Insert mode's Ctrl-v / Ctrl-k / Ctrl-r: the keys they wait for.
    if (ed.mode == .insert and ed.insert.pending != .none) {
        if (try insert_keys.pendingKey(ed, ev)) {
            if (ed.dot.capturing) try ed.dot.keys.append(ed.gpa, ev);
            insert_keys.typedTo(ed);
            return;
        }
    }

    // A picker's actions: Ctrl keys in either mode; in normal mode its
    // letters (and a menu's row keys), then vim keys edit the query.
    if ((ed.mode == .picker or ed.mode == .picker_normal) and try picker_query.openInKey(ed, ev)) return;
    if ((ed.mode == .picker or ed.mode == .picker_normal) and try picker_query.pickerCtrlAction(ed, ev)) return;
    if (ed.mode == .picker_normal and try picker_query.pickerQueryKey(ed, ev)) return;

    // The character argument of f/t/r/q/@.
    if (ed.awaiting_char) |a| {
        ed.awaiting_char = null;
        const cp = ev.text() orelse return ed.resetCommand();
        if (ed.dot.capturing) try ed.dot.keys.append(ed.gpa, ev);
        return a.cmd.run(.{ .ed = ed, .count = a.count, .has_count = a.has_count, .register = a.register, .char = cp });
    }

    // On the matches `s` selected: i / a / o / O type at each of them.
    if (ed.mode == .visual and ed.multi.matches_selected and ed.pending_len == 0 and ed.count == 0) {
        if (ev.text()) |cp| if (try multicursor.matchKey(ed, cp)) return;
    }

    // On a rewrite or a proposed change: Enter takes it, Esc drops it.
    if (ed.mode == .normal and ed.pending_len == 0 and ed.count == 0 and !ev.mods.any() and ev.key == .special) {
        const k = ev.key.special;
        if ((k == .enter or k == .escape) and claude_panel.proposalKey(ed, k == .enter)) return;
    }

    const commandish = ed.mode == .normal or ed.mode == .visual or ed.mode == .operator;
    const plain = !ev.mods.blocksText() and ev.key == .codepoint;
    if (commandish and ed.pending_len == 0 and plain) {
        const cp = ev.key.codepoint;
        // Counts: "3w", "d2w". A leading 0 is the line_start motion.
        if ((cp >= '1' and cp <= '9') or (cp == '0' and ed.count > 0)) {
            ed.count = ed.count *| 10 +| (cp - '0');
            if (ed.dot.capturing and ed.mode == .operator) try ed.dot.keys.append(ed.gpa, ev);
            return;
        }
        if (cp == '"' and ed.mode != .operator) {
            ed.awaiting_register = true;
            return;
        }
        // `Q` while recording stops the recording.
        if (cp == 'Q' and ed.mode == .normal and ed.macro.register != null) return code_motion.stopMacro(ed);
    }

    // Start capturing a possible change for `.`.
    if (ed.mode == .normal and !ed.dot.capturing and !ed.multi.replaying and ed.pending_len == 0) {
        ed.dot.capturing = true;
        ed.dot.repeatable = false;
        ed.dot.count = ed.count;
        ed.dot.keys.clearRetainingCapacity();
    }
    if (ed.dot.capturing) try ed.dot.keys.append(ed.gpa, ev);

    if (ed.pending_len == ed.pending.len) ed.pending_len = 0;
    ed.pending[ed.pending_len] = ev;
    ed.pending_len += 1;
    const seq = ed.pending[0..ed.pending_len];

    switch (ed.keymap.lookup(ed.mode, seq)) {
        .prefix => return,
        .command => |cmd| try runBound(ed, cmd, seq),
        .none => if (try unbound(ed, ev, seq)) return ed.handleKeyInner(ev),
    }
}

/// Runs the command `seq` is bound to, with the count and register typed
/// before it.
fn runBound(ed: *Editor, cmd: *const commands.Command, seq: []const KeyEvent) !void {
    var count = ed.count;
    var has_count = count != 0;
    // In operator-pending mode the counts multiply: 2d3w = 6 words.
    if (ed.mode == .operator) if (ed.op) |op| if (op.has_count) {
        count = @max(count, 1) * op.count;
        has_count = true;
    };
    const register = ed.register;
    // The command editor holds its own scratch buffer: leader menus
    // (buffers, windows, files...) would pull it out from under it.
    if (ed.cmd.window != null and seq[0].key == .codepoint and seq[0].key.codepoint == ' ') {
        ed.resetCommand();
        return ed.setMessage(.info, "close the command editor first (<Esc> in normal mode)", .{});
    }
    // Leader menus, undo, `.` and the like act once, not per cursor.
    if (cmd.jump and !ed.multi.replaying and (ed.mode == .normal or ed.mode == .visual)) {
        jumplist.pushJump(ed);
        if (cmd.in_view) ed.center_from = null;
    }
    if (cmd.once or (seq[0].key == .codepoint and seq[0].key.codepoint == ' ')) ed.multi.once = true;
    ed.pending_len = 0;
    ed.count = 0;
    ed.register = null;
    if (ed.buffer.read_only and cmd.repeat) {
        ed.resetCommand();
        return ed.setMessage(.info, "this is read-only: y copies{s}", .{""});
    }
    if (ed.ghost != null and !cmd.ghost) {
        // Ghost lines are read-only; other commands act on the text.
        if (cmd.repeat or ed.mode == .operator) {
            ed.resetCommand();
            return ed.setMessage(.err, "ghost lines are read-only: yy copies, SPC g r restores", .{});
        }
        ed.ghost = null;
        if (ed.mode == .visual) code_motion.exitVisual(ed);
    }
    if (cmd.repeat) ed.dot.repeatable = true;
    Editor.stepping.note(ed, cmd);
    ed.find.shown = false;
    // A `0` is only Ctrl-d's when nothing came between them.
    if (ed.mode == .insert and !std.mem.eql(u8, cmd.name, "insert_dedent")) ed.insert.zero = null;
    if (cmd.takes_char) {
        ed.awaiting_char = .{ .cmd = cmd, .count = @max(count, 1), .has_count = has_count, .register = register };
        return;
    }
    if (ed.toolMissing(cmd)) return;
    const typing = ed.mode == .insert;
    const version = ed.buffer.edit_version;
    try cmd.run(.{
        .ed = ed,
        .count = @max(count, 1),
        .has_count = has_count,
        .register = register,
    });
    // What the command that begins an insert puts in itself (the new
    // line of `o`) isn't something typed.
    if (!typing and ed.mode == .insert and !ed.multi.replaying) ed.insert.typed.clearRetainingCapacity();
    if (typing and ed.mode == .insert and ed.buffer.edit_version != version) insert_keys.typedTo(ed);
    // A sticky command keeps its menu open: the prefix stays typed.
    if (cmd.sticky and seq.len > 1 and ed.mode == .normal) {
        ed.pending_len = seq.len - 1;
        ed.sticky_menu = true;
        // The typed-keys indicator shows the menu we're in.
        const n = @min(ed.pending_len, ed.showcmd.len);
        @memcpy(ed.showcmd[0..n], ed.pending[0..n]);
        ed.showcmd_len = n;
    } else ed.sticky_menu = false;
}

/// A key bound to nothing (after the keys before it): text in insert mode and
/// the prompts, else dropped. True when the key should be taken again from
/// the top, the keys before it dropped (a sticky menu left, `vi<Esc>`).
fn unbound(ed: *Editor, ev: KeyEvent, seq: []const KeyEvent) !bool {
    // A key the open (sticky) menu doesn't have leaves it and then
    // acts as usual.
    if (ed.sticky_menu and seq.len > 1) {
        ed.sticky_menu = false;
        ed.pending_len = 0;
        ed.count = 0;
        return true;
    }
    // <Esc> after a half-typed combo (`vi<Esc>`) drops it and then is
    // the mode's own <Esc>: visual mode ends.
    const escape = ev.key == .special and ev.key.special == .escape and !ev.mods.any();
    if (escape and seq.len > 1 and (ed.mode == .normal or ed.mode == .visual or ed.mode == .operator)) {
        ed.pending_len = 0;
        ed.count = 0;
        return true;
    }
    ed.pending_len = 0;
    ed.count = 0;
    // Unbound keys in insert and picker modes are text, including any
    // keys held back as a possible multi-key binding prefix.
    switch (ed.mode) {
        .normal, .visual => ed.register = null,
        .operator => ed.resetCommand(),
        .insert => for (seq) |k| if (k.text()) |cp| {
            if (ed.insert.over.on) {
                try insert_keys.overtype(ed, cp);
                insert_keys.typedTo(ed);
                continue;
            }
            try snippet_ops.snippetTypeOver(ed);
            if (!try tags.typed(ed, cp) and !try pairs.typed(ed, cp)) try ed.insertCodepoint(cp);
            ed.insert.zero = if (cp == '0') ed.view.cursor else null;
            if (cp == '}' or cp == ')' or cp == ']') try indenting.dedentCloser(ed);
            insert_keys.typedTo(ed);
            after_typing.afterTyped(ed, cp);
        },
        // Unbound keys while moving through results do nothing.
        .picker_normal => {},
        .picker, .search => {
            if (seq.len == 1) if (seq[0].text()) |cp| if (try prompts.takeSnipeLabel(ed, cp)) return false;
            // A snipe with both its characters takes no third: a key that
            // is no match's label does nothing.
            if (prompts.snipeFull(ed)) return false;
            const input = prompts.activeInput(ed) orelse return false;
            for (seq) |k| if (k.text()) |cp| try input.insert(ed.gpa, cp);
            try prompts.inputChanged(ed);
        },
    }
    return false;
}
