//! Entering insert mode, and the keys inside it.

const std = @import("std");
const Editor = @import("../Editor.zig");
const Text = @import("../core/Text.zig");
const motions = @import("../core/motions.zig");
const pairs = @import("../editing/pairs.zig");
const tags = @import("../editing/tags.zig");
const indenting = @import("../editor/indenting.zig");
const snippet_ops = @import("../editor/snippet_ops.zig");
const completion_ops = @import("../editor/completion_ops.zig");

const cmds = @import("../commands.zig");
const Command = cmds.Command;
const Context = cmds.Context;
const Handler = cmds.Handler;

const leftInLine = @import("motions.zig").leftInLine;

pub const commands = [_]Command{
    .{ .name = "snippet_previous", .doc = "Previous placeholder", .run = snippetPrevious, .hidden = true },
    .{ .name = "insert_before", .doc = "Insert before cursor", .run = insertAt(cursorPos), .repeat = true },
    .{ .name = "insert_after", .doc = "Insert after cursor", .run = insertAt(afterCursorPos), .repeat = true },
    .{ .name = "insert_line_start", .doc = "Insert at line start", .run = insertAt(firstNonBlankPos), .repeat = true },
    .{ .name = "insert_line_end", .doc = "Insert at line end", .run = insertAt(lineEndPos), .repeat = true },
    .{ .name = "open_below", .doc = "Open line below", .run = openLine(.below), .repeat = true, .ghost = true },
    .{ .name = "open_above", .doc = "Open line above", .run = openLine(.above), .repeat = true, .ghost = true },
    .{ .name = "type_over", .doc = "Type over the text", .run = typeOver, .repeat = true },
    .{ .name = "normal_mode", .doc = "Normal mode", .run = normalMode },

    // In insert mode
    .{ .name = "insert_newline", .doc = "New line, keeping indentation", .run = insertNewline },
    .{ .name = "delete_backward", .doc = "Delete previous character", .run = deleteBackward },
    .{ .name = "delete_forward", .doc = "Delete next character", .run = deleteBy(motions.nextChar) },
    .{ .name = "delete_word_backward", .doc = "Delete previous word", .run = insertKey(.delete_word) },
    .{ .name = "insert_delete_line", .doc = "Insert: delete back to the line's first character", .run = insertKey(.delete_line), .hidden = true },
    .{ .name = "insert_again", .doc = "Insert: what was typed last time, again", .run = insertKey(.again), .hidden = true },
    .{ .name = "insert_literal", .doc = "Insert: the next key as it is (u and hex digits: a codepoint)", .run = insertKey(.literal), .hidden = true },
    .{ .name = "insert_digraph", .doc = "Insert: a digraph (two keys, as e' for é)", .run = insertKey(.digraph), .hidden = true },
    .{ .name = "insert_register", .doc = "Insert: a register's text", .run = insertKey(.register), .hidden = true },
    .{ .name = "insert_above", .doc = "Insert: the character above (or accept the completion)", .run = insertKey(.above), .hidden = true },
    .{ .name = "insert_below", .doc = "Insert: the character below (or close the completion)", .run = insertKey(.below), .hidden = true },
    .{ .name = "insert_indent", .doc = "Insert: indent the line", .run = insertKey(.indent), .hidden = true },
    .{ .name = "insert_dedent", .doc = "Insert: dedent the line (after a 0: all of it)", .run = insertKey(.dedent), .hidden = true },
    .{ .name = "insert_tab", .doc = "Insert tab", .run = insertTab },
};

/// A cursor position computed from the editor (e.g. "first non-blank").
const Position = fn (*Editor) usize;

fn insertAt(comptime target: Position) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const pos = target(c.ed);
            c.ed.setMode(.insert);
            c.ed.setCursor(pos);
            Editor.insert_keys.repeatInsert(c.ed, c.count, false);
        }
    }.run;
}

fn cursorPos(ed: *Editor) usize {
    return ed.view.cursor;
}

fn afterCursorPos(ed: *Editor) usize {
    const t = ed.text();
    return @min(motions.nextChar(t, ed.view.cursor), t.lineEnd(ed.cursorLine()));
}

fn lineEndPos(ed: *Editor) usize {
    return ed.text().lineEnd(ed.cursorLine());
}

fn firstNonBlankPos(ed: *Editor) usize {
    return motions.firstNonBlank(ed.text(), ed.cursorLine());
}

const OpenWhere = enum { above, below };

fn openLine(comptime asked: OpenWhere) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            const t = ed.text();
            var where = asked;
            var line = ed.cursorLine();
            // On a ghost line (read-only): the new line goes in the text
            // next to the ghost lines, `O` after the line above them and
            // `o` before the line below them.
            if (ed.ghost) |g| {
                ed.ghost = null;
                const last = t.lineCount() - 1;
                if (asked == .above and g.line > 0) {
                    line = g.line - 1;
                    where = .below;
                } else if (g.line <= last) {
                    line = g.line;
                    where = .above;
                } else {
                    line = last;
                    where = .below;
                }
            }
            // Copy the indent first: inserting may reallocate the text. Below a
            // line that opens a block it is a level deeper, and so is a line
            // above the one that closes it.
            var indent_buf: [256]u8 = undefined;
            var indent: []const u8 = undefined;
            if (where == .below) {
                indent = indenting.newlineIndent(ed, line, t.lineEnd(line), &indent_buf);
            } else if (indenting.isBlankLine(ed, t, line)) {
                // Above a blank line: where the code above it is.
                indent = indenting.contextIndent(ed, line, &indent_buf);
            } else {
                const own = copyIndent(ed, line, &indent_buf);
                const first = motions.firstNonBlank(t, line);
                const closes = first < t.lineEnd(line) and std.mem.indexOfScalar(u8, "})]", t.byteAt(first)) != null;
                var unit_buf: [16]u8 = undefined;
                const unit: []const u8 = if (closes) indenting.indentUnit(ed, &unit_buf) else "";
                if (own.len + unit.len <= indent_buf.len) @memcpy(indent_buf[own.len..][0..unit.len], unit);
                indent = indent_buf[0..@min(own.len + unit.len, indent_buf.len)];
            }
            ed.setMode(.insert);
            switch (where) {
                .below => {
                    ed.setCursor(t.lineEnd(line));
                    try ed.insertText("\n");
                    try ed.insertText(indent);
                },
                .above => {
                    ed.setCursor(t.lineStart(line));
                    try ed.insertText(indent);
                    const after_indent = ed.view.cursor;
                    try ed.insertText("\n");
                    ed.setCursor(after_indent);
                },
            }
            Editor.insert_keys.repeatInsert(ed, c.count, true);
        }
    }.run;
}

/// `R`.
fn typeOver(c: Context) !void {
    Editor.insert_keys.beginOvertype(c.ed);
    Editor.insert_keys.repeatInsert(c.ed, c.count, false);
}

fn copyIndent(ed: *Editor, line: usize, buf: []u8) []const u8 {
    const t = ed.text();
    const indent = t.slice(t.lineStart(line), motions.firstNonBlank(t, line));
    const n = @min(indent.len, buf.len);
    @memcpy(buf[0..n], indent[0..n]);
    return buf[0..n];
}

fn normalMode(c: Context) !void {
    const ed = c.ed;
    // Arguments never filled in don't stay behind as text.
    try snippet_ops.dropUnfilledPlaceholders(ed);
    try Editor.insert_keys.finishRepeat(ed);
    // Like vim, leaving insert mode steps back onto the last inserted char.
    const pos = leftInLine(ed.text(), ed.view.cursor);
    ed.setMode(.normal);
    ed.setCursor(pos);
}

/// Insert-mode deletion between the cursor and `step` (no register).
fn deleteBy(comptime step: fn (*const Text, usize) usize) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const from = c.ed.view.cursor;
            const to = step(c.ed.text(), from);
            // (What was typed and is deleted again isn't Ctrl-a's.)
            if (to < from) Editor.insert_keys.untyped(c.ed, from - to);
            try c.ed.deleteRange(@min(from, to), @max(from, to));
        }
    }.run;
}

/// Insert mode's own keys (`editor/insert_keys.zig`).
fn insertKey(comptime what: enum { delete_word, delete_line, again, literal, digraph, register, above, below, indent, dedent }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            const ik = Editor.insert_keys;
            switch (what) {
                .delete_word => try ik.deleteWord(ed),
                .delete_line => try ik.deleteLine(ed),
                .again => try ik.again(ed),
                .literal => ik.begin(ed, .literal),
                .digraph => ik.begin(ed, .{ .digraph = null }),
                .register => ik.begin(ed, .register),
                .above => if (!try ik.popupKey(ed, true)) try ik.copyFrom(ed, true),
                .below => if (!try ik.popupKey(ed, false)) try ik.copyFrom(ed, false),
                .indent => try ik.shift(ed, true),
                .dedent => try ik.shift(ed, false),
            }
        }
    }.run;
}

pub fn insertNewline(c: Context) !void {
    if (try tags.splitTags(c.ed)) return;
    if (try pairs.splitPair(c.ed)) return;
    // The line's indentation, a level deeper after an opening bracket.
    var indent_buf: [256]u8 = undefined;
    const indent = indenting.newlineIndent(c.ed, c.ed.cursorLine(), c.ed.view.cursor, &indent_buf);
    try c.ed.insertText("\n");
    try c.ed.insertText(indent);
}

pub fn snippetOrTab(c: Context) !void {
    if (snippet_ops.snippetStep(c.ed, true)) return;
    // After an Emmet abbreviation in markup: its markup.
    if (try completion_ops.expandEmmet(c.ed)) return;
    // Before a closing bracket or quote: step over it (`f("x|")` -> `f("x"|)`).
    if (try pairs.tabOut(c.ed)) return;
    try insertTab(c);
}

fn snippetPrevious(c: Context) !void {
    _ = snippet_ops.snippetStep(c.ed, false);
}

/// <BS>: a fresh placeholder goes whole, else one character.
fn deleteBackward(c: Context) !void {
    if (c.ed.insert.over.on) return Editor.insert_keys.untypeOver(c.ed);
    if (try snippet_ops.snippetBackspace(c.ed)) return;
    try deleteBy(motions.prevChar)(c);
}

fn insertTab(c: Context) !void {
    const ed = c.ed;
    if (indenting.usesTabs(ed)) return ed.insertText("\t");
    const col = ed.cursorCol();
    const spaces = motions.nextTabStop(col, @max(indenting.indentWidth(ed), 1)) - col;
    const buf: [16]u8 = @splat(' ');
    try ed.insertText(buf[0..@min(spaces, buf.len)]);
}
