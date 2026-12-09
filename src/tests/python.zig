//! Editor tests: Python files.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const python_ops = @import("../editor/python_ops.zig");
const support = @import("support.zig");
const testEditorAs = support.testEditorAs;

test "Python: Ctrl-Enter on a SQL string goes to the database, a template or a bare delete doesn't" {
    var ed = try testEditorAs("a.py",
        \\db.execute("select * from users")
        \\db.execute("select * from users where id = %s", [1])
        \\db.execute("delete from users")
        \\db.execute(f"select {x} from users")
        \\
    );
    defer ed.deinit();
    const message = struct {
        fn f(e: anytype) []const u8 {
            return e.message.buf[0..e.message.len];
        }
    }.f;
    // No database under tests: it gets as far as looking for one.
    for ([_][]const u8{ "no database", "can't run this SQL here: the script fills", "can't run this SQL here: no where", "can't run this SQL here: the script puts" }) |want| {
        try ed.feed("0fs<C-CR>");
        if (!std.mem.startsWith(u8, message(&ed), want)) {
            std.debug.print("got: {s}\nwant: {s}\n", .{ message(&ed), want });
            return error.TestUnexpectedResult;
        }
        try testing.expectEqual(null, ed.run);
        try ed.feed("j");
    }
}

test "Python: SQL in strings is coloured as SQL" {
    const src = "q = \"select id from users\"\np = \"hello from here\"\nr = (\"select one, \"\n  \"two from parts\")\n";
    var ed = try testEditorAs("a.py", src);
    defer ed.deinit();
    const s = &ed.buffer.syntax.?;
    s.update(ed.text());
    try s.highlight(testing.allocator, ed.text(), 0, src.len);
    try testing.expectEqual(.keyword, s.styleAt(std.mem.indexOf(u8, src, "select").?));
    try testing.expectEqual(.keyword, s.styleAt(std.mem.indexOf(u8, src, "from users").?));
    try testing.expectEqual(.keyword, s.styleAt(std.mem.indexOf(u8, src, "select one").?));
    try testing.expectEqual(.keyword, s.styleAt(std.mem.indexOf(u8, src, "from parts").?));
    try testing.expectEqual(.string, s.styleAt(std.mem.indexOf(u8, src, "from here").?));
}

test "Python: what runs a script" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    const script = try std.fs.path.join(gpa, &.{ dir, "a.py" });
    defer gpa.free(script);
    var ed = try testEditorAs("a.py", "print(1)\n");
    defer ed.deinit();
    const plain = try python_ops.scriptCommand(&ed, script, "print(1)\n");
    defer gpa.free(plain);
    try testing.expect(std.mem.startsWith(u8, plain, "python3 "));
    try tmp.dir.createDirPath(testing.io, ".venv/bin");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".venv/bin/python", .data = "" });
    const venv = try python_ops.scriptCommand(&ed, script, "print(1)\n");
    defer gpa.free(venv);
    try testing.expect(std.mem.indexOf(u8, venv, "/.venv/bin/python ") != null);
}
