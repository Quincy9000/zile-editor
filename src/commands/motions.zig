//! Cursor motions (also an operator's range): characters, words, lines,
//! finds, brackets, paragraphs, the screen; j/k through ghost lines; jumps
//! to the next diagnostic, conflict, comment or indent edge.

const std = @import("std");
const Editor = @import("../Editor.zig");
const Text = @import("../core/Text.zig");
const motions = @import("../core/motions.zig");
const operators = @import("../editing/operators.zig");
const indents = @import("../core/indent.zig");
const comment = @import("../core/comment.zig");
const bracket_jumps = @import("../editor/bracket_jumps.zig");
const row_model = @import("../editor/row_model.zig");
const folding = @import("../editor/folding.zig");
const row_search = @import("../editor/row_search.zig");
const MotionKind = operators.MotionKind;

const cmds = @import("../commands.zig");
const Command = cmds.Command;
const Context = cmds.Context;
const Handler = cmds.Handler;

const searchNextCmd = @import("search.zig").searchNextCmd;

const blockSideways = @import("visual.zig").blockSideways;

pub const commands = [_]Command{
    .{ .name = "move_left", .doc = "Left", .run = blockSideways(false, ghostCol(.left, motion(left, .exclusive, .reset))), .ghost = true },
    .{ .name = "move_right", .doc = "Right", .run = blockSideways(true, ghostCol(.right, motion(right, .exclusive, .reset))), .ghost = true },
    .{ .name = "move_down", .doc = "Down", .run = verticalRow(1), .ghost = true },
    .{ .name = "move_up", .doc = "Up", .run = verticalRow(-1), .ghost = true },
    .{ .name = "word_forward", .doc = "Next word", .run = wordMotion(.forward, false), .ghost = true },
    .{ .name = "word_backward", .doc = "Previous word", .run = wordMotion(.backward, false), .ghost = true },
    .{ .name = "word_end", .doc = "End of word", .run = wordMotion(.end, false), .ghost = true },
    .{ .name = "word_end_backward", .doc = "End of the word before", .run = wordEndBackward(false) },
    .{ .name = "big_word_end_backward", .doc = "End of the WORD before", .run = wordEndBackward(true) },
    .{ .name = "name_forward", .doc = "Next name (over punctuation)", .run = nameHop(true) },
    .{ .name = "name_backward", .doc = "Previous name (over punctuation)", .run = nameHop(false) },
    .{ .name = "big_word_forward", .doc = "Next WORD", .run = wordMotion(.forward, true), .ghost = true },
    .{ .name = "big_word_backward", .doc = "Previous WORD", .run = wordMotion(.backward, true), .ghost = true },
    .{ .name = "big_word_end", .doc = "End of WORD", .run = wordMotion(.end, true), .ghost = true },
    .{ .name = "line_start", .doc = "Start of line", .run = ghostCol(.start, motion(lineStart, .exclusive, .reset)), .ghost = true },
    .{ .name = "first_non_blank", .doc = "First non-blank", .run = ghostCol(.first_non_blank, motion(firstNonBlank, .exclusive, .reset)), .ghost = true },
    .{ .name = "line_end", .doc = "End of line", .run = ghostCol(.end, motion(lineEnd, .inclusive, .eol)), .ghost = true },
    .{ .name = "goto_first_line", .doc = "First line (or line [count])", .run = motion(firstLine, .linewise, .reset), .jump = true },
    .{ .name = "goto_last_line", .doc = "Last line (or line [count])", .run = motion(lastLine, .linewise, .reset), .jump = true },
    .{ .name = "find_char", .doc = "Find character", .run = ghostFind(.{ .forward = true, .till = false }, motion(findChar(true, false), .inclusive, .reset)), .takes_char = true, .ghost = true },
    .{ .name = "find_char_backward", .doc = "Find character backward", .run = ghostFind(.{ .forward = false, .till = false }, motion(findChar(false, false), .exclusive, .reset)), .takes_char = true, .ghost = true },
    .{ .name = "till_char", .doc = "Till character", .run = ghostFind(.{ .forward = true, .till = true }, motion(findChar(true, true), .inclusive, .reset)), .takes_char = true, .ghost = true },
    .{ .name = "till_char_backward", .doc = "Till character backward", .run = ghostFind(.{ .forward = false, .till = true }, motion(findChar(false, true), .exclusive, .reset)), .takes_char = true, .ghost = true },
    .{ .name = "repeat_find", .doc = "Repeat f/t", .run = ghostFind(.repeat, repeatFind(false)), .ghost = true },
    .{ .name = "repeat_find_reverse", .doc = "Repeat f/t backward", .run = ghostFind(.repeat_reverse, repeatFind(true)), .ghost = true },
    .{ .name = "match_bracket", .doc = "Matching bracket", .run = motion(matchBracket, .inclusive, .reset), .jump = true },
    .{ .name = "paragraph_forward", .doc = "Next paragraph", .run = motion(paragraphForward, .exclusive, .reset), .jump = true },
    .{ .name = "paragraph_backward", .doc = "Previous paragraph", .run = motion(paragraphBackward, .exclusive, .reset), .jump = true },
    .{ .name = "screen_top", .doc = "Top of screen", .run = motion(screenLine(.top), .linewise, .reset), .jump = true, .in_view = true },
    .{ .name = "screen_middle", .doc = "Middle of screen", .run = motion(screenLine(.middle), .linewise, .reset), .jump = true, .in_view = true },
    .{ .name = "screen_bottom", .doc = "Bottom of screen", .run = motion(screenLine(.bottom), .linewise, .reset), .jump = true, .in_view = true },

    // mini.bracketed
    .{ .name = "next_diagnostic", .doc = "Next diagnostic", .run = bracketed(.diagnostic, true), .once = true, .jump = true },
    .{ .name = "previous_diagnostic", .doc = "Previous diagnostic", .run = bracketed(.diagnostic, false), .once = true, .jump = true },
    .{ .name = "next_conflict", .doc = "Next conflict marker", .run = bracketed(.conflict, true), .once = true, .jump = true },
    .{ .name = "previous_conflict", .doc = "Previous conflict marker", .run = bracketed(.conflict, false), .once = true, .jump = true },
    .{ .name = "next_comment", .doc = "Next comment block", .run = bracketed(.comment, true), .once = true, .jump = true },
    .{ .name = "previous_comment", .doc = "Previous comment block", .run = bracketed(.comment, false), .once = true, .jump = true },
    .{ .name = "indent_scope_top", .doc = "Top of indent scope", .run = motion(indentEdge(false), .linewise, .reset), .jump = true },
    .{ .name = "indent_scope_bottom", .doc = "Bottom of indent scope", .run = motion(indentEdge(true), .linewise, .reset), .jump = true },
};

/// `ghi` / `gli`: the line above / below the cursor's indent scope (its
/// border); pressed again it goes on to the next scope out.
fn indentEdge(comptime bottom: bool) Target {
    return struct {
        fn target(ed: *Editor, from: usize, _: Context) ?usize {
            const t = ed.text();
            const s = indents.scope(t, t.lineOf(from), ed.options.tab_width, false) orelse return null;
            const line = if (bottom) s.bottom orelse s.last else s.top orelse s.first;
            return motions.firstNonBlank(t, line);
        }
    }.target;
}

fn bracketed(comptime what: enum { diagnostic, conflict, comment }, comptime forward: bool) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            for (0..c.count) |_| switch (what) {
                .diagnostic => bracket_jumps.jumpDiagnostic(c.ed, forward),
                .conflict => bracket_jumps.jumpConflict(c.ed, forward),
                .comment => bracket_jumps.jumpComment(c.ed, forward),
            };
        }
    }.run;
}

/// Where a motion goes from `from`, or null if it fails (e.g. `fx` with no x).
pub const Target = fn (ed: *Editor, from: usize, c: Context) ?usize;

/// What happens to the sticky column: reset it, keep it (j/k), or stick to
/// line ends ($).
const Col = enum { reset, keep, eol };

pub fn motion(comptime target: Target, comptime kind: MotionKind, comptime col: Col) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const from = c.ed.view.cursor;
            const to = target(c.ed, from, c) orelse return fail(c.ed);
            try finishMotion(c.ed, from, to, kind, col);
        }
    }.run;
}

/// Moves the cursor, or, with an operator pending, applies it to the span.
pub fn finishMotion(ed: *Editor, from: usize, to: usize, kind: MotionKind, col: Col) !void {
    if (ed.mode == .operator) return ed.applyPending(operators.motionRange(ed.text(), from, to, kind));
    switch (col) {
        .reset => ed.setCursor(to),
        .keep => ed.gotoLine(ed.text().lineOf(to)),
        .eol => {
            const t = ed.text();
            // In insert mode <End> goes past the last character.
            ed.setCursor(if (ed.mode == .insert) t.lineEnd(t.lineOf(to)) else to);
            ed.view.want_col = std.math.maxInt(usize);
        },
    }
}

/// A failed motion cancels a pending operator.
pub fn fail(ed: *Editor) void {
    if (ed.mode == .operator) ed.resetCommand();
}

pub fn stepN(t: *const Text, from: usize, n: usize, comptime step: fn (*const Text, usize) usize) usize {
    var p = from;
    for (0..n) |_| p = step(t, p);
    return p;
}

pub fn leftInLine(t: *const Text, p: usize) usize {
    return if (p > t.lineStart(t.lineOf(p))) motions.prevChar(t, p) else p;
}

pub fn rightInLine(t: *const Text, p: usize) usize {
    return if (p < t.lineEnd(t.lineOf(p))) motions.nextChar(t, p) else p;
}

pub fn left(ed: *Editor, from: usize, c: Context) ?usize {
    return stepN(ed.text(), from, c.count, leftInLine);
}

pub fn right(ed: *Editor, from: usize, c: Context) ?usize {
    return stepN(ed.text(), from, c.count, rightInLine);
}

// j/k count a closed fold as one line.
pub fn down(ed: *Editor, from: usize, c: Context) ?usize {
    const t = ed.text();
    const line = t.lineOf(from);
    const target = folding.stepVisible(ed, line, @intCast(c.count));
    if (target == folding.visibleLine(ed, line)) return null;
    return t.lineStart(target);
}

pub fn up(ed: *Editor, from: usize, c: Context) ?usize {
    const t = ed.text();
    const line = t.lineOf(from);
    const target = folding.stepVisible(ed, line, -@as(isize, @intCast(c.count)));
    if (target == folding.visibleLine(ed, line)) return null;
    return t.lineStart(target);
}

/// C-l / C-h: from name to name (`motions.nameForward`).
fn nameHop(comptime forward: bool) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            const t = ed.text();
            const from = ed.view.cursor;
            var to = from;
            for (0..c.count) |_| to = if (forward) motions.nameForward(t, to) else motions.nameBackward(t, to);
            return finishMotion(ed, from, to, .exclusive, .reset);
        }
    }.run;
}

fn wordMotion(comptime which: enum { forward, backward, end }, comptime big: bool) Handler {
    const step = switch (which) {
        .forward => motions.wordForward,
        .backward => motions.wordBackward,
        .end => motions.wordEnd,
    };
    const kind: MotionKind = if (which == .end) .inclusive else .exclusive;
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            // Across ghost lines (on one, or with some on screen) words are
            // found row by row, so they reach into and through ghost lines.
            const row_mode = ed.mode == .normal or (ed.mode == .visual and ed.ghost != null);
            if (row_mode and (ed.ghost != null or row_model.hasGhosts(ed))) return rowWords(ed, which, big, c.count);
            const t = ed.text();
            const from = ed.view.cursor;
            // vim's special case: `cw` on a word changes to its end, not up to
            // the next word.
            if (which == .forward and ed.pendingOperator() == .change and !motions.isSpaceAt(t, from)) {
                var to = motions.wordEndCurrent(t, from, big);
                for (1..c.count) |_| to = motions.wordEnd(t, to, big);
                return finishMotion(ed, from, to, .inclusive, .reset);
            }
            var to = from;
            for (0..c.count) |i| {
                const next = step(t, to, big);
                // After an operator, the last `w` doesn't go on to the next
                // line: `dw` on a line's last word takes it (and the blanks
                // after it), not the line break and what follows. An empty
                // line is the exception: it is taken whole.
                if (which == .forward and ed.mode == .operator and i + 1 == c.count and t.lineOf(next) > t.lineOf(to)) {
                    const line = t.lineOf(to);
                    if (t.lineStart(line) == t.lineEnd(line)) {
                        // Begun in its line's indentation: whole lines, as
                        // any motion that ends at a line's start is.
                        const first = t.lineOf(from);
                        if (from <= motions.firstNonBlank(t, first)) return ed.applyPending(operators.linesRange(t, first, line));
                        return ed.applyPending(.{ .start = from, .end = to });
                    }
                    return finishMotion(ed, from, t.lineEnd(line), kind, .reset);
                }
                to = next;
            }
            try finishMotion(ed, from, to, kind, .reset);
        }
    }.run;
}

fn wordEndBackward(comptime big: bool) Handler {
    return motion(struct {
        fn target(ed: *Editor, from: usize, c: Context) ?usize {
            var to = from;
            for (0..c.count) |_| to = motions.wordEndBackward(ed.text(), to, big);
            return to;
        }
    }.target, .inclusive, .reset);
}

// Word motions over screen rows (text and ghost lines), one line at a time.

const WordClass = enum { space, word, punct };

fn wordClass(b: u8, big: bool) WordClass {
    if (b == ' ' or b == '\t') return .space;
    if (big) return .word;
    if (b >= 0x80 or b == '_' or std.ascii.isAlphanumeric(b)) return .word;
    return .punct;
}

/// Start of the next word after `col` in `line`, if any.
fn nextWordIn(line: []const u8, col: usize, big: bool) ?usize {
    var i = col;
    if (i < line.len) {
        const cls = wordClass(line[i], big);
        if (cls != .space) while (i < line.len and wordClass(line[i], big) == cls) : (i += 1) {};
    }
    while (i < line.len and wordClass(line[i], big) == .space) i += 1;
    return if (i < line.len) i else null;
}

/// End of the next word ending after `col` in `line`, if any.
fn nextWordEndIn(line: []const u8, col: usize, big: bool) ?usize {
    var i = col + 1;
    while (i < line.len and wordClass(line[i], big) == .space) i += 1;
    if (i >= line.len) return null;
    const cls = wordClass(line[i], big);
    while (i + 1 < line.len and wordClass(line[i + 1], big) == cls) i += 1;
    return i;
}

/// Start of the word before `col` in `line`, if any.
fn prevWordIn(line: []const u8, col: usize, big: bool) ?usize {
    if (col == 0) return null;
    var i = @min(col, line.len) - 1;
    while (i > 0 and wordClass(line[i], big) == .space) i -= 1;
    if (wordClass(line[i], big) == .space) return null;
    const cls = wordClass(line[i], big);
    while (i > 0 and wordClass(line[i - 1], big) == cls) i -= 1;
    return i;
}

fn firstWordIn(line: []const u8) usize {
    return std.mem.indexOfNone(u8, line, " \t") orelse 0;
}

fn rowText(ed: *Editor, r: Editor.Row) []const u8 {
    return row_search.rowText(ed, r);
}

const FindKind = union(enum) {
    find: struct { forward: bool, till: bool },
    repeat,
    repeat_reverse,
};

/// f / F / t / T and ; / , within a ghost line; elsewhere `normal`.
pub fn ghostFind(comptime kind: anytype, comptime normal: Handler) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            const g = &(ed.ghost orelse return normal(c));
            var f: motions.Find = undefined;
            var repeat = false;
            if (@TypeOf(kind) == @TypeOf(.repeat)) {
                f = ed.find.last orelse return;
                if (kind == .repeat_reverse) f.forward = !f.forward;
                repeat = true;
            } else {
                f = motions.Find.init(c.char, kind.forward, kind.till) orelse return;
                ed.find.last = f;
            }
            // Search the ghost line as a one-line text.
            var tmp = try Text.init(ed.gpa, row_model.ghostText(ed, g.line, g.k));
            defer tmp.deinit(ed.gpa);
            if (motions.findInLine(&tmp, @min(g.col, tmp.len()), f, c.count, repeat)) |col| {
                g.col = col;
                ed.view.want_col = col;
            }
        }
    }.run;
}

/// w / b / e over rows: within the current line, then on to the next/previous
/// row (ghost or text). Empty lines count as words, like vim.
fn rowWords(ed: *Editor, which: anytype, big: bool, count: usize) void {
    var r = row_model.cursorRow(ed);
    var col = if (ed.ghost) |g| g.col else ed.view.cursor - ed.text().lineStart(ed.cursorLine());
    for (0..count) |_| {
        const line = rowText(ed, r);
        switch (which) {
            .forward => if (nextWordIn(line, col, big)) |c| {
                col = c;
            } else {
                const next = row_model.nextRow(ed, r);
                if (next.eql(r)) break;
                r = next;
                col = firstWordIn(rowText(ed, r));
            },
            .end => if (nextWordEndIn(line, col, big)) |c| {
                col = c;
            } else {
                // The first word end on a following non-empty row.
                var n = r;
                while (true) {
                    const next = row_model.nextRow(ed, n);
                    if (next.eql(n)) break;
                    n = next;
                    const text = rowText(ed, n);
                    const start = firstWordIn(text);
                    if (start < text.len) {
                        r = n;
                        col = if (start + 1 < text.len and wordClass(text[start + 1], big) == wordClass(text[start], big))
                            nextWordEndIn(text, start, big) orelse start
                        else
                            start;
                        break;
                    }
                }
            },
            .backward => if (prevWordIn(line, col, big)) |c| {
                col = c;
            } else {
                const prev = row_model.prevRow(ed, r);
                if (prev.eql(r)) break;
                r = prev;
                const text = rowText(ed, r);
                col = prevWordIn(text, text.len, big) orelse 0;
            },
        }
    }
    if (r.ghost) |k| {
        const anchor = if (ed.ghost) |g| (if (g.line == r.line) g.anchor else null) else null;
        ed.ghost = .{ .line = r.line, .k = k, .col = col, .anchor = anchor };
        ed.view.want_col = col;
    } else {
        ed.ghost = null;
        const t = ed.text();
        ed.setCursor(t.lineStart(r.line) + @min(col, t.lineLen(r.line)));
    }
}

fn lineStart(ed: *Editor, from: usize, _: Context) ?usize {
    const t = ed.text();
    return t.lineStart(t.lineOf(from));
}

fn firstNonBlank(ed: *Editor, from: usize, _: Context) ?usize {
    const t = ed.text();
    return motions.firstNonBlank(t, t.lineOf(from));
}

/// `$`: the last character of the line ([count - 1] lines down).
pub fn lineEnd(ed: *Editor, from: usize, c: Context) ?usize {
    const t = ed.text();
    const line = @min(t.lineOf(from) + c.count - 1, t.lineCount() - 1);
    if (t.lineLen(line) == 0) return t.lineStart(line);
    return motions.prevChar(t, t.lineEnd(line));
}

fn firstLine(ed: *Editor, _: usize, c: Context) ?usize {
    const t = ed.text();
    return motions.firstNonBlank(t, if (c.has_count) @min(c.count - 1, t.lineCount() - 1) else 0);
}

fn lastLine(ed: *Editor, _: usize, c: Context) ?usize {
    const t = ed.text();
    const last = t.lineCount() - 1;
    return motions.firstNonBlank(t, if (c.has_count) @min(c.count - 1, last) else last);
}

fn findChar(comptime forward: bool, comptime till: bool) Target {
    return struct {
        fn target(ed: *Editor, from: usize, c: Context) ?usize {
            var f = motions.Find.init(c.char, forward, till) orelse return null;
            // After an operator f/t/F/T are vim's: the character as typed,
            // on the cursor's line and nowhere else (`dfx` with no x on the
            // line deletes nothing).
            if (ed.mode == .operator) {
                f.fold = false;
                ed.find.last = f;
                return motions.findInLine(ed.text(), from, f, c.count, false);
            }
            ed.find.last = f;
            ed.find.shown = true;
            ed.find.dot = true;
            ed.snipe.dot = false;
            // `f` as a motion looks along the line from its start, wherever
            // the cursor is, so one key finds the first match and `;` walks
            // on to the rest. (After an operator, `f` still starts at the
            // cursor: `dfx` deletes forward.)
            if (forward and !till and ed.mode != .operator) {
                const t = ed.text();
                const ls = t.lineStart(t.lineOf(from));
                const le = t.lineEnd(t.lineOf(from));
                const line = t.slice(ls, le);
                var at: usize = 0;
                var n: usize = 0;
                while (motions.indexOfFold(line, at, f.needle())) |m| {
                    n += 1;
                    if (n == c.count) return ls + m;
                    at = m + 1;
                }
            }
            return motions.findAcross(ed.text(), from, f, c.count, false);
        }
    }.target;
}

pub fn repeatFind(comptime reverse: bool) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            if (ed.snipe.dot) {
                const next = comptime searchNextCmd(reverse);
                return next(c);
            }
            var f = ed.find.last orelse return fail(ed);
            if (reverse) f.forward = !f.forward;
            const from = ed.view.cursor;
            // (After an operator: on the line only, as `f` is there.)
            const to = (if (ed.mode == .operator) motions.findInLine(ed.text(), from, f, c.count, true) else motions.findAcross(ed.text(), from, f, c.count, true)) orelse return fail(ed);
            ed.find.shown = true;
            ed.find.dot = true;
            ed.snipe.dot = false;
            try finishMotion(ed, from, to, if (f.forward) .inclusive else .exclusive, .reset);
        }
    }.run;
}

fn matchBracket(ed: *Editor, from: usize, _: Context) ?usize {
    return motions.matchBracket(ed.text(), from);
}

fn paragraphForward(ed: *Editor, from: usize, c: Context) ?usize {
    return motions.paragraphForward(ed.text(), from, c.count);
}

fn paragraphBackward(ed: *Editor, from: usize, c: Context) ?usize {
    return motions.paragraphBackward(ed.text(), from, c.count);
}

fn screenLine(comptime where: enum { top, middle, bottom }) Target {
    return struct {
        fn target(ed: *Editor, _: usize, c: Context) ?usize {
            const t = ed.text();
            const first = ed.view.top;
            const last = @min(first + ed.view.rows - 1, t.lineCount() - 1);
            // Like vim, H and L stay `scrolloff` lines from the edge (unless at
            // the start/end of the text).
            const so = ed.effectiveScrolloff();
            const line = switch (where) {
                .top => @min(@max(first + c.count - 1, if (first == 0) 0 else first + so), last),
                .middle => first + (last - first) / 2,
                .bottom => @max((last + 1) -| c.count, if (last == t.lineCount() - 1) last else last -| so, first),
            };
            return motions.firstNonBlank(t, @min(line, last));
        }
    }.target;
}

/// j/k: step screen rows, onto and through ghost lines. With an operator, or in
/// visual mode on text, they move over text lines only.
pub fn verticalRow(comptime dir: isize) Handler {
    const text_motion = motion(if (dir > 0) down else up, .linewise, .keep);
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            if (ed.mode == .operator or ed.mode == .insert or (ed.mode == .visual and ed.ghost == null)) {
                return text_motion(c);
            }
            const delta = dir * @as(isize, @intCast(c.count));
            // Wrapped lines and lens rows: a row at a time on screen (lens
            // and diagnostic rows skipped); a count moves whole lines.
            if (row_model.layered(ed) and ed.mode == .normal and ed.ghost == null) {
                if (c.has_count) {
                    const t = ed.text();
                    const line = folding.stepVisible(ed, t.lineOf(ed.view.cursor), delta);
                    return row_model.setCursorRow(ed, .{ .line = line, .sub = @intCast(row_model.lensRows(ed, line)) });
                }
                var r = row_model.cursorRow(ed);
                var n = @abs(delta);
                while (n > 0) : (n -= 1) {
                    var next = if (dir > 0) row_model.nextRow(ed, r) else row_model.prevRow(ed, r);
                    // Over a lens row or a diagnostic's (they aren't text).
                    while (!row_model.isTextRow(ed, next)) {
                        const further = if (dir > 0) row_model.nextRow(ed, next) else row_model.prevRow(ed, next);
                        if (further.eql(next)) break;
                        next = further;
                    }
                    if (next.eql(r) or !row_model.isTextRow(ed, next)) break;
                    r = next;
                }
                return row_model.setCursorRow(ed, r);
            }
            var target = row_model.stepRows(ed, row_model.cursorRow(ed), delta);
            if (ed.mode == .visual) {
                // A selection of ghost lines stays within its hunk.
                const g = ed.ghost.?;
                const h = row_model.ghostHunk(ed, g.line) orelse return;
                if (target.line != g.line or target.ghost == null) {
                    const k = std.math.clamp(@as(isize, g.k) + delta, 0, @as(isize, h.old_count) - 1);
                    target = .{ .line = g.line, .ghost = @intCast(k) };
                }
            }
            row_model.setCursorRow(ed, target);
        }
    }.run;
}

/// h / l / 0 / ^ / $ move within a ghost line; elsewhere they are `normal`.
fn ghostCol(comptime action: enum { left, right, start, first_non_blank, end }, comptime normal: Handler) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            const g = &(ed.ghost orelse return normal(c));
            const text = row_model.ghostText(ed, g.line, g.k);
            g.col = switch (action) {
                .left => g.col -| c.count,
                .right => @min(g.col + c.count, text.len -| 1),
                .start => 0,
                .first_non_blank => std.mem.indexOfNone(u8, text, " \t") orelse 0,
                .end => text.len -| 1,
            };
            ed.view.want_col = if (action == .end) std.math.maxInt(usize) else g.col;
        }
    }.run;
}
