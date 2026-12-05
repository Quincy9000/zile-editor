//! Several cursors (gz...).

const multicursor = @import("../editor/multicursor.zig");

const cmds = @import("../commands.zig");
const Command = cmds.Command;
const Context = cmds.Context;
const Handler = cmds.Handler;
const all = cmds.all;

const undo = @import("editing.zig").undo;

const down = @import("motions.zig").down;
const up = @import("motions.zig").up;
const verticalRow = @import("motions.zig").verticalRow;

pub const commands = [_]Command{
    .{ .name = "cursors_in_selection", .doc = "Cursors on regex matches in the selection", .run = selectIn },
    .{ .name = "cursor_next_match", .doc = "Cursor + next match", .run = cursorCmd(.next), .once = true },
    .{ .name = "cursor_previous_match", .doc = "Cursor + previous match", .run = cursorCmd(.previous), .once = true },
    .{ .name = "cursor_skip_match", .doc = "Skip to next match", .run = cursorCmd(.skip), .once = true },
    .{ .name = "cursor_all_matches", .doc = "Cursors on all matches", .run = cursorCmd(.all), .once = true },
    .{ .name = "cursor_down", .doc = "Cursor + move down", .run = cursorCmd(.down), .once = true },
    .{ .name = "cursor_up", .doc = "Cursor + move up", .run = cursorCmd(.up), .once = true },
    .{ .name = "cursor_place", .doc = "Place a cursor here (they stay put while you move; an edit uses them)", .run = cursorCmd(.place), .once = true },
    .{ .name = "cursor_undo", .doc = "Remove last cursor", .run = cursorCmd(.undo), .once = true },
    .{ .name = "cursor_clear", .doc = "Remove all cursors", .run = cursorCmd(.clear), .once = true },
    .{ .name = "cursors_line_starts", .doc = "Cursors at line starts", .run = cursorCmd(.line_starts), .once = true },
    .{ .name = "cursors_line_ends", .doc = "Cursors at line ends", .run = cursorCmd(.line_ends), .once = true },
    .{ .name = "insert_line_starts", .doc = "Insert at each line's start", .run = cursorCmd(.insert_starts), .once = true },
    .{ .name = "append_line_ends", .doc = "Append at each line's end", .run = cursorCmd(.insert_ends), .once = true },
    .{ .name = "cursors_from_matches", .doc = "Cursors on every match", .run = cursorCmd(.from_prompt), .once = true, .hidden = true },
};

fn selectIn(c: Context) !void {
    multicursor.startSelectIn(c.ed);
}

fn cursorCmd(comptime action: enum { next, previous, skip, all, down, up, place, undo, clear, line_starts, line_ends, insert_starts, insert_ends, from_prompt }) Handler {
    return &struct {
        const move = verticalRow(if (action == .up) -1 else 1);
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            switch (action) {
                .next => try multicursor.cursorAtMatch(ed, .next),
                .previous => try multicursor.cursorAtMatch(ed, .previous),
                .skip => try multicursor.cursorAtMatch(ed, .skip),
                .all => try multicursor.cursorAtMatch(ed, .all),
                .down, .up => {
                    for (0..c.count) |_| {
                        try multicursor.addCursorHere(ed);
                        try move(.{ .ed = ed, .count = 1, .has_count = false });
                    }
                    ed.setMessage(.info, "{d} cursors", .{ed.cursors.items.len + 1});
                },
                .place => try multicursor.placeCursor(ed),
                .undo => multicursor.removeLastCursor(ed),
                .clear => multicursor.clearCursors(ed),
                .line_starts => try multicursor.cursorsOnLines(ed, false, false),
                .line_ends => try multicursor.cursorsOnLines(ed, true, false),
                .insert_starts => try multicursor.cursorsOnLines(ed, false, true),
                .insert_ends => try multicursor.cursorsOnLines(ed, true, true),
                .from_prompt => try multicursor.cursorsFromPrompt(ed),
            }
        }
    }.run;
}
