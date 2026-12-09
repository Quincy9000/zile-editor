//! The Python string at a place, as the text it stands for (to run the SQL
//! in it).

const std = @import("std");
const c = @import("tree_sitter");
const Syntax = @import("Syntax.zig");
const Text = @import("../core/Text.zig");
const embedded = @import("../sql/embedded.zig");

pub const Found = union(enum) {
    /// Not in a string that holds SQL.
    none,
    /// SQL the script puts together (an f-string's {}, `+`, `.format`).
    built,
    /// The SQL (owned), and where in it the place is.
    sql: struct { text: []u8, at: usize },
};

/// The SQL string at `pos` in a Python file; strings written one after the
/// other are one.
pub fn sqlAt(gpa: std.mem.Allocator, s: *Syntax, t: *const Text, pos: usize) !Found {
    s.update(t);
    const tree = s.tree orelse return .none;
    const p: u32 = @intCast(@min(pos, t.len()));
    var n = c.ts_node_descendant_for_byte_range(c.ts_tree_root_node(tree), p, p);
    // The outermost string: one inside an f-string's {} is part of that.
    var top: ?c.TSNode = null;
    while (!c.ts_node_is_null(n)) : (n = c.ts_node_parent(n)) {
        if (isType(n, "string") or isType(n, "concatenated_string")) top = n;
    }
    const str = top orelse return .none;
    const joined = isType(str, "concatenated_string");
    const all = t.slice(0, t.len());
    if (!embedded.isSqlLiteral(all[c.ts_node_start_byte(str)..c.ts_node_end_byte(str)])) return .none;
    // Parentheses around it are nothing; being part of an expression is.
    var parent = c.ts_node_parent(str);
    while (!c.ts_node_is_null(parent) and isType(parent, "parenthesized_expression")) parent = c.ts_node_parent(parent);
    if (!c.ts_node_is_null(parent) and (isType(parent, "binary_operator") or isType(parent, "attribute"))) return .built;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var at: ?usize = null;
    const parts = if (joined) c.ts_node_named_child_count(str) else 1;
    for (0..parts) |i| {
        const part = if (joined) c.ts_node_named_child(str, @intCast(i)) else str;
        if (!isType(part, "string")) continue; // a comment between them
        var raw = false;
        for (0..c.ts_node_named_child_count(part)) |j| {
            const piece = c.ts_node_named_child(part, @intCast(j));
            const a = c.ts_node_start_byte(piece);
            const b = c.ts_node_end_byte(piece);
            if (isType(piece, "interpolation")) return .built;
            if (isType(piece, "string_start")) raw = std.mem.indexOfAny(u8, all[a..b], "rR") != null;
            if (!isType(piece, "string_content")) continue;
            var k: usize = a;
            while (k < b) {
                if (at == null and k >= pos) at = out.items.len;
                if (all[k] == '\\' and !raw and k + 1 < b) {
                    switch (all[k + 1]) {
                        'n' => try out.append(gpa, '\n'),
                        't' => try out.append(gpa, '\t'),
                        'r' => try out.append(gpa, '\r'),
                        '\\', '\'', '"' => |x| try out.append(gpa, x),
                        '\n' => {}, // the line goes on
                        else => |x| try out.appendSlice(gpa, &.{ '\\', x }),
                    }
                    k += 2;
                    continue;
                }
                try out.append(gpa, all[k]);
                k += 1;
            }
        }
    }
    const where = at orelse out.items.len;
    return .{ .sql = .{ .text = try out.toOwnedSlice(gpa), .at = where } };
}

fn isType(n: c.TSNode, want: []const u8) bool {
    return std.mem.eql(u8, std.mem.span(c.ts_node_type(n)), want);
}

test "the SQL string at a place" {
    const gpa = std.testing.allocator;
    const src =
        \\a = db.execute("select 'it\'s'\n from t")
        \\b = ("select one, "  # these
        \\     "two from u")
        \\c = f"select {x} from v"
        \\d = "delete from w " + cond
        \\e = "select {} from y".format(z)
        \\f = "hello there"
        \\g = r"select '\n' from raw"
        \\
    ;
    var t = try Text.init(gpa, src);
    defer t.deinit(gpa);
    var s = Syntax.forPath("a.py").?;
    defer s.deinit(gpa);
    const Case = struct { []const u8, ?[]const u8 };
    for ([_]Case{
        .{ "select 'it", "select 'it's'\n from t" },
        .{ "two", "select one, two from u" },
        .{ "select one", "select one, two from u" },
        .{ "'\\n' from raw", "select '\\n' from raw" },
        .{ "hello", null },
        .{ "db.execute", null },
    }) |case| {
        const got = try sqlAt(gpa, &s, &t, std.mem.indexOf(u8, src, case[0]).?);
        defer if (got == .sql) gpa.free(got.sql.text);
        if (case[1]) |want| {
            try std.testing.expectEqualStrings(want, got.sql.text);
        } else try std.testing.expectEqual(.none, std.meta.activeTag(got));
    }
    for ([_][]const u8{ "from v", "delete", "select {} from y" }) |needle|
        try std.testing.expectEqual(.built, std.meta.activeTag(try sqlAt(gpa, &s, &t, std.mem.indexOf(u8, src, needle).?)));
}
