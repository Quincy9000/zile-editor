//! Places to go back to: bookmarks, the jumplist and the quickfix list.

const Editor = @import("../Editor.zig");
const motions = @import("../core/motions.zig");
const jumplist = @import("../editor/jumplist.zig");
const quickfix_list = @import("../editor/quickfix_list.zig");
const row_model = @import("../editor/row_model.zig");

const cmds = @import("../commands.zig");
const Command = cmds.Command;
const Context = cmds.Context;
const Handler = cmds.Handler;

const fail = @import("motions.zig").fail;
const finishMotion = @import("motions.zig").finishMotion;

const openPicker = @import("pickers.zig").openPicker;

pub const commands = [_]Command{
    // `n` / `N`: on through the last thing stepped through.
    .{ .name = "step_next", .doc = "Next: of the search, or what was stepped through since (errors, windows, a list's rows...)", .run = stepCmd(false), .ghost = true },
    .{ .name = "step_previous", .doc = "Previous: of the search, or what was stepped through since", .run = stepCmd(true), .ghost = true },
    .{ .name = "picked_row_next", .doc = "Next row of the list last picked from", .run = rowCmd(false), .once = true, .jump = true },
    .{ .name = "picked_row_previous", .doc = "Previous row of the list last picked from", .run = rowCmd(true), .once = true, .jump = true },
    .{ .name = "jump_toggle", .doc = "The last place you were, and again: back here", .run = jumpToggle, .once = true },

    // The quickfix list
    .{ .name = "quickfix_next", .doc = "Next quickfix entry", .run = qfCmd(.next), .once = true, .jump = true },
    .{ .name = "quickfix_previous", .doc = "Previous quickfix entry", .run = qfCmd(.previous), .once = true, .jump = true },
    .{ .name = "quickfix_list", .doc = "Quickfix list: errors, a run's or the project's", .run = qfCmd(.list), .once = true },
    .{ .name = "quickfix_clear", .doc = "Back to the project's errors", .run = qfCmd(.clear), .once = true },
    .{ .name = "goto_file", .doc = "Open the file (or link) named here", .run = gotoFile, .once = true },
    .{ .name = "jump_older", .doc = "Back (jumplist)", .run = jumpCmd(.older), .once = true },
    .{ .name = "jump_newer", .doc = "Forward (jumplist)", .run = jumpCmd(.newer), .once = true },
    .{ .name = "jump_list", .doc = "Jumplist", .run = openPicker(.jumps), .once = true },
    .{ .name = "set_mark", .doc = "Bookmark this line under a key (again: remove it)", .run = setMark, .takes_char = true, .once = true, .char_prompt = "Bookmark: press a key to name it (Space: no name, Esc: cancel)" },
    .{ .name = "goto_mark_line", .doc = "To a bookmark's line", .run = gotoMark(false), .takes_char = true, .jump = true },
    .{ .name = "goto_mark", .doc = "To a bookmark", .run = gotoMark(true), .takes_char = true, .jump = true },
    .{ .name = "pick_mark", .doc = "Bookmarks", .run = openPicker(.marks), .once = true },
};

fn stepCmd(comptime reverse: bool) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            try Editor.stepping.run(c, reverse);
        }
    }.run;
}

fn rowCmd(comptime reverse: bool) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            try Editor.stepping.row(c.ed, c.count, reverse);
        }
    }.run;
}

fn setMark(c: Context) !void {
    jumplist.setMark(c.ed, c.char);
}

/// `'x` (the mark's line) and `` `x `` (the exact place): motions inside
/// this buffer, a jump when the mark is in another file.
fn gotoMark(comptime exact: bool) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            const m = jumplist.findMark(ed, c.char) orelse {
                fail(ed);
                return ed.setMessage(.info, "no bookmark {u}", .{c.char});
            };
            // A jump (not an operator's or a selection's motion) is a visit.
            const index = @divExact(@intFromPtr(m) - @intFromPtr(ed.marks.items.ptr), @sizeOf(Editor.Mark));
            defer if (c.ed.mode == .normal) jumplist.markVisited(ed, index);
            if (m.buffer != ed.buffer) {
                if (ed.mode != .normal) return fail(ed);
                try jumplist.goMark(ed, m.*, exact);
                return;
            }
            const t = ed.text();
            const pos = @min(m.pos, t.len());
            const from = ed.view.cursor;
            row_model.revealLine(ed, t.lineOf(pos));
            if (exact) return finishMotion(ed, from, pos, .exclusive, .reset);
            try finishMotion(ed, from, motions.firstNonBlank(t, t.lineOf(pos)), .linewise, .reset);
        }
    }.run;
}

fn jumpToggle(c: Context) !void {
    try jumplist.jumpToggle(c.ed);
}

pub fn qfCmd(comptime action: enum { next, previous, list, from_picker, clear }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            switch (action) {
                .next => try quickfix_list.stepQuickfix(c.ed, true, c.count),
                .previous => try quickfix_list.stepQuickfix(c.ed, false, c.count),
                .list => try quickfix_list.showQuickfix(c.ed),
                .from_picker => try quickfix_list.pickerToQuickfix(c.ed),
                .clear => quickfix_list.resetQuickfix(c.ed),
            }
        }
    }.run;
}

fn jumpCmd(comptime dir: enum { older, newer }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            // Where it lands is centered, as for the jump that left it.
            c.ed.center_from = .{ .buffer = c.ed.buffer, .line = c.ed.cursorLine() };
            switch (dir) {
                .older => try jumplist.jumpOlder(c.ed, c.count),
                .newer => try jumplist.jumpNewer(c.ed, c.count),
            }
        }
    }.run;
}

fn gotoFile(c: Context) !void {
    try Editor.goto_file.open(c.ed);
}
