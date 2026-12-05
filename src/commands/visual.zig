//! Visual mode: characters, lines and blocks.

const std = @import("std");
const code_motion = @import("../editor/code_motion.zig");
const block_visual = @import("../editor/block_visual.zig");

const cmds = @import("../commands.zig");
const Command = cmds.Command;
const Context = cmds.Context;
const Handler = cmds.Handler;

pub const commands = [_]Command{
    .{ .name = "visual_mode", .doc = "Visual mode", .run = visualMode(false), .ghost = true },
    .{ .name = "visual_swap_sides", .doc = "Other corner on the same line (block: the other side)", .run = visualSwapSides },
    .{ .name = "visual_replace_char", .doc = "Replace every character of the selection", .run = visualReplaceChar, .takes_char = true },
    .{ .name = "visual_block_mode", .doc = "Visual block mode (columns)", .run = visualBlockMode },
    .{ .name = "visual_line_mode", .doc = "Visual line mode", .run = visualMode(true), .ghost = true },
    .{ .name = "visual_swap_ends", .doc = "Other end of selection", .run = visualSwap },
    .{ .name = "exit_visual", .doc = "Leave visual mode", .run = exitVisual, .hidden = true, .ghost = true },
};

fn visualMode(comptime line: bool) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            if (ed.ghost) |*g| {
                // Selections on ghost lines are always whole lines.
                if (ed.mode == .visual) return code_motion.exitVisual(ed);
                ed.mode = .visual;
                ed.visual.line = true;
                g.anchor = g.k;
                return;
            }
            if (ed.mode != .visual) return ed.enterVisual(line);
            // From a block: `v` / `V` make it charwise / linewise.
            if (ed.visual.block) {
                ed.visual.block = false;
                ed.visual.line = line;
                return;
            }
            // `v` again in charwise visual: line mode, over every line the
            // selection touches.
            if (!line and !ed.visual.line) {
                ed.visual.line = true;
                return;
            }
            // Same key leaves visual mode; the other switches kind.
            if (ed.visual.line == line) code_motion.exitVisual(ed) else ed.visual.line = line;
        }
    }.run;
}

/// `h` / `l`, but in a block they go on into blank space past a line's end.
pub fn blockSideways(comptime right_: bool, comptime inner: Handler) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            if (block_visual.horizontal(c.ed, right_, c.count)) return;
            try inner(c);
        }
    }.run;
}

/// `<C-v>`: a rectangle of columns; again leaves visual mode.
fn visualBlockMode(c: Context) !void {
    const ed = c.ed;
    if (ed.ghost != null) return;
    if (ed.mode != .visual) {
        ed.enterVisual(false);
        ed.visual.block = true;
        ed.view.want_col = null;
        return;
    }
    if (ed.visual.block) return code_motion.exitVisual(ed);
    ed.visual.line = false;
    ed.visual.block = true;
    ed.view.want_col = null;
}

/// `O` in a block: the other corner on the same line.
fn visualSwapSides(c: Context) !void {
    if (block_visual.active(c.ed)) return block_visual.swapSides(c.ed);
    try visualSwap(c);
}

/// `r{char}` on a selection.
fn visualReplaceChar(c: Context) !void {
    if (c.ed.mode == .visual and c.ed.ghost == null) try block_visual.replaceSelection(c.ed, c.char);
}

fn visualSwap(c: Context) !void {
    if (block_visual.active(c.ed)) return block_visual.swapEnds(c.ed);
    const v = &c.ed.view;
    std.mem.swap(usize, &v.anchor, &v.cursor);
    v.want_col = null;
}

fn exitVisual(c: Context) !void {
    code_motion.exitVisual(c.ed);
}
