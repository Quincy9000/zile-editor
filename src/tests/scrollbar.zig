//! Editor tests: the scroll bars.

const std = @import("std");
const testing = std.testing;
const Grid = @import("../tui/Grid.zig");
const Font = @import("../ui/Font.zig");
const Theme = @import("../ui/Theme.zig");
const borders = @import("../editor/borders.zig");
const gfx = @import("../ui/gfx.zig");
const render = @import("../ui/render.zig");
const scrollbar = @import("../editor/scrollbar.zig");
const support = @import("support.zig");

fn repeated(comptime s: []const u8, comptime n: usize) []const u8 {
    comptime {
        @setEvalBranchQuota(10_000);
        var out: []const u8 = "";
        for (0..n) |_| out = out ++ s;
        return out;
    }
}

test "scroll bar: drawn in the last column, dragged from end to end; the border beside it still drags" {
    const gpa = testing.allocator;
    var ed = try support.testEditor(comptime repeated("x\n", 299) ++ "x");
    defer ed.deinit();
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 100, 41);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const theme = Theme.get(ed.theme.index);
    try ed.feed("<cmd:split_right>");
    const l = render.prepare(&ed, &font, 100 * Grid.cell_w, 41 * Grid.cell_h);
    render.draw(&ed, &font, theme, l);
    const right = ed.window;
    const left = ed.windows.next(right);
    const color = render.mix(theme.bg, theme.fg, 0.25);
    // Both have one: at the top, in their last column only.
    for ([_]usize{ 49, 99 }) |col| {
        try testing.expect(std.meta.eql(grid.cells[grid.cols + col].bg, color));
        try testing.expect(!std.meta.eql(grid.cells[grid.cols + col - 1].bg, color));
        try testing.expect(!std.meta.eql(grid.cells[39 * grid.cols + col].bg, color));
    }
    // The left window's thumb, held and taken to the bottom: its end.
    const x = 49.5 * Grid.cell_w;
    try testing.expect(scrollbar.press(&ed, x, 1.5 * Grid.cell_h));
    try testing.expectEqual(left, ed.window);
    try testing.expectEqual(0, ed.view.top); // held, not moved
    try testing.expect(scrollbar.drag(&ed, 1000 * Grid.cell_h));
    try testing.expectEqual(300 - ed.view.rows, ed.view.top);
    try testing.expect(ed.cursorLine() >= ed.view.top);
    try testing.expect(scrollbar.drag(&ed, 0));
    try testing.expectEqual(0, ed.view.top);
    try testing.expect(scrollbar.release(&ed));
    try testing.expect(!scrollbar.drag(&ed, 500));
    // Pressed halfway down the column: about the middle of the file.
    try testing.expect(scrollbar.press(&ed, x, 20.5 * Grid.cell_h));
    try testing.expect(ed.view.top > 110 and ed.view.top < 150);
    _ = scrollbar.release(&ed);
    // The border's own cell, on its right, is still the border's.
    const slop: @import("../core/Windows.zig").Slop = .{ .x = Grid.cell_w * 0.6, .above = 0, .below = Grid.cell_h * 0.6 };
    try testing.expectEqual(null, borders.borderUnder(&ed, x, 20.5 * Grid.cell_h, slop));
    try testing.expect(borders.borderUnder(&ed, 50.5 * Grid.cell_w, 20.5 * Grid.cell_h, slop) != null);
}

test "scroll bar: none when the whole file is in view, or in zen mode; folds and wrapped lines reach the end" {
    var font = Font.cells();
    var short = try support.testEditor("one\ntwo");
    defer short.deinit();
    _ = render.prepare(&short, &font, 60 * Grid.cell_w, 21 * Grid.cell_h);
    try testing.expectEqual(null, scrollbar.barOf(&short, short.window));

    var ed = try support.testEditor(comptime repeated(repeated("word ", 30) ++ "\n", 60) ++ "end");
    defer ed.deinit();
    ed.options.wrap = true;
    _ = render.prepare(&ed, &font, 60 * Grid.cell_w, 21 * Grid.cell_h);
    const b = scrollbar.barOf(&ed, ed.window).?;
    try testing.expect(scrollbar.press(&ed, b.x + 5, b.y + b.h - 1));
    try testing.expect(scrollbar.drag(&ed, 10000));
    const row_model = @import("../editor/row_model.zig");
    try testing.expectEqual(ed.view.rows - 1, row_model.screenRow(&ed, 60).?);
    ed.options.zen = true;
    try testing.expectEqual(null, scrollbar.barOf(&ed, ed.window));
}
