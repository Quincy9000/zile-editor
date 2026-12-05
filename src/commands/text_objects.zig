//! Text objects: one table, expanded into `inner_*` and `around_*` commands
//! here and into `i?`/`a?` bindings by the keymap.

const std = @import("std");
const Editor = @import("../Editor.zig");
const Text = @import("../core/Text.zig");
const motions = @import("../core/motions.zig");
const textobjects = @import("../core/textobjects.zig");
const syntax_objects = @import("../syntax/objects.zig");
const operators = @import("../editing/operators.zig");
const textops = @import("../editing/textops.zig");
const indents = @import("../core/indent.zig");
const comment = @import("../core/comment.zig");
const code_motion = @import("../editor/code_motion.zig");

const cmds = @import("../commands.zig");
const Command = cmds.Command;
const Context = cmds.Context;
const Handler = cmds.Handler;

const fail = @import("motions.zig").fail;
const finishMotion = @import("motions.zig").finishMotion;

pub const ObjectKind = union(enum) {
    word: bool, // big
    quote: u8,
    any_quote,
    bracket: [2]u8,
    any_bracket,
    paragraph,
    line,
    tag,
    /// From the syntax tree (function, class, argument).
    syntax: syntax_objects.Object,
    /// The cursor's indent scope (`ai`: with its border lines).
    indent,
    /// A `{ }` block with its header line(s), as whole lines.
    statement,
    /// One item of a bracketed, comma-separated list (by the text alone).
    argument,
    /// What follows an `=` or `:` (by the text alone).
    value,
};

pub const ObjectSpec = struct {
    name: []const u8,
    doc: []const u8,
    /// Keys after `i`/`a` that select it (`ib`, `i(` and `i)` are all parens).
    keys: []const u8,
    kind: ObjectKind,
    /// Which-key labels when "inner X" / "around X" don't describe it.
    labels: ?[2][]const u8 = null,
    /// Also gets "next" / "previous" forms: `in(` `an(`, `iN(` `aN(`.
    seek: bool = true,
};

pub const text_object_specs = [_]ObjectSpec{
    .{ .name = "word", .doc = "word", .keys = "w", .kind = .{ .word = false } },
    .{ .name = "big_word", .doc = "WORD", .keys = "W", .kind = .{ .word = true } },
    .{ .name = "double_quotes", .doc = "\"quotes\"", .keys = "\"", .kind = .{ .quote = '"' } },
    .{ .name = "single_quotes", .doc = "'quotes'", .keys = "'", .kind = .{ .quote = '\'' } },
    .{ .name = "backticks", .doc = "`backticks`", .keys = "`", .kind = .{ .quote = '`' } },
    .{ .name = "any_quotes", .doc = "nearest quotes", .keys = "q", .kind = .any_quote },
    .{ .name = "any_brackets", .doc = "nearest ([{ brackets", .keys = "b", .kind = .any_bracket },
    .{ .name = "parens", .doc = "(parens)", .keys = "()", .kind = .{ .bracket = .{ '(', ')' } } },
    .{ .name = "brackets", .doc = "[brackets]", .keys = "[]", .kind = .{ .bracket = .{ '[', ']' } } },
    .{ .name = "braces", .doc = "{braces}", .keys = "{}B", .kind = .{ .bracket = .{ '{', '}' } } },
    .{ .name = "angles", .doc = "<angles>", .keys = "<>", .kind = .{ .bracket = .{ '<', '>' } } },
    .{ .name = "paragraph", .doc = "paragraph", .keys = "p", .kind = .paragraph },
    .{ .name = "line", .doc = "line", .keys = "l", .kind = .line, .labels = .{ "in line", "all lines" }, .seek = false },
    .{ .name = "indent", .doc = "indent scope", .keys = "i", .kind = .indent, .seek = false },
    .{ .name = "statement", .doc = "statement (header + block)", .keys = "s", .kind = .statement },
    .{ .name = "tag", .doc = "<tag> block", .keys = "t", .kind = .tag },
    .{ .name = "function", .doc = "function", .keys = "f", .kind = .{ .syntax = .function } },
    .{ .name = "class", .doc = "class/struct", .keys = "c", .kind = .{ .syntax = .class } },
    .{ .name = "argument", .doc = "argument", .keys = "a", .kind = .argument },
    .{ .name = "value", .doc = "value (after = or :)", .keys = "v", .kind = .value },
};

/// Which instance of an object: the one at the cursor (seeking ahead when
/// not in one), or strictly the next / previous one (mini.ai's `n` / `l`;
/// `l` is the line object here, so "previous" is `N`).
const Which = enum { here, next, previous };

/// Per spec: `inner_X`, `around_X`; with `seek`, `inner_next_X`,
/// `around_next_X`, `inner_previous_X`, `around_previous_X`; and the motions
/// `goto_start_X` / `goto_end_X` (`g[` / `g]`: to the object's edges).
pub const commands = blk: {
    @setEvalBranchQuota(100_000);
    var n: usize = 0;
    for (text_object_specs) |spec| n += if (spec.seek) 8 else 4;
    var out: [n]Command = undefined;
    var i: usize = 0;
    for (text_object_specs) |spec| {
        for ([_]Which{ .here, .next, .previous }) |which| {
            if (which != .here and !spec.seek) continue;
            for ([_]textobjects.Scope{ .inner, .around }, 0..) |scope, j| {
                const plain = if (spec.labels) |l| l[j] else (if (scope == .inner) "inner " else "around ") ++ spec.doc;
                out[i] = switch (which) {
                    .here => .{ .name = @tagName(scope) ++ "_" ++ spec.name, .doc = plain, .run = textObject(spec.kind, scope, which) },
                    else => .{
                        .name = @tagName(scope) ++ "_" ++ @tagName(which) ++ "_" ++ spec.name,
                        .doc = @tagName(which) ++ " " ++ spec.doc,
                        .run = textObject(spec.kind, scope, which),
                    },
                };
                i += 1;
            }
        }
        out[i] = .{ .name = "goto_start_" ++ spec.name, .doc = "start of " ++ spec.doc, .run = objectEdge(spec.kind, false), .jump = true };
        out[i + 1] = .{ .name = "goto_end_" ++ spec.name, .doc = "end of " ++ spec.doc, .run = objectEdge(spec.kind, true), .jump = true };
        i += 2;
    }
    const result = out;
    break :blk result;
};

/// The object of `kind` at `pos`.
fn objectAt(ed: *Editor, comptime kind: ObjectKind, scope: textobjects.Scope, pos: usize, count: usize) ?textobjects.Range {
    const t = ed.text();
    return switch (kind) {
        .word => |big| textobjects.word(t, pos, scope, big, count),
        .quote => |q| textobjects.quote(t, pos, q, scope),
        .any_quote => textobjects.anyQuote(t, pos, scope),
        .any_bracket => textobjects.anyBracket(t, pos, scope, count),
        .bracket => |b| textobjects.bracket(t, pos, b[0], b[1], scope, count),
        .paragraph => textobjects.paragraph(t, pos, scope),
        .line => textobjects.lineObject(t, pos, scope),
        .tag => textobjects.tag(t, pos, scope, count),
        .syntax => |obj| if (ed.buffer.syntax) |*s| syntax_objects.find(s, t, pos, obj, scope, count) else null,
        .argument => textobjects.argument(t, pos, scope),
        .value => blk: {
            const style = textops.commentStyle(ed, t.lineOf(pos));
            break :blk textobjects.value(t, pos, scope, if (style.close.len == 0) std.mem.trimEnd(u8, style.open, " ") else "");
        },
        .statement => textobjects.statement(t, pos, scope, count),
        .indent => blk: {
            const s = indents.scope(t, t.lineOf(pos), ed.options.tab_width, true) orelse break :blk null;
            if (scope == .inner) break :blk operators.linesRange(t, s.first, s.last);
            break :blk operators.linesRange(t, s.top orelse s.first, s.bottom orelse s.last);
        },
    };
}

/// Whether an object of `kind` can begin (going forward) or end (going
/// backward) at byte `b`: keeps the search for the next one cheap.
fn objectCandidate(comptime kind: ObjectKind, b: u8, forward: bool) bool {
    return switch (kind) {
        .bracket => |p| b == (if (forward) p[0] else p[1]),
        .any_bracket => std.mem.indexOfScalar(u8, if (forward) "([{" else ")]}", b) != null,
        .quote => |q| b == q,
        .any_quote => b == '"' or b == '\'' or b == '`',
        // A block starts at its `{` (the header is found from there).
        .statement => b == @as(u8, if (forward) '{' else '}'),
        // Arguments start after a bracket or comma, and end before one.
        .argument => true,
        // A value is found from its operator.
        .value => b == '=' or b == ':',
        else => b != ' ' and b != '\t' and b != '\n',
    };
}

/// The first object of `kind` that starts after the cursor (or the last
/// that ends before it), within a few thousand bytes.
fn seekObject(ed: *Editor, comptime kind: ObjectKind, scope: textobjects.Scope, pos: usize, forward: bool) ?textobjects.Range {
    const t = ed.text();
    const reach = 8000;
    if (forward) {
        var p = pos + 1;
        while (p < @min(t.len(), pos + reach)) : (p += 1) {
            if (!objectCandidate(kind, t.byteAt(p), true)) continue;
            const r = objectAt(ed, kind, scope, p, 1) orelse continue;
            if (r.start > pos) return r;
        }
        return null;
    }
    var p = pos;
    while (p > pos -| reach) {
        p -= 1;
        if (!objectCandidate(kind, t.byteAt(p), false)) continue;
        const r = objectAt(ed, kind, scope, p, 1) orelse continue;
        if (r.end <= pos) return r;
    }
    return null;
}

fn textObject(comptime kind: ObjectKind, comptime scope: textobjects.Scope, comptime which: Which) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            const pos = ed.view.cursor;
            var r = switch (which) {
                .here => objectAt(ed, kind, scope, pos, c.count),
                .next => seekObject(ed, kind, scope, pos, true),
                .previous => seekObject(ed, kind, scope, pos, false),
            } orelse {
                // `ciw` on an empty line has no word to change, and types
                // there all the same (not: stays in normal mode, where what
                // is typed next would be commands).
                if (comptime std.meta.activeTag(kind) == .word and which == .here) {
                    const t = ed.text();
                    if (ed.pendingOperator() == .change and t.lineLen(t.lineOf(pos)) == 0) return ed.applyPending(.{ .start = pos, .end = pos });
                }
                return fail(ed);
            };
            // An element with its lines to itself is taken as those lines by
            // y, d and c (`yat`, then `p`, puts it below, indented as it was;
            // `dat` leaves no empty line). One that shares a line stays text.
            if (comptime std.meta.activeTag(kind) == .tag and scope == .around) {
                if (ed.mode == .operator) if (ed.op) |op| switch (op.op) {
                    .yank, .delete, .change => r = wholeLines(ed.text(), r),
                    else => {},
                };
            }
            switch (ed.mode) {
                .operator => try ed.applyPending(r),
                .visual => code_motion.selectRange(ed, r),
                else => {},
            }
        }
    }.run;
}

/// `r` as whole lines when it has its lines to itself: it starts at its
/// line's first character and nothing but blanks follows it.
fn wholeLines(t: *const Text, r: textobjects.Range) textobjects.Range {
    if (r.linewise or r.end <= r.start) return r;
    const first = t.lineOf(r.start);
    const last = t.lineOf(r.end - 1);
    if (r.start != motions.firstNonBlank(t, first)) return r;
    for (t.slice(r.end, t.lineEnd(last))) |b| if (b != ' ' and b != '\t') return r;
    return operators.linesRange(t, first, last);
}

/// `g[` / `g]` + an object's key: a motion to its first / last character.
fn objectEdge(comptime kind: ObjectKind, comptime end: bool) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            const t = ed.text();
            const from = ed.view.cursor;
            const r = objectAt(ed, kind, .around, from, c.count) orelse return fail(ed);
            const to = if (!end) r.start else if (r.end > r.start) motions.prevChar(t, r.end) else r.start;
            try finishMotion(ed, from, to, if (end) .inclusive else .exclusive, .reset);
        }
    }.run;
}

/// `gc` after an operator: the block of comment lines at the cursor.
pub fn commentObject(c: Context) !void {
    const ed = c.ed;
    const t = ed.text();
    const b = comment.block(t, ed.cursorLine(), textops.commentStyle(ed, ed.cursorLine())) orelse return fail(ed);
    const r = operators.linesRange(t, b[0], b[1]);
    switch (ed.mode) {
        .operator => try ed.applyPending(r),
        .visual => code_motion.selectRange(ed, r),
        else => {},
    }
}
