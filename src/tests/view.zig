//! Editor tests: view.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Folds = @import("../core/Folds.zig");
const notifications = @import("../editor/notifications.zig");
const indent_guide = @import("../editor/indent_guide.zig");
const smooth_scrolling = @import("../editor/smooth_scrolling.zig");
const row_model = @import("../editor/row_model.zig");
const folding = @import("../editor/folding.zig");
const code_motion = @import("../editor/code_motion.zig");
const commands = @import("../commands.zig");
const Editor = @import("../Editor.zig");
const Mode = Editor.Mode;
const Seg = Editor.Seg;
const max_segments = Editor.max_segments;
const indent_guide_delay_ms = Editor.indent_guide_delay_ms;
const indent_guide_step_ms = Editor.indent_guide_step_ms;
const support = @import("support.zig");
const testEditor = support.testEditor;
const testEditorAs = support.testEditorAs;
const expectText = support.expectText;

test "the status line's recent keys: the last five pressed, in any mode, not replayed ones" {
    var ed = try testEditor("one two\n");
    defer ed.deinit();
    try ed.feed("ihello<Esc>");
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try @import("../input/keys.zig").formatSequenceDisplay(ed.recent_keys[0..ed.recent_len], &w);
    try testing.expectEqualStrings("e l l o ESC", w.buffered());
    // `.` replays its keys without pressing them.
    try ed.feed("x.");
    try testing.expectEqual(5, ed.recent_len);
    try testing.expectEqual(@as(u21, '.'), ed.recent_keys[4].key.codepoint);
}

test "jumps and searches center the line they land on; H and a search that finds nothing don't scroll" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for (0..200) |i| try text.print(testing.allocator, "{s} {d}\n", .{ if (i == 60 or i == 150) "mark" else "line", i });
    var ed = try testEditor(text.items);
    defer ed.deinit();
    ed.setViewSize(20, 80);
    try ed.feed("/mark<CR>"); // line 60, from the top: in the middle
    try testing.expectEqual(60, ed.cursorLine());
    try testing.expectEqual(50, ed.view.top);
    try ed.feed("n"); // line 150
    try testing.expectEqual(150, ed.cursorLine());
    try testing.expectEqual(140, ed.view.top);
    try ed.feed("/nothing<CR>"); // not found: stays
    try testing.expectEqual(140, ed.view.top);
    try ed.feed("H"); // a place on the screen: the view stays
    try testing.expectEqual(140, ed.cursorLine());
    try testing.expectEqual(140, ed.view.top);
    try ed.feed("5j;"); // back from the H jump, centered (it was in view)
    try testing.expectEqual(150, ed.cursorLine());
    try testing.expectEqual(140, ed.view.top);
    try ed.feed("gg");
    try testing.expectEqual(0, ed.view.top);
    try ed.feed("100G");
    try testing.expectEqual(89, ed.view.top);
    // Plain motions still scroll only as far as they must.
    try ed.feed("5j");
    try testing.expectEqual(89, ed.view.top);
}

test "scrolling keeps the cursor in view" {
    var ed = try testEditor("0\n1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19");
    defer ed.deinit();
    ed.setViewSize(10, 80);
    try ed.feed("15j");
    try testing.expectEqual(15, ed.cursorLine());
    try testing.expect(ed.view.top <= 15 and 15 < ed.view.top + 10);
    ed.scrollLines(-100);
    try testing.expectEqual(0, ed.view.top);
    try testing.expect(ed.cursorLine() < 10);
}

test "mouse: drag selects and copies on release; double-click a word, triple a line" {
    var ed = try testEditor("hello world\nsecond line");
    defer ed.deinit();
    ed.setViewSize(10, 40);
    const Fake = struct {
        var buf: [64]u8 = undefined;
        var len: usize = 0;
        fn get(_: Allocator) ?[]u8 {
            return null;
        }
        fn set(_: Allocator, data: []const u8) void {
            len = @min(data.len, buf.len);
            @memcpy(buf[0..len], data[0..len]);
        }
        fn copied() []const u8 {
            return buf[0..len];
        }
    };
    ed.registers.clipboard = .{ .get = Fake.get, .set = Fake.set };
    row_model.mousePress(&ed, 0, 0, 1);
    row_model.mouseDrag(&ed, 0, 4);
    try testing.expectEqual(Mode.visual, ed.mode);
    row_model.mouseRelease(&ed);
    try testing.expectEqualStrings("hello", Fake.copied());
    try testing.expectEqual(Mode.visual, ed.mode); // still selected, as in nvim
    row_model.mousePress(&ed, 0, 7, 2);
    row_model.mouseRelease(&ed);
    try testing.expectEqualStrings("world", Fake.copied());
    row_model.mousePress(&ed, 1, 2, 3);
    row_model.mouseRelease(&ed);
    try testing.expectEqualStrings("second line", std.mem.trimEnd(u8, Fake.copied(), "\n"));
    row_model.mousePress(&ed, 0, 3, 1); // a plain click: no selection, nothing copied
    row_model.mouseRelease(&ed);
    try testing.expectEqual(Mode.normal, ed.mode);
    try testing.expectEqual(3, ed.view.cursor);
}

test "wrap: long lines break at words, keep their indent; j/k go by screen row" {
    var ed = try testEditor("  alpha beta gamma delta epsilon\nshort");
    defer ed.deinit();
    ed.setViewSize(10, 16);
    var buf: [max_segments]Seg = undefined;
    const segs = row_model.segments(&ed, 0, &buf);
    try testing.expectEqual(3, segs.len);
    try testing.expectEqual(13, segs[1].start); // after "  alpha beta "
    try testing.expectEqual(2, segs[1].indent); // under the indentation
    try testing.expectEqual(3, row_model.subRows(&ed, 0));
    try testing.expectEqual(1, row_model.subRows(&ed, 1));
    try ed.feed("j"); // a screen row down: still line 0
    try testing.expectEqual(0, ed.cursorLine());
    try testing.expectEqual(1, row_model.cursorRow(&ed).sub);
    try ed.feed("jj");
    try testing.expectEqual(1, ed.cursorLine());
    try ed.feed("k");
    try testing.expectEqual(2, row_model.cursorRow(&ed).sub);
    try ed.feed("gg2j"); // a count: whole lines
    try testing.expectEqual(1, ed.cursorLine());
    // A click on a later row lands in that piece.
    row_model.clickCell(&ed, 1, 4);
    try testing.expectEqual(0, ed.cursorLine());
    try testing.expectEqual(15, ed.view.cursor); // col 13 + (4 - indent 2)
    ed.options.wrap = false;
    try testing.expectEqual(1, row_model.segments(&ed, 0, &buf).len);
}

test "sticky context: the headers of the scopes the top line is in" {
    var ed = try testEditorAs("a.zig", "fn f() void {\n    if (x) {\n        a();\n        b();\n        c();\n        d();\n    }\n}");
    defer ed.deinit();
    var buf: [3]usize = undefined;
    // At the top of the file, nothing.
    try testing.expectEqual(0, code_motion.contextLines(&ed, &buf).len);
    ed.view.top = 3;
    ed.view.cursor = ed.text().lineStart(5);
    try testing.expectEqualSlices(usize, &.{ 0, 1 }, code_motion.contextLines(&ed, &buf));
    // Not over the cursor: with it on the top line, none.
    ed.view.cursor = ed.text().lineStart(3);
    try testing.expectEqual(0, code_motion.contextLines(&ed, &buf).len);
    ed.options.sticky_context = false;
    ed.view.cursor = ed.text().lineStart(5);
    try testing.expectEqual(0, code_motion.contextLines(&ed, &buf).len);
}

test "zz / zt / zb place the cursor line in the view" {
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(testing.allocator);
    for (0..100) |i| try lines.print(testing.allocator, "line {d}\n", .{i});
    var ed = try testEditor(lines.items[0 .. lines.items.len - 1]);
    defer ed.deinit();
    ed.setViewSize(21, 80);
    try ed.feed("50G");
    try ed.feed("zt");
    try testing.expectEqual(49 - ed.effectiveScrolloff(), ed.view.top);
    try ed.feed("zb");
    try testing.expectEqual(49 + ed.effectiveScrolloff() + 1 - 21, ed.view.top);
    try ed.feed("zz");
    try testing.expectEqual(49 - 10, ed.view.top);
    try ed.feed("80zz"); // count: center line 80
    try testing.expectEqual(79, ed.cursorLine());
    try testing.expectEqual(79 - 10, ed.view.top);
    try ed.feed("gg");
    try ed.feed("zz"); // can't scroll above the first line
    try testing.expectEqual(0, ed.view.top);
}

test "folds: zc/zo/za, j/k skip closed folds, dd deletes a fold, zf makes one" {
    var ed = try testEditor("");
    defer ed.deinit();
    try ed.openFile("edit-test-folds.zig");
    try ed.insertAt(0, "fn a() void {\n    x();\n    y();\n}\nfn b() void {}\nconst z = 1;");
    try ed.buffer.history.commit(ed.gpa);

    try ed.feed("jzc"); // inside a's body: closes the function (lines 0-3)
    try testing.expectEqual(Folds.Lines{ .first = 0, .last = 3 }, folding.foldAt(&ed, 1).?);
    try testing.expectEqual(0, ed.cursorLine()); // moved to the fold's first line
    try ed.feed("j");
    try testing.expectEqual(4, ed.cursorLine()); // skipped the hidden lines
    try ed.feed("k");
    try testing.expectEqual(0, ed.cursorLine());
    try ed.feed("za");
    try testing.expectEqual(null, folding.foldAt(&ed, 1));
    try ed.feed("za");
    try ed.feed("dd"); // deletes the whole closed fold
    try expectText(&ed, "fn b() void {}\nconst z = 1;");
    try ed.feed("u");
    try ed.feed("zR");
    try testing.expectEqual(null, folding.foldAt(&ed, 1));

    try ed.feed("Gzfk"); // manual fold over the last two lines
    try testing.expectEqual(Folds.Lines{ .first = 4, .last = 5 }, folding.foldAt(&ed, 5).?);
    try ed.feed("/z = <CR>"); // a search into a fold opens it
    try testing.expectEqual(null, folding.foldAt(&ed, 5));
    try testing.expectEqual(5, ed.cursorLine());
}

test "zc on a struct's first line folds the struct" {
    var ed = try testEditor("");
    defer ed.deinit();
    try ed.openFile("edit-test-struct-fold.zig");
    try ed.insertAt(0, "const Foo = struct {\n    a: u8,\n    fn f() void {\n        g();\n    }\n};\nconst x = 1;");
    try ed.buffer.history.commit(ed.gpa);
    try ed.feed("zc");
    try testing.expectEqual(Folds.Lines{ .first = 0, .last = 5 }, folding.foldAt(&ed, 1).?);
    try ed.feed("zo3Gzc"); // inside the method: its fold, not the struct's
    try testing.expectEqual(Folds.Lines{ .first = 2, .last = 4 }, folding.foldAt(&ed, 3).?);
    try ed.feed("zc"); // again: the next level out, the struct
    try testing.expectEqual(Folds.Lines{ .first = 0, .last = 5 }, folding.foldAt(&ed, 3).?);
}

test "smooth scrolling: the offset follows a scroll and glides to zero" {
    var buf: [400]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = if (i % 2 == 0) 'x' else '\n';
    var ed = try testEditor(&buf);
    defer ed.deinit();
    ed.setViewSize(10, 40);
    smooth_scrolling.animate(&ed, 0.016); // sees the buffer
    try ed.feed("<C-d>");
    smooth_scrolling.animate(&ed, 0.016);
    const first = ed.view.scroll_offset;
    try testing.expect(first > 3 and first < 5); // already moving
    try testing.expect(notifications.wantsFrames(&ed));
    // More scrolling while it glides adds on; every frame still moves.
    try ed.feed("<C-e>");
    smooth_scrolling.animate(&ed, 0.016);
    const second = ed.view.scroll_offset;
    try testing.expect(second < first + 1 and second > first * 0.7);
    smooth_scrolling.animate(&ed, 0.016);
    try testing.expect(ed.view.scroll_offset < second);
    for (0..80) |_| smooth_scrolling.animate(&ed, 0.016);
    try testing.expectEqual(0, ed.view.scroll_offset);
    // Another buffer in the window is not a scroll.
    try ed.feed("<cmd:new_buffer>");
    smooth_scrolling.animate(&ed, 0.016);
    try testing.expectEqual(0, ed.view.scroll_offset);
}

test "wheel: fractions of a line show at once, settle on a whole line, stop at the ends" {
    var buf: [400]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = if (i % 2 == 0) 'x' else '\n';
    var ed = try testEditor(&buf);
    defer ed.deinit();
    ed.setViewSize(10, 40);
    smooth_scrolling.animate(&ed, 0.016);
    // At the top, scrolling up does nothing.
    smooth_scrolling.scrollSmooth(&ed, -0.4);
    try testing.expectEqual(0, ed.view.drawOffset());
    // Small steps add up; the text doesn't jump at the moment of input.
    for (0..7) |_| {
        const before = ed.view.drawOffset() - @as(f32, @floatFromInt(ed.view.top));
        smooth_scrolling.scrollSmooth(&ed, 0.4);
        smooth_scrolling.animate(&ed, 0); // sees `top` move, no time passes
        const after = ed.view.drawOffset() - @as(f32, @floatFromInt(ed.view.top));
        try testing.expectApproxEqAbs(before, after, 0.001);
    }
    try testing.expectEqual(2, ed.view.top); // 2.8 rows so far
    try testing.expectApproxEqAbs(0.8, ed.view.scroll_frac, 0.001);
    // The wheel rests: the nearer line (one more), then everything settles.
    for (0..120) |_| smooth_scrolling.animate(&ed, 0.016);
    try testing.expectEqual(3, ed.view.top);
    try testing.expectEqual(0, ed.view.drawOffset());
    try testing.expect(!notifications.wantsFrames(&ed));
}

test "indent guide: appears once the cursor settles in a scope, hides at once on leaving it" {
    var ed = try testEditor("fn a() {\n    x;\n    y;\n}\nfn b() {\n    z;\n}");
    defer ed.deinit();
    try ed.feed("j");
    ed.tick();
    try testing.expectEqual(null, ed.guide.shown); // not yet
    try testing.expect(notifications.wantsFrames(&ed)); // but a frame is due
    ed.now = notifications.timeAfter(&ed, indent_guide_delay_ms + 20);
    indent_guide.tickIndentGuide(&ed);
    try testing.expectEqual(1, ed.guide.shown.?.scope.first);
    // It grows out from the cursor's line, a row every step.
    try testing.expectEqual(1, ed.guide.shown.?.origin);
    try testing.expectEqual(0, ed.guide.shown.?.reach(ed.now));
    try testing.expect(notifications.wantsFrames(&ed)); // still growing
    ed.now.nanoseconds += 10 * indent_guide_step_ms * std.time.ns_per_ms;
    try testing.expectEqual(10, ed.guide.shown.?.reach(ed.now));
    try testing.expect(!notifications.wantsFrames(&ed)); // done: the block is two rows
    // Within the block it stays; typing a line in it keeps it.
    try ed.feed("j");
    indent_guide.tickIndentGuide(&ed);
    try testing.expectEqual(1, ed.guide.shown.?.scope.first);
    try ed.feed("ow;<Esc>");
    indent_guide.tickIndentGuide(&ed);
    try testing.expectEqual(3, ed.guide.shown.?.scope.last);
    // On into the next block: gone straight away, back after the delay.
    try ed.feed("3j");
    indent_guide.tickIndentGuide(&ed);
    try testing.expectEqual(null, ed.guide.shown);
    ed.now = notifications.timeAfter(&ed, 10 * indent_guide_delay_ms); // well past the wait
    indent_guide.tickIndentGuide(&ed);
    try testing.expectEqual(6, ed.guide.shown.?.scope.first);
}

test "TUI: the command editor and the terminal popup are framed with box lines on any size, not a band of cells" {
    const gpa = testing.allocator;
    const render = @import("../ui/render.zig");
    const Grid = @import("../tui/Grid.zig");
    const gfx = @import("../ui/gfx.zig");
    const Theme = @import("../ui/Theme.zig");
    var ed = try testEditor("one\ntwo\n");
    defer ed.deinit();
    var font = @import("../ui/Font.zig").cells();
    const theme = Theme.get(ed.theme.index);
    const border = theme.popup_border;
    // (Odd and even sizes: centered, the boxes would sit half a cell off.)
    for ([_][2]usize{ .{ 80, 30 }, .{ 81, 31 }, .{ 83, 28 } }) |size| for (0..2) |which| {
        if (which == 0) try ed.feed("<cmd:run_shell>") else try ed.feed("<cmd:terminal_toggle>");
        var grid: Grid = .{};
        defer grid.deinit(gpa);
        try grid.resize(gpa, size[0], size[1]);
        gfx.grid = &grid;
        defer gfx.grid = null;
        const sw: i32 = @intFromFloat(@as(f32, @floatFromInt(size[0])) * Grid.cell_w);
        const sh: i32 = @intFromFloat(@as(f32, @floatFromInt(size[1])) * Grid.cell_h);
        render.draw(&ed, &font, theme, render.prepare(&ed, &font, sw, sh));
        var corners: usize = 0;
        for (grid.cells) |cell| {
            if (cell.cp == '╭' or cell.cp == '╮' or cell.cp == '╰' or cell.cp == '╯') corners += 1;
            try testing.expect(!(cell.bg.r == border.r and cell.bg.g == border.g and cell.bg.b == border.b));
        }
        try testing.expectEqual(4, corners);
        if (which == 0) try ed.feed("<Esc><Esc>") else try ed.feed("<cmd:terminal_toggle>");
    };
}

test "zen mode: SPC t zen; the code in the middle, nothing beside it; splits have the whole width" {
    const gpa = testing.allocator;
    const render = @import("../ui/render.zig");
    const pointer = @import("../ui/pointer.zig");
    const settings = @import("../config/settings.zig");
    const Grid = @import("../tui/Grid.zig");
    const gfx = @import("../ui/gfx.zig");
    const Theme = @import("../ui/Theme.zig");
    // The second line is wider than the window.
    var ed = try testEditor("first\n" ++ @as([250]u8, @splat('w')) ++ "\nthird");
    defer ed.deinit();
    var font = @import("../ui/Font.zig").cells();
    const theme = Theme.get(ed.theme.index);
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 100, 30);
    gfx.grid = &grid;
    defer gfx.grid = null;
    const Screen = struct {
        /// The columns from the first to past the last with something in
        /// them, over the text's rows.
        fn drawn(e: *Editor, f: *const @import("../ui/Font.zig"), t: *const Theme, g: *Grid) [2]usize {
            render.draw(e, f, t, render.prepare(e, f, 100 * Grid.cell_w, 30 * Grid.cell_h));
            var lo: usize = 100;
            var hi: usize = 0;
            for (g.cells[0 .. 29 * 100], 0..) |cell, i| {
                const bg = cell.bg.r != t.bg.r or cell.bg.g != t.bg.g or cell.bg.b != t.bg.b;
                if (!bg and (cell.cp == ' ' or cell.cp == 0)) continue;
                lo = @min(lo, i % 100);
                hi = @max(hi, i % 100 + 1);
            }
            return .{ lo, hi };
        }
    };
    try testing.expectEqual([2]usize{ 0, 100 }, Screen.drawn(&ed, &font, theme, &grid));
    const cols = ed.view.cols + 1; // (and the scroll bar's, which zen mode has not)

    try ed.feed("<Space>tzen<CR>");
    try testing.expect(ed.options.zen);
    try ed.feed("<Esc><Esc>");
    try testing.expectEqual(null, ed.picker);
    try testing.expectEqual([2]usize{ 20, 80 }, Screen.drawn(&ed, &font, theme, &grid)); // 20% on each side
    try testing.expectEqual(cols - 40, ed.view.cols); // the text wraps there
    ed.options.wrap = false;
    try testing.expectEqual([2]usize{ 20, 80 }, Screen.drawn(&ed, &font, theme, &grid));

    // A click in the empty space: that end of the row, without scrolling.
    const l = render.windowLayout(&ed, &font, ed.window);
    pointer.pressText(&ed, &font, l, 95 * Grid.cell_w, 1.5 * Grid.cell_h, 1);
    row_model.mouseRelease(&ed);
    try testing.expectEqual(1, ed.cursorLine());
    try testing.expectEqual(cols - 40 - 1, ed.view.cursor - ed.text().lineStart(1));
    ed.scrollToCursor();
    try testing.expectEqual(0, ed.view.left);
    pointer.pressText(&ed, &font, l, 3 * Grid.cell_w, 2.5 * Grid.cell_h, 1);
    row_model.mouseRelease(&ed);
    try testing.expectEqual(ed.text().lineStart(2), ed.view.cursor);
    try testing.expectEqual(null, render.hoverCell(&ed, &font, 95 * Grid.cell_w, 1.5 * Grid.cell_h));

    // Splits use all of it; back to one, it is in the middle again.
    // (Column 0 is blank: the cursor line is the right window's.)
    try ed.feed("<cmd:split_right>");
    try testing.expectEqual([2]usize{ 1, 100 }, Screen.drawn(&ed, &font, theme, &grid));
    try ed.feed("<cmd:window_close>");
    try testing.expectEqual([2]usize{ 20, 80 }, Screen.drawn(&ed, &font, theme, &grid));

    // config.zon: how much; never so much that no code is left.
    for ([_]struct { [:0]const u8, [2]usize }{
        .{ ".{ .zenpadding = 10 }", .{ 10, 90 } },
        .{ ".{ .zenpadding = 0 }", .{ 0, 100 } },
        .{ ".{ .zenpadding = 300 }", .{ 45, 55 } },
    }) |case| {
        const loaded = settings.parse(case[0]);
        try testing.expectEqual(0, loaded.problems.len);
        try testing.expectEqual(0, settings.apply(&ed, &loaded.settings).len);
        try testing.expect(ed.options.zen); // not in the file: as it was
        try testing.expectEqual(case[1], Screen.drawn(&ed, &font, theme, &grid));
    }
    try ed.feed("<Space>tzen<CR><Esc><Esc>");
    try testing.expect(!ed.options.zen);
    try testing.expectEqual([2]usize{ 0, 100 }, Screen.drawn(&ed, &font, theme, &grid));
}

test "SPC in visual mode, then Esc: the selection is still there" {
    var ed = try testEditor("say hello world\n");
    defer ed.deinit();
    try ed.feed("wviw<Space>");
    try testing.expect(ed.picker != null);
    // Still drawn while the menu is up.
    try testing.expect(code_motion.selectionShown(&ed));
    try ed.feed("<Esc>");
    if (ed.picker != null) try ed.feed("<Esc>");
    try testing.expect(ed.picker == null);
    try testing.expectEqual(Mode.visual, ed.mode);
    try ed.feed("gs(");
    try expectText(&ed, "say (hello) world\n");

    // A picker searching for the selection keeps it too: drawn while it is
    // open, selected again after Esc.
    try ed.feed("<Esc>0wviw");
    try ed.runCommand(commands.find("search_buffer").?);
    try testing.expect(ed.picker != null);
    try testing.expect(code_motion.selectionShown(&ed));
    try ed.feed("<Esc>");
    if (ed.picker != null) try ed.feed("<Esc>");
    try testing.expect(ed.picker == null);
    try testing.expectEqual(Mode.visual, ed.mode);
    // A picker that sets something (a theme, the permission mode) and leaves
    // the cursor where it was: picking a row gives the selection back too.
    try ed.runCommand(commands.find("pick_theme").?);
    try testing.expect(ed.picker != null);
    support.settlePicker(&ed);
    try ed.feed("<CR>");
    try testing.expect(ed.picker == null);
    try testing.expectEqual(Mode.visual, ed.mode);
    // One that jumps elsewhere lets it go.
    try ed.feed("<Esc>0viw");
    try ed.runCommand(commands.find("search_buffer").?);
    support.settlePicker(&ed);
    try ed.feed("world<CR>");
    try testing.expect(ed.picker == null);
    try testing.expectEqual(Mode.normal, ed.mode);
}

test "key hints: a surround waiting for its pair lists the pair keys" {
    const key_hints = Editor.key_hints;
    var ed = try testEditor("say (hello) world\n");
    defer ed.deinit();
    var buf: [128]key_hints.Row = undefined;
    const Check = struct {
        fn has(rows: []key_hints.Row, keys_text: []const u8, label: []const u8) bool {
            for (rows) |*r| if (std.mem.eql(u8, r.keyText(), keys_text) and std.mem.eql(u8, r.label, label)) return true;
            return false;
        }
    };

    // ys: what to wrap, `s` the whole line; not the doubled operators.
    try ed.feed("ys");
    try testing.expect(key_hints.shown(&ed));
    try testing.expect(Check.has(key_hints.rows(&ed, &buf), "s", "Whole line (yss)"));
    try testing.expect(Check.has(key_hints.rows(&ed, &buf), "w", "Next word"));
    for (key_hints.rows(&ed, &buf)) |*r| try testing.expect(!std.mem.eql(u8, r.label, "Whole line"));
    // ys{motion}: the wrapping pairs.
    try ed.feed("iw");
    try testing.expect(key_hints.shown(&ed));
    try testing.expect(Check.has(key_hints.rows(&ed, &buf), "( b", "(x)"));
    try testing.expect(Check.has(key_hints.rows(&ed, &buf), ")", "( x )"));
    try ed.feed("<Esc>");
    try testing.expect(!key_hints.shown(&ed));

    // ds: the pairs it can find.
    try ed.feed("ds");
    try testing.expect(Check.has(key_hints.rows(&ed, &buf), "b", "nearest bracket"));
    try ed.feed("<Esc>");

    // cs: the pair to find, then the one to put in its place.
    try ed.feed("fhcs");
    try testing.expect(Check.has(key_hints.rows(&ed, &buf), "t", "tag"));
    try ed.feed("(");
    try testing.expect(key_hints.shown(&ed));
    try testing.expect(Check.has(key_hints.rows(&ed, &buf), "[ r", "[x]"));
    try ed.feed("[");
    try testing.expect(!key_hints.shown(&ed));
    try expectText(&ed, "say [hello] world\n");

    // Visual gs.
    try ed.feed("viwgs");
    try testing.expect(Check.has(key_hints.rows(&ed, &buf), "( b", "(x)"));
    try ed.feed("<Esc>");
}

test "key hints: a half-typed combo lists what comes next" {
    const key_hints = Editor.key_hints;
    var ed = try testEditor("hello (world)\n");
    defer ed.deinit();
    var buf: [128]key_hints.Row = undefined;

    // Nothing half typed: no hints.
    try testing.expect(!key_hints.shown(&ed));

    // `vi`: the text objects, at once.
    try ed.feed("vi");
    try testing.expect(key_hints.shown(&ed));
    var word = false;
    var parens = false;
    for (key_hints.rows(&ed, &buf)) |*r| {
        if (std.mem.eql(u8, r.label, "inner word")) word = true;
        // Keys that do the same share a row.
        if (std.mem.eql(u8, r.keyText(), "( )")) parens = true;
    }
    try testing.expect(word and parens);
    try ed.feed("w<Esc>");
    try testing.expect(!key_hints.shown(&ed));

    // <Esc> half way (`vi<Esc>`) drops the combo and leaves visual mode.
    try ed.feed("vi<Esc>");
    try testing.expectEqual(Mode.normal, ed.mode);
    try testing.expectEqual(0, ed.pending_len);

    // `d`: an operator waiting for its motion lists motions and groups.
    try ed.feed("d");
    try testing.expect(key_hints.shown(&ed));
    var motion = false;
    var inner = false;
    for (key_hints.rows(&ed, &buf)) |*r| {
        if (std.mem.eql(u8, r.label, "Next word")) motion = true;
        if (r.group and std.mem.eql(u8, r.label, "inner")) inner = true;
    }
    try testing.expect(motion and inner);
    try ed.feed("<Esc>");
    try testing.expect(!key_hints.shown(&ed));

    // A count alone isn't a combo.
    try ed.feed("3");
    try testing.expect(!key_hints.shown(&ed));
}
