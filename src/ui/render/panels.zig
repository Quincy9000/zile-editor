//! Windows that aren't a file's text: side panels, floats, popups and terminals.

const std = @import("std");
const rl = @import("raylib");
const Editor = @import("../../Editor.zig");
const Font = @import("../Font.zig");
const Theme = @import("../Theme.zig");
const gfx = @import("../gfx.zig");
const hits = @import("../hits.zig");
const formatting = @import("../../editor/formatting.zig");
const window_ops = @import("../../editor/window_ops.zig");
const quickfix_list = @import("../../editor/quickfix_list.zig");
const claude_panel = @import("../../editor/claude_panel.zig");
const run_popup = @import("../../editor/run_popup.zig");

const render = @import("../render.zig");
const Layout = render.Layout;
const cells = render.cells;
const draw = render.draw;
const prepare = render.prepare;
const rect = render.rect;

const drawText = @import("text.zig").drawText;

/// The command editor: a box growing with its text (3 to 16 lines), at the
/// upper third of the screen.
pub fn cmdFloatRect(ed: *Editor, font: *const Font, screen: Layout) Editor.Windows.Rect {
    const lines = window_ops.windowBuffer(ed, ed.cmd.window.?).text.lineCount();
    const rows: f32 = @floatFromInt(std.math.clamp(lines + 1, 3, 16));
    // Telling Claude: docked along the bottom like a picker, the code in
    // view above it.
    if (ed.cmd.purpose == .claude or ed.cmd.purpose == .claude_inline) {
        const dock_h = @min((rows + 1) * font.cell_h, @max(screen.status_y - font.cell_h, font.cell_h * 2));
        return .{ .x = 0, .y = screen.status_y - dock_h, .w = screen.width, .h = dock_h };
    }
    const w = @max(@min(@floor(screen.width * 0.7 / font.cell_w), 120), 30) * font.cell_w;
    const h = (rows + 1) * font.cell_h; // + the title row
    return .{
        .x = onCells(@floor((screen.width - w) / 2), font.cell_w),
        .y = onCells(@floor(@max(screen.status_y / 3 - h / 2, font.cell_h)), font.cell_h),
        .w = w,
        .h = h,
    };
}

/// In a terminal, `v` down to a whole cell: a centered box on the grid,
/// its frame in the cells around it (half a cell off, a pixel border would
/// fill a whole row or column).
fn onCells(v: f32, cell: f32) f32 {
    return if (gfx.grid != null) @floor(v / cell) * cell else v;
}

/// Where the bottom panels end: above the box to tell Claude something
/// while that is open, else above the status line.
pub fn panelBottom(ed: *const Editor, screen: Layout) f32 {
    return if (ed.cmd.window != null and ed.cmd.purpose == .claude) ed.cmd.window.?.rect.y else screen.status_y;
}

/// A panel's text side as a window (`side_float`): all of its rectangle.
pub fn sideLayout(ed: *Editor, font: *const Font, f: *Editor.Windows.Window) Layout {
    const lines = window_ops.windowBuffer(ed, f).text.lineCount();
    const gutter_cols = @max(std.math.log10_int(lines) + 1, 2) + 2;
    const text_x = @as(f32, @floatFromInt(gutter_cols)) * font.cell_w;
    return .{
        .gutter_cols = gutter_cols,
        .text_x = text_x,
        .rows = @max(@as(usize, @intFromFloat(f.rect.h / font.cell_h)), 1),
        .cols = @max(@as(usize, @intFromFloat(@max(f.rect.w - text_x, 0) / font.cell_w)), 1),
        .status_y = f.rect.h,
        .width = f.rect.w,
        .x0 = f.rect.x,
        .y0 = f.rect.y,
    };
}

pub fn drawSideWindow(ed: *Editor, font: *const Font, theme: *const Theme, f: *Editor.Windows.Window) void {
    const r = f.rect;
    rect(r.x, r.y, r.w, r.h, theme.bg);
    hits.hit(r.x, r.y, r.w, r.h, .{ .text = f });
    const fl = sideLayout(ed, font, f);
    gfx.beginClip(r.x, r.y, r.w, r.h);
    defer gfx.endClip();
    const peek: ?Editor.Peek = if (f == ed.window) null else ed.peekWindow(f);
    defer if (peek) |p| ed.unpeekWindow(p);
    gfx.pushOffset(fl.x0, fl.y0);
    defer gfx.popOffset();
    drawText(ed, font, theme, fl, f == ed.window);
}

pub fn floatLayout(ed: *Editor, font: *const Font, f: *Editor.Windows.Window) Layout {
    const lines = window_ops.windowBuffer(ed, f).text.lineCount();
    const gutter_cols = @max(std.math.log10_int(lines) + 1, 2) + 2;
    const text_x = @as(f32, @floatFromInt(gutter_cols)) * font.cell_w;
    const text_h = f.rect.h - font.cell_h;
    return .{
        .gutter_cols = gutter_cols,
        .text_x = text_x,
        .rows = @max(@as(usize, @intFromFloat(text_h / font.cell_h)), 1),
        .cols = @max(@as(usize, @intFromFloat(@max(f.rect.w - text_x, 0) / font.cell_w)), 1),
        .status_y = text_h,
        .width = f.rect.w,
        .x0 = f.rect.x,
        .y0 = f.rect.y + font.cell_h,
    };
}

/// The command editor: title, then the buffer drawn like any window.
pub fn drawCmdFloat(ed: *Editor, font: *const Font, theme: *const Theme, f: *Editor.Windows.Window, screen: Layout) void {
    const r = f.rect;
    const rewrite = ed.cmd.purpose == .claude_inline;
    const claude = ed.cmd.purpose == .claude or rewrite;
    // (The docked box leaves the code as it is.)
    if (!claude) rect(0, 0, screen.width, screen.status_y, theme.backdrop);
    // (Docked, full width: just the line along its top, in a window.)
    if (claude) rect(r.x - 1, r.y - 1, r.w + 2, r.h + 2, theme.popup_border) else gfx.frame(r.x, r.y, r.w, r.h, theme.popup_border, theme.bg);
    rect(r.x, r.y, r.w, r.h, theme.bg);
    rect(r.x, r.y, r.w, font.cell_h, theme.status_bg);
    hits.hit(r.x, r.y, r.w, r.h, .{ .text = f });
    const debug = ed.cmd.purpose == .debug;
    var title_buf: [160]u8 = undefined;
    const title: []const u8 = if (rewrite) Editor.claude_inline.title(ed, &title_buf) else if (claude) claude_panel.tellTitle(ed, &title_buf) else if (debug) "Debug command (this session)" else if (ed.cmd.prompt) |sp| Editor.prompts.promptTitle(ed, sp.kind, &title_buf) else "Run command";
    _ = font.drawText(title, r.x + font.cell_w, r.y, theme.mode_picker);
    const hint = if (claude)
        (if (ed.mode == .normal) "Enter sends   Esc closes" else "Enter sends   S-Enter new line   Esc normal")
    else if (ed.mode == .normal)
        (if (debug) "Enter debugs   Esc cancels" else "Enter runs   Esc cancels")
    else if (debug) "Esc, then Enter debugs" else "Esc, then Enter runs";
    _ = font.drawText(hint, r.x + r.w - @as(f32, @floatFromInt(cells(hint) + 1)) * font.cell_w, r.y, theme.status_dim);

    const fl = floatLayout(ed, font, f);
    gfx.beginClip(r.x, r.y, r.w, r.h);
    defer gfx.endClip();
    const peek: ?Editor.Peek = if (f == ed.window) null else ed.peekWindow(f);
    defer if (peek) |p| ed.unpeekWindow(p);
    gfx.pushOffset(fl.x0, fl.y0);
    defer gfx.popOffset();
    drawText(ed, font, theme, fl, f == ed.window);
}

/// The terminal popup: most of the screen, centered over the text, on whole cells.
pub fn popupRect(font: *const Font, screen: Layout) Editor.Windows.Rect {
    const w = @max(@floor(screen.width * 0.9 / font.cell_w), 20) * font.cell_w;
    const h = @max(@floor(screen.status_y * 0.85 / font.cell_h), 4) * font.cell_h;
    return .{
        .x = onCells(@floor((screen.width - w) / 2), font.cell_w),
        .y = onCells(@floor((screen.status_y - h) / 2), font.cell_h),
        .w = w,
        .h = h,
    };
}

fn rgbColor(c: Editor.Terminal.Rgb) rl.Color {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = 255 };
}

/// A terminal (shell or run) in the popup: a header line, then its screen.
pub fn drawPopup(ed: *Editor, font: *const Font, theme: *const Theme, screen: Layout) void {
    const t = run_popup.popupTerminal(ed) orelse return;
    const r = popupRect(font, screen);
    const cw = font.cell_w;
    const ch = font.cell_h;
    rect(0, 0, screen.width, screen.status_y, theme.backdrop);
    gfx.frame(r.x, r.y, r.w, r.h, theme.popup_border, theme.popup_bg);
    rect(r.x, r.y, r.w, r.h, theme.popup_bg);
    hits.hit(r.x, r.y, r.w, r.h, .{ .popup_half = false });

    // Header: what runs here and how it is going.
    rect(r.x, r.y, r.w, ch, theme.status_bg);
    var buf: [160]u8 = undefined;
    const title: []const u8 = switch (ed.popup.?) {
        .shell => "Terminal",
        .run => std.fmt.bufPrint(&buf, "$ {s}", .{ed.runner.command orelse ""}) catch "$",
    };
    const split = run_popup.splitShown(ed);
    const run_keys = !split or !ed.runner.split_keys_shell;
    _ = font.drawText(title, r.x + cw, r.y, if (run_keys) theme.status_fg else theme.status_dim);
    var right_buf: [96]u8 = undefined;
    const right, const right_color = if (ed.popup.? == .shell)
        .{ "Esc Esc hides", theme.status_dim }
    else if (ed.runner.debug and ed.dbg.session != null)
        .{ "debugging   Esc Esc hides", theme.status_dim }
    else if (ed.runner.debug and ed.dbg.outcome != null)
        // The program's own end: the terminal's process only stood in for it.
        switch (ed.dbg.outcome.?) {
            .exited => |code| if (code == 0)
                .{ "done   r: again   q: close", theme.diff_add }
            else
                .{ std.fmt.bufPrint(&right_buf, "failed ({d})   r: again   q: close", .{code}) catch "", theme.diag_error },
            .ended => .{ "ended (no exit code)   r: again   q: close", theme.diag_error },
            .stopped => .{ "stopped   r: again   q: close", theme.status_dim },
        }
    else if (t.isRunning())
        .{ std.fmt.bufPrint(&right_buf, "running {d:.1}s   Esc Esc hides", .{quickfix_list.runSeconds(ed)}) catch "", theme.status_dim }
    else if (t.exit_code == 0)
        .{ "done   r: again   q: close", theme.diff_add }
    else
        .{ if (ed.runner.errors.items.len > 0)
            std.fmt.bufPrint(&right_buf, "failed ({d})   e: {d} errors   r: again   q: close", .{ t.exit_code, ed.runner.errors.items.len }) catch ""
        else
            std.fmt.bufPrint(&right_buf, "failed ({d})   r: again   q: close", .{t.exit_code}) catch "", theme.diag_error };
    _ = font.drawText(right, r.x + r.w - @as(f32, @floatFromInt(cells(right) + 1)) * cw, r.y, right_color);

    // The screen, one cell of padding at the sides.
    drawTerminalScreen(t, font, theme, r.x + cw, r.y + ch, run_keys);
    if (!split) return;

    // The shell under the run, with a header line of its own.
    const rows = splitRows(ed.term_size.rows);
    const sy = r.y + ch * @as(f32, @floatFromInt(1 + rows[0]));
    hits.hit(r.x, sy, r.w, r.y + r.h - sy, .{ .popup_half = true });
    rect(r.x, sy, r.w, ch, theme.status_bg);
    _ = font.drawText("Terminal", r.x + cw, sy, if (run_keys) theme.status_dim else theme.status_fg);
    const hint = "C-\\: the other   Esc Esc hides";
    _ = font.drawText(hint, r.x + r.w - @as(f32, @floatFromInt(cells(hint) + 1)) * cw, sy, theme.status_dim);
    drawTerminalScreen(ed.shell.?, font, theme, r.x + cw, sy + ch, !run_keys);
}

/// The rows of the run and of the shell in a split popup of `rows` (the
/// shell's header line is between them).
pub fn splitRows(rows: u16) [2]u16 {
    const panes = @max(rows, 3) - 1;
    const top = panes / 2;
    return .{ @max(top, 1), @max(panes - top, 1) };
}

/// A terminal's screen with its top-left cell at (x0, y0), and its cursor
/// (drawn if `focused`, hinted to the terminal either way).
fn drawTerminalScreen(t: *Editor.Terminal, font: *const Font, theme: *const Theme, x0: f32, y0: f32, focused: bool) void {
    const cw = font.cell_w;
    const ch = font.cell_h;
    const Ctx = struct {
        font: *const Font,
        x0: f32,
        y0: f32,
        /// The character under the cursor, to draw on its block.
        under: *?u21,
        pub fn cell(self: @This(), cl: Editor.Terminal.Cell) void {
            const f = self.font;
            if (cl.cursor and cl.text.len > 0) self.under.* = std.math.cast(u21, cl.text[0]);
            const x = self.x0 + @as(f32, @floatFromInt(cl.x)) * f.cell_w;
            const y = self.y0 + @as(f32, @floatFromInt(cl.y)) * f.cell_h;
            const w = @as(f32, @floatFromInt(cl.width)) * f.cell_w;
            if (cl.has_bg) rect(x, y, w, f.cell_h, rgbColor(cl.bg));
            var fg = rgbColor(cl.fg);
            if (cl.faint) fg.a = 150;
            if (cl.text.len > 0) if (std.math.cast(u21, cl.text[0])) |cp| f.drawCodepoint(cp, x, y, fg);
            if (cl.underline) rect(x, y + f.cell_h - 2, w, 1, fg);
        }
    };
    var under: ?u21 = null;
    const cur = t.draw(Ctx{ .font = font, .x0 = x0, .y0 = y0, .under = &under }) orelse return;
    const x = x0 + @as(f32, @floatFromInt(cur.x)) * cw;
    const y = y0 + @as(f32, @floatFromInt(cur.y)) * ch;
    var c = theme.cursor;
    if (!focused) {
        c.a = 70;
        return rect(x, y, cw, ch, c);
    }
    gfx.cursor(x, y, switch (cur.style) {
        .bar => .bar,
        .underline => .underline,
        .block, .hollow => .block,
    });
    // In a terminal its own cursor is drawn over the cell (see drawCursorAt).
    if (gfx.grid != null) return;
    switch (cur.style) {
        .block => {
            rect(x, y, cw, ch, c);
            if (under) |cp| if (cp != ' ') font.drawCodepoint(cp, x, y, theme.cursor_text);
        },
        .bar => rect(x, y, 2, ch, c),
        .underline => rect(x, y + ch - 2, cw, 2, c),
        .hollow => {
            rect(x, y, cw, 1, c);
            rect(x, y + ch - 1, cw, 1, c);
            rect(x, y, 1, ch, c);
            rect(x + cw - 1, y, 1, ch, c);
        },
    }
}

/// A window showing a terminal (the Claude panel): a header, then its screen.
pub fn drawTermWindow(ed: *Editor, font: *const Font, theme: *const Theme, w: *Editor.Windows.Window, t: *Editor.Terminal) void {
    const focused = w == ed.window;
    const r = w.rect;
    gfx.beginClip(r.x, r.y, r.w, r.h);
    defer gfx.endClip();
    rect(r.x, r.y, r.w, r.h, theme.popup_bg);
    rect(r.x, r.y, r.w, font.cell_h, if (focused) theme.status_bg else theme.bg);
    rect(r.x, r.y + font.cell_h - 1, r.w, 1, theme.popup_border);
    const is_claude = if (ed.claude) |c| c.term == t else false;
    const title: []const u8 = if (is_claude) "Claude Code" else "Terminal";
    _ = font.drawText(title, r.x + font.cell_w, r.y, if (focused) theme.status_fg else theme.status_dim);
    if (is_claude) {
        const c = ed.claude.?;
        const status: []const u8 = if (c.ready) "connected" else "connecting…";
        const hint = if (!focused) "" else if (w.term_normal) "   NORMAL · i types · Esc code" else "   C-w code · Esc Esc scroll";
        var buf: [96]u8 = undefined;
        const right = std.fmt.bufPrint(&buf, "{s}{s}", .{ status, hint }) catch status;
        _ = font.drawText(right, r.x + r.w - @as(f32, @floatFromInt(cells(right) + 1)) * font.cell_w, r.y, if (c.ready) theme.diff_add else theme.status_dim);
    }
    if (!is_claude and focused) {
        const hint: []const u8 = if (w.term_normal) "NORMAL · i types · Esc code" else "C-\\ code · Esc Esc scroll";
        _ = font.drawText(hint, r.x + r.w - @as(f32, @floatFromInt(cells(hint) + 1)) * font.cell_w, r.y, theme.status_dim);
    }
    if (r.x > 0) rect(r.x, r.y, 1, r.h, theme.popup_border);
    drawTerminalScreen(t, font, theme, r.x + font.cell_w, r.y + font.cell_h, focused);
}

test "terminal mode: Claude's conversation in a panel along the bottom, the box under it" {
    const Grid = @import("../../tui/Grid.zig");
    const Chat = @import("../../ai/Chat.zig");
    const claude_chat = @import("../../editor/claude_chat.zig");
    const gpa = std.testing.allocator;
    var ed = try Editor.init(gpa, std.testing.io);
    defer ed.deinit();
    try ed.text().insert(gpa, 0, "code\n");
    ed.chat = try Chat.create(gpa, std.testing.io, ".", Editor.noWake);
    ed.chat.?.offline = true;
    try claude_chat.tell(&ed, "fix it", null);
    try ed.chat.?.event("{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"On it.\\nA second line of the answer.\"}}}");
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 80, 30);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const theme = Theme.get(ed.theme.index);
    const Rows = struct {
        fn find(g: *const Grid, a: std.mem.Allocator, needle: []const u8) !?usize {
            for (0..g.rows) |r| {
                var line: std.ArrayList(u8) = .empty;
                defer line.deinit(a);
                for (g.cells[r * g.cols ..][0..g.cols]) |cell| {
                    var b: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(if (cell.cp == 0) ' ' else cell.cp, &b) catch continue;
                    try line.appendSlice(a, b[0..n]);
                }
                if (std.mem.indexOf(u8, line.items, needle) != null) return r;
            }
            return null;
        }
    };
    // Shown, the code keeping the keyboard: the code on top, the panel below.
    for (0..2) |_| {
        ed.tick();
        const l = prepare(&ed, &font, 80 * Grid.cell_w, 30 * Grid.cell_h);
        draw(&ed, &font, theme, l);
    }
    try std.testing.expectEqual(0, (try Rows.find(&grid, gpa, "code")).?);
    const title = (try Rows.find(&grid, gpa, "Claude · working")).?;
    try std.testing.expect(title > 10);
    // A row each on the left; the whole of the selected (the last) on the right.
    const you = (try Rows.find(&grid, gpa, "› fix it")).?;
    try std.testing.expectEqual(title + 1, you);
    // (Its text starts level with the first row; its own row is the second.)
    try std.testing.expectEqual(you, (try Rows.find(&grid, gpa, "On it.")).?);
    try std.testing.expectEqual(you + 1, (try Rows.find(&grid, gpa, "A second line of the answer.")).?);
    // Gone into the text (Tab): a window over that side, the cursor in it.
    try claude_chat.toggle(&ed);
    try ed.feed("<Tab>j");
    for (0..2) |_| {
        const l = prepare(&ed, &font, 80 * Grid.cell_w, 30 * Grid.cell_h);
        draw(&ed, &font, theme, l);
    }
    const second = (try Rows.find(&grid, gpa, "A second line of the answer.")).?;
    try std.testing.expectEqual(you + 1, second);
    try std.testing.expectEqual(second, grid.cursor.?.row);
    try std.testing.expect(grid.cursor.?.col > 28); // past the rows
    try ed.feed("<Tab>");
    ed.chat_panel.focus = false;
    // The box open under it: the conversation moves up.
    try @import("../../editor/claude_panel.zig").claudeAskPrompt(&ed);
    for (0..2) |_| {
        const l = prepare(&ed, &font, 80 * Grid.cell_w, 30 * Grid.cell_h);
        draw(&ed, &font, theme, l);
    }
    const box = (try Rows.find(&grid, gpa, "Tell Claude")).?;
    const title2 = (try Rows.find(&grid, gpa, "Claude · working")).?;
    try std.testing.expect(title2 < title and box > title2);
    try std.testing.expect((try Rows.find(&grid, gpa, "A second line of the answer.")).? < box);
}

test "terminal mode: a conversation row opened with Tab, other buffers open, draws (its text isn't one of them)" {
    const Grid = @import("../../tui/Grid.zig");
    const Chat = @import("../../ai/Chat.zig");
    const gpa = std.testing.allocator;
    var ed = try Editor.init(gpa, std.testing.io);
    defer ed.deinit();
    try formatting.newBuffer(&ed); // two buffers: the status line counts them
    ed.chat = try Chat.create(gpa, ed.io, ".", Editor.noWake);
    ed.chat.?.offline = true;
    try ed.chat.?.say("what is this error", null);
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 100, 20);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    try Editor.claude_chat.toggle(&ed);
    try ed.feed("<Tab>");
    try std.testing.expect(Editor.side_float.focused(&ed));
    // (It was "reached unreachable code": its place among the buffers.)
    draw(&ed, &font, Theme.get(ed.theme.index), prepare(&ed, &font, 100 * Grid.cell_w, 20 * Grid.cell_h));
    try ed.feed("<Tab>");
    try std.testing.expect(!Editor.side_float.focused(&ed));
    draw(&ed, &font, Theme.get(ed.theme.index), prepare(&ed, &font, 100 * Grid.cell_w, 20 * Grid.cell_h));
}
