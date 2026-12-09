//! SQL inside another language's strings (Python): which strings are SQL,
//! and whether a statement can run as it is written there. Pure helpers.

const std = @import("std");

/// Whether a string literal, as written (`"select 1"`, `f"""..."""`, or
/// several in a row), holds SQL.
pub fn isSqlLiteral(literal: []const u8) bool {
    var s = literal;
    while (s.len > 0 and std.ascii.isAlphabetic(s[0])) s = s[1..]; // f, r, b
    return isSql(std.mem.trimEnd(u8, std.mem.trimStart(u8, s, "\"'\\"), "\"'"));
}

/// Whether `text` starts like a SQL statement and not a sentence ("Select a
/// file", "update the list"): its first word in one case, and what that
/// statement goes on with.
pub fn isSql(text: []const u8) bool {
    var w: Words = .{ .text = text };
    const first = w.next() orelse return false;
    const upper = allCase(first, std.ascii.isUpper);
    if (!upper and !allCase(first, std.ascii.isLower)) return false;
    const rest = text[w.at..];
    if (is(first, "select")) return upper or hasWord(rest, "from") or std.mem.indexOfAny(u8, rest, "*()'=0123456789") != null;
    if (is(first, "update")) return hasWord(rest, "set");
    if (is(first, "with")) return hasWord(rest, "as") and std.mem.indexOfScalar(u8, rest, '(') != null;
    const second = w.next() orelse return false;
    if (is(first, "insert") or is(first, "replace")) return is(second, "into") or is(second, "or");
    if (is(first, "delete")) return is(second, "from");
    if (is(first, "explain")) return is(second, "select") or is(second, "analyze") or is(second, "query");
    if (is(first, "pragma")) return true;
    for ([_][]const u8{ "create", "alter", "drop", "truncate" }) |verb| if (is(first, verb)) {
        for ([_][]const u8{ "table", "index", "view", "unique", "temp", "temporary", "materialized", "schema", "database", "type", "function", "trigger", "extension", "sequence", "or", "virtual" }) |what|
            if (is(second, what)) return true;
    };
    return false;
}

/// Why `statement` can't run as it is written in a string, if it can't: a
/// value the program fills in, or a change to every row of a table (the
/// program may add its `where` later).
pub fn cannotRun(statement: []const u8) ?[]const u8 {
    var w: Words = .{ .text = statement };
    const first = w.next() orelse return "no statement here";
    var where = false;
    var i: usize = 0;
    while (code(statement, &i)) |b| : (i += 1) {
        const next = if (i + 1 < statement.len) statement[i + 1] else 0;
        const before = if (i > 0) statement[i - 1] else 0;
        const filled = switch (b) {
            '?', '{' => true,
            '%' => next == 's' or next == '(',
            '$' => std.ascii.isDigit(next),
            // (`::` is a Postgres cast, `a[1:n]` a slice.)
            ':' => before != ':' and !isName(before) and before != ']' and (std.ascii.isAlphabetic(next) or next == '_'),
            else => false,
        };
        if (filled) return "the script fills in its values";
        if ((b == 'w' or b == 'W') and !isName(before) and std.ascii.startsWithIgnoreCase(statement[i..], "where")) where = true;
    }
    if (!where and (is(first, "delete") or is(first, "update"))) return "no where: it would change every row";
    return null;
}

/// The next byte at or after `i` that isn't in quotes or a comment (`i` goes
/// to it); null at the end.
fn code(s: []const u8, i: *usize) ?u8 {
    while (i.* < s.len) {
        const b = s[i.*];
        if (b == '\'' or b == '"') {
            i.* = (std.mem.indexOfScalarPos(u8, s, i.* + 1, b) orelse return null) + 1;
        } else if (std.mem.startsWith(u8, s[i.*..], "--")) {
            i.* = std.mem.indexOfScalarPos(u8, s, i.*, '\n') orelse return null;
        } else if (std.mem.startsWith(u8, s[i.*..], "/*")) {
            i.* = (std.mem.indexOfPos(u8, s, i.* + 2, "*/") orelse return null) + 2;
        } else return b;
    }
    return null;
}

/// The words of a statement, comments passed over.
const Words = struct {
    text: []const u8,
    at: usize = 0,

    fn next(w: *Words) ?[]const u8 {
        while (code(w.text, &w.at)) |b| : (w.at += 1) if (!std.ascii.isWhitespace(b) and b != '\\') break;
        const start = w.at;
        while (w.at < w.text.len and isName(w.text[w.at])) w.at += 1;
        return if (w.at > start) w.text[start..w.at] else null;
    }
};

fn is(word: []const u8, want: []const u8) bool {
    return std.ascii.eqlIgnoreCase(word, want);
}

fn isName(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_';
}

fn allCase(word: []const u8, comptime f: fn (u8) bool) bool {
    for (word) |b| if (!f(b)) return false;
    return true;
}

fn hasWord(text: []const u8, word: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n\\()");
    while (it.next()) |w| if (is(w, word)) return true;
    return false;
}

test "SQL in a string, not sentences" {
    for ([_][]const u8{
        "\"select * from users\"",    "'SELECT name'",
        "f\"select {cols} from t\"",  "\"\"\"\n  -- who\n  with a as (select 1) select * from a\"\"\"",
        "'insert into t values (1)'", "\"update t set a = 1\"",
        "'delete from t'",            "\"CREATE TABLE t (id int)\"",
        "r'select 1'",                "'pragma table_info(t)'",
    }) |s| try std.testing.expect(isSqlLiteral(s));
    for ([_][]const u8{
        "\"Select a file from the list\"", "'select one'",       "\"update the list\"",
        "'with love'",                     "'create a new one'", "''",
        "\"hello\"",                       "'delete it'",        "'Insert into the slot'",
    }) |s| try std.testing.expect(!isSqlLiteral(s));
}

test "statements that can't run as written in a script" {
    for ([_][]const u8{
        "select * from t where id = %s", "select * from t where id = ?", "select * from t where id = :id",
        "select * from t where id = $1", "select %(a)s",                 "select * from {}",
        "delete from t",                 "update t set a = 'where'",     "delete from t -- where",
    }) |s| try std.testing.expect(cannotRun(s) != null);
    for ([_][]const u8{
        "select * from t where a like 'x%s?'", "select a::text from t",          "delete from t where id = 1",
        "select 1 -- ok?",                     "update t set a = 1 WHERE b = 2", "select '{}'::jsonb",
    }) |s| try std.testing.expectEqual(null, cannotRun(s));
}
