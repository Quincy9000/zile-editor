//! `gq`: paragraphs and comments broken again into lines that fit
//! (`textwidth`). The comment prefix, the quote marks and the indentation
//! under a list item come back on each line. Pure; the edit is `wrap`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Editor = @import("../Editor.zig");
const comment = @import("../core/comment.zig");
const motions = @import("../core/motions.zig");
const operators = @import("operators.zig");
const textops = @import("textops.zig");

/// `gq` on the range's lines. The cursor goes to the last of them.
pub fn wrap(ed: *Editor, r: operators.Range) !void {
    const t = ed.text();
    const first = t.lineOf(r.start);
    const last = operators.lastLine(t, r);
    const start = t.lineStart(first);
    const end = t.lineEnd(last);
    const old = t.slice(start, end);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(ed.gpa);
    // (A file without a language: its prefix is a guess, and a `#` there
    // is as likely a heading.)
    const plain = ed.buffer.syntax == null;
    try wrapText(ed.gpa, old, .{
        .width = @max(ed.options.text_width, 10),
        .tab = ed.options.tab_width,
        .style = if (plain) null else textops.commentStyle(ed, first),
    }, &out);
    if (!std.mem.eql(u8, old, out.items)) {
        try ed.deleteRange(start, end);
        try ed.insertAt(start, out.items);
    }
    ed.setCursor(motions.firstNonBlank(t, first + std.mem.count(u8, out.items, "\n")));
}

pub const Options = struct {
    width: usize,
    tab: usize = 4,
    /// How the file's comments are written (null: it has none).
    style: ?comment.Style = null,
};

/// A line taken apart.
const Parts = struct {
    /// Indentation and marks (`    /// `, `> `), without the blanks after.
    mark: []const u8,
    /// The blanks between those and the text.
    gap: []const u8,
    /// A list item's own mark and the blanks after it (`- `, `12. `).
    item: []const u8,
    body: []const u8,
};

fn takeApart(line: []const u8, style: ?comment.Style) Parts {
    var i = std.mem.indexOfNone(u8, line, " \t") orelse line.len;
    const indent = i;
    const prose = style == null or style.?.close.len > 0;
    if (style) |st| {
        if (st.close.len == 0 and std.mem.startsWith(u8, line[i..], st.open)) {
            i += st.open.len;
            // `///`, `//!`, `##`: all of it is the mark.
            while (i < line.len and (line[i] == st.open[st.open.len - 1] or line[i] == '!')) i += 1;
        } else if (starLines(st) and i < line.len and line[i] == '*' and (i + 1 == line.len or line[i + 1] == ' ')) {
            i += 1; // inside /* ... */
        }
    }
    if (i == indent and prose) while (i < line.len and line[i] == '>') {
        i += 1;
        while (i + 1 < line.len and line[i] == ' ' and line[i + 1] == '>') i += 1;
    };
    const mark = line[0..i];
    const text = std.mem.indexOfNonePos(u8, line, i, " \t") orelse line.len;
    const item = itemMark(line[text..]);
    return .{
        // Only indentation: no mark, all of it is the gap.
        .mark = if (i == indent) "" else mark,
        .gap = if (i == indent) line[0..text] else line[i..text],
        .item = line[text..][0..item],
        .body = std.mem.trimEnd(u8, line[text + item ..], " \t"),
    };
}

/// Languages with `/* */`, whose lines begin with a `*`.
fn starLines(st: comment.Style) bool {
    return std.mem.startsWith(u8, st.open, "//") or std.mem.startsWith(u8, st.open, "/*");
}

/// How long the list mark `text` begins with is, the blanks after it
/// included (0: it isn't an item).
fn itemMark(text: []const u8) usize {
    var i: usize = 0;
    if (text.len > 1 and (text[0] == '-' or text[0] == '*' or text[0] == '+')) {
        i = 1;
    } else {
        while (i < text.len and i < 3 and std.ascii.isDigit(text[i])) i += 1;
        if (i == 0 or i >= text.len or (text[i] != '.' and text[i] != ')')) return 0;
        i += 1;
    }
    const after = std.mem.indexOfNonePos(u8, text, i, " ") orelse return 0;
    return if (after > i) after else 0;
}

/// A line that is never joined to another: a heading, a table's row, a
/// rule, the ends of a block comment.
fn standsAlone(p: Parts, style: ?comment.Style) bool {
    const b = p.body;
    if (b.len == 0) return false;
    if (p.mark.len == 0) if (style) |st| if (starLines(st)) {
        if (std.mem.startsWith(u8, b, "/*") or std.mem.startsWith(u8, b, "*/")) return true;
    };
    if (b[0] == '|') return true;
    if (b[0] == '#' and (style == null or style.?.close.len > 0)) return true;
    return b.len > 2 and std.mem.indexOfNone(u8, b, "-=*_~") == null;
}

const Paragraph = struct {
    gpa: Allocator,
    o: Options,
    out: *std.ArrayList(u8),
    lines: usize = 0,
    open: bool = false,
    first: Parts = undefined,
    /// The column the text of its later lines starts at.
    text_at: usize = 0,
    column: usize = 0,

    fn newLine(p: *Paragraph) !void {
        if (p.lines > 0) try p.out.append(p.gpa, '\n');
        p.lines += 1;
        p.column = 0;
    }

    fn put(p: *Paragraph, text: []const u8) !void {
        try p.out.appendSlice(p.gpa, text);
        for (text) |b| {
            if (b == '\t') p.column = motions.nextTabStop(p.column, p.o.tab) else if (!motions.isContinuation(b)) p.column += 1;
        }
    }

    fn verbatim(p: *Paragraph, line: []const u8) !void {
        p.open = false;
        try p.newLine();
        try p.put(line);
    }

    fn begin(p: *Paragraph, parts: Parts) !void {
        p.open = true;
        p.first = parts;
        try p.newLine();
        for ([_][]const u8{ parts.mark, parts.gap, parts.item }) |x| try p.put(x);
        p.text_at = p.column;
        try p.words(parts.body);
    }

    fn words(p: *Paragraph, body: []const u8) !void {
        var it = std.mem.tokenizeAny(u8, body, " \t");
        while (it.next()) |word| {
            var n: usize = 0;
            for (word) |b| {
                if (!motions.isContinuation(b)) n += 1;
            }
            if (p.column > p.text_at) {
                if (p.column + 1 + n <= p.o.width) {
                    try p.put(" ");
                } else {
                    try p.newLine();
                    try p.put(p.first.mark);
                    try p.put(p.first.gap);
                    for (p.first.item) |_| try p.put(" ");
                }
            }
            try p.put(word);
        }
    }
};

pub fn wrapText(gpa: Allocator, text: []const u8, o: Options, out: *std.ArrayList(u8)) !void {
    var p: Paragraph = .{ .gpa = gpa, .o = o, .out = out };
    // How far in the text is at least: 4 more than that is code.
    var base: usize = std.math.maxInt(usize);
    var all = std.mem.splitScalar(u8, text, '\n');
    while (all.next()) |line| {
        const parts = takeApart(line, o.style);
        if (parts.body.len > 0) base = @min(base, motions.displayCol(parts.gap, parts.gap.len, o.tab));
    }
    var fenced = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const parts = takeApart(line, o.style);
        const fence = std.mem.startsWith(u8, parts.body, "```") or std.mem.startsWith(u8, parts.body, "~~~");
        if (fence) fenced = !fenced;
        if (fence or fenced or standsAlone(parts, o.style)) {
            try p.verbatim(line);
            continue;
        }
        if (parts.body.len == 0 and parts.item.len == 0) {
            // An empty line (its mark kept): between paragraphs.
            try p.verbatim(parts.mark);
            continue;
        }
        const goes_on = p.open and parts.item.len == 0 and std.mem.eql(u8, parts.mark, p.first.mark);
        const gap = motions.displayCol(parts.gap, parts.gap.len, o.tab);
        if (goes_on) {
            const own = motions.displayCol(p.first.gap, p.first.gap.len, o.tab) + p.first.item.len;
            // Set in from the rest: code in a comment, left as it is.
            if (gap < own + 4) {
                try p.words(parts.body);
                continue;
            }
        }
        if (goes_on or (!p.open and parts.item.len == 0 and gap >= base + 4)) try p.verbatim(line) else try p.begin(parts);
    }
}

const testing = std.testing;

fn expectWrapped(text: []const u8, o: Options, want: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try wrapText(testing.allocator, text, o, &out);
    try testing.expectEqualStrings(want, out.items);
}

test "paragraphs, list items, quotes and headings" {
    try expectWrapped("one two three\nfour five\n\nsix", .{ .width = 11 }, "one two\nthree four\nfive\n\nsix");
    try expectWrapped("- one two three four\n- five\n  six seven eight", .{ .width = 12 }, "- one two\n  three four\n- five six\n  seven\n  eight");
    try expectWrapped("> one two three\n> four", .{ .width = 11 }, "> one two\n> three\n> four");
    try expectWrapped("# A long heading here\ntext\n```\nlet  x =  1\n```", .{ .width = 10, .style = comment.Style.html }, "# A long heading here\ntext\n```\nlet  x =  1\n```");
    // A word longer than the width has a line of its own; é is one column.
    try expectWrapped("a abcdefghijkl éé éé", .{ .width = 5 }, "a\nabcdefghijkl\néé éé");
}

test "comments keep their prefix, code set in is left alone" {
    const zig: comment.Style = .{ .open = "//" };
    try expectWrapped("    /// one two three\n    /// four", .{ .width = 18, .style = zig }, "    /// one two\n    /// three four");
    try expectWrapped("//! a b\n//!\n//!     x = 1\n//!     y = 2\n//! c\n//! d", .{ .width = 40, .style = zig }, "//! a b\n//!\n//!     x = 1\n//!     y = 2\n//! c d");
    try expectWrapped("/**\n * one two three\n * four\n */", .{ .width = 12, .style = zig }, "/**\n * one two\n * three\n * four\n */");
}
