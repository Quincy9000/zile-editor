//! Draws editor state. Reads `Editor`, never mutates it.

const std = @import("std");
const char_width = @import("../core/width.zig");
const debugging = @import("../debugging.zig");
const rl = @import("raylib");
const Editor = @import("../Editor.zig");
const Completion = @import("../lsp/Completion.zig");
const motions = @import("../core/motions.zig");
const Font = @import("Font.zig");
const Theme = @import("Theme.zig");
const keymap = @import("../input/keymap.zig");
const keys = @import("../input/keys.zig");
const picker_view = @import("picker_view.zig");
const gfx = @import("gfx.zig");
const hits = @import("hits.zig");
const operators = @import("../operators.zig");
const Syntax = @import("../syntax/Syntax.zig");
const Lsp = @import("../lsp/Lsp.zig");
const hipatterns = @import("../core/hipatterns.zig");
const indent = @import("../core/indent.zig");
const search = @import("../core/search.zig");
const Blame = @import("../git/Blame.zig");
const blame = @import("../editor/blame.zig");
const state_files = @import("../editor/state_files.zig");
const formatting = @import("../editor/formatting.zig");
const notifications = @import("../editor/notifications.zig");
const window_ops = @import("../editor/window_ops.zig");
const project_ops = @import("../editor/project_ops.zig");
const inlay = @import("../editor/inlay.zig");
const quickfix_list = @import("../editor/quickfix_list.zig");
const claude_panel = @import("../editor/claude_panel.zig");
const run_popup = @import("../editor/run_popup.zig");
const borders = @import("../editor/borders.zig");
const resting = @import("../editor/resting.zig");
const row_model = @import("../editor/row_model.zig");
const jumplist = @import("../editor/jumplist.zig");
const folding = @import("../editor/folding.zig");
const code_motion = @import("../editor/code_motion.zig");
const block_visual = @import("../editor/block_visual.zig");
const row_search = @import("../editor/row_search.zig");
const prompts = @import("../editor/prompts.zig");
const ai_ghost = @import("../editor/ai_ghost.zig");
const completion_ops = @import("../editor/completion_ops.zig");

/// Screen geometry in pixels and cells, recomputed every frame.
pub const Layout = struct {
    /// Gutter width in cells (line numbers + padding).
    gutter_cols: usize,
    text_x: f32,
    rows: usize,
    cols: usize,
    status_y: f32,
    width: f32,
    /// Screen position of this area (windows; 0 for the whole screen).
    x0: f32 = 0,
    y0: f32 = 0,

    /// Maps a pixel to a (row, col) cell of the text area, if inside it.
    pub fn cellAt(l: Layout, font: *const Font, x: f32, y: f32) ?struct { row: usize, col: usize } {
        if (y < 0 or y >= l.status_y) return null;
        const col = if (x < l.text_x) 0 else (x - l.text_x) / font.cell_w;
        return .{ .row = @intFromFloat(y / font.cell_h), .col = @intFromFloat(col) };
    }
};

pub fn layout(ed: *Editor, font: *const Font, width: i32, height: i32) Layout {
    const w: f32 = @floatFromInt(@max(width, 1));
    const h: f32 = @floatFromInt(@max(height, 1));
    const digits = std.math.log10_int(ed.text().lineCount()) + 1;
    const gutter_cols = @max(digits, 3) + 2;
    const text_x = @as(f32, @floatFromInt(gutter_cols)) * font.cell_w;
    const status_y = @max(h - font.cell_h, 0);
    return .{
        .gutter_cols = gutter_cols,
        .text_x = text_x,
        .rows = @max(@as(usize, @intFromFloat(status_y / font.cell_h)), 1),
        .cols = @max(@as(usize, @intFromFloat((w - text_x) / font.cell_w)), 1),
        .status_y = status_y,
        .width = w,
    };
}

/// Lays out the windows for a `width` x `height` screen and sizes their
/// views. Returns the whole-screen layout (status line, popups).
pub fn prepare(ed: *Editor, font: *const Font, width: i32, height: i32) Layout {
    const screen = layout(ed, font, width, height);
    ed.windows.layout(.{ .w = screen.width, .h = screen.status_y }, font.cell_w, font.cell_h);
    // The terminal popup's grid; the shown terminal follows its size.
    const pr = popupRect(font, screen);
    ed.term_size = .{
        .cols = @intFromFloat(@max(pr.w / font.cell_w - 2, 1)),
        .rows = @intFromFloat(@max(pr.h / font.cell_h - 1, 1)),
        .cell_w = @intFromFloat(font.cell_w),
        .cell_h = @intFromFloat(font.cell_h),
    };
    const sz = ed.term_size;
    if (run_popup.splitShown(ed)) {
        // The run above, the shell (under its own header line) below.
        const rows = splitRows(sz.rows);
        ed.run.?.resize(sz.cols, rows[0], sz.cell_w, sz.cell_h);
        ed.shell.?.resize(sz.cols, rows[1], sz.cell_w, sz.cell_h);
    } else if (run_popup.popupTerminal(ed)) |t| t.resize(sz.cols, sz.rows, sz.cell_w, sz.cell_h);
    if (ed.cmd_float) |f| {
        f.rect = cmdFloatRect(ed, font, screen);
        const fl = floatLayout(ed, font, f);
        if (f == ed.window) ed.setViewSize(fl.rows, fl.cols) else {
            f.view.rows = fl.rows;
            f.view.cols = fl.cols;
        }
    }
    if (ed.side_window) |f| {
        // Over the text side of the panel it belongs to.
        if (picker_view.paneGeometry(font, screen, panelBottom(ed, screen))) |g| f.rect = g.text;
        const fl = sideLayout(ed, font, f);
        if (f == ed.window) ed.setViewSize(fl.rows, fl.cols) else {
            f.view.rows = fl.rows;
            f.view.cols = fl.cols;
        }
    }
    for (ed.window_list.items) |w| {
        if (w.term) |t| {
            // Its screen: the window less a header row and a cell of padding.
            const cols: u16 = @intFromFloat(@max(w.rect.w / font.cell_w - 2, 1));
            const rows: u16 = @intFromFloat(@max(w.rect.h / font.cell_h - 1, 1));
            t.resize(cols, rows, @intFromFloat(font.cell_w), @intFromFloat(font.cell_h));
        }
        const wl = windowLayout(ed, font, w);
        if (w == ed.window) {
            ed.setViewSize(wl.rows, wl.cols);
        } else {
            w.view.rows = wl.rows;
            w.view.cols = wl.cols;
        }
    }
    // Side by side: the two windows show the same rows.
    Editor.compare.sync(ed);
    return screen;
}

/// The text cell of the focused window under screen point (`x`, `y`), for
/// the pointer resting there (null: elsewhere, the gutter, or something is
/// open over the windows). The window and the terminal both ask this.
pub fn hoverCell(ed: *Editor, font: *const Font, x: f32, y: f32) ?[2]usize {
    if (ed.cmd_float != null or run_popup.popupTerminal(ed) != null or ed.picker != null or ed.window.term != null) return null;
    if (ed.windows.at(x, y) != ed.window) return null;
    const l = windowLayout(ed, font, ed.window);
    if (x - l.x0 < l.text_x) return null; // the gutter
    const c = l.cellAt(font, x - l.x0, y - l.y0) orelse return null;
    return .{ c.row, c.col };
}

/// The text area of window `w` wherever it is: a split, the command
/// editor, a panel's text side.
pub fn layoutFor(ed: *Editor, font: *const Font, w: *Editor.Windows.Window) Layout {
    if (ed.cmd_float == w) return floatLayout(ed, font, w);
    if (ed.side_window == w) return sideLayout(ed, font, w);
    return windowLayout(ed, font, w);
}

/// The text area of window `w`: below its header (when there are several
/// windows), in coordinates local to `x0`/`y0`.
pub fn windowLayout(ed: *Editor, font: *const Font, w: *Editor.Windows.Window) Layout {
    const header: f32 = if (ed.window_list.items.len > 1) font.cell_h else 0;
    const lines = window_ops.windowBuffer(ed, w).text.lineCount();
    const gutter_cols = @max(std.math.log10_int(lines) + 1, 3) + 2;
    const text_x = @as(f32, @floatFromInt(gutter_cols)) * font.cell_w;
    const text_h = @max(w.rect.h - header, 0);
    return .{
        .gutter_cols = gutter_cols,
        .text_x = text_x,
        .rows = @max(@as(usize, @intFromFloat(text_h / font.cell_h)), 1),
        .cols = @max(@as(usize, @intFromFloat(@max(w.rect.w - text_x, 0) / font.cell_w)), 1),
        .status_y = text_h,
        .width = w.rect.w,
        .x0 = w.rect.x,
        .y0 = w.rect.y + header,
    };
}


pub fn draw(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout) void {
    gfx.clear(theme.bg);
    hits.clear();
    for (ed.window_list.items) |w| drawWindow(ed, font, theme, w);
    // Claude's conversation: above the box to tell it something, if open.
    if (ed.chat_panel.shown) picker_view.drawChat(ed, font, theme, l, panelBottom(ed, l));
    if (ed.pad_panel.shown) picker_view.drawPads(ed, font, theme, l, panelBottom(ed, l));
    if (ed.side_window) |f| drawSideWindow(ed, font, theme, f);
    if (ed.cmd_float) |f| drawCmdFloat(ed, font, theme, f, l);
    // Popups at the focused window's cursor.
    const fl = if (ed.cmd_float != null and ed.window == ed.cmd_float.?)
        floatLayout(ed, font, ed.window)
    else if (ed.side_window != null and ed.window == ed.side_window.?)
        sideLayout(ed, font, ed.window)
    else
        windowLayout(ed, font, ed.window);
    gfx.pushOffset(fl.x0, fl.y0);
    drawHover(ed, font, theme, fl);
    drawDiagHover(ed, font, theme, fl);
    drawCompletion(ed, font, theme, fl, @as(f32, @floatFromInt(signatureRows(ed))) * font.cell_h);
    gfx.popOffset();
    drawPopup(ed, font, theme, l);
    gfx.pushOffset(fl.x0, fl.y0);
    drawColorPicker(ed, font, theme, fl);
    gfx.popOffset();
    drawStatus(ed, font, theme, l);
    drawToasts(ed, font, theme, l);
    drawKeyHints(ed, font, theme, l);
    if (ed.picker) |p| picker_view.draw(p, font, theme, l);
    if (ed.grid) |*g| picker_view.drawGrid(g, font, theme, l);
    // A command waiting for one key, and saying so (a bookmark's name).
    if (ed.awaiting_char) |a| if (a.cmd.char_prompt.len > 0) picker_view.drawPromptBox(font, theme, l, a.cmd.char_prompt, "");
    if (ed.search_prompt) |*sp| if (sp.kind.boxed()) {
        if (sp.kind == .replace) {
            if (ed.replace) |r| picker_view.drawReplace(r, font, theme, l, &sp.input);
        } else picker_view.drawPromptBox(font, theme, l, sp.kind.title(), sp.input.items());
    };
}


pub fn cells(s: []const u8) usize {
    return char_width.ofText(s);
}

fn keyCells(k: keys.KeyEvent) usize {
    var b: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&b);
    keys.formatDisplay(k, &w) catch return 1;
    return cells(w.buffered());
}

pub fn rect(x: f32, y: f32, w: f32, h: f32, color: rl.Color) void {
    gfx.rect(x, y, w, h, color);
}

/// A path for lists: relative inside the current project, else its last
/// two parts.
fn shortPath(ed: *Editor, path: []const u8) []const u8 {
    const root = project_ops.projectRoot(ed);
    if (path.len > root.len + 1 and std.mem.startsWith(u8, path, root) and path[root.len] == '/') return path[root.len + 1 ..];
    if (!std.fs.path.isAbsolute(path)) return path;
    const base = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    const parent = std.mem.lastIndexOfScalar(u8, path[0..base], '/') orelse return path;
    return path[parent + 1 ..];
}

/// The command editor: a box growing with its text (3 to 16 lines), at the
/// upper third of the screen.
fn cmdFloatRect(ed: *Editor, font: *const Font, screen: Layout) Editor.Windows.Rect {
    const lines = window_ops.windowBuffer(ed, ed.cmd_float.?).text.lineCount();
    const rows: f32 = @floatFromInt(std.math.clamp(lines + 1, 3, 16));
    // Telling Claude: docked along the bottom like a picker, the code in
    // view above it.
    if (ed.cmd_purpose == .claude or ed.cmd_purpose == .claude_inline) {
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
fn panelBottom(ed: *const Editor, screen: Layout) f32 {
    return if (ed.cmd_float != null and ed.cmd_purpose == .claude) ed.cmd_float.?.rect.y else screen.status_y;
}

/// A panel's text side as a window (`side_float`): all of its rectangle.
fn sideLayout(ed: *Editor, font: *const Font, f: *Editor.Windows.Window) Layout {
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

fn drawSideWindow(ed: *Editor, font: *const Font, theme: *const Theme, f: *Editor.Windows.Window) void {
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

fn floatLayout(ed: *Editor, font: *const Font, f: *Editor.Windows.Window) Layout {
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
fn drawCmdFloat(ed: *Editor, font: *const Font, theme: *const Theme, f: *Editor.Windows.Window, screen: Layout) void {
    const r = f.rect;
    const rewrite = ed.cmd_purpose == .claude_inline;
    const claude = ed.cmd_purpose == .claude or rewrite;
    // (The docked box leaves the code as it is.)
    if (!claude) rect(0, 0, screen.width, screen.status_y, theme.backdrop);
    // (Docked, full width: just the line along its top, in a window.)
    if (claude) rect(r.x - 1, r.y - 1, r.w + 2, r.h + 2, theme.popup_border) else gfx.frame(r.x, r.y, r.w, r.h, theme.popup_border, theme.bg);
    rect(r.x, r.y, r.w, r.h, theme.bg);
    rect(r.x, r.y, r.w, font.cell_h, theme.status_bg);
    hits.hit(r.x, r.y, r.w, r.h, .{ .text = f });
    const debug = ed.cmd_purpose == .debug;
    var title_buf: [160]u8 = undefined;
    const title: []const u8 = if (rewrite) Editor.claude_inline.title(ed, &title_buf) else if (claude) claude_panel.tellTitle(ed, &title_buf) else if (debug) "Debug command (this session)" else if (ed.cmd_prompt) |sp| sp.kind.title() else "Run command";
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
fn popupRect(font: *const Font, screen: Layout) Editor.Windows.Rect {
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
fn drawPopup(ed: *Editor, font: *const Font, theme: *const Theme, screen: Layout) void {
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
        .run => std.fmt.bufPrint(&buf, "$ {s}", .{ed.run_command orelse ""}) catch "$",
    };
    const split = run_popup.splitShown(ed);
    const run_keys = !split or !ed.split_keys_shell;
    _ = font.drawText(title, r.x + cw, r.y, if (run_keys) theme.status_fg else theme.status_dim);
    var right_buf: [96]u8 = undefined;
    const right, const right_color = if (ed.popup.? == .shell)
        .{ "Esc Esc hides", theme.status_dim }
    else if (ed.run_debug and ed.dbg.session != null)
        .{ "debugging   Esc Esc hides", theme.status_dim }
    else if (ed.run_debug and ed.dbg.outcome != null)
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
        .{ if (ed.run_errors.items.len > 0)
            std.fmt.bufPrint(&right_buf, "failed ({d})   e: {d} errors   r: again   q: close", .{ t.exit_code, ed.run_errors.items.len }) catch ""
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
fn splitRows(rows: u16) [2]u16 {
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
fn drawTermWindow(ed: *Editor, font: *const Font, theme: *const Theme, w: *Editor.Windows.Window, t: *Editor.Terminal) void {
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

/// One window: its header (when there are several), then its text, clipped
/// to its rectangle.
fn drawWindow(ed: *Editor, font: *const Font, theme: *const Theme, w: *Editor.Windows.Window) void {
    if (w.term) |t| return drawTermWindow(ed, font, theme, w, t);
    const focused = w == ed.window;
    const wl = windowLayout(ed, font, w);
    const r = w.rect;
    gfx.beginClip(r.x, r.y, r.w, r.h);
    defer gfx.endClip();

    const peek: ?Editor.Peek = if (focused) null else ed.peekWindow(w);
    defer if (peek) |p| ed.unpeekWindow(p);
    ed.highlightView();

    if (ed.window_list.items.len > 1) {
        rect(r.x, r.y, r.w, font.cell_h, if (focused) theme.status_bg else theme.bg);
        rect(r.x, r.y + font.cell_h - 1, r.w, 1, theme.popup_border);
        var x = r.x + font.cell_w;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (ed.buffer.project) |p| {
            // Name the project when it isn't the one we started in.
            if (!std.mem.eql(u8, p.root, ed.cwd)) {
                x = font.drawText(p.name(), x, r.y, theme.whichkey_group);
                x += font.cell_w * 2;
            }
        }
        x = font.drawText(projectPath(ed, &path_buf), x, r.y, if (focused) theme.status_fg else theme.status_dim);
        if (ed.buffer.modified) x = font.drawText(" [+]", x, r.y, if (focused) theme.status_fg else theme.status_dim);
    }
    if (r.x > 0) rect(r.x, r.y, 1, r.h, theme.popup_border);

    // The text stays below the header while a scroll glides.
    gfx.endClip();
    gfx.beginClip(r.x, wl.y0, r.w, @max(r.y + r.h - wl.y0, 0));
    gfx.pushOffset(wl.x0, wl.y0);
    defer gfx.popOffset();
    drawText(ed, font, theme, wl, focused);
}

/// The inlay hints of the line being drawn (set per line by `drawText`; the
/// helpers below read it so every column on the line allows for them).
var line_hints: []const inlay.LineHint = &.{};

/// The part of the line on the row being drawn: visual columns
/// `[win_left, win_right)`, drawn `win_indent` cells in (one row of a
/// wrapped line). Unwrapped: from `view.left` across the window.
var win_left: usize = 0;
var win_right: usize = std.math.maxInt(usize);
var win_indent: usize = 0;

/// The first visual column past what this row shows.
fn winEnd(l: Layout) usize {
    return @min(win_right, win_left + (l.cols -| win_indent));
}

/// Where visual column `c` (at or after `win_left`) is drawn.
fn colX(font: *const Font, l: Layout, c: usize) f32 {
    return l.text_x + @as(f32, @floatFromInt(c - win_left + win_indent)) * font.cell_w;
}

/// The whole width, from `view.left` (ghost rows, which don't wrap).
fn unwrappedWindow(ed: *const Editor) void {
    win_left = ed.view.left;
    win_right = std.math.maxInt(usize);
    win_indent = 0;
}

/// The screen column of byte `off` of the line being drawn: where its
/// character is, after the hints in front of it.
fn dcol(bytes: []const u8, off: usize, tab: usize) usize {
    return motions.displayCol(bytes, off, tab) + inlay.hintShift(line_hints, off);
}

/// The screen column where a range ending at byte `off` ends: a hint in
/// front of the next character isn't part of it.
fn dcolEnd(bytes: []const u8, off: usize, tab: usize) usize {
    return motions.displayCol(bytes, off, tab) + inlay.hintShiftBefore(line_hints, off);
}

fn drawText(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, focused: bool) void {
    defer line_hints = &.{};
    unwrappedWindow(ed);
    defer unwrappedWindow(ed);
    const block: ?block_visual.Block = if (block_visual.active(ed)) block_visual.bounds(ed) else null;
    const selection: ?operators.Range = if (code_motion.selectionShown(ed) and block == null) code_motion.visualRange(ed) else null;
    const syntax: ?*const Syntax = if (ed.buffer.syntax) |*s| s else null;
    const t = ed.text();
    const v = &ed.view;
    const cursor_line = ed.cursorLine();
    // Breakpoints and the debugger's stop are kept by absolute path.
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    // (Resolved as `Editor.absolutePath` does, so `./a.c` is `a.c`.)
    var abs_fba: std.heap.FixedBufferAllocator = .init(&abs_buf);
    const debug_path: ?[]const u8 = if (ed.dbg.breakpoints.items.len == 0 and ed.dbg.session == null) null else if (ed.buffer.path) |bp|
        (std.fs.path.resolve(abs_fba.allocator(), &.{ ed.cwd, bp }) catch null)
    else
        null;
    const tab_width = ed.options.tab_width;
    var values_buf: [256]u8 = undefined;
    var ghost_below: ?struct { text: []const u8, y: f32 } = null;

    // mini.nvim decorations, worked out once per window.
    const cword: ?search.Pattern = if (cursorWord(ed, focused)) |w| .{ .needle = w, .case_sensitive = true, .whole_word = true } else null;
    // The indent guide appears once the cursor has settled in a scope
    // (`notifications.tickIndentGuide`), so it doesn't flash while travelling.
    const guide: ?Editor.IndentGuide = if (focused) (if (ed.indent_guide) |g| (if (g.buffer == ed.buffer) g else null) else null) else null;
    const guide_reach: f32 = if (guide) |g| g.reach(ed.now) else 0;
    const show_trail = ed.options.trailing_space and ed.buffer.path != null;
    const find: ?motions.Find = if (focused and ed.find_shown) ed.last_find else null;
    const exchange: ?operators.Range = if (ed.exchange_mark) |m| (if (m.buffer == ed.buffer and m.version == ed.buffer.edit_version) m.range else null) else null;

    // A gliding scroll: everything is drawn `scroll_offset` rows lower (or
    // higher), with the rows that slide in from beyond the top or bottom.
    const y_off = scrollPx(ed, font);
    const draw_off = v.drawOffset();
    // The first row in view, and where it is relative to `top`: rows above
    // `top` while the text is lower, rows below it while it is higher.
    var first_row = row_model.topRow(ed);
    var first_index: f32 = 0;
    if (draw_off > 0) {
        var n: usize = @intFromFloat(@ceil(draw_off));
        while (n > 0) : (n -= 1) {
            const prev = row_model.prevRow(ed, first_row);
            if (prev.eql(first_row)) break;
            first_row = prev;
            first_index -= 1;
        }
    } else if (draw_off < 0) {
        var n: usize = @intFromFloat(@floor(-draw_off));
        while (n > 0) : (n -= 1) {
            const next = row_model.nextRow(ed, first_row);
            if (next.eql(first_row)) break;
            first_row = next;
            first_index += 1;
        }
    }
    const area_h = @as(f32, @floatFromInt(l.rows)) * font.cell_h;

    // Rows walk visible lines: a closed fold is drawn as its first line plus a
    // marker, and the lines it hides are skipped.
    // Rows: text lines (a closed fold is one) and ghost lines (old HEAD text).
    var row: usize = 0;
    // Rows taken by an AI suggestion's extra lines (pushing the text below
    // down, like inserted lines).
    var virtual: usize = 0;
    var r = first_row;
    while (true) : (row += 1) {
        if (row > 0) {
            const next = row_model.nextRow(ed, r);
            if (next.eql(r)) break;
            r = next;
        }
        const y = (@as(f32, @floatFromInt(row + virtual)) + first_index) * font.cell_h + y_off;
        if (y >= area_h) break;
        if (r.ghost) |k| {
            line_hints = &.{};
            unwrappedWindow(ed);
            drawGhostRow(ed, font, theme, l, r.line, k, y);
            continue;
        }
        const line = r.line;
        if (line >= t.lineCount()) break;
        // A code lens row: the server's note above the line, at its indent.
        const lens_n = row_model.lensRows(ed, line);
        if (r.sub < lens_n) {
            const lb = t.lineSlice(line);
            const ind = motions.displayCol(lb, std.mem.indexOfNone(u8, lb, " \t") orelse 0, tab_width) -| v.left;
            if (row_model.lensText(ed, line)) |lt| _ = font.drawText(clip(lt, l.cols -| ind), l.text_x + @as(f32, @floatFromInt(ind)) * font.cell_w, y, theme.inlay_fg);
            continue;
        }
        var seg_buf: [Editor.max_segments]Editor.Seg = undefined;
        const segs = row_model.segments(ed, line, &seg_buf);
        // A row of the line's diagnostic message, under it.
        if (@as(usize, r.sub) - lens_n >= segs.len) {
            if (row_model.diagText(ed, line, segs)) |d| {
                const k = @as(usize, r.sub) - lens_n - segs.len + 1;
                if (k < d.n) drawDiagPiece(font, theme, l, d, k, y);
            }
            continue;
        }
        const piece = @as(usize, r.sub) - lens_n;
        const first_piece = piece == 0;
        const last_piece = piece + 1 == segs.len;
        if (inlay.wraps(ed)) {
            win_left = segs[piece].start;
            win_right = segs[piece].end;
            win_indent = segs[piece].indent;
        } else unwrappedWindow(ed);
        var hint_buf: [inlay.max_line_hints]inlay.LineHint = undefined;
        const hints = inlay.lineHints(ed, ed.buffer, line, &hint_buf);
        line_hints = hints;
        const fold = folding.foldAt(ed, line);
        const is_current = line == cursor_line;
        if (fold != null) rect(0, y, l.width, font.cell_h, theme.fold_bg);
        // Side by side: a changed line is tinted (the old side's as
        // removed, the new side's as added).
        if (ed.buffer.compare != .none and changedLine(ed, line))
            rect(0, y, l.width, font.cell_h, mix(theme.bg, if (ed.buffer.compare == .old) theme.diff_delete else theme.diff_add, 0.16));

        if (is_current and focused) rect(0, y, l.width, font.cell_h, if (ed.buffer.compare != .none and changedLine(ed, line)) mix(theme.cursorline_bg, if (ed.buffer.compare == .old) theme.diff_delete else theme.diff_add, 0.22) else theme.cursorline_bg);
        const marks: debugging.Marks = if (debug_path) |dp| debugging.marks(ed, dp, line) else .{};
        // Where the debugger stopped: the line tinted.
        if (marks.here) rect(0, y, l.width, font.cell_h, withAlpha(theme.diag_warning, 40));
        if (selection) |sel| drawSelection(ed, font, theme, l, sel, line, y);
        if (block) |b| if (line >= b.first and line <= b.last) drawBlockRow(ed, font, theme, l, b, line, y);
        if (selection != null) for (ed.cursors.items) |c| {
            drawSelection(ed, font, theme, l, code_motion.selectionRange(ed, c.anchor, c.pos), line, y);
        };
        // Snippet placeholders: the current one (typing replaces it) like a
        // selection, the ones still ahead faintly.
        if (focused) if (ed.snippet) |sn| if (sn.buffer == ed.buffer) {
            for (sn.stops, 0..) |stop, i| {
                if (stop[1] <= stop[0] or i < sn.current) continue;
                const current = i == sn.current;
                if (current and !sn.fresh) continue;
                drawRange(ed, font, l, .{ .start = stop[0], .end = stop[1] }, line, y, if (current) theme.selection_bg else theme.fold_bg);
            }
        };

        // Line number, right-aligned in the gutter with one cell of padding.
        var num_buf: [24]u8 = undefined;
        // Relative numbers: distance to the cursor line (the cursor line keeps
        // its absolute number).
        const shown = if (ed.options.relative_numbers and !is_current)
            (if (line > cursor_line) line - cursor_line else cursor_line - line)
        else
            line + 1;
        const num = std.fmt.bufPrint(&num_buf, "{d}", .{shown}) catch unreachable;
        const num_x = @as(f32, @floatFromInt(l.gutter_cols - 1 - num.len)) * font.cell_w;
        const line_diag = row_model.lineDiagnostic(ed, line);
        const num_color = if (line_diag) |d| diagColor(theme, d.severity) else if (fold != null) theme.fold_fg else if (is_current) theme.gutter_current_fg else theme.gutter_fg;
        // The number on a line's first row only (later rows continue it).
        if (first_piece) _ = font.drawText(num, num_x, y, num_color);
        drawGitSign(ed, theme, line, y, font.cell_h);
        if (first_piece and (marks.breakpoint or marks.here)) {
            // Breakpoints switched off stay, hollow.
            const glyph = if (marks.here) "▶" else if (ed.dbg.breakpoints_on) "●" else "○";
            _ = font.drawText(glyph, 0, y, if (marks.here) theme.diag_warning else if (ed.dbg.breakpoints_on) theme.diag_error else theme.gutter_fg);
        } else if (first_piece) if (jumplist.bookmarkOn(ed, line)) |i| {
            var name_buf: [4]u8 = undefined;
            _ = font.drawText(ed.marks.items[i].shown(&name_buf), 0, y, theme.diag_info);
        };

        if (ed.search_highlight) drawSearchMatches(ed, font, theme, l, line, y);
        drawYankFlash(ed, font, theme, l, line, y);

        // Text, starting at the first visible display column, colored by syntax.
        const ls = t.lineStart(line);
        const bytes = t.lineSlice(line);

        // Backgrounds under the text: the text marked for exchange, the word
        // under the cursor, f/t targets, trailing whitespace, todo words and
        // colour literals.
        if (exchange) |x| drawRange(ed, font, l, x, line, y, theme.search_match);
        if (cword) |p| {
            var i: usize = 0;
            while (p.forward(bytes, i)) |m| : (i = m + p.needle.len) drawSpan(ed, font, l, bytes, m, m + p.needle.len, y, font.cell_h, theme.cursorword_bg);
        }
        if (find) |f| {
            var i: usize = 0;
            while (motions.indexOfFold(bytes, i, f.needle())) |m| : (i = m + f.len) drawSpan(ed, font, l, bytes, m, m + f.len, y, font.cell_h, theme.search_match);
        }
        if (show_trail and !(is_current and ed.mode == .insert)) {
            // After text only: a blank line's indentation is left alone.
            const keep = std.mem.trimEnd(u8, bytes, " \t").len;
            if (keep > 0 and keep < bytes.len) drawSpan(ed, font, l, bytes, keep, bytes.len, y, font.cell_h, theme.trail_bg);
        }
        var hp_buf: [24]hipatterns.Match = undefined;
        var hps: []hipatterns.Match = if (ed.options.highlight_patterns) hipatterns.scan(bytes, &hp_buf) else hp_buf[0..0];
        {
            // Todo words count only in comments (anywhere without a grammar).
            var kept: usize = 0;
            for (hps) |m| {
                if (m.kind == .todo) if (syntax) |s| if (s.styleAt(ls + m.start) != .comment) continue;
                hps[kept] = m;
                kept += 1;
            }
            hps = hps[0..kept];
        }
        // The literal under the colour wheel shows the wheel's colour, live.
        if (ed.color_picker) |*p| if (p.buffer == ed.buffer) for (hps) |*m| {
            if (ls + m.start != p.start) continue;
            const c = p.color();
            const rgb: hipatterns.Rgb = .{ .r = c.r, .g = c.g, .b = c.b };
            m.kind = if (m.kind == .hex_number) .{ .hex_number = rgb } else .{ .color = rgb };
        };
        for (hps) |m| switch (m.kind) {
            .todo => |class| drawSpan(ed, font, l, bytes, m.start, m.end, y, font.cell_h, todoColor(theme, class)),
            .color => |c| drawSpan(ed, font, l, bytes, m.start, m.end, y, font.cell_h, .{ .r = c.r, .g = c.g, .b = c.b, .a = 255 }),
            .hex_number => |c| drawSpan(ed, font, l, bytes, m.start, m.end, y + font.cell_h - 2, 2, .{ .r = c.r, .g = c.g, .b = c.b, .a = 255 }),
        };
        // The indent scope's guide: a line down the scope at its border's indent.
        // It grows out from where the cursor was, a row at a time: the rows
        // it has reached are whole, the one it is in is part drawn.
        if (guide) |g| if (line >= g.scope.first and line <= g.scope.last and g.scope.guide_col >= v.left and g.scope.guide_col < v.left + l.cols and (first_piece or g.scope.guide_col < win_indent)) {
            const below = line >= g.origin;
            const away: f32 = @floatFromInt(if (below) line - g.origin else g.origin - line);
            // The origin's own row is there from the start.
            var part = std.math.clamp(guide_reach - (away - 1), 0, 1);
            // A terminal has whole cells only.
            if (gfx.grid != null) part = @floor(part);
            if (part > 0) {
                const h = @round(part * font.cell_h);
                const x = l.text_x + @as(f32, @floatFromInt(g.scope.guide_col - v.left)) * font.cell_w;
                rect(x, if (below) y else y + font.cell_h - h, 1, h, theme.indent_guide);
            }
        };
        var hp_i: usize = 0;
        // An AI suggestion at the cursor: its first line goes inline (the
        // rest of the line moves right), more lines are drawn below.
        const ghost: ?[]const u8 = if (focused and is_current) Editor.ai_fill.previewHere(ed) orelse ai_ghost.aiSuggestionHere(ed) else null;
        const ghost_at = if (ghost != null) v.cursor - ls else bytes.len + 1;
        const ghost_first = if (ghost) |g| std.mem.sliceTo(g, '\n') else "";
        const ghost_cells = cells(ghost_first);
        var lig_buf: [max_ligature_line]u16 = undefined;
        const cursor_off: ?usize = if (focused and is_current) v.cursor - ls else null;
        const ligs = if (ed.options.ligatures) drawnLigatures(font, bytes, hints, ghost_at, ghost_cells, cursor_off, &lig_buf) else null;
        var it = Font.Utf8Lossy{ .bytes = bytes };
        var col: usize = 0;
        var ci: usize = 0; // the codepoint's index, for `ligs`
        while (true) {
            const offset = it.i;
            const cp = it.next() orelse break;
            const next_col = if (cp == '\t') motions.nextTabStop(col, tab_width) else col + char_width.of(cp);
            defer col = next_col;
            defer ci += 1;
            const shift: usize = (if (offset >= ghost_at) ghost_cells else 0) + inlay.hintShift(hints, offset);
            if (next_col + shift <= win_left) continue;
            if (col + shift >= winEnd(l)) break;
            if (cp == '\t' or cp == ' ') continue;
            const x = colX(font, l, col + shift);
            const style = if (syntax) |s| s.styleAt(ls + offset) else .none;
            var color = theme.syntax.get(style);
            // On a todo word or a colour: text that reads on that background.
            while (hp_i < hps.len and hps[hp_i].end <= offset) hp_i += 1;
            if (hp_i < hps.len and hps[hp_i].start <= offset) switch (hps[hp_i].kind) {
                .todo => color = theme.bg,
                .color => |c| color = Theme.contrast(.{ .r = c.r, .g = c.g, .b = c.b, .a = 255 }),
                .hex_number => {},
            };
            const lig: u16 = if (ligs) |lg| lg[ci] else 0;
            if (lig != 0) font.drawGlyph(lig, x, y, color) else font.drawCodepoint(cp, x, y, color);
        }
        // A snipe's labels: the key that jumps to a match, just after it.
        if (focused) for (prompts.snipeLabels(ed)) |sl| {
            if (sl.end < ls or sl.end > ls + bytes.len) continue;
            const c = dcol(bytes, sl.end - ls, tab_width);
            if (c < win_left or c >= winEnd(l)) continue;
            const x = colX(font, l, c);
            rect(x, y, font.cell_w, font.cell_h, theme.mode_visual);
            font.drawCodepoint(sl.key, x, y, theme.mode_text);
        };
        // Inlay hints: the server's labels, in front of the text they belong to.
        for (hints, 0..) |h, j| {
            const c = motions.displayCol(bytes, @min(h.off, bytes.len), tab_width) + inlay.hintShift(hints[0..j], std.math.maxInt(usize));
            const w = h.cells();
            if (c < win_left or c >= winEnd(l)) continue;
            const hx = colX(font, l, c);
            rect(hx, y, @as(f32, @floatFromInt(w)) * font.cell_w, font.cell_h, theme.inlay_bg);
            _ = font.drawText(clip(h.text, winEnd(l) - c), hx, y, theme.inlay_fg);
        }
        if (ghost) |g| {
            const gc = motions.displayCol(bytes, ghost_at, tab_width);
            if (gc >= win_left and gc <= winEnd(l)) _ = font.drawText(ghost_first, colX(font, l, gc), y, theme.ai_fg);
            if (g.len > ghost_first.len) ghost_below = .{ .text = g[ghost_first.len + 1 ..], .y = y };
        }
        if (fold) |f| {
            // "… 12 lines" after the fold's first line.
            const end_col = dcol(bytes, bytes.len, tab_width) + 2;
            if (end_col >= win_left and end_col < winEnd(l)) {
                var buf: [32]u8 = undefined;
                const label = std.fmt.bufPrint(&buf, "… {d} lines", .{f.last - f.first}) catch "…";
                _ = font.drawText(label, colX(font, l, end_col), y, theme.fold_fg);
            }
        } else if (debug_path != null and last_piece and inlineValuesAt(ed, debug_path.?, line, &values_buf) != null) {
            // Stopped in the debugger: the values this line uses, after it.
            const vals = inlineValuesAt(ed, debug_path.?, line, &values_buf).?;
            const end_col = dcol(bytes, bytes.len, tab_width) + 3;
            if (end_col >= win_left and end_col < winEnd(l)) _ = font.drawText(clip(vals, winEnd(l) - end_col), colX(font, l, end_col), y, theme.inlay_fg);
        } else if (line_diag != null and ghost == null) drawDiagnostics(ed, font, theme, l, line, y, last_piece);
        // Inline blame: who last changed the cursor's line.
        if (last_piece and focused and is_current and ed.options.git_blame and fold == null and ghost == null and ed.ghost == null and
            !(line_diag != null and ed.options.diagnostic_text)) drawBlame(ed, font, theme, l, bytes, line, y);

        // The suggestion's further lines: rows of their own under this one
        // (no line numbers: they aren't in the file yet).
        if (ghost_below) |gb| {
            var lines = std.mem.splitScalar(u8, gb.text, '\n');
            while (lines.next()) |gl| {
                if (row + virtual + 1 >= l.rows) break;
                virtual += 1;
                const yy = @as(f32, @floatFromInt(row + virtual)) * font.cell_h;
                _ = font.drawText(gl, l.text_x - @as(f32, @floatFromInt(v.left)) * font.cell_w, yy, theme.ai_fg);
            }
            ghost_below = null;
        }
        // Signature help: rows of its own under the line being typed.
        if (is_current and last_piece and focused and ed.signature != null) {
            const at_x = if (cellPos(ed, font, l, ed.view.cursor)) |c| c.x - font.cell_w else l.text_x;
            const rows_n = signatureRows(ed);
            if (row + virtual + rows_n < l.rows) {
                const yy = @as(f32, @floatFromInt(row + virtual + 1)) * font.cell_h + y_off + first_index * font.cell_h;
                drawSignatureRows(ed, font, theme, l, at_x, yy);
                virtual += rows_n;
            }
        }
    }

    drawContext(ed, font, theme, l);

    // Extra cursors: the same shape, a little dimmer.
    var extra = theme.cursor;
    extra.a = 150;
    for (ed.cursors.items) |c| drawCursorAt(ed, font, theme, l, @min(c.pos, ed.text().len()), extra);
    if (ed.ghost) |g| return drawGhostCursor(ed, font, theme, l, g);
    // An unfocused window's cursor is a faint block.
    var cursor_color = theme.cursor;
    if (!focused) cursor_color.a = 70;
    drawCursorAt(ed, font, theme, l, ed.view.cursor, cursor_color);
}

fn inlineValuesAt(ed: *Editor, abs: []const u8, line: usize, buf: []u8) ?[]const u8 {
    if (!ed.options.debug_values) return null;
    return debugging.inlineValues(ed, abs, line, buf);
}

/// How far (in pixels) a gliding scroll still has the text from its place.
fn scrollPx(ed: *Editor, font: *const Font) f32 {
    return @round(ed.view.drawOffset() * font.cell_h);
}

/// The word under the cursor, when its other occurrences should stand out.
fn cursorWord(ed: *Editor, focused: bool) ?[]const u8 {
    if (!focused or !ed.options.cursor_word or ed.ghost != null) return null;
    if (ed.mode != .normal and ed.mode != .operator) return null;
    const t = ed.text();
    const pos = ed.view.cursor;
    if (pos >= t.len() or !search.isWord(t.byteAt(pos))) return null;
    const line = t.lineOf(pos);
    var start = pos;
    var end = pos;
    while (start > t.lineStart(line) and search.isWord(t.byteAt(start - 1))) start -= 1;
    while (end < t.lineEnd(line) and search.isWord(t.byteAt(end))) end += 1;
    // One letter (`i`, `x`) would light up half the file.
    if (end - start < 2) return null;
    return t.slice(start, end);
}

fn todoColor(theme: *const Theme, class: hipatterns.Class) rl.Color {
    return switch (class) {
        .todo => theme.diag_info,
        .fixme => theme.diag_error,
        .hack => theme.diag_warning,
        .note => theme.diff_add,
    };
}

/// A rectangle of height `h` at `y` behind bytes `[a, b)` of the line `bytes`.
fn drawSpan(ed: *Editor, font: *const Font, l: Layout, bytes: []const u8, a: usize, b: usize, y: f32, h: f32, color: rl.Color) void {
    const tab = ed.options.tab_width;
    const c0 = dcol(bytes, a, tab);
    const c1 = @min(dcolEnd(bytes, b, tab), winEnd(l));
    if (c1 <= win_left or c0 >= winEnd(l)) return;
    const start = @max(c0, win_left);
    rect(colX(font, l, start), y, @as(f32, @floatFromInt(c1 - start)) * font.cell_w, h, color);
}

/// "author, 3 days ago · summary" after the end of the line.
fn drawBlame(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, bytes: []const u8, line: usize, y: f32) void {
    var buf: [200]u8 = undefined;
    var ago_buf: [32]u8 = undefined;
    const text = switch (blame.blameLine(ed, line)) {
        .unknown => return,
        .uncommitted => "not committed yet",
        .commit => |c| std.fmt.bufPrint(&buf, "{s}, {s} \u{b7} {s}", .{ c.author, Blame.ago(&ago_buf, state_files.unixNow(ed) - c.time), c.summary }) catch return,
    };
    const end_col = dcol(bytes, bytes.len, ed.options.tab_width) + 4;
    if (end_col < win_left or end_col >= winEnd(l)) return;
    _ = font.drawText(clip(text, winEnd(l) - end_col), colX(font, l, end_col), y, theme.ai_fg);
}

fn rlColor(c: Editor.ColorPicker.Rgba) rl.Color {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = 255 };
}

/// The colour wheel (`SPC l c`), next to the literal it edits: hue around
/// the wheel, saturation from centre to rim, brightness on the bar beside
/// it; the old and new colours, the literal as it will be written, and the
/// keys. In a terminal (no circles there) the three are strips.
fn drawColorPicker(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout) void {
    const p = &(ed.color_picker orelse return);
    if (p.buffer != ed.buffer) return;
    const at = cellPos(ed, font, l, p.start) orelse return;
    const cw = font.cell_w;
    const ch = font.cell_h;
    const tui = gfx.grid != null;
    const wheel_rows: usize = if (tui) 5 else 9;
    // The wheel is as many pixels wide as it is tall.
    const wheel_px = @as(f32, @floatFromInt(wheel_rows)) * ch;
    const wheel_cols: usize = if (tui) 26 else @intFromFloat(@ceil(wheel_px / cw));
    const text_cols = 24;
    const gap: usize = if (tui) 2 else 6;
    const cols = 2 + wheel_cols + gap + text_cols;
    const rows = wheel_rows + 5;
    const box = popupBox(font, theme, l, at.x, at.y, cols, rows);
    const hsv = p.hsv;
    const now = p.color();
    const x0 = box.x + cw * 2;
    const y0 = box.y + ch;

    if (tui) {
        // Strips: each shows its range with the other two as they are.
        const n = wheel_cols;
        const strips = [_]struct { []const u8, f32 }{ .{ "H", hsv.h / 360 }, .{ "S", hsv.s }, .{ "V", hsv.v } };
        for (strips, 0..) |s, row| {
            const y = y0 + @as(f32, @floatFromInt(row * 2)) * ch;
            _ = font.drawText(s[0], box.x + cw * 0.5, y, theme.status_dim);
            for (0..n) |i| {
                const f = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n - 1));
                const c: Editor.ColorPicker.Hsv = switch (row) {
                    0 => .{ .h = f * 359.9, .s = 1, .v = 1 },
                    1 => .{ .h = hsv.h, .s = f, .v = hsv.v },
                    else => .{ .h = hsv.h, .s = hsv.s, .v = f },
                };
                rect(x0 + @as(f32, @floatFromInt(i)) * cw, y, cw, ch, rlColor(Editor.ColorPicker.toRgb(c)));
            }
            const mark: usize = @intFromFloat(@round(s[1] * @as(f32, @floatFromInt(n - 1))));
            font.drawCodepoint(0x25CF, x0 + @as(f32, @floatFromInt(mark)) * cw, y, Theme.contrast(rlColor(now)));
        }
    } else {
        // The wheel: rings of wedges, each its hue and saturation at the
        // current brightness.
        const radius = wheel_px / 2;
        const center: rl.Vector2 = .{ .x = @round(x0 + radius), .y = @round(y0 + radius) };
        const bands = 28;
        const wedges = 72;
        for (0..bands) |band| {
            const inner = radius * @as(f32, @floatFromInt(band)) / bands;
            const outer = radius * @as(f32, @floatFromInt(band + 1)) / bands;
            const s = (@as(f32, @floatFromInt(band)) + 0.5) / bands;
            for (0..wedges) |w| {
                const a0 = @as(f32, @floatFromInt(w)) * 360 / wedges;
                const a1 = a0 + 360.0 / @as(f32, wedges);
                const c = Editor.ColorPicker.toRgb(.{ .h = a0 + 180.0 / @as(f32, wedges), .s = s, .v = hsv.v });
                // A hair of overlap hides the seams between wedges.
                rl.DrawRing(center, @max(inner - 0.5, 0), outer + 0.5, a0 - 0.3, a1 + 0.3, 2, rlColor(c));
            }
        }
        // Where the colour is on it.
        const angle = hsv.h * std.math.pi / 180.0;
        const mark: rl.Vector2 = .{ .x = center.x + @cos(angle) * hsv.s * radius, .y = center.y + @sin(angle) * hsv.s * radius };
        rl.DrawCircleV(mark, 7, .{ .r = 0, .g = 0, .b = 0, .a = 255 });
        rl.DrawCircleV(mark, 6, .{ .r = 255, .g = 255, .b = 255, .a = 255 });
        rl.DrawCircleV(mark, 4, rlColor(now));

        // The brightness bar: this hue and saturation, dark to light.
        const bar_x = x0 + wheel_px + cw * 1.5;
        const bar_w = cw * 2;
        const slices = 48;
        const slice_h = wheel_px / slices;
        for (0..slices) |i| {
            const v = 1 - (@as(f32, @floatFromInt(i)) + 0.5) / slices;
            const c = Editor.ColorPicker.toRgb(.{ .h = hsv.h, .s = hsv.s, .v = v });
            rect(bar_x, y0 + @as(f32, @floatFromInt(i)) * slice_h, bar_w, slice_h + 1, rlColor(c));
        }
        const mark_y = @round(y0 + (1 - hsv.v) * wheel_px);
        rect(bar_x - 3, mark_y - 2, bar_w + 6, 4, .{ .r = 0, .g = 0, .b = 0, .a = 255 });
        rect(bar_x - 2, mark_y - 1, bar_w + 4, 2, .{ .r = 255, .g = 255, .b = 255, .a = 255 });
    }

    // Old and new, the literal, and the numbers.
    const tx = x0 + @as(f32, @floatFromInt(wheel_cols + gap)) * cw;
    rect(tx, y0, cw * 8, ch * 2, rlColor(p.original));
    rect(tx + cw * 8, y0, cw * 8, ch * 2, rlColor(now));
    _ = font.drawText("was", tx + cw * 0.5, y0, Theme.contrast(rlColor(p.original)));
    _ = font.drawText("now", tx + cw * 8.5, y0, Theme.contrast(rlColor(now)));
    var lit_buf: [16]u8 = undefined;
    _ = font.drawText(p.write(&lit_buf), tx, y0 + ch * 3, theme.fg);
    var num_buf: [48]u8 = undefined;
    const numbers = [_]struct { []const u8, []const u8, f32, bool }{
        .{ "hue", "h l", hsv.h, true },
        .{ "saturation", "j k", hsv.s * 100, false },
        .{ "brightness", "J K", hsv.v * 100, false },
        .{ "opacity", "a A", p.alpha * 100, false },
    };
    for (numbers, 0..) |n, i| {
        if (i == 3 and !p.hasAlpha()) continue;
        const y = y0 + ch * @as(f32, @floatFromInt(4 + i));
        var x = font.drawText(n[1], tx, y, theme.whichkey_key);
        x = font.drawText(n[0], x + cw, y, theme.status_dim);
        const value = std.fmt.bufPrint(&num_buf, "{d:.0}{s}", .{ n[2], if (n[3]) "\u{b0}" else "%" }) catch "";
        _ = font.drawText(value, tx + cw * @as(f32, @floatFromInt(text_cols -| (cells(value) + 2))), y, theme.fg);
    }
    // Keys, along the bottom.
    const hints = [_][2][]const u8{ .{ "Enter", "set" }, .{ "y", "copy" }, .{ "r", "reset" }, .{ "Esc", "cancel" }, .{ "5l", "count" } };
    var hx = box.x + cw * 2;
    const hy = box.y + @as(f32, @floatFromInt(rows - 2)) * ch;
    rect(box.x, hy - ch * 0.5, @as(f32, @floatFromInt(cols)) * cw, 1, theme.popup_border);
    for (hints) |h| {
        hx = font.drawText(h[0], hx, hy, theme.whichkey_key);
        hx = font.drawText(h[1], hx + cw, hy, theme.status_dim) + cw * 2;
    }
}

/// Notifications (mini.notify): stacked at the top right, newest lowest,
/// fading out as they expire.
fn drawToasts(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout) void {
    const max_cols = 60;
    var y = font.cell_h;
    for (ed.toasts.items, 0..) |*toast, i| {
        const text = clip(toast.text(), max_cols);
        const cols = cells(text) + 4;
        const w = @as(f32, @floatFromInt(cols)) * font.cell_w;
        const x = l.width - w - font.cell_w;
        if (x < 0 or y + font.cell_h > l.status_y) break;
        // The last half second fades (windows; a terminal has no alpha).
        var alpha: f32 = 1;
        if (!toast.busy and gfx.grid == null) {
            const left_ms = @as(f32, @floatFromInt(@divTrunc(toast.expires.nanoseconds - ed.now.nanoseconds, std.time.ns_per_ms)));
            alpha = std.math.clamp(left_ms / Editor.Toast.fade_ms, 0, 1);
        }
        const accent = if (toast.kind == .err) theme.message_err else if (toast.busy) theme.diag_warning else theme.mode_normal;
        hits.hit(x, y, w, font.cell_h, .{ .toast = i });
        rect(x - 1, y - 1, w + 2, font.cell_h + 2, faded(theme.popup_border, alpha));
        rect(x, y, w, font.cell_h, faded(theme.status_bg, alpha));
        rect(x, y, font.cell_w, font.cell_h, faded(accent, alpha));
        _ = font.drawText(text, x + font.cell_w * 2, y, faded(if (toast.kind == .err) theme.message_err else theme.fg, alpha));
        y += font.cell_h + 4;
    }
}

fn faded(c: rl.Color, alpha: f32) rl.Color {
    var out = c;
    out.a = @intFromFloat(@as(f32, @floatFromInt(c.a)) * alpha);
    return out;
}

/// The screen row of text position `pos` and its visual column, with the
/// column window set to the row it is on (a wrapped line's piece).
fn posRow(ed: *Editor, pos: usize) ?struct { row: usize, col: usize } {
    const t = ed.text();
    const line = t.lineOf(pos);
    const col = row_model.visualCol(ed, line, pos - t.lineStart(line));
    if (!row_model.layered(ed)) {
        unwrappedWindow(ed);
        return .{ .row = row_model.screenRow(ed, line) orelse return null, .col = col };
    }
    var seg_buf: [Editor.max_segments]Editor.Seg = undefined;
    const vis = folding.visibleLine(ed, line);
    const segs = row_model.segments(ed, vis, &seg_buf);
    const k = if (vis == line) row_model.segmentIndex(segs, col) else 0;
    if (inlay.wraps(ed)) {
        win_left = segs[k].start;
        win_right = segs[k].end;
        win_indent = segs[k].indent;
    } else unwrappedWindow(ed);
    const row = row_model.rowOnScreen(ed, .{ .line = vis, .sub = @intCast(row_model.lensRows(ed, vis) + k) }) orelse return null;
    return .{ .row = row, .col = col };
}

fn drawCursorAt(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, pos: usize, color: rl.Color) void {
    const at = posRow(ed, pos) orelse return;
    const row = at.row;
    const col = at.col + if (pos == ed.view.cursor) block_visual.cursorShift(ed) else 0;
    // At the end of a wrapped row the cursor sits at its last cell.
    if (col < win_left or col > winEnd(l) or (col == winEnd(l) and win_right == std.math.maxInt(usize))) return;
    const x = colX(font, l, @min(col, winEnd(l)));
    const y = @as(f32, @floatFromInt(row)) * font.cell_h + scrollPx(ed, font);
    // The terminal's own cursor goes on the focused one (a no-op in a window).
    if (color.a == 255) gfx.cursor(x, y, switch (ed.mode) {
        .insert => .bar,
        .operator => .underline,
        else => .block,
    });
    // In a terminal the real cursor is the focused one, drawn over the cell
    // as it is: painting our block under it too would hand the terminal a
    // cursor-colored cell, and a terminal whose cursor text is "the cell's
    // background" (kitty's `cursor_text_color background`) would then draw
    // the letter in the cursor's own color.
    if (gfx.grid != null and color.a == 255) return;
    switch (ed.mode) {
        .insert => rect(x, y, 2, font.cell_h, color),
        // Half block: an operator is waiting for its motion.
        .operator => rect(x, y + font.cell_h / 2, font.cell_w, font.cell_h / 2, color),
        .normal, .picker, .picker_normal, .visual, .search => {
            rect(x, y, font.cell_w, font.cell_h, color);
            // Redraw the character under the block in the contrasting color.
            const t = ed.text();
            if (pos < t.lineEnd(t.lineOf(pos)) and col == at.col) {
                var it = Font.Utf8Lossy{ .bytes = t.slice(pos, @min(pos + 4, t.len())) };
                if (it.next()) |cp| {
                    if (cp != '\t' and cp != ' ') font.drawCodepoint(cp, x, y, theme.cursor_text);
                }
            }
        },
    }
}

fn drawStatus(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout) void {
    const y = l.status_y;
    rect(0, y, l.width, font.cell_h, theme.status_bg);

    // Mode pill.
    const mode_name, const mode_color = if (ed.window.term != null and ed.popup == null) .{ " TERM ", theme.mode_insert } else if (ed.popup) |pp| switch (pp) {
        .shell => .{ " TERM ", theme.mode_insert },
        .run => .{ " RUN ", theme.mode_insert },
    } else switch (ed.mode) {
        .normal => .{ " NORMAL ", theme.mode_normal },
        .insert => .{ " INSERT ", theme.mode_insert },
        .picker => .{ " PICKER ", theme.mode_picker },
        .picker_normal => .{ " PICKER ", theme.mode_normal },
        .visual => if (ed.visual_block) .{ " V-BLOCK ", theme.mode_visual } else if (ed.visual_line) .{ " V-LINE ", theme.mode_visual } else .{ " VISUAL ", theme.mode_visual },
        .operator => .{ " NORMAL ", theme.mode_normal },
        .search => switch (if (ed.search_prompt) |sp| sp.kind else .search) {
            .search => .{ " SEARCH ", theme.mode_visual },
            .snipe => .{ " SNIPE ", theme.mode_visual },
            .select_in => .{ " SELECT ", theme.mode_visual },
            .rename => .{ " RENAME ", theme.mode_insert },
            .replace => .{ " REPLACE ", theme.mode_insert },
            .git_commit, .git_remote => .{ " GIT ", theme.mode_insert },
            .run_on_save => .{ " RUN ", theme.mode_insert },
            .new_file, .save_as, .rename_file, .copy_file, .new_pad, .rename_pad => .{ " FILE ", theme.mode_insert },
            .browse_new_folder, .browse_new_file, .browse_rename, .browse_move => .{ " FILE ", theme.mode_insert },
        },
    };
    rect(0, y, @as(f32, @floatFromInt(mode_name.len)) * font.cell_w, font.cell_h, mode_color);
    var x = font.drawText(mode_name, 0, y, theme.mode_text);

    // The search prompt, the latest message, or the file name.
    x += font.cell_w;
    if (ed.search_prompt != null and !ed.search_prompt.?.kind.boxed()) {
        const sp = &ed.search_prompt.?;
        const label = switch (sp.kind) {
            .search => if (sp.forward) "/" else "?",
            .snipe => "snipe › ",
            .select_in => "in selection › ",
            else => "",
        };
        x = font.drawText(label, x, y, theme.status_dim);
        x = font.drawText(sp.input.items(), x, y, theme.fg);
        if (gfx.grid == null) rect(x, y + 2, 2, font.cell_h - 4, theme.cursor);
        gfx.cursor(x, y, .bar);
    } else if (ed.message.len > 0) {
        const color = if (ed.message.kind == .err) theme.message_err else theme.message_info;
        x = font.drawText(ed.message.text(), x, y, color);
    } else {
        // "project  path/in/project"
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (ed.buffer.project) |p| {
            x = font.drawText(p.name(), x, y, theme.whichkey_group);
            x += font.cell_w * 2;
        }
        x = font.drawText(projectPath(ed, &path_buf), x, y, theme.status_fg);
        if (ed.buffer.hex) x = font.drawText(" [hex]", x, y, theme.whichkey_group);
        if (ed.buffer.modified) x = font.drawText(" [+]", x, y, theme.status_fg);
    }

    // Right side: what's going on and the position, e.g. "[2/3]  12:5  40%".
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    writeRight(ed, &w) catch {};
    const right = w.buffered();
    const right_x = l.width - @as(f32, @floatFromInt(char_width.ofText(right) + 1)) * font.cell_w;
    _ = font.drawText(right, right_x, y, theme.status_dim);

    // Middle: the last keys pressed, a `-` after them while a command is half
    // typed. Left out when the two sides leave no room for it.
    var keys_buf: [64]u8 = undefined;
    var kw: std.Io.Writer = .fixed(&keys_buf);
    keys.formatSequenceDisplay(ed.recent_keys[0..ed.recent_len], &kw) catch {};
    if (code_motion.showcmdKeys(ed).len > 0) kw.writeByte('-') catch {};
    const typed = kw.buffered();
    if (typed.len == 0) return;
    const cols: usize = @intFromFloat(l.width / font.cell_w);
    const n = char_width.ofText(typed);
    const mid_x = @as(f32, @floatFromInt((cols -| n) / 2)) * font.cell_w;
    if (mid_x < x + font.cell_w * 2 or mid_x + @as(f32, @floatFromInt(n)) * font.cell_w > right_x - font.cell_w * 2) return;
    _ = font.drawText(typed, mid_x, y, theme.status_dim);
}

/// A half-typed combo after a pause: every key that can come next, in a
/// box over the bottom right corner, in columns when there are many.
fn drawKeyHints(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout) void {
    if (!Editor.key_hints.shown(ed)) return;
    var buf: [128]Editor.key_hints.Row = undefined;
    const rows = Editor.key_hints.rows(ed, &buf);
    if (rows.len == 0) return;
    var key_w: usize = 1;
    var label_w: usize = 1;
    for (rows) |*r| {
        key_w = @max(key_w, cells(r.keyText()));
        label_w = @max(label_w, cells(r.label) + @intFromBool(r.group));
    }
    label_w = @min(label_w, 28);
    const gap = 3;
    const col_w = key_w + 2 + label_w;
    const screen_cols: usize = @intFromFloat(l.width / font.cell_w);
    const max_rows = @max(@as(usize, @intFromFloat(l.status_y / font.cell_h)) -| 2, 1);
    // Up to 10 rows a column, as many columns as fit, then taller.
    var ncols = @max((rows.len + 9) / 10, 1);
    const fit = @max((screen_cols -| 4 + gap) / (col_w + gap), 1);
    ncols = @min(ncols, fit);
    const nrows = @min((rows.len + ncols - 1) / ncols, max_rows);
    const box_cols = ncols * col_w + (ncols - 1) * gap + 2;
    const w = @as(f32, @floatFromInt(box_cols)) * font.cell_w;
    const h = @as(f32, @floatFromInt(nrows)) * font.cell_h;
    const x0 = @max(l.width - w - font.cell_w, 0);
    const y0 = @max(l.status_y - h - font.cell_h, 0);
    rect(x0 - 1, y0 - 1, w + 2, h + 2, theme.popup_border);
    rect(x0, y0, w, h, theme.popup_bg);
    hits.hit(x0, y0, w, h, .inside);
    for (rows, 0..) |*r, i| {
        const col = i / nrows;
        if (col >= ncols) break;
        const x = x0 + @as(f32, @floatFromInt(1 + col * (col_w + gap))) * font.cell_w;
        const y = y0 + @as(f32, @floatFromInt(i % nrows)) * font.cell_h;
        // A click types its key.
        if (r.ev) |ev| hits.hit(x, y, @as(f32, @floatFromInt(col_w)) * font.cell_w, font.cell_h, .{ .keys = .one(ev) });
        _ = font.drawText(r.keyText(), x, y, theme.whichkey_key);
        var lx = x + @as(f32, @floatFromInt(key_w + 2)) * font.cell_w;
        if (r.group) lx = font.drawText("+", lx, y, theme.whichkey_group);
        _ = font.drawText(clip(r.label, label_w - @intFromBool(r.group)), lx, y, if (r.group) theme.whichkey_group else theme.whichkey_command);
    }
}

/// The current file's path inside its project (else as the buffer has it).
fn projectPath(ed: *Editor, buf: []u8) []const u8 {
    const b = ed.buffer;
    const path = b.path orelse return b.displayName();
    const p = b.project orelse return path;
    const abs = if (std.fs.path.isAbsolute(path)) path else std.fmt.bufPrint(buf, "{s}/{s}", .{ ed.cwd, path }) catch return path;
    if (abs.len > p.root.len + 1 and std.mem.startsWith(u8, abs, p.root) and abs[p.root.len] == '/') return abs[p.root.len + 1 ..];
    return path;
}

fn writeRight(ed: *Editor, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (ed.macro_register) |r| try w.print("recording @{c}   ", .{r});
    // The conversation at work with its panel hidden: it shows here.
    if (ed.chat) |c| if (!ed.chat_panel.shown) switch (c.state) {
        .idle => {},
        .working => try w.print("{s} working…   ", .{c.backend.title()}),
        .asking => try w.print("{s} asks: SPC a a   ", .{c.backend.title()}),
    };
    if (ed.cursors_placing) {
        try w.print("placing: {d} cursors (qp here)   ", .{ed.cursors.items.len});
    } else if (ed.cursors.items.len > 0) try w.print("{d} cursors   ", .{ed.cursors.items.len + 1});
    // A completion asked for by hand: who is asked, or whose is on show.
    var fill_buf: [64]u8 = undefined;
    const filling = Editor.ai_fill.indicator(ed, &fill_buf);
    if (filling.len > 0) try w.print("{s}   ", .{filling});
    // Insert mode's Ctrl-v / Ctrl-k waiting for its keys.
    var pending_buf: [16]u8 = undefined;
    const waiting = Editor.insert_keys.indicator(ed, &pending_buf);
    if (waiting.len > 0) try w.print("{s}   ", .{waiting});
    // (A float's own text, not one of the buffers, has no place among them.)
    if (ed.buffers.items.len > 1) if (formatting.listIndex(ed, ed.buffer)) |i| try w.print("[{d}/{d}]  ", .{ i + 1, ed.buffers.items.len });

    const line = ed.cursorLine();
    const total = ed.text().lineCount();
    if (ed.ghost) |g| if (ed.buffer.compare == .none) {
        const h = row_model.ghostHunk(ed, g.line);
        if (h) |hh| try w.print("HEAD:{d}  ", .{hh.old_start + g.k + 1});
    };
    try w.print("{d}:{d}  ", .{ line + 1, ed.cursorCol() + 1 });
    if (total <= 1) try w.writeAll("All ") else try w.print("{d: >3}% ", .{line * 100 / (total - 1)});
}

/// Highlights the part of `line` inside the visual selection.
fn drawSelection(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, sel: operators.Range, line: usize, y: f32) void {
    drawRange(ed, font, l, sel, line, y, theme.selection_bg);
}

/// The block's columns on `line`, past the end of a short line too: the
/// rectangle keeps its shape (`$` blocks stop at each line's end).
fn drawBlockRow(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, b: block_visual.Block, line: usize, y: f32) void {
    const bytes = ed.text().lineSlice(line);
    const end_of_line = dcol(bytes, bytes.len, ed.options.tab_width) + 1;
    const c1 = if (b.right == std.math.maxInt(usize)) end_of_line else b.right;
    if (c1 <= b.left) return;
    const end = @min(c1, winEnd(l));
    const start = @max(b.left, win_left);
    if (end <= start) return;
    rect(colX(font, l, start), y, @as(f32, @floatFromInt(end - start)) * font.cell_w, font.cell_h, theme.selection_bg);
}

/// Colors the part of `line` inside `sel`.
fn drawRange(ed: *Editor, font: *const Font, l: Layout, sel: operators.Range, line: usize, y: f32, color: rl.Color) void {
    const t = ed.text();
    const ls = t.lineStart(line);
    const le = t.lineEnd(line);
    // Linewise ranges stop before the last line's break; still highlight it.
    const sel_end = if (sel.linewise) t.lineEnd(t.lineOf(sel.end)) + 1 else sel.end;
    if (sel_end <= ls or sel.start > le) return;
    const tab = ed.options.tab_width;
    const bytes = t.lineSlice(line);
    const c0 = dcol(bytes, @max(sel.start, ls) - ls, tab);
    // Selecting past the end of the line covers one extra cell for the break.
    const c1 = if (sel_end > le) dcol(bytes, bytes.len, tab) + 1 else dcolEnd(bytes, sel_end - ls, tab);
    // On a wrapped line's row: the part of the range on that row (the line
    // break's extra cell goes on its last row).
    const end = @min(c1, winEnd(l));
    if (end <= win_left or c0 >= winEnd(l)) return;
    const x0 = colX(font, l, @max(c0, win_left));
    const w = @as(f32, @floatFromInt(end - @max(c0, win_left))) * font.cell_w;
    rect(x0, y, w, font.cell_h, color);
}

/// Background for every match of the active search on `line`; the match
/// under the cursor is brighter.
fn drawSearchMatches(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, line: usize, y: f32) void {
    const t = ed.text();
    const ls = t.lineStart(line);
    const at_cursor: ?usize = if (ed.ghost == null and ed.view.cursor >= ls) ed.view.cursor - ls else null;
    drawMatchesIn(ed, font, theme, l, t.lineSlice(line), at_cursor, y);
}

/// Search match backgrounds in `bytes` (a text or ghost line); the match
/// starting at `cursor_col` is brighter.
fn drawMatchesIn(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, bytes: []const u8, cursor_col: ?usize, y: f32) void {
    const pattern = row_search.searchPattern(ed) orelse return;
    if (pattern.needle.len == 0) return;
    const tab = ed.options.tab_width;
    var i: usize = 0;
    while (pattern.forward(bytes, i)) |m| : (i = m + 1) {
        const c0 = dcol(bytes, m, tab);
        const c1 = dcolEnd(bytes, m + (pattern.matchLen(bytes, m) orelse continue), tab);
        if (c1 <= win_left or c0 >= winEnd(l)) continue;
        const start = @max(c0, win_left);
        const x = colX(font, l, start);
        const w = @as(f32, @floatFromInt(@min(c1, winEnd(l)) - start)) * font.cell_w;
        const current = cursor_col != null and cursor_col.? == m;
        rect(x, y, w, font.cell_h, if (current) theme.search_current else theme.search_match);
    }
}

/// The text just yanked, lit and fading.
fn drawYankFlash(ed: *Editor, font: *const Font, _: *const Theme, l: Layout, line: usize, y: f32) void {
    const f = ed.yank_flash orelse return;
    if (f.buffer != ed.buffer) return;
    const t = ed.text();
    const ls = t.lineStart(line);
    const le = t.lineEnd(line);
    if (f.end < ls or f.start > le or f.start >= t.len() and !f.linewise) return;
    const bytes = t.lineSlice(line);
    const tab = ed.options.tab_width;
    const from = if (f.linewise) 0 else (if (f.start > ls) f.start - ls else 0);
    const to = if (f.linewise) bytes.len else @min(f.end -| ls, bytes.len);
    const c0 = dcol(bytes, from, tab);
    // An empty line, or one whose break is yanked, still shows a cell.
    const c1 = @max(dcolEnd(bytes, to, tab), c0 + 1);
    if (c1 <= win_left or c0 >= winEnd(l)) return;
    const start = @max(c0, win_left);
    const x = colX(font, l, start);
    const w = @as(f32, @floatFromInt(@min(c1, winEnd(l)) - start)) * font.cell_w;
    // Yellow on any theme, see-through enough to read the text under it.
    const alpha: u8 = @intFromFloat(140 * f.strength(ed.now));
    rect(x, y, w, font.cell_h, .{ .r = 255, .g = 214, .b = 51, .a = alpha });
}

fn diagColor(theme: *const Theme, sev: Lsp.Severity) rl.Color {
    return switch (sev) {
        .err => theme.diag_error,
        .warning => theme.diag_warning,
        .info => theme.diag_info,
        .hint => theme.diag_hint,
    };
}

const max_ligature_line = 1024;

/// A line's ligatures as drawn (per codepoint: a glyph, or 0 for its own):
/// one with the cursor in it is drawn as its characters (as kitty's
/// `disable_ligatures cursor`), and so is one whose cells don't sit side by
/// side (a tab, an inlay hint or a suggestion inside it).
fn drawnLigatures(font: *const Font, bytes: []const u8, hints: []const inlay.LineHint, ghost_at: usize, ghost_cells: usize, cursor_off: ?usize, out: *[max_ligature_line]u16) ?[]const u16 {
    const shaped = font.ligatures(bytes) orelse return null;
    if (shaped.len > out.len) return null;
    const ligs = out[0..shaped.len];
    @memcpy(ligs, shaped);
    // Runs of substituted glyphs, kept or not as a whole.
    var it = Font.Utf8Lossy{ .bytes = bytes };
    var run_start: ?usize = null;
    var run_shift: usize = 0;
    var keep = true;
    var i: usize = 0;
    while (true) : (i += 1) {
        const off = it.i;
        const cp = it.next();
        const in_run = cp != null and ligs[i] != 0;
        if (!in_run) {
            if (run_start) |rs| if (!keep) @memset(ligs[rs..i], 0);
            run_start = null;
            if (cp == null) break;
            continue;
        }
        const shift = (if (off >= ghost_at) ghost_cells else 0) + inlay.hintShift(hints, off);
        if (run_start == null) {
            run_start = i;
            run_shift = shift;
            keep = true;
        }
        if (cp.? == '\t' or shift != run_shift) keep = false;
        if (cursor_off) |c| if (c >= off and c < it.i) {
            keep = false;
        };
    }
    return ligs;
}

/// Underlines each diagnostic's range on `line` and shows the first message
/// after the end of the line.
fn drawDiagnostics(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, line: usize, y: f32, last_piece: bool) void {
    const t = ed.text();
    const bytes = t.lineSlice(line);
    const tab = ed.options.tab_width;
    var on_buf: [16]*const Lsp.Diagnostic = undefined;
    for (row_model.diagnosticsOn(ed, line, null, &on_buf)) |d| {
        const end_byte = if (d.end_line == d.line) @max(d.end_col, d.col + 1) else bytes.len;
        const c0 = dcol(bytes, @min(d.col, bytes.len), tab);
        const c1 = @min(@max(dcolEnd(bytes, @min(end_byte, bytes.len), tab), c0 + 1), winEnd(l));
        if (c1 <= win_left or c0 >= winEnd(l)) continue;
        const x = colX(font, l, @max(c0, win_left));
        const w = @as(f32, @floatFromInt(c1 - @max(c0, win_left))) * font.cell_w;
        gfx.squiggle(x, y + font.cell_h, w, diagColor(theme, d.severity));
    }
    // Virtual text: the most severe message, after the line (and on rows
    // under it, for what doesn't fit).
    if (!last_piece) return;
    var seg_buf: [Editor.max_segments]Editor.Seg = undefined;
    const d = row_model.diagText(ed, line, row_model.segments(ed, line, &seg_buf)) orelse return;
    drawDiagPiece(font, theme, l, d, 0, y);
}

/// Piece `k` of a diagnostic message: 0 after the line's text, then a row
/// each under it.
fn drawDiagPiece(font: *const Font, theme: *const Theme, l: Layout, d: row_model.DiagText, k: usize, y: f32) void {
    if (d.pointer and k > 0) return drawPointerPiece(font, theme, l, d, k, y);
    const piece = d.pieces[k];
    if (piece.len == 0) return;
    const col = if (k == 0) d.first_col else d.col;
    if (col >= l.cols) return;
    var color = diagColor(theme, d.severity);
    color.a = 200;
    _ = font.drawText(clip(piece, l.cols - col), l.text_x + @as(f32, @floatFromInt(col)) * font.cell_w, y, color);
}

/// Row `k` under the cursor's line: `│` for each diagnostic still to come
/// (left of this one), then this one's `└─` (on its first row) and text.
fn drawPointerPiece(font: *const Font, theme: *const Theme, l: Layout, d: row_model.DiagText, k: usize, y: f32) void {
    const mine = d.row_of[k];
    const shade = struct {
        fn f(t: *const Theme, s: Lsp.Severity) rl.Color {
            var c = diagColor(t, s);
            c.a = 200;
            return c;
        }
    }.f;
    for (mine + 1..d.ndiags) |j| {
        if (d.cols[j] < l.cols) _ = font.drawText("│", l.text_x + @as(f32, @floatFromInt(d.cols[j])) * font.cell_w, y, shade(theme, d.sevs[j]));
    }
    const col = d.cols[mine];
    if (col >= l.cols) return;
    const color = shade(theme, d.sevs[mine]);
    if (d.first_of[k]) _ = font.drawText(clip("└─", l.cols - col), l.text_x + @as(f32, @floatFromInt(col)) * font.cell_w, y, color);
    if (col + 3 >= l.cols) return;
    _ = font.drawText(clip(d.pieces[k], l.cols - col - 3), l.text_x + @as(f32, @floatFromInt(col + 3)) * font.cell_w, y, color);
}

/// The first `cells` codepoints of `s`.
fn clip(s: []const u8, max_cells: usize) []const u8 {
    var it = Font.Utf8Lossy{ .bytes = s };
    var n: usize = 0;
    while (n < max_cells) : (n += 1) _ = it.next() orelse return s;
    return s[0..it.i];
}

/// Screen position of a text position, if visible.
fn cellPos(ed: *Editor, font: *const Font, l: Layout, pos: usize) ?struct { x: f32, y: f32 } {
    const at = posRow(ed, pos) orelse return null;
    if (at.row >= l.rows or at.col < win_left) return null;
    return .{
        .x = colX(font, l, @min(at.col, winEnd(l))),
        .y = @as(f32, @floatFromInt(at.row)) * font.cell_h,
    };
}

/// A bordered box of `rows` x `cols` cells next to the line at `anchor_y`:
/// below it if there is room, else above. Returns its top-left.
const BoxAt = struct { x: f32, y: f32 };

fn popupBox(font: *const Font, theme: *const Theme, l: Layout, x0: f32, anchor_y: f32, cols: usize, rows: usize) BoxAt {
    return popupBoxUnder(font, theme, l, x0, anchor_y, 0, cols, rows);
}

/// `popupBox`, below the line at `anchor_y` and `gap` more (room for
/// another popup there), else above the line.
fn popupBoxUnder(font: *const Font, theme: *const Theme, l: Layout, x0: f32, anchor_y: f32, gap: f32, cols: usize, rows: usize) BoxAt {
    const w = @as(f32, @floatFromInt(cols)) * font.cell_w;
    const h = @as(f32, @floatFromInt(rows)) * font.cell_h;
    const below = anchor_y + font.cell_h + gap;
    const y = if (below + h <= l.status_y) below else @max(anchor_y - h, 0);
    const x = @max(@min(x0, l.width - w - 1), 0);
    rect(x - 1, y - 1, w + 2, h + 2, theme.popup_border);
    rect(x, y, w, h, theme.popup_bg);
    return .{ .x = x, .y = y };
}

fn drawHover(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout) void {
    const text = ed.hover orelse return;
    const at = cellPos(ed, font, l, ed.view.cursor) orelse return;
    // Markdown fences are noise in a plain-text box.
    var lines: [24][]const u8 = undefined;
    var n: usize = 0;
    var width: usize = 1;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "```")) continue;
        if (n == lines.len) break;
        lines[n] = line;
        n += 1;
        width = @max(width, cells(line));
    }
    while (n > 0 and std.mem.trim(u8, lines[n - 1], " ").len == 0) n -= 1;
    if (n == 0) return;
    const cols = @min(width + 2, 80);
    const box = popupBox(font, theme, l, at.x, at.y, cols, n);
    for (lines[0..n], 0..) |line, i| {
        _ = font.drawText(clip(line, cols - 2), box.x + font.cell_w, box.y + @as(f32, @floatFromInt(i)) * font.cell_h, theme.fg);
    }
}

/// The diagnostics the mouse rests on, whole, in a box by it.
fn drawDiagHover(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout) void {
    if (ed.hover != null) return;
    var found: [4]*const Lsp.Diagnostic = undefined;
    // The mouse's (the cursor line's are rows under it: row_model.diagText).
    const diags = borders.hoveredDiagnostics(ed, &found);
    if (diags.len == 0) return;
    const x0 = l.text_x + @as(f32, @floatFromInt(ed.mouse_hover.?.col)) * font.cell_w;
    const y0 = @as(f32, @floatFromInt(ed.mouse_hover.?.row)) * font.cell_h;
    // Rows: each message word-wrapped, a bullet in its colour first.
    const max_cols: usize = @max(@min(l.cols -| 4, 80), 20);
    const Piece = struct { text: []const u8, diag: usize, first: bool };
    var pieces: [32]Piece = undefined;
    var n: usize = 0;
    var width: usize = 1;
    for (diags, 0..) |d, di| {
        var rest = std.mem.trim(u8, d.message, " \t\r\n");
        var first = true;
        while (rest.len > 0 and n < pieces.len) {
            const p = row_model.wrapPiece(rest, max_cols - 2);
            pieces[n] = .{ .text = p[0], .diag = di, .first = first };
            width = @max(width, cells(p[0]));
            n += 1;
            rest = p[1];
            first = false;
        }
    }
    if (n == 0) return;
    const cols = width + 4;
    const box = popupBox(font, theme, l, x0, y0, cols, n);
    for (pieces[0..n], 0..) |p, i| {
        const y = box.y + @as(f32, @floatFromInt(i)) * font.cell_h;
        if (p.first) _ = font.drawText("●", box.x + font.cell_w, y, diagColor(theme, diags[p.diag].severity));
        _ = font.drawText(p.text, box.x + 3 * font.cell_w, y, theme.fg);
    }
}

/// The rows signature help takes under the cursor line: its signature,
/// and its documentation's first line.
fn signatureRows(ed: *const Editor) usize {
    const sig = ed.signature orelse return 0;
    return if (sig.doc.len > 0) 2 else 1;
}

/// Signature help, as virtual lines under the cursor line (the text below
/// moves down for them, so nothing is covered): the call's signature with
/// the current parameter highlighted, then its documentation's first line.
/// `x`: where the call is; `y`: the first row's.
fn drawSignatureRows(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, x0: f32, y: f32) void {
    const sig = ed.signature orelse return;
    const max_cols: usize = @min(@as(usize, @intFromFloat(l.width / font.cell_w)) -| 4, 100);
    const label_cells = cells(sig.label);
    // Long signatures: show the window around the current parameter.
    var skip: usize = 0;
    if (label_cells > max_cols) {
        const param_end_cells = cells(sig.label[0..sig.param_end]);
        if (param_end_cells + 2 > max_cols) skip = param_end_cells + 2 - max_cols;
    }
    const shown_cells = @min(label_cells - skip, max_cols);
    const doc_cells = @min(cells(sig.doc), max_cols);
    const cols = @max(shown_cells, doc_cells) + 2;
    const w = @as(f32, @floatFromInt(cols)) * font.cell_w;
    const h = @as(f32, @floatFromInt(signatureRows(ed))) * font.cell_h;
    const x = @max(@min(x0, l.width - w - 1), l.text_x);
    rect(x, y, w, h, theme.popup_bg);

    var cx = x + font.cell_w;
    var it = Font.Utf8Lossy{ .bytes = sig.label };
    var n: usize = 0;
    while (true) : (n += 1) {
        const offset = it.i;
        const cp = it.next() orelse break;
        if (n < skip) continue;
        if (n - skip >= shown_cells) break;
        const in_param = offset >= sig.param_start and offset < sig.param_end;
        if (in_param) rect(cx, y + font.cell_h - 2, font.cell_w, 1, theme.whichkey_key);
        if (cp != ' ') font.drawCodepoint(cp, cx, y, if (in_param) theme.whichkey_key else theme.fg);
        cx += font.cell_w;
    }
    if (sig.doc.len > 0) _ = font.drawText(clip(sig.doc, max_cols), x + font.cell_w, y + font.cell_h, theme.status_dim);
}

/// `sig_below`: the height signature help takes under the cursor line (the
/// list goes below it).
fn drawCompletion(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, sig_below: f32) void {
    const c = completion_ops.completionShown(ed) orelse return;
    // Under the name being typed (not the `.` before it, when the server's
    // edit starts there).
    const at = cellPos(ed, font, l, @min(c.word_start + c.lead, ed.view.cursor)) orelse return;
    const max_rows = 10;
    const rows = @min(c.shown.items.len, max_rows);
    // Scroll so the selection is visible.
    const first = if (c.selected >= max_rows) c.selected + 1 - max_rows else 0;
    var label_w: usize = 1;
    var detail_w: usize = 0;
    for (c.shown.items[first .. first + rows]) |i| {
        label_w = @max(label_w, cells(c.items[i].label));
        detail_w = @max(detail_w, cells(c.items[i].detail));
    }
    label_w = @min(label_w, 40);
    detail_w = @min(detail_w, 40);
    const cols = label_w + (if (detail_w > 0) detail_w + 2 else 0) + 2;
    const box = popupBoxUnder(font, theme, l, at.x - font.cell_w, at.y, sig_below, cols, rows);
    hits.scrollArea(box.x, box.y, @as(f32, @floatFromInt(cols)) * font.cell_w, @as(f32, @floatFromInt(rows)) * font.cell_h, .completion);
    for (c.shown.items[first .. first + rows], first..) |i, row| {
        const item = c.items[i];
        const y = box.y + @as(f32, @floatFromInt(row - first)) * font.cell_h;
        hits.hit(box.x, y, @as(f32, @floatFromInt(cols)) * font.cell_w, font.cell_h, .{ .completion = row });
        if (row == c.selected) {
            rect(box.x, y, @as(f32, @floatFromInt(cols)) * font.cell_w, font.cell_h, theme.selection_bg);
        }
        _ = font.drawText(clip(item.label, label_w), box.x + font.cell_w, y, theme.fg);
        if (item.detail.len > 0) {
            const dx = box.x + @as(f32, @floatFromInt(label_w + 3)) * font.cell_w;
            _ = font.drawText(clip(item.detail, detail_w), dx, y, theme.status_dim);
        }
    }
    drawCompletionDoc(c, font, theme, l, box.x, box.y, cols);
}

/// The selected suggestion's documentation, beside the list (on the side
/// with room for it; none when neither has).
fn drawCompletionDoc(c: *Completion, font: *const Font, theme: *const Theme, l: Layout, list_x: f32, list_y: f32, list_cols: usize) void {
    const text = c.docText();
    if (text.len == 0) return;
    const max_rows = 16;
    var lines: [max_rows][]const u8 = undefined;
    var n: usize = 0;
    var width: usize = 1;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (n == lines.len) {
            lines[n - 1] = "…";
            break;
        }
        lines[n] = line;
        n += 1;
        width = @max(width, cells(line));
    }
    const cols = @min(width, Completion.doc_cols) + 2;
    const w = @as(f32, @floatFromInt(cols)) * font.cell_w;
    const h = @as(f32, @floatFromInt(n)) * font.cell_h;
    const list_w = @as(f32, @floatFromInt(list_cols)) * font.cell_w;
    const right = list_x + list_w + 2;
    const x = if (right + w + 1 <= l.width) right else if (list_x - w - 2 >= 0) list_x - w - 2 else return;
    // Kept on the screen when the list is near the bottom.
    const y = @max(@min(list_y, l.status_y - h - 1), 0);
    rect(x - 1, y - 1, w + 2, h + 2, theme.popup_border);
    rect(x, y, w, h, theme.popup_bg);
    for (lines[0..n], 0..) |line, i| {
        _ = font.drawText(clip(line, cols - 2), x + font.cell_w, y + @as(f32, @floatFromInt(i)) * font.cell_h, theme.fg);
    }
}

/// A ghost line: an old HEAD line of a git hunk, shown inline (read-only).
fn drawGhostRow(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, line: usize, k: u32, y: f32) void {
    // Side by side: a blank row where the other side has a line.
    if (ed.buffer.compare != .none) {
        // (From the second cell: the first is the window's left border.)
        rect(font.cell_w, y, l.width - font.cell_w, font.cell_h, theme.fold_bg);
        if (ed.ghost) |g| if (g.line == line and g.k == k) rect(font.cell_w, y, l.width - font.cell_w, font.cell_h, theme.cursorline_bg);
        return;
    }
    rect(0, y, l.width, font.cell_h, theme.ghost_bg);
    if (ed.ghost) |g| {
        // A visual selection of ghost lines.
        if (ed.mode == .visual and g.line == line) if (g.anchor) |a| {
            if (k >= @min(a, g.k) and k <= @max(a, g.k)) rect(l.text_x, y, l.width - l.text_x, font.cell_h, theme.selection_bg);
        };
        if (g.line == line and g.k == k and ed.mode != .visual) rect(0, y, l.width, font.cell_h, theme.ghost_current_bg);
    }
    const sign_x = @as(f32, @floatFromInt(l.gutter_cols - 2)) * font.cell_w;
    _ = font.drawText("-", sign_x, y, theme.ghost_fg);
    if (ed.search_highlight) {
        const on_it: ?usize = if (ed.ghost) |g| (if (g.line == line and g.k == k) g.col else null) else null;
        drawMatchesIn(ed, font, theme, l, row_model.ghostText(ed, line, k), on_it, y);
    }
    rect(0, y, 3, font.cell_h, theme.diff_delete);
    const text = row_model.ghostText(ed, line, k);
    var it = Font.Utf8Lossy{ .bytes = text };
    var col: usize = 0;
    const left = ed.view.left;
    while (it.next()) |cp| {
        const next_col = if (cp == '\t') motions.nextTabStop(col, ed.options.tab_width) else col + char_width.of(cp);
        defer col = next_col;
        if (next_col <= left) continue;
        if (col >= left + l.cols) break;
        if (cp == '\t' or cp == ' ') continue;
        font.drawCodepoint(cp, l.text_x + @as(f32, @floatFromInt(col - left)) * font.cell_w, y, theme.ghost_fg);
    }
}

fn drawGhostCursor(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, g: Editor.GhostCursor) void {
    const row = row_model.rowOnScreen(ed, .{ .line = g.line, .ghost = g.k }) orelse return;
    const text = row_model.ghostText(ed, g.line, g.k);
    const col = motions.displayCol(text, @min(g.col, text.len), ed.options.tab_width);
    if (col < ed.view.left or col >= ed.view.left + l.cols) return;
    const x = l.text_x + @as(f32, @floatFromInt(col - ed.view.left)) * font.cell_w;
    const y = @as(f32, @floatFromInt(row)) * font.cell_h + scrollPx(ed, font);
    rect(x, y, font.cell_w, font.cell_h, theme.cursor);
    if (g.col < text.len) {
        var it = Font.Utf8Lossy{ .bytes = text[g.col..] };
        if (it.next()) |cp| if (cp != ' ' and cp != '\t') font.drawCodepoint(cp, x, y, theme.cursor_text);
    }
}

/// Whether `line` is one of a change's (of the buffer's diff).
fn changedLine(ed: *const Editor, line: usize) bool {
    const g = ed.buffer.git orelse return false;
    for (g.hunks.items) |hunk| {
        if (hunk.new_start > line) break;
        if (line < hunk.new_start + hunk.new_count) return true;
    }
    return false;
}

/// `a` with `share` of `b` in it (a tint that is a colour of its own, as
/// the terminal needs).
fn mix(a: rl.Color, b: rl.Color, share: f32) rl.Color {
    const f = struct {
        fn ch(x: u8, y: u8, s: f32) u8 {
            return @intFromFloat(@round(@as(f32, @floatFromInt(x)) * (1 - s) + @as(f32, @floatFromInt(y)) * s));
        }
    }.ch;
    return .{ .r = f(a.r, b.r, share), .g = f(a.g, b.g, share), .b = f(a.b, b.b, share), .a = 255 };
}

/// Gutter bar for git changes: green added, yellow changed; with ghost lines
/// off, a red tick where lines were deleted. (Side by side: the old side's
/// lines are red, the new side's green.)
fn drawGitSign(ed: *Editor, theme: *const Theme, line: usize, y: f32, h: f32) void {
    const g = ed.buffer.git orelse return;
    if (ed.buffer.compare != .none) {
        if (changedLine(ed, line)) rect(0, y, 3, h, if (ed.buffer.compare == .old) theme.diff_delete else theme.diff_add);
        return;
    }
    for (g.hunks.items) |hunk| {
        if (hunk.new_start > line + 1) break;
        if (hunk.new_count > 0 and line >= hunk.new_start and line < hunk.new_start + hunk.new_count) {
            rect(0, y, 3, h, if (hunk.old_count == 0) theme.diff_add else theme.diff_change);
            return;
        }
        if (hunk.new_count == 0 and !ed.options.ghost_lines and hunk.new_start == line) {
            rect(0, y, 8, 3, theme.diff_delete);
            return;
        }
    }
}

test "terminal mode: the focused cursor's cell keeps its colors" {
    // The terminal draws its own cursor over the cell; a cursor-colored
    // cell under it turns `cursor_text_color background` into blue on blue.
    const Grid = @import("../tui/Grid.zig");
    const gpa = std.testing.allocator;
    var ed = try Editor.init(gpa, std.testing.io);
    defer ed.deinit();
    try ed.text().insert(gpa, 0, "hello\n");
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 40, 10);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const theme = Theme.get(ed.theme_index);
    const l = prepare(&ed, &font, 40 * Grid.cell_w, 10 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    const cur = grid.cursor orelse return error.NoCursor;
    const cell = grid.cells[cur.row * grid.cols + cur.col];
    try std.testing.expectEqual('h', cell.cp);
    try std.testing.expect(!std.meta.eql(cell.bg, theme.cursor));
    try std.testing.expect(!std.meta.eql(cell.fg, cell.bg));
}

test "terminal mode: a popup over the cursor hides the terminal's cursor" {
    const Grid = @import("../tui/Grid.zig");
    const gpa = std.testing.allocator;
    var ed = try Editor.init(gpa, std.testing.io);
    defer ed.deinit();
    try ed.text().insert(gpa, 0, "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n");
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 60, 12);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const theme = Theme.get(ed.theme_index);
    try ed.feed("9G");
    var l = prepare(&ed, &font, 60 * Grid.cell_w, 12 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    try std.testing.expect(grid.cursor != null);
    // SPC: which-key fills the rows above the status line, over line 9.
    try ed.feed("<Space>");
    l = prepare(&ed, &font, 60 * Grid.cell_w, 12 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    try std.testing.expect(grid.cursor == null);
    try ed.feed("<Esc>");
    l = prepare(&ed, &font, 60 * Grid.cell_w, 12 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    try std.testing.expect(grid.cursor != null);
}

test "key hints draw over the bottom right corner in a terminal" {
    const Grid = @import("../tui/Grid.zig");
    const gpa = std.testing.allocator;
    var ed = try Editor.init(gpa, std.testing.io);
    defer ed.deinit();
    try ed.text().insert(gpa, 0, "one two\n");
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 80, 24);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const theme = Theme.get(ed.theme_index);
    try ed.feed("d");
    const l = prepare(&ed, &font, 80 * Grid.cell_w, 24 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    try std.testing.expect(Editor.key_hints.shown(&ed));
}

/// Sticky context: the first lines of the scopes the top of the window is
/// inside (function, `if`, JSX element...) pinned over its top rows,
/// highlighted, with a line under them.
fn drawContext(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout) void {
    var buf: [3]usize = undefined;
    const lines = code_motion.contextLines(ed, &buf);
    if (lines.len == 0) return;
    const t = ed.text();
    const syntax = ed.buffer.syntax;
    for (lines, 0..) |line, i| {
        const y = @as(f32, @floatFromInt(i)) * font.cell_h;
        rect(0, y, l.width, font.cell_h, theme.fold_bg);
        // Its line number in the gutter.
        var num_buf: [24]u8 = undefined;
        const num = std.fmt.bufPrint(&num_buf, "{d}", .{line + 1}) catch "";
        const nx = l.text_x - @as(f32, @floatFromInt(num.len + 1)) * font.cell_w;
        if (nx >= 0) _ = font.drawText(num, nx, y, theme.gutter_fg);
        // The line, highlighted on its own (tabs as spaces, from `view.left`).
        const text = t.lineSlice(line);
        var styles: std.ArrayList(Syntax.Style) = .empty;
        defer styles.deinit(ed.gpa);
        if (syntax) |sx| Syntax.highlightText(ed.gpa, sx.lang, text, &styles) catch {};
        var it = Font.Utf8Lossy{ .bytes = text };
        var col: usize = 0;
        while (true) {
            const off = it.i;
            const cp = it.next() orelse break;
            if (cp == '\t') {
                col = (col / ed.options.tab_width + 1) * ed.options.tab_width;
                continue;
            }
            defer col += 1;
            if (col < ed.view.left) continue;
            const c = col - ed.view.left;
            if (c >= l.cols) break;
            const color = if (off < styles.items.len) theme.syntax.get(styles.items[off]) else theme.fg;
            if (cp != ' ') font.drawCodepoint(cp, l.text_x + @as(f32, @floatFromInt(c)) * font.cell_w, y, color);
        }
    }
    const bottom = @as(f32, @floatFromInt(lines.len)) * font.cell_h;
    rect(0, bottom - 1, l.width, 1, theme.popup_border);
}

fn withAlpha(c: rl.Color, a: u8) rl.Color {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = a };
}

test "terminal mode: a long diagnostic wraps under its line; resting the mouse on it pops it up" {
    const Grid = @import("../tui/Grid.zig");
    const gpa = std.testing.allocator;
    var ed = try Editor.init(gpa, std.testing.io);
    defer ed.deinit();
    ed.options.diagnostic_text = true;
    try ed.text().insert(gpa, 0, "    const a = 1;\nnext\n");
    const diags = try gpa.alloc(Lsp.Diagnostic, 1);
    diags[0] = .{ .line = 0, .col = 10, .end_line = 0, .end_col = 11, .severity = .err, .message = try gpa.dupe(u8, "expected type 'u8', found 'comptime_int' because of reasons") };
    try ed.check_results.append(gpa, .{ .buffer = ed.buffer, .diags = diags, .libc = false });
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 50, 12);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const theme = Theme.get(ed.theme_index);
    var l = prepare(&ed, &font, 50 * Grid.cell_w, 12 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    const row = struct {
        fn f(g: *const Grid, r: usize, out: []u8) []const u8 {
            for (0..g.cols) |c| out[c] = std.math.cast(u8, g.cells[r * g.cols + c].cp) orelse '?';
            return std.mem.trimEnd(u8, out[0..g.cols], " \x00");
        }
    }.f;
    var buf: [64]u8 = undefined;
    // The gutter is 5 cells: 45 for text.
    try std.testing.expect(std.mem.endsWith(u8, row(&grid, 0, &buf), "const a = 1;   expected type 'u8', found"));
    try std.testing.expect(std.mem.endsWith(u8, row(&grid, 1, &buf), "    'comptime_int' because of reasons"));
    try std.testing.expect(std.mem.endsWith(u8, row(&grid, 2, &buf), "next"));
    // The `a` is underlined in the error's colour.
    try std.testing.expect(grid.cells[15].ul != null);
    try std.testing.expect(grid.cells[14].ul == null);
    // The mouse on the `a`, a moment: the whole message in a box.
    resting.mouseHover(&ed, .{ 0, 10 });
    ed.now = notifications.timeAfter(&ed, 500);
    l = prepare(&ed, &font, 50 * Grid.cell_w, 12 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    try std.testing.expect(std.mem.indexOf(u8, row(&grid, 1, &buf), "expected type 'u8', found") != null);
}

test "terminal mode: the cursor's line shows its diagnostic under it, pointing at it" {
    const Grid = @import("../tui/Grid.zig");
    const gpa = std.testing.allocator;
    var ed = try Editor.init(gpa, std.testing.io);
    defer ed.deinit();
    try ed.text().insert(gpa, 0, "const a = 1;\nnext\nmore\n");
    const diags = try gpa.alloc(Lsp.Diagnostic, 1);
    diags[0] = .{ .line = 0, .col = 6, .end_line = 0, .end_col = 7, .severity = .err, .message = try gpa.dupe(u8, "unused local constant") };
    try ed.check_results.append(gpa, .{ .buffer = ed.buffer, .diags = diags, .libc = false });
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 50, 12);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const theme = Theme.get(ed.theme_index);
    // Where on the grid `needle` is (row, column), as ASCII ('?' for others).
    const find = struct {
        fn f(g: *const Grid, needle: []const u8) ?[2]usize {
            var buf: [64]u8 = undefined;
            for (0..g.rows) |r| {
                for (0..g.cols) |c| buf[c] = std.math.cast(u8, g.cells[r * g.cols + c].cp) orelse '?';
                if (std.mem.indexOf(u8, buf[0..g.cols], needle)) |c| return .{ r, c };
            }
            return null;
        }
    }.f;
    ed.setCursor(0); // the line's start: anywhere on it will do
    var l = prepare(&ed, &font, 50 * Grid.cell_w, 12 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    const msg = find(&grid, "unused local") orelse return error.TestExpectedMessage;
    const code = find(&grid, "const a").?;
    const next = find(&grid, "next").?;
    try std.testing.expectEqual(code[0] + 1, msg[0]); // the row under it
    try std.testing.expectEqual(code[0] + 2, next[0]); // pushing the text down
    try std.testing.expectEqual('└', grid.cells[msg[0] * grid.cols + code[1] + 6].cp); // under the `a`
    // On another line: gone.
    ed.setCursor(14);
    l = prepare(&ed, &font, 50 * Grid.cell_w, 12 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    try std.testing.expect(find(&grid, "unused local") == null);
}

test "terminal mode: every diagnostic on the cursor's line, the rightmost first, the others' pointers running down" {
    const Grid = @import("../tui/Grid.zig");
    const gpa = std.testing.allocator;
    var ed = try Editor.init(gpa, std.testing.io);
    defer ed.deinit();
    try ed.text().insert(gpa, 0, "const a = b;\nnext\n");
    const diags = try gpa.alloc(Lsp.Diagnostic, 2);
    diags[0] = .{ .line = 0, .col = 6, .end_line = 0, .end_col = 7, .severity = .err, .message = try gpa.dupe(u8, "unused a") };
    diags[1] = .{ .line = 0, .col = 10, .end_line = 0, .end_col = 11, .severity = .warning, .message = try gpa.dupe(u8, "unknown b") };
    try ed.check_results.append(gpa, .{ .buffer = ed.buffer, .diags = diags, .libc = false });
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 50, 12);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const find = struct {
        fn f(g: *const Grid, needle: []const u8) ?[2]usize {
            var buf: [64]u8 = undefined;
            for (0..g.rows) |r| {
                for (0..g.cols) |c| buf[c] = std.math.cast(u8, g.cells[r * g.cols + c].cp) orelse '?';
                if (std.mem.indexOf(u8, buf[0..g.cols], needle)) |c| return .{ r, c };
            }
            return null;
        }
    }.f;
    ed.setCursor(0);
    const l = prepare(&ed, &font, 50 * Grid.cell_w, 12 * Grid.cell_h);
    draw(&ed, &font, Theme.get(ed.theme_index), l);
    const code = find(&grid, "const a").?;
    const b_msg = find(&grid, "unknown b").?;
    const a_msg = find(&grid, "unused a").?;
    try std.testing.expectEqual(code[0] + 1, b_msg[0]);
    try std.testing.expectEqual(code[0] + 2, a_msg[0]);
    try std.testing.expectEqual(code[0] + 3, find(&grid, "next").?[0]);
    const at = struct {
        fn f(g: *const Grid, r: usize, c: usize) u21 {
            return g.cells[r * g.cols + c].cp;
        }
    }.f;
    try std.testing.expectEqual('│', at(&grid, b_msg[0], code[1] + 6)); // a's, on its way down
    try std.testing.expectEqual('└', at(&grid, b_msg[0], code[1] + 10));
    try std.testing.expectEqual('└', at(&grid, a_msg[0], code[1] + 6));
}

test "terminal mode: the mouse resting on a diagnostic pops it up" {
    const Grid = @import("../tui/Grid.zig");
    const gpa = std.testing.allocator;
    var ed = try Editor.init(gpa, std.testing.io);
    defer ed.deinit();
    try ed.text().insert(gpa, 0, "const a = 1;\nnext\nmore\n");
    const diags = try gpa.alloc(Lsp.Diagnostic, 1);
    diags[0] = .{ .line = 0, .col = 6, .end_line = 0, .end_col = 7, .severity = .err, .message = try gpa.dupe(u8, "unused local constant") };
    try ed.check_results.append(gpa, .{ .buffer = ed.buffer, .diags = diags, .libc = false });
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 50, 12);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const theme = Theme.get(ed.theme_index);
    const l = prepare(&ed, &font, 50 * Grid.cell_w, 12 * Grid.cell_h);
    // The pointer over the `a` (the gutter is 5 cells), the cursor elsewhere.
    const cell = hoverCell(&ed, &font, (5 + 6 + 0.5) * Grid.cell_w, 0.5 * Grid.cell_h).?;
    try std.testing.expectEqual([2]usize{ 0, 6 }, cell);
    try std.testing.expectEqual(null, hoverCell(&ed, &font, 2 * Grid.cell_w, 0.5 * Grid.cell_h)); // the gutter
    resting.mouseHover(&ed, cell);
    ed.now = notifications.timeAfter(&ed, 500);
    draw(&ed, &font, theme, l);
    var found = false;
    for (0..grid.rows) |r| {
        var buf: [64]u8 = undefined;
        for (0..grid.cols) |c| buf[c] = std.math.cast(u8, grid.cells[r * grid.cols + c].cp) orelse '?';
        if (std.mem.indexOf(u8, buf[0..grid.cols], "unused local") != null) found = true;
    }
    try std.testing.expect(found);
}

test "ligatures: drawn but for the one with the cursor in it, or one spread apart" {
    const gpa = std.testing.allocator;
    var font = Font.cells();
    font.lig = Font.Ligatures.load(gpa, std.testing.io, "/usr/share/fonts/TTF/JetBrainsMono-Regular.ttf", 16) orelse return error.SkipZigTest;
    defer font.lig.?.destroy();
    const line = "a -> b != c";
    var buf: [max_ligature_line]u16 = undefined;
    const none = std.math.maxInt(usize);
    var ligs = drawnLigatures(&font, line, &.{}, none, 0, null, &buf).?;
    try std.testing.expect(ligs[2] != 0 and ligs[3] != 0); // ->
    try std.testing.expect(ligs[7] != 0 and ligs[8] != 0); // !=
    try std.testing.expect(ligs[0] == 0 and ligs[5] == 0);
    // The cursor on the `>`: that one is drawn as `-` `>`, the other stays.
    ligs = drawnLigatures(&font, line, &.{}, none, 0, 3, &buf).?;
    try std.testing.expect(ligs[2] == 0 and ligs[3] == 0);
    try std.testing.expect(ligs[7] != 0 and ligs[8] != 0);
    // An inlay hint between `!` and `=`: drawn as its characters.
    const hints = [_]inlay.LineHint{.{ .off = 8, .text = ": T" }};
    ligs = drawnLigatures(&font, line, &hints, none, 0, null, &buf).?;
    try std.testing.expect(ligs[2] != 0 and ligs[7] == 0 and ligs[8] == 0);
    // Plain text has none.
    try std.testing.expectEqual(null, drawnLigatures(&font, "plain text", &.{}, none, 0, null, &buf));
}

test "terminal mode: Claude's conversation in a panel along the bottom, the box under it" {
    const Grid = @import("../tui/Grid.zig");
    const Chat = @import("../ai/Chat.zig");
    const claude_chat = @import("../editor/claude_chat.zig");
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
    const theme = Theme.get(ed.theme_index);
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
    try @import("../editor/claude_panel.zig").claudeAskPrompt(&ed);
    for (0..2) |_| {
        const l = prepare(&ed, &font, 80 * Grid.cell_w, 30 * Grid.cell_h);
        draw(&ed, &font, theme, l);
    }
    const box = (try Rows.find(&grid, gpa, "Tell Claude")).?;
    const title2 = (try Rows.find(&grid, gpa, "Claude · working")).?;
    try std.testing.expect(title2 < title and box > title2);
    try std.testing.expect((try Rows.find(&grid, gpa, "A second line of the answer.")).? < box);
}

test "terminal mode: signature help is two rows under the line being typed; the code below moves down for them" {
    const Grid = @import("../tui/Grid.zig");
    const gpa = std.testing.allocator;
    var ed = try Editor.init(gpa, std.testing.io);
    defer ed.deinit();
    try ed.text().insert(gpa, 0, "top\nf(\nbelow\n");
    try ed.feed("jA");
    ed.signature = .{ .label = try gpa.dupe(u8, "fn f(a: u8) void"), .param_start = 5, .param_end = 10, .doc = try gpa.dupe(u8, "Does f.") };
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 80, 20);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const theme = Theme.get(ed.theme_index);
    const l = prepare(&ed, &font, 80 * Grid.cell_w, 20 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    const Find = struct {
        fn row(g: *const Grid, needle: []const u8) ?usize {
            for (0..g.rows) |r| {
                var line: [160]u8 = undefined;
                var n: usize = 0;
                for (g.cells[r * g.cols ..][0..g.cols]) |cell| {
                    n += std.unicode.utf8Encode(if (cell.cp == 0 or cell.cp > 0x10FFFF) ' ' else cell.cp, line[n..]) catch 0;
                    if (n + 4 > line.len) break;
                }
                if (std.mem.indexOf(u8, line[0..n], needle) != null) return r;
            }
            return null;
        }
    };
    const call = Find.row(&grid, "f(").?;
    try std.testing.expectEqual(call + 1, Find.row(&grid, "fn f(a: u8) void").?);
    try std.testing.expectEqual(call + 2, Find.row(&grid, "Does f.").?);
    try std.testing.expectEqual(call + 3, Find.row(&grid, "below").?);
}

test "terminal mode: a conversation row opened with Tab, other buffers open, draws (its text isn't one of them)" {
    const Grid = @import("../tui/Grid.zig");
    const Chat = @import("../ai/Chat.zig");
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
    draw(&ed, &font, Theme.get(ed.theme_index), prepare(&ed, &font, 100 * Grid.cell_w, 20 * Grid.cell_h));
    try ed.feed("<Tab>");
    try std.testing.expect(!Editor.side_float.focused(&ed));
    draw(&ed, &font, Theme.get(ed.theme_index), prepare(&ed, &font, 100 * Grid.cell_w, 20 * Grid.cell_h));
}
