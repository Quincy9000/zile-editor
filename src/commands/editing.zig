//! Editing in normal mode: paste, replace, move lines, join, numbers, case,
//! undo and redo, repeat, macros, formatting, and the syntax tree (grow the
//! selection, siblings, swaps).

const std = @import("std");
const Editor = @import("../Editor.zig");
const motions = @import("../core/motions.zig");
const operators = @import("../editing/operators.zig");
const Registers = @import("../editing/Registers.zig");
const formatting = @import("../editor/formatting.zig");
const code_motion = @import("../editor/code_motion.zig");
const block_visual = @import("../editor/block_visual.zig");
const prompts = @import("../editor/prompts.zig");

const cmds = @import("../commands.zig");
const Command = cmds.Command;
const Context = cmds.Context;
const Handler = cmds.Handler;

const quitWithoutSaving = @import("files.zig").quitWithoutSaving;

const down = @import("motions.zig").down;
const fail = @import("motions.zig").fail;
const ghostFind = @import("motions.zig").ghostFind;
const left = @import("motions.zig").left;
const repeatFind = @import("motions.zig").repeatFind;
const right = @import("motions.zig").right;
const rightInLine = @import("motions.zig").rightInLine;
const stepN = @import("motions.zig").stepN;
const up = @import("motions.zig").up;

const openPicker = @import("pickers.zig").openPicker;

const searchNextCmd = @import("search.zig").searchNextCmd;

pub const commands = [_]Command{
    .{ .name = "todo_tag", .doc = "Write a todo tag (TODO, FIXME...)", .run = openPicker(.todo_tags), .once = true },
    .{ .name = "paste_after", .doc = "Paste after", .run = pasteMode(false, false), .repeat = true },
    .{ .name = "paste_before", .doc = "Paste before", .run = pasteMode(true, false), .repeat = true },
    .{ .name = "paste_clipboard", .doc = "Paste the system clipboard", .run = pasteClipboard, .repeat = true },
    .{ .name = "paste_inline_after", .doc = "Paste inline after (a yanked line without its newline)", .run = pasteMode(false, true), .repeat = true },
    .{ .name = "paste_inline_before", .doc = "Paste inline before (a yanked line without its newline)", .run = pasteMode(true, true), .repeat = true },
    .{ .name = "replace_char", .doc = "Replace character", .run = replaceChar, .repeat = true, .takes_char = true },
    .{ .name = "shift_text_down", .doc = "Move line/selection down", .run = moveCmd(.down) },
    .{ .name = "shift_text_up", .doc = "Move line/selection up", .run = moveCmd(.up) },
    .{ .name = "shift_text_left", .doc = "Move line/selection left", .run = moveCmd(.left) },
    .{ .name = "shift_text_right", .doc = "Move line/selection right", .run = moveCmd(.right) },
    .{ .name = "join_lines", .doc = "Join lines", .run = joinLines, .repeat = true },
    .{ .name = "number_increment", .doc = "Add to the number at or after the cursor", .run = numberStep(1), .repeat = true },
    .{ .name = "number_decrement", .doc = "Subtract from the number at or after the cursor", .run = numberStep(-1), .repeat = true },
    .{ .name = "number_sequence_up", .doc = "Count up: +1, +2, +3... down the selected lines", .run = numberSequence(1) },
    .{ .name = "number_sequence_down", .doc = "Count down: -1, -2, -3... down the selected lines", .run = numberSequence(-1) },
    .{ .name = "toggle_case_char", .doc = "Toggle case of character", .run = toggleCaseChar, .repeat = true },
    .{ .name = "undo", .doc = "Undo", .run = undo, .once = true },
    .{ .name = "redo", .doc = "Redo", .run = redo, .once = true },
    .{ .name = "append_semicolon", .doc = "Add ; at the end of the line", .run = appendSemicolon },
    .{ .name = "select_last_change", .doc = "Select the last change or yank", .run = selectLastChange, .once = true },
    .{ .name = "reselect", .doc = "Select the last selection again", .run = reselect, .once = true },
    .{ .name = "insert_again_here", .doc = "Insert where insert mode was last left", .run = insertAgain, .repeat = true, .once = true },
    .{ .name = "change_older", .doc = "To the last change, then the ones before it", .run = goToChange(true), .once = true },
    .{ .name = "change_newer", .doc = "Back to the newer changes", .run = goToChange(false), .once = true },
    .{ .name = "repeat_change", .doc = "Repeat last change", .run = repeatChange, .once = true },
    .{ .name = "record_macro", .doc = "Record macro (Q again to stop; QQ quits without saving)", .run = recordMacro, .takes_char = true, .once = true },
    .{ .name = "play_macro", .doc = "Play macro (@@ for the last one)", .run = playMacro, .takes_char = true, .once = true },
    .{ .name = "format_buffer", .doc = "Format (file, or the selected lines)", .run = formatCmd, .once = true },

    // The syntax tree
    .{ .name = "grow_selection", .doc = "Select the next node up the syntax tree", .run = structureCmd(.grow), .once = true },
    .{ .name = "shrink_selection", .doc = "Back to the selection before growing it", .run = structureCmd(.shrink), .once = true },
    .{ .name = "next_sibling", .doc = "To the next sibling node (argument, statement, field...)", .run = structureCmd(.next) },
    .{ .name = "previous_sibling", .doc = "To the previous sibling node", .run = structureCmd(.previous) },
    .{ .name = "swap_next", .doc = "Swap the node with the next sibling (carry it right)", .run = structureCmd(.swap_next), .repeat = true },
    .{ .name = "swap_previous", .doc = "Swap the node with the previous sibling (carry it left)", .run = structureCmd(.swap_previous), .repeat = true },
    .{ .name = "next_function", .doc = "To the next function", .run = structureCmd(.function_next), .jump = true },
    .{ .name = "previous_function", .doc = "To the previous function", .run = structureCmd(.function_previous), .jump = true },
    .{ .name = "cycle_case", .doc = "Next case: snake_case, camelCase, PascalCase, SCREAMING_CASE, kebab-case", .run = structureCmd(.case), .repeat = true },
    .{ .name = "pick_register", .doc = "Registers (Enter pastes)", .run = openPicker(.registers), .once = true },
    .{ .name = "undo_history", .doc = "Undo history", .run = openPicker(.undo), .once = true },
};

/// `p` / `P`; `gp` / `gP` (`inline`): as text within the line, so a line
/// yanked whole goes inside `foo()` instead of below: without its newline
/// and its first line's indent.
fn pasteMode(comptime before: bool, comptime inline_: bool) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            const v = ed.registers.get(c.register) orelse return ed.setMessage(.err, "nothing to paste", .{});
            // Copy it: replacing a selection below may overwrite registers.
            const text = try ed.gpa.dupe(u8, if (inline_) inlineText(v.text) else v.text);
            defer ed.gpa.free(text);
            if (text.len == 0) return;
            const value: @TypeOf(v) = .{ .text = text, .linewise = v.linewise and !inline_, .block = v.block and !inline_ };
            if (ed.mode == .visual) {
                if (block_visual.active(ed)) {
                    try block_visual.apply(ed, .delete, '_');
                    if (value.block) return block_visual.paste(ed, value.text, v.block_width, c.count, true);
                    return operators.paste(ed, value, c.count, true, true);
                }
                // Replace the selection, keeping the pasted text in the register.
                const r = code_motion.visualRange(ed);
                code_motion.exitVisual(ed);
                try operators.apply(ed, .delete, r, '_');
                return operators.paste(ed, value, c.count, true, true);
            }
            if (value.block) return block_visual.paste(ed, value.text, v.block_width, c.count, before);
            try operators.paste(ed, value, c.count, before, !before);
        }
    }.run;
}

/// Ctrl+Shift+V: the system clipboard, put where typing would go (a prompt
/// or picker query, the text in insert mode), after the cursor in normal
/// mode, over the selection in visual. No register is read or written: `p`
/// keeps what it had.
fn pasteClipboard(c: Context) anyerror!void {
    const ed = c.ed;
    const read: ?[]u8 = if (ed.paste_text != null) null else if (ed.registers.clipboard) |cb| cb.get(ed.gpa) else null;
    defer if (read) |r| ed.gpa.free(r);
    const text: []const u8 = ed.paste_text orelse read orelse return ed.setMessage(.info, "the clipboard is empty", .{});
    if (text.len == 0) return;
    if (prompts.activeInput(ed)) |inp| {
        var it = std.unicode.Utf8View.initUnchecked(text).iterator();
        while (it.nextCodepoint()) |cp| if (cp != '\n' and cp != '\r') try inp.insert(ed.gpa, cp);
        return prompts.inputChanged(ed);
    }
    if (ed.mode == .insert) return ed.insertText(text);
    const value: Registers.Value = .{ .text = text, .linewise = text[text.len - 1] == '\n' };
    if (ed.mode == .visual) {
        if (block_visual.active(ed)) {
            try block_visual.apply(ed, .delete, '_');
        } else {
            const r = code_motion.visualRange(ed);
            code_motion.exitVisual(ed);
            try operators.apply(ed, .delete, r, '_');
        }
        return operators.paste(ed, value, c.count, true, true);
    }
    if (ed.mode != .normal) return;
    try operators.paste(ed, value, c.count, false, true);
}

/// Text for an inline paste: no leading indent, no trailing newline.
fn inlineText(text: []const u8) []const u8 {
    return std.mem.trimStart(u8, std.mem.trimEnd(u8, text, "\r\n"), " \t");
}

fn structureCmd(comptime action: enum { grow, shrink, next, previous, swap_next, swap_previous, function_next, function_previous, case }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            for (0..@max(c.count, 1)) |_| switch (action) {
                .grow => try code_motion.growSelection(ed),
                .shrink => code_motion.shrinkSelection(ed),
                .next => code_motion.siblingNode(ed, true),
                .previous => code_motion.siblingNode(ed, false),
                .swap_next => try code_motion.swapNode(ed, true),
                .swap_previous => try code_motion.swapNode(ed, false),
                .function_next => code_motion.functionJump(ed, true),
                .function_previous => code_motion.functionJump(ed, false),
                .case => try code_motion.cycleCase(ed),
            };
        }
    }.run;
}

fn replaceChar(c: Context) !void {
    _ = try operators.replaceChars(c.ed, c.char, c.count);
}

fn joinLines(c: Context) !void {
    const ed = c.ed;
    if (ed.mode == .visual) {
        const t = ed.text();
        const a = t.lineOf(ed.view.anchor);
        const b = t.lineOf(ed.view.cursor);
        code_motion.exitVisual(ed);
        ed.gotoLine(@min(a, b));
        return operators.join(ed, @max(a, b) - @min(a, b) + 1);
    }
    try operators.join(ed, c.count);
}

const MoveDir = enum { down, up, left, right };

fn moveCmd(comptime dir: MoveDir) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            if (c.ed.ghost != null) return;
            for (0..c.count) |_| {
                const moved = switch (dir) {
                    .down, .up => try moveLines(c.ed, dir == .down),
                    .left, .right => try moveSideways(c.ed, dir == .right),
                };
                if (!moved) break;
            }
        }
    }.run;
}

/// mini.move: swaps the current line (or the selected lines) with the one
/// below/above. The cursor and selection travel with the text.
fn moveLines(ed: *Editor, to_down: bool) !bool {
    const t = ed.text();
    const visual = ed.mode == .visual;
    const a = t.lineOf(if (visual) @min(ed.view.anchor, ed.view.cursor) else ed.view.cursor);
    const b = t.lineOf(if (visual) @max(ed.view.anchor, ed.view.cursor) else ed.view.cursor);
    const gpa = ed.gpa;
    if (to_down) {
        if (b + 1 >= t.lineCount()) return false;
        const other = try gpa.dupe(u8, t.lineSlice(b + 1));
        defer gpa.free(other);
        const shift = other.len + 1;
        const cur = ed.view.cursor + shift;
        const anchor = ed.view.anchor + shift;
        try ed.deleteRangeKeepCursor(t.lineEnd(b), t.lineEnd(b + 1));
        const ins = try std.mem.concat(gpa, u8, &.{ other, "\n" });
        defer gpa.free(ins);
        try ed.insertAt(ed.text().lineStart(a), ins);
        ed.view.cursor = cur;
        ed.view.anchor = anchor;
    } else {
        if (a == 0) return false;
        const other = try gpa.dupe(u8, t.lineSlice(a - 1));
        defer gpa.free(other);
        const shift = other.len + 1;
        const cur = ed.view.cursor - shift;
        const anchor = ed.view.anchor -| shift;
        const old_end = t.lineEnd(b);
        try ed.deleteRangeKeepCursor(t.lineStart(a - 1), t.lineStart(a));
        const ins = try std.mem.concat(gpa, u8, &.{ "\n", other });
        defer gpa.free(ins);
        try ed.insertAt(old_end - shift, ins);
        ed.view.cursor = cur;
        ed.view.anchor = anchor;
    }
    ed.view.want_col = null;
    ed.scrollToCursor();
    return true;
}

/// mini.move: shifts the line (or linewise selection) by an indent level, or
/// moves a charwise selection one character along its line.
fn moveSideways(ed: *Editor, to_right: bool) !bool {
    const t = ed.text();
    if (ed.mode == .visual and !ed.visual.line) {
        const r = code_motion.visualRange(ed);
        const line = t.lineOf(r.start);
        if (t.lineOf(r.end -| 1) != line) return false;
        var delta: usize = undefined;
        if (to_right) {
            if (r.end >= t.lineEnd(line)) return false;
            const next = motions.nextChar(t, r.end);
            delta = next - r.end;
            var buf: [8]u8 = undefined;
            @memcpy(buf[0..delta], t.slice(r.end, next));
            try ed.deleteRangeKeepCursor(r.end, next);
            try ed.insertAt(r.start, buf[0..delta]);
            ed.view.cursor += delta;
            ed.view.anchor += delta;
        } else {
            if (r.start <= t.lineStart(line)) return false;
            const prev = motions.prevChar(t, r.start);
            delta = r.start - prev;
            var buf: [8]u8 = undefined;
            @memcpy(buf[0..delta], t.slice(prev, r.start));
            try ed.deleteRangeKeepCursor(prev, r.start);
            try ed.insertAt(r.end - delta, buf[0..delta]);
            ed.view.cursor -= delta;
            ed.view.anchor -= delta;
        }
        ed.scrollToCursor();
        return true;
    }
    const visual = ed.mode == .visual;
    const range = if (visual) code_motion.visualRange(ed) else operators.linesRange(t, ed.cursorLine(), ed.cursorLine());
    const col = ed.view.cursor - t.lineStart(t.lineOf(ed.view.cursor));
    const old_len = t.lineLen(t.lineOf(ed.view.cursor));
    const anchor_line = t.lineOf(ed.view.anchor);
    const anchor_col = ed.view.anchor - t.lineStart(anchor_line);
    const anchor_len = t.lineLen(anchor_line);
    const cur_line = t.lineOf(ed.view.cursor);
    try operators.apply(ed, if (to_right) .indent else .outdent, range, null);
    const nt = ed.text();
    if (visual) {
        const na = nt.lineStart(anchor_line) + @min(nt.lineLen(anchor_line), anchor_col + nt.lineLen(anchor_line) -| anchor_len);
        ed.view.anchor = na;
    }
    const grown = nt.lineLen(cur_line);
    const pos = if (grown >= old_len) col + (grown - old_len) else col -| (old_len - grown);
    ed.view.cursor = nt.lineStart(cur_line) + @min(pos, grown);
    ed.view.want_col = null;
    return true;
}

/// `~` in normal mode: toggles case and moves past the characters.
fn toggleCaseChar(c: Context) !void {
    const ed = c.ed;
    const t = ed.text();
    const from = ed.view.cursor;
    const to = stepN(t, from, c.count, rightInLine);
    if (to == from) return;
    try operators.apply(ed, .toggle_case, .{ .start = from, .end = to }, null);
    ed.setCursor(to);
}

/// `<C-a>` / `<C-x>`: the decimal number under the cursor, else the first one
/// after it on the line, changed by the count. The cursor ends on the last
/// digit. In visual mode the first number on each selected line.
fn numberStep(comptime sign: i8) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            if (ed.mode == .visual) return numbersIn(ed, c.count, sign, false);
            const t = ed.text();
            const line = ed.cursorLine();
            const ls = t.lineStart(line);
            var p = ed.view.cursor;
            while (p > ls and std.ascii.isDigit(t.byteAt(p - 1))) p -= 1;
            const step = std.math.mul(i64, std.math.cast(i64, c.count) orelse return fail(ed), sign) catch return fail(ed);
            ed.setCursor(try addToNumber(ed, ls, p, t.lineEnd(line), step) orelse return fail(ed));
        }
    }.run;
}

/// `g<C-a>` / `g<C-x>` on a selection: a sequence, the first line's number
/// changed by the count, the next one's by twice that, and so on.
fn numberSequence(comptime sign: i8) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            if (c.ed.mode == .visual) try numbersIn(c.ed, c.count, sign, true);
        }
    }.run;
}

/// The first number of each selected line (in the selected part of it).
fn numbersIn(ed: *Editor, count: usize, sign: i8, sequence: bool) !void {
    const t = ed.text();
    const block: ?block_visual.Block = if (block_visual.active(ed)) block_visual.bounds(ed) else null;
    const r = code_motion.visualRange(ed);
    const first = t.lineOf(r.start);
    const last = operators.lastLine(t, r);
    code_motion.exitVisual(ed);
    const step = std.math.mul(i64, std.math.cast(i64, count) orelse return, sign) catch return;
    var total: i64 = 0;
    var found = false;
    var line = first;
    var end = r.end;
    while (line <= last) : (line += 1) {
        const span: operators.Range = if (block) |b|
            block_visual.span(ed, b, line) orelse continue
        else
            .{ .start = @max(t.lineStart(line), r.start), .end = @min(t.lineEnd(line), end) };
        const next = if (sequence) std.math.add(i64, total, step) catch return else step;
        const len = t.len();
        _ = try addToNumber(ed, span.start, span.start, span.end, next) orelse continue;
        // (Only a line with a number counts for the sequence.)
        total = next;
        found = true;
        end = end + t.len() - len;
    }
    ed.setCursor(r.start);
    if (!found) ed.setMessage(.info, "no numbers selected", .{});
}

/// Adds `step` to the first decimal number that begins in `[from, end)`. A
/// `-` right before it (not before `start`) is its sign; leading zeros keep
/// the width. Returns where its last digit is now, null when there is none.
fn addToNumber(ed: *Editor, start: usize, from: usize, end: usize, step: i64) !?usize {
    const t = ed.text();
    var p = from;
    while (p < end and !std.ascii.isDigit(t.byteAt(p))) p += 1;
    if (p >= end) return null;
    var e = p;
    while (e < end and std.ascii.isDigit(t.byteAt(e))) e += 1;
    const negative = p > start and t.byteAt(p - 1) == '-';
    const at = if (negative) p - 1 else p;
    const digits = t.slice(p, e);
    const mag = std.fmt.parseInt(i64, digits, 10) catch return null;
    const value = std.math.add(i64, if (negative) -mag else mag, step) catch return null;
    var buf: [32]u8 = undefined;
    const abs = std.fmt.bufPrint(&buf, "{d}", .{@abs(value)}) catch return null;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(ed.gpa);
    if (value < 0) try out.append(ed.gpa, '-');
    if (digits.len > 1 and digits[0] == '0')
        for (0..digits.len -| abs.len) |_| try out.append(ed.gpa, '0');
    try out.appendSlice(ed.gpa, abs);
    try ed.deleteRange(at, e);
    try ed.insertAt(at, out.items);
    return at + out.items.len - 1;
}

pub fn undo(c: Context) !void {
    try code_motion.undo(c.ed, c.count);
}

fn redo(c: Context) !void {
    try code_motion.redo(c.ed, c.count);
}

/// `.`: the find just made again (`f` then `.` walks the matches), else the
/// last change.
fn repeatChange(c: Context) !void {
    if (c.ed.snipe.dot) {
        const next = comptime searchNextCmd(false);
        return next(c);
    }
    if (c.ed.find.dot and c.ed.find.last != null) {
        const again = comptime ghostFind(.repeat, repeatFind(false));
        return again(c);
    }
    try code_motion.repeatLastChange(c.ed, c.count, c.has_count);
}

fn recordMacro(c: Context) !void {
    // `QQ` quits at once, unsaved changes or not (like `SPC q k`). Macros
    // record into lower-case registers: `Qq` is the one for register q.
    if (c.char == 'Q') return quitWithoutSaving(c);
    code_motion.startMacro(c.ed, c.char);
}

fn playMacro(c: Context) !void {
    try code_motion.playMacro(c.ed, c.char, c.count);
}

/// `SPC l f`: the file, or in visual mode the selected lines.
fn formatCmd(c: Context) !void {
    const ed = c.ed;
    if (ed.mode == .visual) {
        const t = ed.text();
        const first = t.lineOf(@min(ed.view.anchor, ed.view.cursor));
        const last = t.lineOf(@max(ed.view.anchor, ed.view.cursor));
        code_motion.exitVisual(ed);
        return formatting.formatBuffer(ed, .{ first, last }, false);
    }
    try formatting.formatBuffer(ed, null, false);
}

/// Insert-mode <C-;>: a `;` at the end of the line (unless one is there),
/// the cursor staying where it is.
fn appendSemicolon(c: Context) !void {
    const ed = c.ed;
    const t = ed.text();
    const line = ed.cursorLine();
    const ls = t.lineStart(line);
    const body = std.mem.trimEnd(u8, t.slice(ls, t.lineEnd(line)), " \t");
    if (std.mem.endsWith(u8, body, ";")) return;
    try ed.insertAt(ls + body.len, ";");
}

fn reselect(c: Context) !void {
    Editor.last_places.reselect(c.ed);
}

fn insertAgain(c: Context) !void {
    Editor.last_places.insertAgain(c.ed);
}

fn goToChange(comptime older: bool) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            Editor.last_places.goToChange(c.ed, older, c.count);
        }
    }.run;
}

fn selectLastChange(c: Context) !void {
    c.ed.selectLastChange();
}
