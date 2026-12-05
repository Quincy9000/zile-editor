//! Scrolling, folds, and placing the cursor line in the window (zz zt zb).

const std = @import("std");
const Editor = @import("../Editor.zig");
const motions = @import("../core/motions.zig");
const syntax_objects = @import("../syntax/objects.zig");
const row_model = @import("../editor/row_model.zig");
const folding = @import("../editor/folding.zig");

const cmds = @import("../commands.zig");
const Command = cmds.Command;
const Context = cmds.Context;
const Handler = cmds.Handler;

const operator = @import("ops.zig").operator;

const toggle = @import("settings.zig").toggle;

pub const commands = [_]Command{
    .{ .name = "half_page_down", .doc = "Half page down", .run = scroll(.half_page, 1), .ghost = true },
    .{ .name = "half_page_up", .doc = "Half page up", .run = scroll(.half_page, -1), .ghost = true },
    .{ .name = "page_down", .doc = "Page down", .run = scroll(.page, 1), .ghost = true },
    .{ .name = "page_up", .doc = "Page up", .run = scroll(.page, -1), .ghost = true },
    .{ .name = "scroll_down", .doc = "Scroll down", .run = scroll(.line, 1), .ghost = true },
    .{ .name = "scroll_up", .doc = "Scroll up", .run = scroll(.line, -1), .ghost = true },
    .{ .name = "fold_close", .doc = "Close fold", .run = foldCmd(.close) },
    .{ .name = "fold_open", .doc = "Open fold", .run = foldCmd(.open) },
    .{ .name = "fold_open_recursive", .doc = "Open all folds here", .run = foldCmd(.open_all_here) },
    .{ .name = "fold_toggle", .doc = "Toggle fold", .run = foldCmd(.toggle) },
    .{ .name = "fold_open_all", .doc = "Open all folds", .run = foldCmd(.open_everything) },
    .{ .name = "fold_close_all", .doc = "Close all folds", .run = foldCmd(.close_everything) },
    .{ .name = "fold_create", .doc = "Create fold", .run = operator(.fold) },
    .{ .name = "view_center", .doc = "Center line", .run = placeLine(.center, false), .ghost = true },
    .{ .name = "view_top", .doc = "Line to top", .run = placeLine(.top, false), .ghost = true },
    .{ .name = "view_bottom", .doc = "Line to bottom", .run = placeLine(.bottom, false), .ghost = true },
    .{ .name = "view_center_first_non_blank", .doc = "Center line, to first non-blank", .run = placeLine(.center, true) },
    .{ .name = "view_top_first_non_blank", .doc = "Line to top, to first non-blank", .run = placeLine(.top, true) },
    .{ .name = "view_bottom_first_non_blank", .doc = "Line to bottom, to first non-blank", .run = placeLine(.bottom, true) },
};

const ScrollAmount = enum { line, half_page, page };

fn scroll(comptime amount: ScrollAmount, comptime dir: isize) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            const count: isize = @intCast(c.count);
            const rows: isize = @intCast(ed.view.rows);
            switch (amount) {
                .line => ed.scrollLines(dir * count),
                // vim: <C-d>/<C-u> move the view and the cursor by the same amount.
                .half_page => {
                    const n = dir * @max(@divTrunc(rows, 2), 1);
                    ed.scrollLines(n);
                    ed.moveLines(n);
                },
                .page => {
                    const n = dir * count * @max(rows - 2, 1);
                    ed.scrollLines(n);
                    ed.moveLines(n);
                },
            }
        }
    }.run;
}

const FoldAction = enum { close, open, open_all_here, toggle, open_everything, close_everything };

/// zc / zo / zO / za / zR / zM (zd deletes a fold = zo). Syntax folds come
/// from the tree; manual ones from `zf`.
fn foldCmd(comptime action: FoldAction) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            const t = ed.text();
            const folds = &ed.buffer.folds;
            const line = ed.cursorLine();
            switch (action) {
                .open => if (!folds.open(t, line, false)) ed.setMessage(.info, "no closed fold here", .{}),
                .open_all_here => _ = folds.open(t, line, true),
                .open_everything => folds.clear(),
                .close => try closeFold(ed, line),
                .toggle => if (folding.foldAt(ed, line) != null) {
                    _ = folds.open(t, line, false);
                } else try closeFold(ed, line),
                .close_everything => {
                    const s = &(ed.buffer.syntax orelse return);
                    var ranges: std.ArrayList(syntax_objects.FoldLines) = .empty;
                    defer ranges.deinit(ed.gpa);
                    try syntax_objects.allFolds(ed.gpa, s, t, &ranges);
                    for (ranges.items) |f| try folds.add(ed.gpa, t, f.first, f.last);
                },
            }
            if (folding.foldAt(ed, ed.cursorLine())) |f| ed.setCursor(motions.firstNonBlank(t, f.first));
        }
    }.run;
}

/// Closes the innermost syntax fold around `line` that isn't closed yet, so
/// repeating `zc` closes the next level out.
fn closeFold(ed: *Editor, line: usize) !void {
    const t = ed.text();
    const s = &(ed.buffer.syntax orelse return ed.setMessage(.info, "no fold here (zf{{motion}} makes one)", .{}));
    var buf: [32]syntax_objects.FoldLines = undefined;
    for (syntax_objects.foldsAround(s, t, line, &buf)) |f| {
        if (ed.buffer.folds.isClosed(t, f.first, f.last)) continue;
        return ed.buffer.folds.add(ed.gpa, t, f.first, f.last);
    }
    ed.setMessage(.info, "no fold here (zf{{motion}} makes one)", .{});
}

/// zz / zt / zb (and z. / z<CR> / z-, which also go to the first non-blank):
/// scrolls so the cursor line (or line [count]) sits at the center, top or
/// bottom of the view, keeping `scrolloff`.
fn placeLine(comptime where: enum { center, top, bottom }, comptime first_non_blank: bool) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            const t = ed.text();
            if (c.has_count) {
                ed.ghost = null;
                ed.gotoLine(@min(c.count - 1, t.lineCount() - 1));
            }
            if (first_non_blank and ed.ghost == null) ed.setCursor(motions.firstNonBlank(t, ed.cursorLine()));
            const rows = ed.view.rows;
            const so = ed.effectiveScrolloff();
            const up_rows: usize = switch (where) {
                .center => rows / 2,
                .top => so,
                .bottom => rows -| (so + 1),
            };
            row_model.setTop(ed, row_model.stepRows(ed, row_model.cursorRow(ed), -@as(isize, @intCast(up_rows))));
        }
    }.run;
}
