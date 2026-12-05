//! Vim text objects as pure functions of (text, cursor) -> range.
//! `inner` ("i") excludes delimiters/surrounding space, `around` ("a") includes them.

const std = @import("std");
const Text = @import("Text.zig");
const motions = @import("motions.zig");

/// Byte range `[start, end)`. Linewise ranges cover whole lines: `start` is a
/// line start and `end` the end of the last line (before its newline).
pub const Range = struct {
    start: usize,
    end: usize,
    linewise: bool = false,
};

pub const Scope = enum { inner, around };

const Class = enum { space, word, punct };

fn classOf(b: u8, big: bool) Class {
    if (b == ' ' or b == '\t') return .space;
    if (big) return .word;
    if (b >= 0x80 or b == '_' or std.ascii.isAlphanumeric(b)) return .word;
    return .punct;
}

/// iw / aw / iW / aW, within the cursor's line.
pub fn word(t: *const Text, pos: usize, scope: Scope, big: bool, count: usize) ?Range {
    const line = t.lineOf(pos);
    const ls = t.lineStart(line);
    const le = t.lineEnd(line);
    if (ls == le) return null;
    const p = @min(pos, le - 1);

    const run = struct {
        fn end(tt: *const Text, from: usize, limit: usize, b: bool) usize {
            const c = classOf(tt.byteAt(from), b);
            var e = from;
            while (e < limit and classOf(tt.byteAt(e), b) == c) e += 1;
            return e;
        }
    }.end;

    var start = p;
    const c0 = classOf(t.byteAt(p), big);
    while (start > ls and classOf(t.byteAt(start - 1), big) == c0) start -= 1;
    var end = run(t, p, le, big);
    if (scope == .inner) {
        // Each further count adds the next run (word or whitespace).
        for (1..count) |_| {
            if (end >= le) break;
            end = run(t, end, le, big);
        }
        return .{ .start = start, .end = end };
    }
    // Around, as vim counts it: each step takes what comes next with its
    // neighbour, a word and the whitespace after it, or whitespace and the
    // word after it. (`end` is past the first run already.)
    if (end < le and (c0 == .space or classOf(t.byteAt(end), big) == .space)) end = run(t, end, le, big);
    for (1..count) |_| {
        if (end >= le) break;
        const white = classOf(t.byteAt(end), big) == .space;
        end = run(t, end, le, big);
        if (end < le and (white or classOf(t.byteAt(end), big) == .space)) end = run(t, end, le, big);
    }
    // From a word, with no whitespace after the last one: what is before.
    if (c0 != .space and classOf(t.byteAt(end - 1), big) != .space) {
        while (start > ls and classOf(t.byteAt(start - 1), big) == .space) start -= 1;
    }
    return .{ .start = start, .end = end };
}

/// How far ahead (in lines) objects look for a pair when the cursor isn't in
/// one, like mini.ai's `n_lines`.
pub const seek_lines = 50;

/// i" / a" (and ' `): the quoted string around or after the cursor on its
/// line, else the first one on the following lines.
pub fn quote(t: *const Text, pos: usize, q: u8, scope: Scope) ?Range {
    if (quoteOnLine(t, pos, q, scope)) |r| return r;
    const first = t.lineOf(pos) + 1;
    for (first..@min(t.lineCount(), first + seek_lines)) |line| {
        if (quoteOnLine(t, t.lineStart(line), q, scope)) |r| return r;
    }
    return null;
}

/// `iq` / `aq`: whichever kind of quote is nearest: the innermost around
/// the cursor, else the next one.
pub fn anyQuote(t: *const Text, pos: usize, scope: Scope) ?Range {
    var best: ?Range = null;
    var best_outer: Range = undefined;
    for ("\"'`") |q| {
        const outer = quote(t, pos, q, .around) orelse continue;
        const covers = outer.start <= pos;
        const better = if (best == null) true else blk: {
            const best_covers = best_outer.start <= pos;
            if (covers != best_covers) break :blk covers;
            // Both around the cursor: the inner one; both ahead: the nearer.
            break :blk if (covers) outer.start > best_outer.start else outer.start < best_outer.start;
        };
        if (better) {
            best = quote(t, pos, q, scope);
            best_outer = outer;
        }
    }
    return best;
}

fn quoteOnLine(t: *const Text, pos: usize, q: u8, scope: Scope) ?Range {
    const line = t.lineOf(pos);
    const ls = t.lineStart(line);
    const le = t.lineEnd(line);
    // Pair unescaped quotes left to right: (0,1), (2,3), ...
    var open: ?usize = null;
    var i = ls;
    while (i < le) : (i += 1) {
        const b = t.byteAt(i);
        if (b == '\\') {
            i += 1;
            continue;
        }
        if (b != q) continue;
        if (open) |o| {
            if (pos <= i) {
                if (scope == .inner) return .{ .start = o + 1, .end = i };
                var end = i + 1;
                while (end < le and (t.byteAt(end) == ' ' or t.byteAt(end) == '\t')) end += 1;
                return .{ .start = o, .end = end };
            }
            open = null;
        } else open = i;
    }
    return null;
}

/// i( / a( and friends: the innermost bracket pair around the cursor
/// (`count` levels out). Not inside one: the next pair ahead (within
/// `seek_lines`), else the previous one, like mini.ai. An inner block whose
/// brackets sit on their own lines is linewise, so `di{` keeps the brace lines.
pub fn bracket(t: *const Text, pos: usize, open: u8, close: u8, scope: Scope, count: usize) ?Range {
    const pair = [_][2]u8{.{ open, close }};
    return bracketOf(t, pos, &pair, scope, count);
}

/// `ib` / `ab`: the same, for whichever of (), [] and {} is nearest.
pub fn anyBracket(t: *const Text, pos: usize, scope: Scope, count: usize) ?Range {
    return bracketOf(t, pos, &any_brackets, scope, count);
}

const any_brackets = [_][2]u8{ .{ '(', ')' }, .{ '[', ']' }, .{ '{', '}' } };

fn pairIndex(pairs: []const [2]u8, b: u8, side: u1) ?usize {
    for (pairs, 0..) |p, i| if (p[side] == b) return i;
    return null;
}

fn bracketOf(t: *const Text, pos: usize, pairs: []const [2]u8, scope: Scope, count: usize) ?Range {
    if (t.len() == 0) return null;
    if (enclosingOpen(t, pos, pairs, count)) |o| {
        if (pairFrom(t, o, pairs, scope)) |r| return r;
    }
    return seekPair(t, pos, pairs, scope);
}

/// The opening bracket `count` levels out from `pos`. The cursor on a
/// bracket counts as inside that pair.
fn enclosingOpen(t: *const Text, pos: usize, pairs: []const [2]u8, count: usize) ?usize {
    var remaining = count;
    var from = @min(pos, t.len());
    var found: ?usize = null;
    if (pos < t.len()) {
        const b = t.byteAt(pos);
        if (pairIndex(pairs, b, 0) != null) {
            found = pos;
            remaining -= 1;
        } else if (pairIndex(pairs, b, 1)) |pi| {
            found = matchBackward(t, pos, pairs[pi]) orelse return null;
            from = found.?;
            remaining -= 1;
        }
    }
    // Walk back; a closer means a pair to skip over, per kind.
    var skip: [any_brackets.len]usize = @splat(0);
    var i = from;
    while (remaining > 0) {
        if (i == 0) return null;
        i -= 1;
        const b = t.byteAt(i);
        if (pairIndex(pairs, b, 1)) |pi| {
            skip[pi] += 1;
        } else if (pairIndex(pairs, b, 0)) |pi| {
            if (skip[pi] > 0) skip[pi] -= 1 else {
                found = i;
                remaining -= 1;
            }
        }
    }
    return found;
}

fn matchBackward(t: *const Text, close_pos: usize, pair: [2]u8) ?usize {
    var o = close_pos;
    var d: usize = 0;
    while (o > 0) {
        o -= 1;
        const b = t.byteAt(o);
        if (b == pair[1]) d += 1 else if (b == pair[0]) {
            if (d == 0) return o;
            d -= 1;
        }
    }
    return null;
}

fn matchForward(t: *const Text, open_pos: usize, pair: [2]u8) ?usize {
    var c = open_pos + 1;
    var d: usize = 0;
    while (c < t.len()) : (c += 1) {
        const b = t.byteAt(c);
        if (b == pair[0]) d += 1 else if (b == pair[1]) {
            if (d == 0) return c;
            d -= 1;
        }
    }
    return null;
}

/// The range for the pair opening at `o`.
fn pairFrom(t: *const Text, o: usize, pairs: []const [2]u8, scope: Scope) ?Range {
    const pair = pairs[pairIndex(pairs, t.byteAt(o), 0).?];
    const c = matchForward(t, o, pair) orelse return null;
    if (scope == .around) return .{ .start = o, .end = c + 1 };
    const lo = t.lineOf(o);
    const lc = t.lineOf(c);
    if (lc >= lo + 2 and isBlank(t, o + 1, t.lineEnd(lo)) and motions.firstNonBlank(t, lc) == c) {
        return .{ .start = t.lineStart(lo + 1), .end = t.lineEnd(lc - 1), .linewise = true };
    }
    return .{ .start = o + 1, .end = c };
}

/// Not inside a pair: the first one opening after the cursor, else the
/// last one closing before it.
fn seekPair(t: *const Text, pos: usize, pairs: []const [2]u8, scope: Scope) ?Range {
    const line = t.lineOf(pos);
    const fwd_limit = t.lineEnd(@min(t.lineCount() - 1, line + seek_lines));
    var i = pos;
    while (i < fwd_limit) : (i += 1) {
        if (pairIndex(pairs, t.byteAt(i), 0) != null) {
            if (pairFrom(t, i, pairs, scope)) |r| return r;
        }
    }
    const back_limit = t.lineStart(line -| seek_lines);
    i = @min(pos, t.len());
    while (i > back_limit) {
        i -= 1;
        if (pairIndex(pairs, t.byteAt(i), 1)) |pi| {
            const o = matchBackward(t, i, pairs[pi]) orelse continue;
            return pairFrom(t, o, pairs, scope);
        }
    }
    return null;
}

fn isBlank(t: *const Text, from: usize, to: usize) bool {
    for (from..to) |i| {
        const b = t.byteAt(i);
        if (b != ' ' and b != '\t') return false;
    }
    return true;
}

const braces = [_][2]u8{.{ '{', '}' }};

/// is / as: a `{ }` block with its header, as whole lines: from the line the
/// statement starts on (`fn foo(...) {`, a signature over several lines,
/// the `if` of an `} else {` chain) to the line of its closing `}`, the rest
/// of an `} else {` / `} catch {` chain included. On a line that opens a
/// block it's that block; otherwise the innermost one around the cursor
/// (`count` levels out). `as` adds the comments and attributes just above
/// and the blank lines after (or before, at the end of the text).
pub fn statement(t: *const Text, pos: usize, scope: Scope, count: usize) ?Range {
    if (t.len() == 0) return null;
    const anchor = lineOpener(t, t.lineOf(pos)) orelse @min(pos, t.len() - 1);
    const open = enclosingOpen(t, anchor, &braces, @max(count, 1)) orelse return null;
    var close = matchForward(t, open, braces[0]) orelse return null;

    // Back to where the header starts: a closer before the `{` on its line
    // (`) void {` of a long signature, `} else {`) belongs to an earlier line.
    var first = t.lineOf(open);
    var at = open;
    while (unmatchedCloser(t, t.lineStart(first), at)) |c| {
        const pair = any_brackets[pairIndex(&any_brackets, t.byteAt(c), 1).?];
        at = matchBackward(t, c, pair) orelse break;
        first = t.lineOf(at);
    }
    // On through `} else {` and the like.
    var last = t.lineOf(close);
    while (lastUnmatchedOpen(t, close + 1, t.lineEnd(last))) |o| {
        close = matchForward(t, o, braces[0]) orelse break;
        last = t.lineOf(close);
    }

    if (scope == .around) {
        while (first > 0 and isPreamble(t, first - 1)) first -= 1;
        const n = t.lineCount();
        if (last + 1 < n and t.lineLen(last + 1) == 0) {
            while (last + 1 < n and t.lineLen(last + 1) == 0) last += 1;
        } else {
            while (first > 0 and t.lineLen(first - 1) == 0) first -= 1;
        }
    }
    return .{ .start = t.lineStart(first), .end = t.lineEnd(last), .linewise = true };
}

/// The `{` a line opens (its last unclosed one); for a line that opens a
/// `(` it doesn't close (`pub fn foo(`), the `{` after the matching `)`.
fn lineOpener(t: *const Text, line: usize) ?usize {
    const ls = t.lineStart(line);
    const le = t.lineEnd(line);
    if (lastUnmatchedOpen(t, ls, le)) |o| return o;
    var depth: usize = 0;
    var paren: ?usize = null;
    for (ls..le) |i| switch (t.byteAt(i)) {
        '(' => {
            if (depth == 0) paren = i;
            depth += 1;
        },
        ')' => {
            depth -|= 1;
            if (depth == 0) paren = null;
        },
        else => {},
    };
    if (paren) |p| {
        const m = matchForward(t, p, .{ '(', ')' }) orelse return null;
        return lastUnmatchedOpen(t, m + 1, t.lineEnd(t.lineOf(m)));
    }
    // A block opened and closed on the line (`while (x) {}`): that one.
    for (ls..le) |i| if (t.byteAt(i) == '{') return i;
    return null;
}

/// The last `{` in `[from, to)` not closed before `to`.
fn lastUnmatchedOpen(t: *const Text, from: usize, to: usize) ?usize {
    var depth: usize = 0;
    var i = to;
    while (i > from) {
        i -= 1;
        switch (t.byteAt(i)) {
            '}' => depth += 1,
            '{' => if (depth == 0) return i else {
                depth -= 1;
            },
            else => {},
        }
    }
    return null;
}

/// The first `)`, `]` or `}` in `[from, to)` whose opener is before `from`.
fn unmatchedCloser(t: *const Text, from: usize, to: usize) ?usize {
    var depth: [any_brackets.len]usize = @splat(0);
    for (from..to) |i| {
        const b = t.byteAt(i);
        if (pairIndex(&any_brackets, b, 0)) |pi| depth[pi] += 1 else if (pairIndex(&any_brackets, b, 1)) |pi| {
            if (depth[pi] == 0) return i;
            depth[pi] -= 1;
        }
    }
    return null;
}

/// A doc comment or attribute line that belongs to the statement below.
fn isPreamble(t: *const Text, line: usize) bool {
    const s = t.slice(motions.firstNonBlank(t, line), t.lineEnd(line));
    for ([_][]const u8{ "//", "/*", "*", "#[", "#!", "@", "# ", "--" }) |p| {
        if (std.mem.startsWith(u8, s, p)) return true;
    }
    return std.mem.eql(u8, s, "#");
}

/// ip / ap: the run of blank or non-blank lines around the cursor (linewise).
/// `ap` adds the blank lines after it (or before it, at the end of the text).
pub fn paragraph(t: *const Text, pos: usize, scope: Scope) ?Range {
    const n = t.lineCount();
    const line = t.lineOf(pos);
    // (A line of only spaces and tabs is a blank one here, as in vim.)
    const blank = blankLine(t, line);
    var first = line;
    var last = line;
    while (first > 0 and blankLine(t, first - 1) == blank) first -= 1;
    while (last + 1 < n and blankLine(t, last + 1) == blank) last += 1;
    if (scope == .around and !blank) {
        if (last + 1 < n and blankLine(t, last + 1)) {
            while (last + 1 < n and blankLine(t, last + 1)) last += 1;
        } else {
            while (first > 0 and blankLine(t, first - 1)) first -= 1;
        }
    }
    return .{ .start = t.lineStart(first), .end = t.lineEnd(last), .linewise = true };
}

fn blankLine(t: *const Text, line: usize) bool {
    for (t.lineSlice(line)) |b| if (b != ' ' and b != '\t') return false;
    return true;
}

/// il / al: `il` is the cursor's line without its indentation and trailing
/// whitespace; `al` is every line of the buffer (linewise).
pub fn lineObject(t: *const Text, pos: usize, scope: Scope) ?Range {
    if (scope == .around) return .{ .start = 0, .end = t.len(), .linewise = true };
    const l = t.lineOf(pos);
    var end = t.lineEnd(l);
    const start = motions.firstNonBlank(t, l);
    while (end > start and (t.byteAt(end - 1) == ' ' or t.byteAt(end - 1) == '\t')) end -= 1;
    return .{ .start = start, .end = end };
}

/// it / at: the XML/HTML element around the cursor (`count` levels out),
/// matched textually like vim does. `it` is the content between the tags,
/// `at` includes them.
pub fn tag(t: *const Text, pos: usize, scope: Scope, count: usize) ?Range {
    const src = t.slice(0, t.len());
    // Walk all tags, pairing them with a stack, and remember the pairs that
    // enclose the cursor, innermost last.
    const Open = struct { name: []const u8, start: usize, end: usize };
    var stack: [64]Open = undefined;
    var depth: usize = 0;
    var enclosing: [64]Range = undefined;
    var n_enclosing: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, src, i, '<')) |lt| {
        const tk = parseTag(src, lt) orelse {
            i = lt + 1;
            continue;
        };
        i = tk.end;
        if (!tk.closing) {
            if (tk.self_closing) continue;
            if (depth == stack.len) return null; // absurdly deep: give up
            stack[depth] = .{ .name = tk.name, .start = lt, .end = tk.end };
            depth += 1;
            continue;
        }
        // Close the nearest open tag with this name (lenient with unclosed ones).
        var k = depth;
        while (k > 0) : (k -= 1) {
            if (std.mem.eql(u8, stack[k - 1].name, tk.name)) break;
        } else continue;
        const open = stack[k - 1];
        depth = k - 1;
        if (open.start <= pos and pos < tk.end) {
            // Pairs close inner-first, so later pairs enclose earlier ones.
            if (n_enclosing < enclosing.len) {
                enclosing[n_enclosing] = if (scope == .inner)
                    .{ .start = open.end, .end = lt }
                else
                    .{ .start = open.start, .end = tk.end };
                n_enclosing += 1;
            }
        }
    }
    if (count == 0 or count > n_enclosing) return null;
    return enclosing[count - 1];
}

const Tag = struct { name: []const u8, end: usize, closing: bool, self_closing: bool };

/// The tag starting at `src[lt] == '<'`, or null if it isn't one.
fn parseTag(src: []const u8, lt: usize) ?Tag {
    var i = lt + 1;
    const closing = i < src.len and src[i] == '/';
    if (closing) i += 1;
    // A name must start with a letter (`a < b`, `<!--`, `<?xml` are not tags).
    if (i >= src.len or !std.ascii.isAlphabetic(src[i])) return null;
    const name_start = i;
    while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or std.mem.indexOfScalar(u8, "-_:.", src[i]) != null)) i += 1;
    const name = src[name_start..i];
    // Up to '>', skipping quoted attribute values and JSX `{...}`.
    var in_quote: u8 = 0;
    var depth: usize = 0;
    while (i < src.len) : (i += 1) {
        const b = src[i];
        if (in_quote != 0) {
            if (b == in_quote) in_quote = 0;
        } else if (b == '"' or b == '\'') {
            in_quote = b;
        } else if (b == '{') {
            depth += 1;
        } else if (b == '}') {
            depth -|= 1;
        } else if (depth > 0) {
            continue;
        } else if (b == '>') {
            return .{ .name = name, .end = i + 1, .closing = closing, .self_closing = src[i - 1] == '/' };
        } else if (b == '<') return null;
    }
    return null;
}

const testing = std.testing;

test "tag objects" {
    const src = "<div class=\"a>b\">\n  <p>hi <b>there</b></p><br/>\n</div>";
    var t = try Text.init(testing.allocator, src);
    defer t.deinit(testing.allocator);
    const at_there = std.mem.indexOf(u8, src, "there").?;
    try testing.expectEqualStrings("there", sliceOf(&t, tag(&t, at_there, .inner, 1)));
    try testing.expectEqualStrings("<b>there</b>", sliceOf(&t, tag(&t, at_there, .around, 1)));
    try testing.expectEqualStrings("hi <b>there</b>", sliceOf(&t, tag(&t, at_there, .inner, 2)));
    const div_inner = sliceOf(&t, tag(&t, at_there, .inner, 3));
    try testing.expectEqualStrings("\n  <p>hi <b>there</b></p><br/>\n", div_inner);
    // On a tag itself: that element.
    try testing.expectEqualStrings("hi <b>there</b>", sliceOf(&t, tag(&t, std.mem.indexOf(u8, src, "<p>").?, .inner, 1)));
    var plain = try Text.init(testing.allocator, "if (a < b) x = 1;");
    defer plain.deinit(testing.allocator);
    try testing.expect(tag(&plain, 5, .inner, 1) == null);
}

test "line objects" {
    var t = try Text.init(testing.allocator, "a\n    b c  \nd");
    defer t.deinit(testing.allocator);
    try testing.expectEqualStrings("b c", sliceOf(&t, lineObject(&t, 8, .inner)));
    const all = lineObject(&t, 8, .around).?;
    try testing.expect(all.linewise);
    try testing.expectEqualStrings("a\n    b c  \nd", t.slice(all.start, all.end));
}

fn sliceOf(t: *const Text, r: ?Range) []const u8 {
    const rr = r orelse return "<null>";
    return t.slice(rr.start, rr.end);
}

test "word objects" {
    var t = try Text.init(testing.allocator, "foo bar.baz  qux");
    defer t.deinit(testing.allocator);
    try testing.expectEqualStrings("bar", sliceOf(&t, word(&t, 5, .inner, false, 1)));
    try testing.expectEqualStrings("bar", sliceOf(&t, word(&t, 4, .inner, false, 1)));
    try testing.expectEqualStrings("foo ", sliceOf(&t, word(&t, 1, .around, false, 1)));
    try testing.expectEqualStrings("bar.baz", sliceOf(&t, word(&t, 5, .inner, true, 1)));
    try testing.expectEqualStrings("bar.baz  ", sliceOf(&t, word(&t, 5, .around, true, 1)));
    // Last word without trailing space takes the leading space.
    try testing.expectEqualStrings("  qux", sliceOf(&t, word(&t, 14, .around, false, 1)));
    try testing.expectEqualStrings("bar.", sliceOf(&t, word(&t, 4, .inner, false, 2)));
}

test "quote objects" {
    var t = try Text.init(testing.allocator, "x = \"a \\\"b\" + 'c'");
    defer t.deinit(testing.allocator);
    try testing.expectEqualStrings("a \\\"b", sliceOf(&t, quote(&t, 6, '"', .inner)));
    try testing.expectEqualStrings("\"a \\\"b\" ", sliceOf(&t, quote(&t, 6, '"', .around)));
    // Cursor before any quote: the first pair after it.
    try testing.expectEqualStrings("a \\\"b", sliceOf(&t, quote(&t, 0, '"', .inner)));
    try testing.expectEqualStrings("c", sliceOf(&t, quote(&t, 0, '\'', .inner)));
}

test "objects seek the nearest pair, like mini.ai" {
    var t = try Text.init(testing.allocator, "x = 1; foo(a, b) + [c]\nbar(d)");
    defer t.deinit(testing.allocator);
    // Not inside: the next pair ahead.
    try testing.expectEqualStrings("a, b", sliceOf(&t, bracket(&t, 0, '(', ')', .inner, 1)));
    try testing.expectEqualStrings("c", sliceOf(&t, bracket(&t, 0, '[', ']', .inner, 1)));
    try testing.expectEqualStrings("a, b", sliceOf(&t, anyBracket(&t, 0, .inner, 1)));
    try testing.expectEqualStrings("c", sliceOf(&t, anyBracket(&t, 17, .inner, 1)));
    // On the next line.
    try testing.expectEqualStrings("d", sliceOf(&t, bracket(&t, 20, '(', ')', .inner, 1)));
    // Nothing ahead: the previous pair.
    try testing.expectEqualStrings("[c]", sliceOf(&t, bracket(&t, t.len() - 1, '[', ']', .around, 1)));

    // `b`: the innermost of any kind around the cursor, then outwards.
    var n = try Text.init(testing.allocator, "f({ x: [1, 2] })");
    defer n.deinit(testing.allocator);
    try testing.expectEqualStrings("1, 2", sliceOf(&n, anyBracket(&n, 8, .inner, 1)));
    try testing.expectEqualStrings(" x: [1, 2] ", sliceOf(&n, anyBracket(&n, 8, .inner, 2)));
    try testing.expectEqualStrings("{ x: [1, 2] }", sliceOf(&n, anyBracket(&n, 8, .inner, 3)));
    try testing.expectEqualStrings("[1, 2]", sliceOf(&n, anyBracket(&n, 12, .around, 1))); // on ']'

    // Quotes: on a later line, and `q` for the nearest kind.
    var q = try Text.init(testing.allocator, "x\nsay('hi', \"yo\")");
    defer q.deinit(testing.allocator);
    try testing.expectEqualStrings("yo", sliceOf(&q, quote(&q, 0, '"', .inner)));
    try testing.expectEqualStrings("hi", sliceOf(&q, anyQuote(&q, 0, .inner)));
    try testing.expectEqualStrings("yo", sliceOf(&q, anyQuote(&q, 13, .inner)));
}

test "bracket objects" {
    var t = try Text.init(testing.allocator, "f(a, (b), c)");
    defer t.deinit(testing.allocator);
    try testing.expectEqualStrings("b", sliceOf(&t, bracket(&t, 6, '(', ')', .inner, 1)));
    try testing.expectEqualStrings("a, (b), c", sliceOf(&t, bracket(&t, 6, '(', ')', .inner, 2)));
    try testing.expectEqualStrings("(a, (b), c)", sliceOf(&t, bracket(&t, 2, '(', ')', .around, 1)));
    try testing.expectEqualStrings("a, (b), c", sliceOf(&t, bracket(&t, 1, '(', ')', .inner, 1))); // on '('
    try testing.expectEqualStrings("b", sliceOf(&t, bracket(&t, 7, '(', ')', .inner, 1))); // on ')'

    var blk = try Text.init(testing.allocator, "fn x() {\n    a;\n    b;\n}");
    defer blk.deinit(testing.allocator);
    const r = bracket(&blk, 14, '{', '}', .inner, 1).?;
    try testing.expect(r.linewise);
    try testing.expectEqualStrings("    a;\n    b;", blk.slice(r.start, r.end));
}

test "paragraph objects" {
    var t = try Text.init(testing.allocator, "a\nb\n\n\nc");
    defer t.deinit(testing.allocator);
    try testing.expectEqualStrings("a\nb", sliceOf(&t, paragraph(&t, 0, .inner)));
    try testing.expectEqualStrings("a\nb\n\n", sliceOf(&t, paragraph(&t, 0, .around)));
    try testing.expectEqualStrings("\n\nc", sliceOf(&t, paragraph(&t, 6, .around)));
}

// ---------------------------------------------------------------------------
// Arguments (ia / aa): by the text alone, in any brackets.

/// Whether the byte at `i` opens (`side` 0) or closes (1) a list. Angle
/// brackets count only where they read as brackets (`Vec<T>`, `Map<K, V>`),
/// not as comparisons or arrows (`a < b`, `->`, `=>`).
fn listBracket(t: *const Text, i: usize, side: u1) bool {
    const b = t.byteAt(i);
    if (side == 0) {
        if (b == '(' or b == '[' or b == '{') return true;
        if (b != '<' or i == 0 or i + 1 >= t.len()) return false;
        const prev = t.byteAt(i - 1);
        const next = t.byteAt(i + 1);
        return (classOf(prev, false) == .word or prev == ':') and next != ' ' and next != '=' and next != '<';
    }
    if (b == ')' or b == ']' or b == '}') return true;
    if (b != '>' or i == 0) return false;
    const prev = t.byteAt(i - 1);
    return prev != '-' and prev != '=' and prev != ' ' and prev != '>' or (prev == '>' and listBracket(t, i - 1, 1));
}

/// How far back (in bytes) an argument's opening bracket is looked for.
const argument_reach = 20_000;

/// The bracket that opens the list around `pos` (the cursor on a bracket is
/// inside its list).
fn listOpen(t: *const Text, pos: usize) ?usize {
    if (pos < t.len() and listBracket(t, pos, 0)) return pos;
    return listOpenBefore(t, pos);
}

/// The bracket that opens the list around `pos`, looking only before it.
fn listOpenBefore(t: *const Text, pos: usize) ?usize {
    var depth: usize = 0;
    var i = @min(pos, t.len());
    const stop = pos -| argument_reach;
    while (i > stop) {
        i -= 1;
        if (listBracket(t, i, 1)) {
            depth += 1;
        } else if (listBracket(t, i, 0)) {
            if (depth == 0) return i;
            depth -= 1;
        }
    }
    return null;
}

/// `ia` / `aa`: the argument at the cursor, by the text alone, so it works
/// in any file and any brackets: `(a, b)`, `[1, 2]`, `{ .x = 1, .y = 2 }`,
/// `<K, V>`. An argument is whatever lies between the list's bracket and a
/// comma, or between two commas, at that list's own level (commas inside
/// nested brackets or strings don't count; `:` and `=` are just text).
///
/// `ia` is the argument without the space around it. `aa` adds what makes
/// the list whole again without it: the comma after it and the space that
/// follows (or, for the last argument, the comma before it); an argument on
/// lines of its own goes with those lines. Outside any list, the first
/// argument of the next one ahead.
pub fn argument(t: *const Text, pos: usize, scope: Scope) ?Range {
    if (t.len() == 0) return null;
    const open = listOpen(t, pos) orelse blk: {
        // Not in a list: the next one ahead.
        const limit = t.lineEnd(@min(t.lineCount() - 1, t.lineOf(pos) + seek_lines));
        var i = pos;
        while (i < limit) : (i += 1) if (listBracket(t, i, 0)) break :blk i;
        return null;
    };
    const at = @max(pos, open + 1);

    // Walk the list: the commas at its own level, and its closing bracket.
    var seg_start = open + 1; // start of the argument holding the cursor
    var prev_comma: ?usize = null; // the comma before it
    var seg_end: ?usize = null; // the comma or bracket ending it
    var next_comma = false;
    var depth: usize = 0;
    var in_quote: u8 = 0;
    var i = open + 1;
    while (i < t.len()) : (i += 1) {
        const b = t.byteAt(i);
        if (in_quote != 0) {
            if (b == '\\') i += 1 else if (b == in_quote) in_quote = 0;
            continue;
        }
        if (b == '"' or b == '`') {
            in_quote = b;
        } else if (b == '\'') {
            // A character literal (it closes within a few bytes), not a
            // Rust lifetime or an apostrophe.
            const end = @min(t.len(), i + 5);
            if (std.mem.indexOfScalarPos(u8, t.slice(0, end), i + 1, '\'') != null) in_quote = b;
        } else if (listBracket(t, i, 0)) {
            depth += 1;
        } else if (listBracket(t, i, 1)) {
            if (depth == 0) {
                seg_end = i;
                break;
            }
            depth -= 1;
        } else if (b == ',' and depth == 0) {
            if (i >= at) {
                seg_end = i;
                next_comma = true;
                break;
            }
            prev_comma = i;
            seg_start = i + 1;
        }
    }
    const end = seg_end orelse return null; // unclosed
    if (at > end) return null;

    // Without the blanks (and line breaks) around it.
    var a = seg_start;
    var z = end;
    while (a < z and std.ascii.isWhitespace(t.byteAt(a))) a += 1;
    while (z > a and std.ascii.isWhitespace(t.byteAt(z - 1))) z -= 1;
    if (a == z) return null; // nothing there (after a trailing comma)
    if (scope == .inner) return .{ .start = a, .end = z };

    if (next_comma) {
        // With its comma. On lines of its own: those lines.
        const first = t.lineOf(a);
        const last = t.lineOf(end);
        if (isBlank(t, t.lineStart(first), a) and isBlank(t, end + 1, t.lineEnd(last))) {
            return .{ .start = t.lineStart(first), .end = t.lineEnd(last), .linewise = true };
        }
        var e = end + 1;
        while (e < t.len() and (t.byteAt(e) == ' ' or t.byteAt(e) == '\t')) e += 1;
        return .{ .start = a, .end = e };
    }
    // The last one: with the comma before it, if there is one.
    return .{ .start = prev_comma orelse a, .end = z };
}

fn expectArgument(src: []const u8, cursor: []const u8, scope: Scope, expected: ?[]const u8) !void {
    const gpa = std.testing.allocator;
    var t = try Text.init(gpa, src);
    defer t.deinit(gpa);
    const pos = std.mem.indexOf(u8, src, cursor).?;
    const r = argument(&t, pos, scope);
    if (expected) |e| {
        try std.testing.expectEqualStrings(e, src[r.?.start..r.?.end]);
    } else try std.testing.expectEqual(null, r);
}

test "arguments: any brackets, nested lists and strings, first / middle / last" {
    const call = "f(alpha, g(b, c), \"x, y\", last: u8)";
    try expectArgument(call, "alpha", .inner, "alpha");
    try expectArgument(call, "alpha", .around, "alpha, ");
    try expectArgument(call, "g(b", .inner, "g(b, c)"); // on the callee: the whole call
    try expectArgument(call, "b, c", .around, "b, ");
    try expectArgument(call, "c)", .around, ", c");
    try expectArgument(call, "x, y", .inner, "\"x, y\"");
    try expectArgument(call, "u8", .inner, "last: u8"); // `:` is just text
    try expectArgument(call, "last", .around, ", last: u8");
    try expectArgument(call, "f(", .inner, "alpha"); // before the list: its first
    try expectArgument("[1, 2, 3]", "2", .around, "2, ");
    try expectArgument(".{ .x = 1, .y = 2 }", ".y", .inner, ".y = 2");
    try expectArgument("Map<K, Vec<T>> = a < b, c", "K", .around, "K, ");
    try expectArgument("Map<K, Vec<T>> = a < b, c", "T", .inner, "T");
    try expectArgument("if (a < b and c > d) x", "b and", .inner, "a < b and c > d");
    try expectArgument("f(only)", "only", .around, "only");
    try expectArgument("f()", "f", .inner, null);
    // One per line: `aa` takes the line.
    try expectArgument("f(\n    one,\n    two,\n)", "one", .around, "    one,");
    try expectArgument("f(\n    one,\n    two\n)", "two", .around, ",\n    two");
    try expectArgument("f(\n    one,\n    two,\n)", "one", .inner, "one");
}

// ---------------------------------------------------------------------------
// Values (iv / av): what follows an `=` or `:`, by the text alone.

/// `iv` / `av`: the value of the assignment, field, key or switch prong the
/// cursor is in: what follows its `=` (or `+=`, `:=`, `=>`, ...), else its
/// `:` (`"key": 1`, `x: u8`), up to the `,`, `;`, closing bracket or line end
/// that ends it (a line ending in an operator goes on). The cursor can be on
/// the name, or inside the value: in `.a = foo(x, y)` from `x` it's
/// `foo(x, y)` (the first item outwards that has a value). Comments and the
/// blanks after it are left out. `av` takes the operator and the blanks
/// before it too: `dav` makes `const x: u8 = 1;` `const x: u8;`.
/// `line_comment` is the file's ("" when it has none); `/* */` always counts.
pub fn value(t: *const Text, pos: usize, scope: Scope, line_comment: []const u8) ?Range {
    if (t.len() == 0) return null;
    var at = @min(pos, t.len() - 1);
    var open = listOpen(t, at);
    for (0..16) |_| {
        const it = valueItem(t, open, at, line_comment) orelse return null;
        if (it.op) |op| {
            var a = op.end;
            while (a < it.code_end and std.ascii.isWhitespace(t.byteAt(a))) a += 1;
            if (a < it.code_end) {
                if (scope == .inner) return .{ .start = a, .end = it.code_end };
                var s = op.start;
                while (s > it.start and (t.byteAt(s - 1) == ' ' or t.byteAt(s - 1) == '\t')) s -= 1;
                return .{ .start = s, .end = it.code_end };
            }
        }
        // No value here: the item of the list around this one (not out of a
        // block of statements, `{ foo(x); }`, into the function it's in).
        const o = open orelse return null;
        if (!it.may_leave) return null;
        at = o;
        open = listOpenBefore(t, o);
    }
    return null;
}

const ValueOp = struct { start: usize, end: usize };

const ValueItem = struct {
    /// Just after the separator or bracket before it.
    start: usize,
    /// After its last byte of code (comments and blanks not counted).
    code_end: usize,
    /// Its first `=`-like operator, else its first `:`.
    op: ?ValueOp,
    /// Whether the list it's in can be left for the one around it.
    may_leave: bool,
};

/// The item holding `at` in the list opening at `open` (else at the top
/// level): items end at `,` and `;`, and in `{ }` and at the top level also
/// at line ends.
fn valueItem(t: *const Text, open: ?usize, at: usize, line_comment: []const u8) ?ValueItem {
    const kind: u8 = if (open) |o| t.byteAt(o) else 0;
    const lines_split = kind == 0 or kind == '{';
    var i: usize = if (open) |o| o + 1 else t.lineStart(t.lineOf(at) -| 200);
    var item: ValueItem = .{ .start = i, .code_end = i, .op = null, .may_leave = true };
    var colon: ?ValueOp = null;
    var earlier_items: usize = 0;
    var commas = false;
    var semicolons = false;
    var depth: usize = 0;
    var in_quote: u8 = 0;
    const len = t.len();
    while (i < len) : (i += 1) {
        if (i > at + argument_reach) return null;
        const b = t.byteAt(i);
        if (in_quote != 0) {
            if (b == '\\') i += 1 else if (b == in_quote or b == '\n') in_quote = 0;
            item.code_end = @min(i + 1, len);
            continue;
        }
        if (commentAt(t, i, line_comment)) |last| {
            i = last;
            continue;
        }
        const separator = depth == 0 and (b == ',' or b == ';' or
            (b == '\n' and lines_split and !continues(t, item, i)));
        if (separator) {
            if (i >= at) {
                item.op = item.op orelse colon;
                item.may_leave = kind != '{' or commas or (!semicolons and earlier_items == 0 and b != ';');
                return item;
            }
            if (item.code_end > item.start) earlier_items += 1;
            if (b == ',') commas = true;
            if (b == ';') semicolons = true;
            item = .{ .start = i + 1, .code_end = i + 1, .op = null, .may_leave = true };
            colon = null;
            continue;
        }
        if (depth == 0 and listBracket(t, i, 1)) {
            // The list ends: the item holding `at` is the last one.
            if (i < at) return null;
            item.op = item.op orelse colon;
            item.may_leave = kind != '{' or commas or (!semicolons and earlier_items == 0);
            return item;
        }
        if (!std.ascii.isWhitespace(b)) item.code_end = i + 1;
        if (b == '"' or b == '`') {
            in_quote = b;
        } else if (b == '\'') {
            // A string or character literal when it closes on this line (not
            // a Rust lifetime, or an apostrophe).
            const le = t.lineEnd(t.lineOf(i));
            if (i + 1 < le and std.mem.indexOfScalar(u8, t.slice(i + 1, le), '\'') != null) in_quote = b;
        } else if (listBracket(t, i, 0)) {
            depth += 1;
        } else if (listBracket(t, i, 1)) {
            depth -= 1;
        } else if (depth == 0 and b == '=' and item.op == null) {
            const eq = equalsAt(t, item.start, i);
            item.op = eq.op;
            i = eq.last;
        } else if (depth == 0 and b == ':' and colon == null) {
            const next: u8 = if (i + 1 < len) t.byteAt(i + 1) else 0;
            const prev: u8 = if (i > item.start) t.byteAt(i - 1) else 0;
            if (next == ':') {
                i += 1; // `::`, a path
                continue;
            }
            if (next == '=' or prev == ':') continue;
            colon = .{ .start = i, .end = i + 1 };
        }
    }
    // The end of the text ends the item (an unclosed list doesn't).
    if (open != null) return null;
    item.op = item.op orelse colon;
    item.may_leave = false;
    return item;
}

/// The last byte of the comment starting at `i` (a line comment, Zig's
/// `\\` lines, `/* */`), else null when none starts there.
fn commentAt(t: *const Text, i: usize, line_comment: []const u8) ?usize {
    const len = t.len();
    if ((line_comment.len > 0 and startsAt(t, i, line_comment)) or startsAt(t, i, "\\\\")) {
        const nl = t.lineEnd(t.lineOf(i));
        return if (nl <= i) i else nl - 1;
    }
    if (startsAt(t, i, "/*")) {
        var e = i + 2;
        while (e + 1 < len and !(t.byteAt(e) == '*' and t.byteAt(e + 1) == '/')) e += 1;
        return @min(e + 1, len - 1);
    }
    return null;
}

/// The `=` at `i` in an item starting at `start`: the operator it makes (an
/// assignment like `=`, `+=`, `<<=`, or `=>`), none for a comparison (`==`,
/// `!=`, `<=`); and the last byte of it to go on after.
fn equalsAt(t: *const Text, start: usize, i: usize) struct { op: ?ValueOp, last: usize } {
    const len = t.len();
    const next: u8 = if (i + 1 < len) t.byteAt(i + 1) else 0;
    const prev: u8 = if (i > start) t.byteAt(i - 1) else 0;
    if (next == '=') {
        // `==`, `===`: a comparison.
        var last = i;
        while (last + 1 < len and t.byteAt(last + 1) == '=') last += 1;
        return .{ .op = null, .last = last };
    }
    if (next == '>') return .{ .op = .{ .start = i, .end = i + 2 }, .last = i + 1 };
    if (prev == '!' or prev == '=') return .{ .op = null, .last = i };
    // `<=`, `>=` compare; `<<=`, `>>=` assign.
    if ((prev == '<' or prev == '>') and !(i >= start + 2 and t.byteAt(i - 2) == prev)) return .{ .op = null, .last = i };
    var s = i;
    while (s > start and std.mem.indexOfScalar(u8, "+-*/%|&^:<>~?", t.byteAt(s - 1)) != null) s -= 1;
    return .{ .op = .{ .start = s, .end = i + 1 }, .last = i };
}

fn startsAt(t: *const Text, i: usize, s: []const u8) bool {
    if (i + s.len > t.len()) return false;
    for (s, 0..) |c, k| if (t.byteAt(i + k) != c) return false;
    return true;
}

/// Whether the line ending at `nl` goes on into the next (the item so far
/// ends in an operator, or the next line starts with `.` or `?`).
fn continues(t: *const Text, item: ValueItem, nl: usize) bool {
    if (item.code_end <= item.start) return true; // nothing yet: blank lines
    if (std.mem.indexOfScalar(u8, "=+-*/%|&^.?:<>", t.byteAt(item.code_end - 1)) != null) return true;
    var j = nl + 1;
    while (j < t.len() and (t.byteAt(j) == ' ' or t.byteAt(j) == '\t')) j += 1;
    return j < t.len() and (t.byteAt(j) == '.' or t.byteAt(j) == '?') and !startsAt(t, j, "..");
}

fn expectValue(src: []const u8, cursor: []const u8, scope: Scope, comment_prefix: []const u8, expected: ?[]const u8) !void {
    const gpa = std.testing.allocator;
    var t = try Text.init(gpa, src);
    defer t.deinit(gpa);
    const pos = std.mem.indexOf(u8, src, cursor).?;
    const r = value(&t, pos, scope, comment_prefix);
    if (expected) |e| {
        if (r == null) {
            std.debug.print("no value at \"{s}\" in: {s}\n", .{ cursor, src });
            return error.TestExpectedEqual;
        }
        try std.testing.expectEqualStrings(e, src[r.?.start..r.?.end]);
    } else try std.testing.expectEqual(null, r);
}

test "values: after `=`, else `:`, from the name or inside the value" {
    const zig = "//";
    try expectValue("const x = foo(1, 2);", "x", .inner, zig, "foo(1, 2)");
    try expectValue("const x = foo(1, 2);", "const", .inner, zig, "foo(1, 2)");
    try expectValue("const x = foo(1, 2);", "2", .inner, zig, "foo(1, 2)"); // inside: outwards
    try expectValue("const x: u8 = 5;", "u8", .inner, zig, "5"); // `=` over `:`
    try expectValue("const x: u8 = 5;", "x", .around, zig, " = 5");
    try expectValue("const x: u8 = 5; // five", "5", .inner, zig, "5");
    try expectValue(".{ .a = 1, .b = \"x, y\" }", ".b", .inner, zig, "\"x, y\"");
    try expectValue(".{ .a = 1, .b = 2 }", "1", .around, zig, " = 1");
    try expectValue("fn f(a: u8, b: Map<K, V>) void", "b", .inner, zig, "Map<K, V>");
    try expectValue("switch (x) {\n    .a => one(),\n    .b => 2,\n}", ".a", .inner, zig, "one()");
    try expectValue("x += a == b;", "x", .inner, zig, "a == b");
    try expectValue("x += 1;", "x", .around, zig, " += 1");
    try expectValue("if (a <= b) {}", "a", .inner, zig, null);
    try expectValue("x := 5", "x", .inner, zig, "5");
    try expectValue("const s = .{\n    1,\n    2,\n};", "2", .inner, zig, ".{\n    1,\n    2,\n}");
    // A line ending in an operator goes on.
    try expectValue("const x = a +\n    b;\nconst y = 2;", "x", .inner, zig, "a +\n    b");
    try expectValue("const x = a\n    .b();", "x", .inner, zig, "a\n    .b()");
    // Not out of a block of statements, into the function it's in.
    try expectValue("const f = fn () void {\n    foo(a);\n    bar();\n};", "a)", .inner, zig, null);
    try expectValue("{ foo(a); }", "a", .inner, zig, null);
    // Other languages: keys, lines, their comments.
    const py = "#";
    try expectValue("d = {\"k\": [1, 2], 'v': x // 2}", "k", .inner, py, "[1, 2]");
    try expectValue("d = {\"k\": [1, 2], 'v': x // 2}", "v", .inner, py, "x // 2");
    try expectValue("a = 1\nb = 2  # two\n", "b", .inner, py, "2");
    try expectValue("def f(x=1, y: int = 2):", "y", .inner, py, "2");
    try expectValue("[server]\nport = 8080\n", "port", .inner, py, "8080");
    try expectValue("color: red;", "color", .inner, "", "red");
    try expectValue("let v: Vec<u8> = vec![1];", "v", .inner, zig, "vec![1]");
    try expectValue("std::mem::swap(a, b)", "mem", .inner, zig, null);
}

test "statement: a block with its header, as whole lines" {
    const src =
        \\const std = @import("std");
        \\
        \\/// Doc.
        \\pub fn foo(
        \\    a: u8,
        \\) void {
        \\    if (a > 1) {
        \\        bar();
        \\    } else if (a == 0) {
        \\        baz();
        \\    } else {
        \\        qux();
        \\    }
        \\    while (true) {}
        \\}
        \\
        \\fn tail() void {}
    ;
    var t = try Text.init(testing.allocator, src);
    defer t.deinit(testing.allocator);
    const at = struct {
        fn f(tt: *const Text, needle: []const u8) usize {
            return std.mem.indexOf(u8, tt.slice(0, tt.len()), needle).?;
        }
    }.f;
    const chain =
        \\    if (a > 1) {
        \\        bar();
        \\    } else if (a == 0) {
        \\        baz();
        \\    } else {
        \\        qux();
        \\    }
    ;
    // On the header line, from anywhere on it: that block (not the parent).
    try testing.expectEqualStrings(chain, sliceOf(&t, statement(&t, at(&t, "if (a > 1)"), .inner, 1)));
    try testing.expectEqualStrings(chain, sliceOf(&t, statement(&t, at(&t, "if (a > 1)") - 4, .inner, 1)));
    // Inside an else branch, on its `} else {` line, on the closing line: the whole chain.
    try testing.expectEqualStrings(chain, sliceOf(&t, statement(&t, at(&t, "baz"), .inner, 1)));
    try testing.expectEqualStrings(chain, sliceOf(&t, statement(&t, at(&t, "} else {"), .inner, 1)));
    try testing.expectEqualStrings(chain, sliceOf(&t, statement(&t, at(&t, "qux();\n    }") + 11, .inner, 1)));
    // The function, from its first line, its `) void {` line or `count` out.
    const func = t.slice(at(&t, "pub fn"), at(&t, "\n\nfn tail"));
    try testing.expectEqualStrings(func, sliceOf(&t, statement(&t, at(&t, "pub fn"), .inner, 1)));
    try testing.expectEqualStrings(func, sliceOf(&t, statement(&t, at(&t, ") void {"), .inner, 1)));
    try testing.expectEqualStrings(func, sliceOf(&t, statement(&t, at(&t, "bar"), .inner, 2)));
    try testing.expectEqualStrings(func, sliceOf(&t, statement(&t, at(&t, "while"), .inner, 2)));
    // A one-line block is its line.
    try testing.expectEqualStrings("    while (true) {}", sliceOf(&t, statement(&t, at(&t, "while"), .inner, 1)));
    // `as`: with the doc comment and the blank line after.
    const r = statement(&t, at(&t, "pub fn"), .around, 1).?;
    try testing.expectEqualStrings(t.slice(at(&t, "/// Doc."), at(&t, "fn tail") - 1), t.slice(r.start, r.end));
    try testing.expect(r.linewise);
    // At the end of the text: the blank lines before instead.
    try testing.expectEqualStrings("\nfn tail() void {}", sliceOf(&t, statement(&t, at(&t, "tail"), .around, 1)));
    // Outside every block.
    try testing.expect(statement(&t, at(&t, "@import"), .inner, 1) == null);
}
