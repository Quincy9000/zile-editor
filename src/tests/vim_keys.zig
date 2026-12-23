//! Editor tests: vim's keys that go back to a place or a selection (`gv`
//! `gi` `g;`), repeat an insert (`3i`), type over (`R`), paste while typing
//! (Ctrl-r) and act on several lines.

const std = @import("std");
const testing = std.testing;
const Editor = @import("../Editor.zig");
const support = @import("support.zig");
const testEditor = support.testEditor;
const testEditorAs = support.testEditorAs;
const expectText = support.expectText;
const expectCursor = support.expectCursor;

test "gv: the last selection again, of its kind, after edits inside it and above it" {
    var ed = try testEditor("one\ntwo\nthree\nfour\nfive");
    defer ed.deinit();
    try ed.feed("gv"); // nothing yet
    try testing.expectEqual(.normal, ed.mode);
    try ed.feed("jlvjl<Esc>gg");
    try ed.feed("gv");
    try testing.expectEqual(.visual, ed.mode);
    try testing.expect(!ed.visual.line);
    try testing.expectEqual(5, ed.view.anchor);
    try expectCursor(&ed, 2, 2);
    // Changed in place: the same text is selected again.
    try ed.feed("Ugv");
    try expectText(&ed, "one\ntWO\nTHRee\nfour\nfive");
    try testing.expectEqual(5, ed.view.anchor);
    try expectCursor(&ed, 2, 2);
    // Whole lines, shifted; then a line opened above.
    try ed.feed("<Esc>jVj>gv");
    try testing.expect(ed.visual.line);
    try testing.expectEqual(3, ed.text().lineOf(ed.view.anchor));
    try testing.expectEqual(4, ed.cursorLine());
    try ed.feed("<Esc>ggOzero<Esc>gv");
    try testing.expectEqual(4, ed.text().lineOf(ed.view.anchor));
    try testing.expectEqual(5, ed.cursorLine());
    // Deleted and brought back.
    try ed.feed("dugv");
    try testing.expectEqual(4, ed.text().lineOf(ed.view.anchor));
    try testing.expectEqual(5, ed.cursorLine());
    // A block is a block again.
    try ed.feed("<Esc>gg<C-v>jl<Esc>Ggv");
    try testing.expect(ed.visual.block);
    try ed.feed("d");
    try expectText(&ed, "ro\ne\ntWO\nTHRee\n    four\n    five");
}

test "gi goes on typing where typing stopped; g; and g, walk the changes" {
    var ed = try testEditor("a\nb\nc\nd\ne\nf");
    defer ed.deinit();
    try ed.feed("g;"); // nothing changed yet
    try expectCursor(&ed, 0, 0);
    try ed.feed("jAxx<Esc>Ggi!<Esc>");
    try expectText(&ed, "a\nbxx!\nc\nd\ne\nf");
    try ed.feed("3GA3<Esc>5GA5<Esc>G");
    try ed.feed("g;");
    try testing.expectEqual(4, ed.cursorLine());
    try ed.feed("g;");
    try testing.expectEqual(2, ed.cursorLine());
    try ed.feed("g;");
    try testing.expectEqual(1, ed.cursorLine());
    try ed.feed("g;"); // the oldest
    try testing.expectEqual(1, ed.cursorLine());
    try ed.feed("2g,");
    try testing.expectEqual(4, ed.cursorLine());
    // Lines that come above move them.
    try ed.feed("ggOnew<Esc>G2g;");
    try testing.expectEqual(5, ed.cursorLine());
}

test "a count before an insert: typed that many times, one undo step, . again" {
    var ed = try testEditor("x");
    defer ed.deinit();
    try ed.feed("3iab<Esc>");
    try expectText(&ed, "abababx");
    try expectCursor(&ed, 0, 5);
    try ed.feed("u");
    try expectText(&ed, "x");
    try ed.feed("2A-<Esc>.");
    try expectText(&ed, "x----");
    try ed.feed("u<C-r>u");
    try expectText(&ed, "x--");

    var lines = try testEditor("  a\nz");
    defer lines.deinit();
    try lines.feed("3ob<Esc>");
    try expectText(&lines, "  a\n  b\n  b\n  b\nz");
    try lines.feed("ugg2Oq<Esc>");
    try expectText(&lines, "  q\n  q\n  a\nz");
    // Corrected as it was typed; moved away: once.
    try lines.feed("Gdd3Axy<BS><Esc>");
    try expectText(&lines, "  q\n  q\n  axxx");
    try lines.feed("3Ime<Left><Esc>");
    try expectText(&lines, "  q\n  q\n  meaxxx");
}

test "R types over; <BS> puts back; past the end it adds; Esc and . as one change" {
    var ed = try testEditor("hello\nworld");
    defer ed.deinit();
    try ed.feed("lRabc");
    try expectText(&ed, "habco\nworld");
    try ed.feed("<BS><BS>");
    try expectText(&ed, "hallo\nworld");
    try ed.feed("<BS><BS><BS>"); // before where it began: only moves
    try expectText(&ed, "hello\nworld");
    try expectCursor(&ed, 0, 0);
    try ed.feed("<Esc>$R1234<Esc>");
    try expectText(&ed, "hell1234\nworld");
    try ed.feed("j0.");
    try expectText(&ed, "hell1234\n1234d");
    try ed.feed("u");
    try expectText(&ed, "hell1234\nworld");
    try ed.feed("gg02Rab<Esc>");
    try expectText(&ed, "abab1234\nworld");
    // Pairs aren't closed, and `i` after it inserts again.
    try ed.feed("j0R(<Esc>");
    try expectText(&ed, "abab1234\n(orld");
    try ed.feed("0ix<Esc>");
    try expectText(&ed, "abab1234\nx(orld");
}

test "insert Ctrl-r pastes a register while typing, with the registers in the hints" {
    var ed = try testEditor("word other\n");
    defer ed.deinit();
    try ed.feed("yiww\"ayiwjifn <C-r>");
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("^R", Editor.insert_keys.indicator(&ed, &buf));
    try testing.expect(Editor.key_hints.shown(&ed));
    var rows: [64]Editor.key_hints.Row = undefined;
    const shown = Editor.key_hints.rows(&ed, &rows);
    try testing.expectEqualStrings("\"", shown[0].keyText());
    try testing.expectEqualStrings("other", shown[0].label);
    try testing.expectEqual(3, shown.len); // "" "0 "a
    try ed.feed("0 <C-r>a<C-r><Esc>"); // Esc: only the paste is given up
    try testing.expectEqual(.insert, ed.mode);
    try expectText(&ed, "word other\nfn word other");
    try ed.feed("<Esc>o<C-r>z"); // empty
    try expectText(&ed, "word other\nfn word other\n");
}

test "ge / gE: back to the end of the word before, also after an operator" {
    var ed = try testEditor("one two.three  four\n\nfive");
    defer ed.deinit();
    try ed.feed("$ge");
    try expectCursor(&ed, 0, 12);
    try ed.feed("ge");
    try expectCursor(&ed, 0, 7);
    try ed.feed("ge");
    try expectCursor(&ed, 0, 6);
    try ed.feed("$2gE");
    try expectCursor(&ed, 0, 2);
    try ed.feed("Gge");
    try expectCursor(&ed, 1, 0);
    try ed.feed("gg$dge");
    try expectText(&ed, "one two.thre\n\nfive");
}

test "visual Ctrl-a / Ctrl-x: each line's number; g Ctrl-a: a sequence" {
    var ed = try testEditor("a 1 1\nb\nc 9\nd -1");
    defer ed.deinit();
    try ed.feed("VG<C-a>");
    try expectText(&ed, "a 2 1\nb\nc 10\nd 0");
    try testing.expectEqual(.normal, ed.mode);
    try ed.feed("gv3<C-x>");
    try expectText(&ed, "a -1 1\nb\nc 7\nd -3");
    try ed.feed("u");
    try expectText(&ed, "a 2 1\nb\nc 10\nd 0");

    var list = try testEditor("0. x\n0. y\n0. z");
    defer list.deinit();
    try list.feed("VGg<C-a>");
    try expectText(&list, "1. x\n2. y\n3. z");
    // A block: the number in its columns.
    var cols = try testEditor("1 1\n1 1");
    defer cols.deinit();
    try cols.feed("$<C-v>j<C-a>");
    try expectText(&cols, "1 2\n1 2");
}

test "gf: the file named here, at its line, wherever it is; a folder; a link" {
    const gpa = testing.allocator;
    const dir = try std.fmt.allocPrint(gpa, "/tmp/zile-test-gf-{d}", .{std.Io.Timestamp.now(testing.io, .real).nanoseconds});
    defer gpa.free(dir);
    const cwd = std.Io.Dir.cwd();
    const sub = try std.fmt.allocPrint(gpa, "{s}/src", .{dir});
    defer gpa.free(sub);
    try cwd.createDirPath(testing.io, sub);
    defer cwd.deleteTree(testing.io, dir) catch {};
    for ([_][2][]const u8{ .{ "src/a.js", "import b from './b';\nsee b.js:3:2, and https://x.org/y.\nnone.txt\n" }, .{ "src/b.js", "1\n2\n3three\n4\n" } }) |f| {
        const p = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, f[0] });
        defer gpa.free(p);
        try cwd.writeFile(testing.io, .{ .sub_path = p, .data = f[1] });
    }
    var ed = try testEditor("");
    defer ed.deinit();
    const a = try std.fmt.allocPrint(gpa, "{s}/a.js", .{sub});
    defer gpa.free(a);
    try ed.openFile(a);
    try ed.feed("$gf"); // an import, without its extension
    try testing.expect(std.mem.endsWith(u8, ed.buffer.path.?, "src/b.js"));
    try ed.feed("<C-o>j0wgf");
    try testing.expect(std.mem.endsWith(u8, ed.buffer.path.?, "src/b.js"));
    try expectCursor(&ed, 2, 1);
    try ed.feed("<C-o>j0gf");
    try testing.expect(std.mem.endsWith(u8, ed.buffer.path.?, "src/a.js"));
    try testing.expectEqualStrings("no file none.txt", ed.message.text());
    try ed.feed("k$Fhgf");
    try testing.expectEqualStrings("opening https://x.org/y", ed.message.text());
}

fn waitForFilter(ed: *Editor) !void {
    for (0..1000) |_| {
        ed.tick();
        if (ed.filter.job == null) return;
        try std.Io.sleep(testing.io, .fromMilliseconds(5), .awake);
    }
    return error.TimedOut;
}

test "!: lines through a shell command, one undo step; a failure leaves them; the selection stays while asking" {
    var ed = try testEditor("c\nb\na\nend");
    defer ed.deinit();
    try ed.feed("!2jsort<CR>");
    try waitForFilter(&ed);
    try expectText(&ed, "a\nb\nc\nend");
    try testing.expectEqual(.normal, ed.mode);
    try ed.feed("u");
    try expectText(&ed, "c\nb\na\nend");
    try ed.feed("gg!!sleep 0.25; tr a-z A-Z<CR>"); // longer than one look
    try waitForFilter(&ed);
    try expectText(&ed, "C\nb\na\nend");
    try ed.feed("!!echo no >&2; exit 3<CR>");
    try waitForFilter(&ed);
    try expectText(&ed, "C\nb\na\nend");
    // Nothing written: the lines go.
    try ed.feed("jVj!");
    try testing.expect(ed.cmd.window != null);
    try testing.expect(ed.held_visual != null);
    try ed.feed("<Esc><Esc>"); // given up: still selected
    try testing.expectEqual(.visual, ed.mode);
    try testing.expect(ed.visual.line);
    try testing.expectEqual(2, ed.text().lineOf(ed.view.anchor) + ed.cursorLine() - 1);
    try ed.feed("!cat >/dev/null<CR>");
    try waitForFilter(&ed);
    try expectText(&ed, "C\nend");
    // Changed meanwhile: not put in.
    try ed.feed("gg!!sleep 0.2; echo x<CR>x");
    try waitForFilter(&ed);
    try expectText(&ed, "\nend");
    // Left behind when zile ends: `deinit` stops it.
    try ed.feed("!!sleep 30<CR>");
}

test "gq breaks a comment to textwidth, with its prefix; gqq the line" {
    var ed = try testEditorAs("x.zig", "    /// one two three four five\n    /// six\n    const a = 1;");
    defer ed.deinit();
    ed.options.text_width = 24;
    try ed.feed("gqj");
    try expectText(&ed, "    /// one two three\n    /// four five six\n    const a = 1;");
    try expectCursor(&ed, 1, 4);
    try ed.feed("ugqq");
    try expectText(&ed, "    /// one two three\n    /// four five\n    /// six\n    const a = 1;");
}

fn expectIndented(path: []const u8, before: []const u8, keys: []const u8, after: []const u8) !void {
    var ed = try testEditorAs(path, before);
    defer ed.deinit();
    try ed.feed(keys);
    try expectText(&ed, after);
}

test "= indents by the brackets; what goes on from a line keeps its shape" {
    const good =
        \\const std = @import("std");
        \\
        \\pub fn main(
        \\    a: usize,
        \\) !void {
        \\    const s =
        \\        \\{ text
        \\        \\  more
        \\    ;
        \\    switch (a) {
        \\        1 => foo(.{
        \\            .x = "}",
        \\        }, .{
        \\            .y = 2, // }
        \\        }),
        \\        else => {},
        \\    }
        \\    if (a > 1)
        \\        bar();
        \\    // done
        \\    s.a()
        \\        .b();
        \\}
    ;
    // As it is already: nothing changes.
    try expectIndented("a.zig", good, "gg=G", good);
    // One line, some lines, put where they belong.
    try expectIndented("a.zig", "fn a() void {\n    x();\n  y();\n}\n", "jj==", "fn a() void {\n    x();\n    y();\n}\n");
    try expectIndented("a.zig", "fn a() void {\nif (x) {\ny();\n}\nz();\n}", "gg=G", "fn a() void {\n    if (x) {\n        y();\n    }\n    z();\n}");
    // Lines of only blanks are left as they are.
    try expectIndented("a.zig", "fn a() void {\nx();\n  \n       \ny();\n}", "gg=G", "fn a() void {\n    x();\n  \n       \n    y();\n}");
    // C: labels at either depth, the preprocessor at the edge.
    const c =
        \\int f(int a)
        \\{
        \\    switch (a) {
        \\    case 1:
        \\        g();
        \\        break;
        \\    default:
        \\        h();
        \\    }
        \\#ifdef X
        \\    i();
        \\#endif
        \\    return 0;
        \\}
    ;
    try expectIndented("a.c", c, "gg=G", c);
    // Tabs where the file has them.
    try expectIndented("a.go", "func a() {\n\tb()\n\tif x {\nc()\n\t}\n}", "3j==", "func a() {\n\tb()\n\tif x {\n\t\tc()\n\t}\n}");
}

test "= where brackets don't say how a file is indented: the lines move together" {
    const py =
        \\class A:
        \\    def b(self):
        \\        x = {
        \\            "k": 1,
        \\        }
        \\        if x:
        \\            return x
        \\        return None
    ;
    try expectIndented("a.py", py, "gg=G", py);
    try expectIndented("a.py", "def a():\n    b()\n\ndef c():\n            if d:\n                e()\n            f()", "4jVG=", "def a():\n    b()\n\ndef c():\n    if d:\n        e()\n    f()");
    const jsx =
        \\function A() {
        \\  const a = 1;
        \\  return (
        \\    <div>
        \\      <b>
        \\        {a}
        \\      </b>
        \\      {xs.map((x) => (
        \\        <i key={x}>
        \\          {x}
        \\        </i>
        \\      ))}
        \\      <p />
        \\    </div>
        \\  );
        \\}
    ;
    try expectIndented("a.jsx", jsx, "gg=G", jsx);
}

test "gn / gN and gh / gl: what was on [ and ], which begin nothing" {
    var ed = try testEditor("# one\nx\n# two\nf(abc)");
    defer ed.deinit();
    try ed.feed("gnc");
    try expectCursor(&ed, 2, 0);
    try ed.feed("gNc");
    try expectCursor(&ed, 0, 0);
    try ed.feed("n"); // goes on from there, the way it went
    try expectCursor(&ed, 2, 0);
    try ed.feed("j$hghb"); // the bracket itself
    try expectCursor(&ed, 3, 1);
    try ed.feed("glb");
    try expectCursor(&ed, 3, 5);
    try ed.feed("hdghb"); // after an operator
    try expectText(&ed, "# one\nx\n# two\nfc)");
    try ed.feed("[");
    try testing.expectEqual(0, ed.pending_len);
    try ed.feed("]");
    try testing.expectEqual(0, ed.pending_len);
}
