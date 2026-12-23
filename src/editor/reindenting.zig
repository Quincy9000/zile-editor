//! `=`: lines indented by the brackets they are in. No language is known
//! here; the text says how it is indented. Where brackets explain a file's
//! indentation, each statement goes a level inside the line that opened its
//! bracket, and what goes on from the line above (a `.call()`, an `if`'s
//! only statement, markup) keeps its shape. Where they don't (Python, YAML,
//! HTML), the lines move together to where the code around them is.

const std = @import("std");
const Editor = @import("../Editor.zig");
const Text = @import("../core/Text.zig");
const comment = @import("../core/comment.zig");
const motions = @import("../core/motions.zig");
const operators = @import("../editing/operators.zig");
const textops = @import("../editing/textops.zig");
const syntax_objects = @import("../syntax/objects.zig");
const indenting = @import("indenting.zig");

/// A bracket that is open, and what has been seen inside it so far.
const Frame = struct {
    /// The line its statement began on (null: the file itself).
    line: ?usize = null,
    /// The statement being read, as it was and as it is now indented.
    was: usize = 0,
    now: usize = 0,
    /// It has ended (or none has begun): the next line begins one.
    done: bool = true,
    begun: bool = false,
    /// The last character of its last line.
    ended_by: u8 = 0,
    /// The last label (`case 1:`, `public:`): what follows is under it.
    label: ?struct { was: usize, now: usize } = null,
};

/// How many lines the brackets put where they are, and how many they don't
/// explain.
const Evidence = struct {
    explained: usize = 0,
    not: usize = 0,

    fn brackets(e: Evidence) bool {
        return e.not * 5 <= e.explained;
    }
};

/// Lines looked at past the range for how the file is indented.
const look_ahead = 2000;

pub fn reindent(ed: *Editor, r: operators.Range) !void {
    const t = ed.text();
    const first = t.lineOf(r.start);
    const last = operators.lastLine(t, r);
    const gpa = ed.gpa;
    if (ed.buffer.syntax) |*s| s.update(t);

    const until = @min(last + look_ahead, t.lineCount() - 1);
    const was = try gpa.alloc(usize, until + 1);
    defer gpa.free(was);
    const now = try gpa.alloc(usize, until + 1);
    defer gpa.free(now);
    for (was, now, 0..) |*w, *n, line| {
        const indent = t.slice(t.lineStart(line), motions.firstNonBlank(t, line));
        w.* = motions.displayCol(indent, indent.len, ed.options.tab_width);
        n.* = w.*;
    }
    var walk: Walk = .{ .ed = ed, .t = t, .was = was, .now = now, .first = first, .last = last, .unit = @max(indenting.indentWidth(ed), 1), .style = textops.commentStyle(ed, first) };
    defer walk.frames.deinit(gpa);
    // What the lines around say; the lines themselves when they are all.
    try walk.run(until, false);
    const evidence = if (walk.outside.explained + walk.outside.not > 0) walk.outside else walk.inside;
    if (evidence.brackets()) try walk.run(last, true) else together(ed, was, now, first, last);

    // Bottom-up, so earlier line positions stay valid.
    var line = last + 1;
    while (line > first) {
        line -= 1;
        if (now[line] == was[line] or indenting.isBlankLine(ed, t, line)) continue;
        const start = t.lineStart(line);
        const end = motions.firstNonBlank(t, line);
        var buf: [256]u8 = undefined;
        const indent = indentText(ed, now[line], &buf);
        try ed.deleteRangeKeepCursor(start, end);
        try ed.insertAt(start, indent);
    }
    ed.setCursor(motions.firstNonBlank(t, first));
}

fn indentText(ed: *const Editor, cols: usize, buf: []u8) []const u8 {
    const tab = @max(ed.options.tab_width, 1);
    const tabs = if (indenting.usesTabs(ed)) @min(cols / tab, buf.len) else 0;
    const n = @min(tabs + cols - tabs * tab, buf.len);
    @memset(buf[0..tabs], '\t');
    @memset(buf[tabs..n], ' ');
    return buf[0..n];
}

/// The lines keep their shape and go where the first one belongs: with the
/// code above it, a level in if that opens a block. A first line that is
/// further out already stays: it ends a block.
fn together(ed: *Editor, was: []const usize, now: []usize, first: usize, last: usize) void {
    const t = ed.text();
    var top = first;
    while (top < last and indenting.isBlankLine(ed, t, top)) top += 1;
    var above: ?usize = null;
    var l = top;
    while (l > 0) {
        l -= 1;
        if (indenting.isBlankLine(ed, t, l)) continue;
        above = l;
        break;
    }
    var buf: [256]u8 = undefined;
    const want = if (above) |a| blk: {
        const indent = indenting.newlineIndent(ed, a, t.lineEnd(a), &buf);
        break :blk motions.displayCol(indent, indent.len, ed.options.tab_width);
    } else 0;
    if (was[top] <= want) return;
    for (top..last + 1) |i| now[i] = was[i] -| (was[top] - want);
}

const Walk = struct {
    ed: *Editor,
    t: *const Text,
    was: []const usize,
    now: []usize,
    first: usize,
    last: usize,
    unit: usize,
    style: comment.Style,
    frames: std.ArrayList(Frame) = .empty,
    outside: Evidence = .{},
    inside: Evidence = .{},

    /// Goes over the lines up to `until`; `place`: the range's lines are
    /// given their new indentation (else what there is is only looked at).
    fn run(w: *Walk, until: usize, place: bool) !void {
        w.frames.clearRetainingCapacity();
        try w.frames.append(w.ed.gpa, .{});
        for (0..until + 1) |line| {
            if (indenting.isBlankLine(w.ed, w.t, line)) continue;
            try w.one(line, place and line >= w.first and line <= w.last);
        }
    }

    fn top(w: *Walk) *Frame {
        return &w.frames.items[w.frames.items.len - 1];
    }

    fn one(w: *Walk, line: usize, place: bool) !void {
        const t = w.t;
        const start = motions.firstNonBlank(t, line);
        const end = w.codeEnd(line, start);
        var pos = start;
        // The line brackets opened here belong to: this one, or, when the
        // line first closes some, the one that opened those.
        var owner = line;
        while (pos < end and isCloser(t.byteAt(pos)) and w.isCode(pos)) : (pos += 1) {
            if (w.frames.items.len > 1) owner = @min(owner, w.frames.pop().?.line.?);
        }
        const text = w.textLine(line, start);
        if (text == .kept) {
            // Inside a string: its blanks are part of it.
        } else if (pos > start) {
            if (place) w.now[line] = w.now[owner];
        } else if (end == start) {
            // Only a comment: with the statement it is before.
            if (place) w.now[line] = w.begins(line);
        } else w.statement(line, start, end, text == .goes_on or w.operatorFirst(start), place);

        while (pos < end) : (pos += 1) {
            const b = t.byteAt(pos);
            if (isOpener(b)) {
                if (w.isCode(pos)) try w.frames.append(w.ed.gpa, .{ .line = owner });
            } else if (isCloser(b) and w.frames.items.len > 1 and w.isCode(pos)) {
                owner = @min(owner, w.frames.pop().?.line.?);
            }
        }
        const f = w.top();
        if (end > start and (f.line == null or f.line.? != owner)) {
            f.ended_by = t.byteAt(end - 1);
            f.done = switch (f.ended_by) {
                ';', ',', '}' => w.isCode(end - 1),
                else => false,
            };
        }
    }

    /// A line that begins with an operator goes on from the one above it,
    /// whatever that ends with (`}` then `.then(`, `| {` in a type).
    fn operatorFirst(w: *Walk, start: usize) bool {
        return switch (w.t.byteAt(start)) {
            '?', ':', '|', ',', '+', '=' => true,
            // (After a `,` it is a field: `.x = 1,`.)
            '.' => w.top().ended_by == '}',
            '&' => start + 1 < w.t.len() and w.t.byteAt(start + 1) == '&',
            else => false,
        };
    }

    /// Where a statement that begins on `line` goes.
    fn begins(w: *Walk, line: usize) usize {
        const f = w.top();
        if (f.label) |l| if (w.was[line] > l.was) return l.now + w.unit;
        return if (f.line) |o| w.now[o] + w.unit else 0;
    }

    fn statement(w: *Walk, line: usize, start: usize, end: usize, goes_on: bool, place: bool) void {
        const f = w.top();
        const was = w.was[line];
        const t = w.t;
        // `#include` and the like are at the edge whatever they are in.
        if (was == 0 and t.byteAt(start) == '#' and !std.mem.startsWith(u8, w.style.open, "#")) return;
        const label = !goes_on and f.line != null and t.byteAt(end - 1) == ':';
        if (f.begun and (goes_on or (!f.done and !label))) {
            if (!goes_on and f.line == null and was > 0) w.count(line, false);
            // The same statement: as far from its first line as it was (or,
            // further out than that, from the line that opened its bracket:
            // the `else` of `(if (x)`).
            if (!place) return;
            const o = f.line orelse {
                w.now[line] = f.now + (was -| f.was);
                return;
            };
            w.now[line] = if (was < f.was and was >= w.was[o]) w.now[o] + (was - w.was[o]) else f.now + (was -| f.was);
            return;
        }
        var to = w.begins(line);
        if (label) {
            // As far in as what opened it, or a level inside: as it is.
            const o = f.line.?;
            to = if (w.was[o] == was) w.now[o] else w.now[o] + w.unit;
        }
        // (Further out than the brackets say: only not indented yet.)
        if (was >= to and (f.line != null or was > 0)) w.count(line, was == to);
        if (place) w.now[line] = to;
        if (label) f.label = .{ .was = was, .now = w.now[line] };
        f.was = was;
        f.now = w.now[line];
        f.done = label;
        f.begun = true;
    }

    fn count(w: *Walk, line: usize, explained: bool) void {
        const e = if (line >= w.first and line <= w.last) &w.inside else &w.outside;
        if (explained) e.explained += 1 else e.not += 1;
    }

    /// The end of the code on `line`, without a comment after it.
    fn codeEnd(w: *Walk, line: usize, start: usize) usize {
        const t = w.t;
        const bytes = t.slice(start, t.lineEnd(line));
        var end = bytes.len;
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, bytes, from, w.style.open)) |at| : (from = at + 1) {
            if (!w.isComment(start + at)) continue;
            end = at;
            break;
        }
        return start + std.mem.trimEnd(u8, bytes[0..end], " \t\r").len;
    }

    fn isComment(w: *Walk, pos: usize) bool {
        const s = &(w.ed.buffer.syntax orelse return pos == motions.firstNonBlank(w.t, w.t.lineOf(pos)));
        const n = syntax_objects.nodeTypeAt(s, pos) orelse return pos == motions.firstNonBlank(w.t, w.t.lineOf(pos));
        return std.mem.indexOf(u8, n.name, "comment") != null;
    }

    /// The bracket at `pos` is one, not a character in a string or comment.
    fn isCode(w: *Walk, pos: usize) bool {
        const s = &(w.ed.buffer.syntax orelse return true);
        const n = syntax_objects.nodeTypeAt(s, pos) orelse return true;
        // The grammar has a token of its own for each (`{`, `#{`, `${`).
        return std.mem.indexOfScalar(u8, n.name, w.t.byteAt(pos)) != null;
    }

    const Kind = enum { code, kept, goes_on };

    /// Whether `line` begins inside something begun on an earlier one: a
    /// string (kept as it is), a comment or markup (which goes with it).
    fn textLine(w: *Walk, line: usize, start: usize) Kind {
        const s = &(w.ed.buffer.syntax orelse return .code);
        const ls = w.t.lineStart(line);
        const n = syntax_objects.nodeTypeAt(s, start) orelse return .code;
        if (n.start < ls) {
            if (std.mem.indexOf(u8, n.name, "comment") != null) return .goes_on;
            // (Zig's `\\` lines carry their own mark: the blanks before it
            // aren't in the string.)
            if (std.mem.startsWith(u8, w.t.slice(start, w.t.lineEnd(line)), "\\\\")) return .goes_on;
            for ([_][]const u8{ "string", "template", "heredoc", "raw", "text" }) |k| if (std.mem.indexOf(u8, n.name, k) != null) return .kept;
        }
        return if (syntax_objects.inMarkup(s, start, ls)) .goes_on else .code;
    }
};

fn isOpener(b: u8) bool {
    return b == '{' or b == '(' or b == '[';
}

fn isCloser(b: u8) bool {
    return b == '}' or b == ')' or b == ']';
}
