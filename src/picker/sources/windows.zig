//! `SPC w`: the windows, as a picker of rows.

const std = @import("std");
const Editor = @import("../../Editor.zig");
const Items = @import("../Items.zig");
const Item = Items.Item;
const window_ops = @import("../../editor/window_ops.zig");

const sources = @import("../sources.zig");
const Action = sources.Action;
const StartMode = sources.StartMode;
const command = sources.command;

/// `SPC w`: the windows, and new ones. The rows: the one you're in, the
/// others, the last used first, then "+ New window right / below / terminal" (a new
/// window opens once you pick what it shows).
/// Keys about where you are (split, sizes, maximise, only, its buffer,
/// terminal) act on the window you're in; Enter, `x` and `X` on the row.
/// Until you go to a row, Enter (and `X`) mean the previous window, so
/// `SPC w Enter` flips back, after `<` `>` too.
pub const WindowList = struct {
    pub const title = "Windows";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    /// Ids of the rows that make a new window.
    const new_right = 1 << 20;
    const new_below = new_right + 1;
    const new_terminal = new_right + 2;

    pub fn fill(ed: *Editor, items: *Items) !void {
        const list = ed.window_list.items;
        var order: [64]usize = undefined;
        const n = @min(list.len, order.len);
        for (0..n) |i| order[i] = i;
        // The one you're in, then the last used first.
        const Ctx = struct {
            ed: *Editor,
            fn less(c: @This(), a: usize, b: usize) bool {
                const wa = c.ed.window_list.items[a];
                const wb = c.ed.window_list.items[b];
                if ((wa == c.ed.window) != (wb == c.ed.window)) return wa == c.ed.window;
                return wa.used > wb.used;
            }
        };
        std.mem.sort(usize, order[0..n], Ctx{ .ed = ed }, Ctx.less);
        var buf: [std.fs.max_path_bytes + 32]u8 = undefined;
        for (order[0..n]) |i| {
            const w = list[i];
            const name = if (w.term != null) "terminal" else window_ops.windowBuffer(ed, w).displayName();
            const text = std.fmt.bufPrint(&buf, "{d}  {s}", .{ i + 1, name }) catch continue;
            const detail: []const u8 = if (w == ed.window) "here" else if (w.term == null and window_ops.windowBuffer(ed, w).modified) "[+]" else "";
            try items.append(.{ .text = text, .detail = detail, .id = @intCast(i) });
        }
        try items.append(.{ .text = "+ New window right...", .detail = "", .id = new_right });
        try items.append(.{ .text = "+ New window below...", .detail = "", .id = new_below });
        try items.append(.{ .text = "+ New terminal window", .detail = "", .id = new_terminal });
    }

    fn windowOf(ed: *Editor, item: ?Item) ?*Editor.Windows.Window {
        const it = item orelse return null;
        if (it.id >= ed.window_list.items.len) return null;
        return ed.window_list.items[it.id];
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        switch (item.id) {
            new_right => try newWindow(ed, .right),
            new_below => try newWindow(ed, .below),
            new_terminal => try command("terminal_window")(ed, null),
            else => if (windowOf(ed, item)) |w| window_ops.focusWindow(ed, w),
        }
    }

    /// A new window beside the current one, showing what you pick in the
    /// Files picker next (nothing if you cancel it).
    fn newWindow(ed: *Editor, target: Editor.OpenTarget) !void {
        try command("find_file")(ed, null);
        ed.deferred_target = target;
    }

    /// No preview: the windows are in view above it, numbered
    /// (`picker_view.drawWindowNumbers`), so it is only as tall as its rows.
    pub fn fitRows(ed: *const Editor) usize {
        return ed.window_list.items.len + 3;
    }

    /// `1`-`9`: to the window with that number (left to right, top to
    /// bottom; the rows and the windows show them).
    pub fn numberKey(ed: *Editor, n: usize) anyerror!void {
        if (n > ed.window_list.items.len) return ed.setMessage(.info, "no window {d}", .{n});
        window_ops.focusWindow(ed, ed.window_list.items[n - 1]);
    }

    /// `h j k l`: to the window that way from the one you're in.
    fn toward(comptime dir: Editor.Windows.Dir) *const fn (*Editor, ?Item) anyerror!void {
        return &struct {
            fn run(ed: *Editor, _: ?Item) anyerror!void {
                const w = ed.windows.neighbor(ed.window, dir) orelse return ed.setMessage(.info, "no window that way", .{});
                window_ops.focusWindow(ed, w);
            }
        }.run;
    }

    /// Your window bigger or smaller along `axis`, whichever side its
    /// divider is on.
    fn grow(comptime axis: Editor.Windows.Axis, comptime delta: f32) *const fn (*Editor, ?Item) anyerror!void {
        return &struct {
            fn run(ed: *Editor, _: ?Item) anyerror!void {
                ed.zoom = null;
                Editor.Windows.resize(ed.window, axis, delta);
            }
        }.run;
    }

    /// `<` `>`: the line beside your window moves the way the key points,
    /// whichever side of it you're on.
    fn moveLine(comptime delta: f32) *const fn (*Editor, ?Item) anyerror!void {
        return &struct {
            fn run(ed: *Editor, _: ?Item) anyerror!void {
                ed.zoom = null;
                if (!Editor.Windows.moveDivider(ed.window, .horizontal, delta))
                    ed.setMessage(.info, "no window beside this one", .{});
            }
        }.run;
    }

    /// `w` (`SPC w w`): back to the window you were in before this one.
    fn previous(ed: *Editor, _: ?Item) anyerror!void {
        window_ops.focusWindow(ed, lastUsed(ed) orelse return ed.setMessage(.info, "only one window", .{}));
    }

    /// Enter with no row gone to: the same.
    pub const acceptUnchosen = previous;

    /// The window you were in before this one.
    fn lastUsed(ed: *Editor) ?*Editor.Windows.Window {
        var best: ?*Editor.Windows.Window = null;
        for (ed.window_list.items) |w| {
            if (w == ed.window) continue;
            if (best == null or w.used > best.?.used) best = w;
        }
        return best;
    }

    /// `X`: your window's contents and the row's trade places (on your own
    /// row: the previous window's).
    fn swap(ed: *Editor, item: ?Item) anyerror!void {
        const w = windowOf(ed, item) orelse return;
        window_ops.swapWindows(ed, ed.window, if (w == ed.window) lastUsed(ed) orelse return else w);
    }

    fn zoom(ed: *Editor, _: ?Item) anyerror!void {
        window_ops.toggleZoom(ed, ed.window);
    }

    /// `x`: closes the row's window; you stay in yours (unless it's yours).
    fn closeThat(ed: *Editor, item: ?Item) anyerror!void {
        const w = windowOf(ed, item) orelse return;
        const mine = ed.window;
        window_ops.focusWindow(ed, w);
        try command("window_close")(ed, null);
        for (ed.window_list.items) |x| if (x == mine) {
            window_ops.focusWindow(ed, mine);
            break;
        };
    }

    pub const item_actions = [_]Action{
        .{ .label = "previous window", .key = 'w', .any = true, .run = previous },
        // `SPC w n`: round the windows (then `n` / `N` alone go on).
        .{ .label = "next window", .key = 'n', .any = true, .run = command("window_next") },
        .{ .label = "the one before", .key = 'N', .any = true, .run = command("window_previous") },
        .{ .label = "left", .key = 'h', .any = true, .run = toward(.left) },
        .{ .label = "down", .key = 'j', .any = true, .run = toward(.down) },
        .{ .label = "up", .key = 'k', .any = true, .run = toward(.up) },
        .{ .label = "right", .key = 'l', .any = true, .run = toward(.right) },
        // Where you are: these act on the window you're in.
        .{ .label = "split right", .key = 'v', .any = true, .run = command("split_right") },
        .{ .label = "split below", .key = 's', .any = true, .run = command("split_down") },
        .{ .label = "maximise / back", .key = 'z', .stay = true, .any = true, .run = zoom },
        .{ .label = "only this one", .key = 'o', .any = true, .run = command("window_only") },
        .{ .label = "its buffer", .key = 'b', .any = true, .run = command("switch_buffer") },
        .{ .label = "terminal here", .key = 't', .any = true, .run = command("terminal_window") },
        .{ .label = "equal sizes", .key = '=', .stay = true, .any = true, .run = command("window_balance") },
        .{ .label = "line right", .key = '>', .stay = true, .any = true, .run = moveLine(0.05) },
        .{ .label = "line left", .key = '<', .stay = true, .any = true, .run = moveLine(-0.05) },
        .{ .label = "taller", .key = '+', .stay = true, .any = true, .run = grow(.vertical, 0.05) },
        .{ .label = "shorter", .key = '-', .stay = true, .any = true, .run = grow(.vertical, -0.05) },
        // A window as a thing: these act on the selected row.
        .{ .label = "close", .key = 'x', .ctrl = 'x', .stay = true, .run = closeThat },
        .{ .label = "swap with it", .key = 'X', .stay = true, .run = swap },
    };
};
