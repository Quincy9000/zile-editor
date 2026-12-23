//! Operators (d c y > < gu gU g~, and mini.nvim's comment, replace,
//! exchange, sort, multiply, align), their shortcuts (x X D C Y S), and
//! surrounds (ys ds cs).

const motions = @import("../core/motions.zig");
const operators = @import("../editing/operators.zig");
const pairs = @import("../editing/pairs.zig");
const textops = @import("../editing/textops.zig");
const filtering = @import("../editor/filtering.zig");
const row_model = @import("../editor/row_model.zig");
const code_motion = @import("../editor/code_motion.zig");
const block_visual = @import("../editor/block_visual.zig");
const git_ops = @import("../editor/git_ops.zig");
const Operator = operators.Operator;
const MotionKind = operators.MotionKind;

const cmds = @import("../commands.zig");
const Command = cmds.Command;
const Context = cmds.Context;
const Handler = cmds.Handler;

const Target = @import("motions.zig").Target;
const left = @import("motions.zig").left;
const lineEnd = @import("motions.zig").lineEnd;
const right = @import("motions.zig").right;

const startSearch = @import("search.zig").startSearch;

const commentObject = @import("text_objects.zig").commentObject;

pub const commands = [_]Command{
    // Operators: wait for a motion or text object (or act on the selection).
    .{ .name = "delete", .doc = "Delete", .run = operator(.delete), .repeat = true },
    .{ .name = "change", .doc = "Change", .run = operator(.change), .repeat = true },
    .{ .name = "yank", .doc = "Yank", .run = yankCmd, .ghost = true },
    .{ .name = "indent", .doc = "Indent", .run = operator(.indent), .repeat = true },
    .{ .name = "outdent", .doc = "Outdent", .run = operator(.outdent), .repeat = true },
    .{ .name = "lowercase", .doc = "Lowercase", .run = operator(.lowercase), .repeat = true },
    .{ .name = "uppercase", .doc = "Uppercase", .run = operator(.uppercase), .repeat = true },
    .{ .name = "toggle_case", .doc = "Toggle case", .run = operator(.toggle_case), .repeat = true },
    .{ .name = "operate_line", .doc = "Whole line", .run = operateLine, .hidden = true, .ghost = true },
    .{ .name = "cancel", .doc = "Cancel", .run = cancel, .hidden = true, .ghost = true },

    // Operator + motion shortcuts
    .{ .name = "delete_char", .doc = "Delete character", .run = opMotion(.delete, right, .exclusive), .repeat = true },
    .{ .name = "delete_char_before", .doc = "Delete character before", .run = opMotion(.delete, left, .exclusive), .repeat = true },
    .{ .name = "delete_to_line_end", .doc = "Delete to end of line", .run = opMotion(.delete, lineEnd, .inclusive), .repeat = true },
    .{ .name = "change_to_line_end", .doc = "Change to end of line", .run = opMotion(.change, lineEnd, .inclusive), .repeat = true },
    .{ .name = "yank_to_line_end", .doc = "Yank to end of line", .run = yankToLineEnd, .ghost = true },
    .{ .name = "substitute_line", .doc = "Substitute line", .run = opLines(.change), .repeat = true },

    // Surround (ys ds cs; S or gs in visual)
    .{ .name = "surround_or_snipe", .doc = "Surround (after y/d/c), else snipe", .run = surroundOrSnipe },
    .{ .name = "surround_add", .doc = "Surround with", .run = surroundStep(.add), .takes_char = true, .hidden = true },
    .{ .name = "surround_delete", .doc = "Delete surrounding", .run = surroundStep(.delete), .takes_char = true, .hidden = true },
    .{ .name = "surround_change_from", .doc = "Change surrounding", .run = surroundStep(.change_from), .takes_char = true, .hidden = true },
    .{ .name = "surround_change_to", .doc = "Change surrounding to", .run = surroundStep(.change_to), .takes_char = true, .hidden = true },
    .{ .name = "surround_visual", .doc = "Surround selection", .run = surroundStep(.visual), .takes_char = true, .repeat = true },

    // mini.nvim: comment, operators, align, splitjoin, trailspace.
    .{ .name = "comment", .doc = "Comment / uncomment", .run = operator(.comment), .repeat = true },
    .{ .name = "toggle_comment", .doc = "Comment / uncomment line(s)", .run = toggleComment, .repeat = true },
    .{ .name = "comment_object", .doc = "comment block", .run = commentObject, .hidden = true },
    .{ .name = "replace_with_register", .doc = "Replace with register", .run = operator(.replace), .repeat = true },
    .{ .name = "exchange", .doc = "Exchange (twice: swaps two texts)", .run = operator(.exchange) },
    .{ .name = "sort", .doc = "Sort lines / list items", .run = operator(.sort), .repeat = true },
    .{ .name = "multiply", .doc = "Duplicate", .run = operator(.multiply), .repeat = true },
    .{ .name = "replace_line", .doc = "Whole line", .run = operatorLine(.replace), .hidden = true },
    .{ .name = "exchange_line", .doc = "Whole line", .run = operatorLine(.exchange), .hidden = true },
    .{ .name = "multiply_line", .doc = "Whole line", .run = operatorLine(.multiply), .hidden = true },
    .{ .name = "align", .doc = "Align lines on a character", .run = operator(.@"align"), .repeat = true },
    .{ .name = "reindent", .doc = "Indent by the brackets around", .run = operator(.reindent), .repeat = true },
    .{ .name = "wrap_text", .doc = "Break lines to fit (textwidth)", .run = operator(.wrap), .repeat = true },
    .{ .name = "filter_lines", .doc = "Through a shell command", .run = filterLines },
    .{ .name = "reindent_line", .doc = "Whole line", .run = operatorLine(.reindent), .hidden = true },
    .{ .name = "wrap_line", .doc = "Whole line", .run = operatorLine(.wrap), .hidden = true },
    .{ .name = "filter_line", .doc = "Whole line", .run = operatorLine(.filter), .hidden = true },
    .{ .name = "align_char", .doc = "Align on", .run = alignChar, .takes_char = true, .hidden = true },
    .{ .name = "split_join", .doc = "Split / join arguments", .run = splitJoin, .repeat = true },
    .{ .name = "trim_trailing_whitespace", .doc = "Trim trailing whitespace", .run = trimTrailing, .once = true },
};

/// A doubled mini operator (`grr`, `gxx`, `gmm`): the whole line. After
/// another operator the key means nothing (`dr` is not `dd`).
fn operatorLine(comptime op: Operator) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            if (c.ed.pendingOperator() != op) return c.ed.resetCommand();
            try operateLine(c);
        }
    }.run;
}

/// `<C-/>`: comments or uncomments [count] lines (visual: the selected
/// lines) in any mode. The cursor stays on the text it was on.
fn toggleComment(c: Context) !void {
    const ed = c.ed;
    const t = ed.text();
    const line = ed.cursorLine();
    var first = line;
    var last = @min(line + c.count - 1, t.lineCount() - 1);
    if (ed.mode == .visual) {
        first = t.lineOf(@min(ed.view.anchor, ed.view.cursor));
        last = t.lineOf(@max(ed.view.anchor, ed.view.cursor));
        code_motion.exitVisual(ed);
    }
    const col = ed.view.cursor - t.lineStart(line);
    const indent = motions.firstNonBlank(t, line) - t.lineStart(line);
    const old_len = t.lineLen(line);
    try textops.toggleComment(ed, first, last);
    // The prefix came or went before the cursor: move with the text.
    const new_len = t.lineLen(line);
    const moved = if (col < indent) col else if (new_len >= old_len) col + (new_len - old_len) else col -| (old_len - new_len);
    ed.setCursor(t.lineStart(line) + @min(moved, new_len));
}

/// `!`: from visual mode the selection stays while the command is asked for.
fn filterLines(c: Context) !void {
    const ed = c.ed;
    if (ed.mode == .visual) return filtering.ask(ed, code_motion.visualRange(ed));
    try operator(.filter)(c);
}

fn alignChar(c: Context) !void {
    c.ed.dot.repeatable = true;
    try textops.alignLines(c.ed, c.ed.align_range, c.char);
}

fn splitJoin(c: Context) !void {
    try textops.splitJoin(c.ed);
}

fn trimTrailing(c: Context) !void {
    const n = try textops.trimTrailing(c.ed);
    c.ed.setMessage(.info, "trimmed {d} line(s)", .{n});
}

pub fn operator(comptime op: Operator) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            switch (ed.mode) {
                .visual => {
                    if (block_visual.active(ed)) return block_visual.apply(ed, op, c.register);
                    const r = code_motion.visualRange(ed);
                    code_motion.exitVisual(ed);
                    try operators.apply(ed, op, r, c.register);
                    // A yank leaves the cursor where it was before `v`.
                    if (op == .yank) ed.setCursor(@min(ed.visual.origin, ed.text().len()));
                },
                .normal => ed.beginOperator(op, c),
                else => {},
            }
        }
    }.run;
}

/// A doubled operator (`dd`, `cc`, `yy`, `>>`, `guu`): [count] whole lines.
fn operateLine(c: Context) !void {
    const ed = c.ed;
    if (ed.mode != .operator) return;
    if (ed.ghost) |g| {
        // `yy` on a ghost line yanks [count] ghost lines of its hunk.
        const op = ed.op orelse return;
        ed.op = null;
        ed.mode = .normal;
        const h = row_model.ghostHunk(ed, g.line) orelse return;
        const last: u32 = @intCast(@min(g.k + c.count - 1, h.old_count - 1));
        return git_ops.yankGhostLines(ed, g.line, g.k, last, op.register);
    }
    const t = ed.text();
    const first = ed.cursorLine();
    try ed.applyPending(operators.linesRange(t, first, @min(first + c.count - 1, t.lineCount() - 1)));
}

fn cancel(c: Context) !void {
    c.ed.resetCommand();
}

/// An operator applied to a fixed motion (`x` = `dl`, `D` = `d$`).
fn opMotion(comptime op: Operator, comptime target: Target, comptime kind: MotionKind) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            const from = ed.view.cursor;
            const to = target(ed, from, c) orelse return;
            try operators.apply(ed, op, operators.motionRange(ed.text(), from, to, kind), c.register);
        }
    }.run;
}

/// An operator applied to [count] whole lines (`S` = `cc`).
fn opLines(comptime op: Operator) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            const t = ed.text();
            const first = ed.cursorLine();
            const r = operators.linesRange(t, first, @min(first + c.count - 1, t.lineCount() - 1));
            try operators.apply(ed, op, r, c.register);
        }
    }.run;
}

/// `y`: on ghost lines, yanks the selection (visual) or waits for `y` (`yy`).
fn yankCmd(c: Context) !void {
    const ed = c.ed;
    if (ed.ghost) |g| {
        if (ed.mode == .visual) {
            try git_ops.yankGhostLines(ed, g.line, g.anchor orelse g.k, g.k, c.register);
            code_motion.exitVisual(ed);
            return;
        }
        if (ed.mode == .normal) return ed.beginOperator(.yank, c);
        return;
    }
    try operator(.yank)(c);
}

/// `Y`: yank to the end of the line (also on a ghost line).
fn yankToLineEnd(c: Context) !void {
    const ed = c.ed;
    if (ed.ghost) |g| {
        const text = row_model.ghostText(ed, g.line, g.k);
        try ed.registers.store(c.register, .yank, text[@min(g.col, text.len)..], false);
        return;
    }
    try opMotion(.yank, lineEnd, .inclusive)(c);
}

/// `s` after an operator: `ys` starts a surround (`ysiw)`, `yss)`), `ds` and
/// `cs` read the pair to delete or change. After other operators it is still
/// the snipe motion (`gUs...`).
fn surroundOrSnipe(c: Context) !void {
    const ed = c.ed;
    const op = ed.op orelse return;
    switch (op.op) {
        .yank => ed.op.?.op = .surround, // still waiting for a motion
        .sort => try operateLine(c), // `gss`
        .surround => {
            // `yss`: [count] lines.
            const t = ed.text();
            const first = ed.cursorLine();
            const r = operators.linesRange(t, first, @min(first + op.count * c.count - 1, t.lineCount() - 1));
            ed.op = null;
            ed.setMode(.normal);
            ed.awaitSurroundChar(r);
        },
        .delete, .change => {
            ed.op = null;
            ed.setMode(.normal);
            if (op.op == .delete) ed.awaitChar("surround_delete", op.count) else ed.awaitChar("surround_change_from", op.count);
        },
        else => try startSearch(true, .snipe)(c),
    }
}

fn surroundStep(comptime step: enum { add, delete, change_from, change_to, visual }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            // These finish a change that `.` repeats.
            if (step != .change_from) ed.dot.repeatable = true;
            switch (step) {
                .add => try pairs.add(ed, ed.surround_range, c.char, false),
                .delete => try pairs.delete(ed, c.char, c.count),
                .change_from => {
                    ed.surround_from = c.char;
                    ed.awaitChar("surround_change_to", c.count);
                },
                .change_to => try pairs.change(ed, ed.surround_from, c.char, c.count),
                .visual => {
                    if (ed.mode != .visual) return;
                    const r = code_motion.visualRange(ed);
                    code_motion.exitVisual(ed);
                    try pairs.add(ed, r, c.char, r.linewise);
                },
            }
        }
    }.run;
}
