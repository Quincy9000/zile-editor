//! `SPC w`: the windows, as a picker of rows.

const std = @import("std");
const Editor = @import("../../Editor.zig");
const Items = @import("../Items.zig");
const Item = Items.Item;
const window_ops = @import("../../editor/window_ops.zig");

const sources = @import("../sources.zig");
const Action = sources.Action;
const Preview = sources.Preview;
const StartMode = sources.StartMode;
const command = sources.command;

/// `SPC w`: the windows, and new ones. The rows: the other windows, the
/// last used first (so `SPC w Enter` goes back to the previous one), the
/// one you're in last, then "+ New window right / below / terminal" (a new
/// window opens once you pick what it shows). The preview draws the layout.
/// Keys about where you are (split, sizes, maximise, only, its buffer,
/// terminal) act on the window you're in; Enter, `x` and `X` on the row.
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
        // Last used first; the one you're in at the end (so Enter flips).
        const Ctx = struct {
            ed: *Editor,
            fn less(c: @This(), a: usize, b: usize) bool {
                const wa = c.ed.window_list.items[a];
                const wb = c.ed.window_list.items[b];
                if ((wa == c.ed.window) != (wb == c.ed.window)) return wb == c.ed.window;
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

    /// The layout, drawn: every window as a box (the selected one in double
    /// lines), then the selected window's text at its cursor.
    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        const sel = windowOf(ed, item.*);
        try drawLayout(ed, sel, out);
        const w = sel orelse return;
        if (w.term != null) return out.text.appendSlice(ed.gpa, "\n(a terminal)\n");
        const b = window_ops.windowBuffer(ed, w);
        const t = &b.text;
        const at = t.lineOf(@min(window_ops.windowView(ed, w).cursor, t.len()));
        try out.text.appendSlice(ed.gpa, "\n");
        for (at -| 3..@min(at + 12, t.lineCount())) |l| try out.text.print(ed.gpa, "{s}\n", .{t.lineSlice(l)});
    }

    fn drawLayout(ed: *Editor, sel: ?*Editor.Windows.Window, out: *Preview) !void {
        const W = 48;
        const H = 14;
        var grid: [H][W]u21 = undefined;
        for (&grid) |*row| @memset(row, ' ');
        const list = ed.window_list.items;
        if (list.len == 0) return;
        var x0: f32 = std.math.inf(f32);
        var y0: f32 = std.math.inf(f32);
        var x1: f32 = 0;
        var y1: f32 = 0;
        for (list) |w| {
            x0 = @min(x0, w.rect.x);
            y0 = @min(y0, w.rect.y);
            x1 = @max(x1, w.rect.x + w.rect.w);
            y1 = @max(y1, w.rect.y + w.rect.h);
        }
        const sw = @max(x1 - x0, 1);
        const sh = @max(y1 - y0, 1);
        // The selected one last, so its double lines win shared borders.
        var order: [65]*Editor.Windows.Window = undefined;
        var n: usize = 0;
        for (list) |w| if (w != sel and n < 64) {
            order[n] = w;
            n += 1;
        };
        if (sel) |s| {
            order[n] = s;
            n += 1;
        }
        for (order[0..n]) |w| {
            const cx0: usize = @intFromFloat(@round((w.rect.x - x0) / sw * (W - 1)));
            const cx1: usize = @intFromFloat(@round((w.rect.x + w.rect.w - x0) / sw * (W - 1)));
            const cy0: usize = @intFromFloat(@round((w.rect.y - y0) / sh * (H - 1)));
            const cy1: usize = @intFromFloat(@round((w.rect.y + w.rect.h - y0) / sh * (H - 1)));
            const double = w == sel;
            const hz: u21 = if (double) '═' else '─';
            const vt: u21 = if (double) '║' else '│';
            for (cx0..cx1 + 1) |x| {
                grid[cy0][x] = hz;
                grid[cy1][x] = hz;
            }
            for (cy0..cy1 + 1) |y| {
                grid[y][cx0] = vt;
                grid[y][cx1] = vt;
            }
            grid[cy0][cx0] = if (double) '╔' else '┌';
            grid[cy0][cx1] = if (double) '╗' else '┐';
            grid[cy1][cx0] = if (double) '╚' else '└';
            grid[cy1][cx1] = if (double) '╝' else '┘';
            // Its number and name inside, the focused one marked.
            const i = std.mem.indexOfScalar(*Editor.Windows.Window, list, w) orelse 0;
            const name = if (w.term != null) "terminal" else std.fs.path.basename(window_ops.windowBuffer(ed, w).displayName());
            var label_buf: [80]u8 = undefined;
            const label = std.fmt.bufPrint(&label_buf, "{d} {s}{s}", .{ i + 1, name, if (w == ed.window) " *" else "" }) catch continue;
            if (cy1 > cy0 + 1 and cx1 > cx0 + 2) {
                var it = std.unicode.Utf8View.initUnchecked(label).iterator();
                var x = cx0 + 1;
                while (it.nextCodepoint()) |cp| : (x += 1) {
                    if (x >= cx1) break;
                    grid[cy0 + 1][x] = cp;
                }
            }
        }
        for (grid) |row| {
            var end: usize = W;
            while (end > 0 and row[end - 1] == ' ') end -= 1;
            for (row[0..end]) |cp| {
                var b: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &b) catch 1;
                try out.text.appendSlice(ed.gpa, b[0..len]);
            }
            try out.text.append(ed.gpa, '\n');
        }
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

    /// `w` (`SPC w w`): back to the window you were in before this one.
    fn previous(ed: *Editor, _: ?Item) anyerror!void {
        var best: ?*Editor.Windows.Window = null;
        for (ed.window_list.items) |w| {
            if (w == ed.window) continue;
            if (best == null or w.used > best.?.used) best = w;
        }
        window_ops.focusWindow(ed, best orelse return ed.setMessage(.info, "only one window", .{}));
    }

    /// `X`: your window's contents and the row's trade places.
    fn swap(ed: *Editor, item: ?Item) anyerror!void {
        const w = windowOf(ed, item) orelse return;
        window_ops.swapWindows(ed, ed.window, if (w == ed.window) ed.windows.next(w) else w);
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
        .{ .label = "wider", .key = '>', .stay = true, .any = true, .run = grow(.horizontal, 0.05) },
        .{ .label = "narrower", .key = '<', .stay = true, .any = true, .run = grow(.horizontal, -0.05) },
        .{ .label = "taller", .key = '+', .stay = true, .any = true, .run = grow(.vertical, 0.05) },
        .{ .label = "shorter", .key = '-', .stay = true, .any = true, .run = grow(.vertical, -0.05) },
        // A window as a thing: these act on the selected row.
        .{ .label = "close", .key = 'x', .ctrl = 'x', .stay = true, .run = closeThat },
        .{ .label = "swap with it", .key = 'X', .stay = true, .run = swap },
    };
};
