//! Draws editor state. Reads `Editor`, never mutates it.
//!
//! Here: the layout, the frame (`draw`), each window's frame, and the
//! column helpers every part of a window's text uses. The parts are in
//! render/: the text (text.zig) and what goes over it (selections, git_rows,
//! diagnostics), popups at the cursor, the status line, panels and
//! terminals, the colour wheel.

const std = @import("std");
const char_width = @import("../core/width.zig");
const rl = @import("raylib");
const Editor = @import("../Editor.zig");
const motions = @import("../core/motions.zig");
const Font = @import("Font.zig");
const Theme = @import("Theme.zig");
const keys = @import("../input/keys.zig");
const picker_view = @import("picker_view.zig");
const replace_view = @import("replace_view.zig");
const grid_view = @import("grid_view.zig");
const chat_view = @import("chat_view.zig");
const gfx = @import("gfx.zig");
const hits = @import("hits.zig");
const scrollbar = @import("../editor/scrollbar.zig");
const window_ops = @import("../editor/window_ops.zig");
const project_ops = @import("../editor/project_ops.zig");
const inlay = @import("../editor/inlay.zig");
const run_popup = @import("../editor/run_popup.zig");

const text = @import("render/text.zig");
const popups = @import("render/popups.zig");
const status = @import("render/status.zig");
const color_picker = @import("render/color_picker.zig");
const panels = @import("render/panels.zig");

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
    const pr = panels.popupRect(font, screen);
    ed.term_size = .{
        .cols = @intFromFloat(@max(pr.w / font.cell_w - 2, 1)),
        .rows = @intFromFloat(@max(pr.h / font.cell_h - 1, 1)),
        .cell_w = @intFromFloat(font.cell_w),
        .cell_h = @intFromFloat(font.cell_h),
    };
    const sz = ed.term_size;
    if (run_popup.splitShown(ed)) {
        // The run above, the shell (under its own header line) below.
        const rows = panels.splitRows(sz.rows);
        ed.run.?.resize(sz.cols, rows[0], sz.cell_w, sz.cell_h);
        ed.shell.?.resize(sz.cols, rows[1], sz.cell_w, sz.cell_h);
    } else if (run_popup.popupTerminal(ed)) |t| t.resize(sz.cols, sz.rows, sz.cell_w, sz.cell_h);
    if (ed.cmd.window) |f| {
        f.rect = panels.cmdFloatRect(ed, font, screen);
        const fl = panels.floatLayout(ed, font, f);
        if (f == ed.window) ed.setViewSize(fl.rows, fl.cols) else {
            f.view.rows = fl.rows;
            f.view.cols = fl.cols;
        }
    }
    if (ed.side.window) |f| {
        // Over the text side of the panel it belongs to.
        if (chat_view.paneGeometry(font, screen, panels.panelBottom(ed, screen))) |g| f.rect = g.text;
        const fl = panels.sideLayout(ed, font, f);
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
    if (ed.cmd.window != null or run_popup.popupTerminal(ed) != null or ed.picker != null or ed.window.term != null) return null;
    if (ed.windows.at(x, y) != ed.window) return null;
    const l = windowLayout(ed, font, ed.window);
    if (x - l.x0 < l.text_x or x - l.x0 >= l.width) return null; // the gutter, zen mode's space
    const c = l.cellAt(font, x - l.x0, y - l.y0) orelse return null;
    return .{ c.row, c.col };
}

/// The text area of window `w` wherever it is: a split, the command
/// editor, a panel's text side.
pub fn layoutFor(ed: *Editor, font: *const Font, w: *Editor.Windows.Window) Layout {
    if (ed.cmd.window == w) return panels.floatLayout(ed, font, w);
    if (ed.side.window == w) return panels.sideLayout(ed, font, w);
    return windowLayout(ed, font, w);
}

/// Zen mode's empty space on each side of window `w`'s text, in whole
/// cells: only while it is the one window showing text.
fn zenPadding(ed: *const Editor, font: *const Font, w: *const Editor.Windows.Window) f32 {
    if (!ed.options.zen or w.term != null or window_ops.textWindowCount(ed) != 1) return 0;
    const share = @as(f32, @floatFromInt(@min(ed.options.zen_padding, 45))) / 100;
    return @floor(w.rect.w * share / font.cell_w) * font.cell_w;
}

/// The text area of window `w`: below its header (when there are several
/// windows) and between zen mode's empty sides, in coordinates local to
/// `x0`/`y0`.
pub fn windowLayout(ed: *Editor, font: *const Font, w: *Editor.Windows.Window) Layout {
    const header: f32 = if (ed.window_list.items.len > 1) font.cell_h else 0;
    const lines = window_ops.windowBuffer(ed, w).text.lineCount();
    const gutter_cols = @max(std.math.log10_int(lines) + 1, 3) + 2;
    const text_x = @as(f32, @floatFromInt(gutter_cols)) * font.cell_w;
    const text_h = @max(w.rect.h - header, 0);
    const pad = zenPadding(ed, font, w);
    const width = w.rect.w - 2 * pad;
    // The last column is the scroll bar's, also while there is none: the
    // text doesn't wrap anew when a file gets long enough for one.
    const bar: f32 = if (scrollbar.hasColumn(ed, w)) font.cell_w else 0;
    return .{
        .gutter_cols = gutter_cols,
        .text_x = text_x,
        .rows = @max(@as(usize, @intFromFloat(text_h / font.cell_h)), 1),
        .cols = @max(@as(usize, @intFromFloat(@max(width - text_x - bar, 0) / font.cell_w)), 1),
        .status_y = text_h,
        .width = width,
        .x0 = w.rect.x + pad,
        .y0 = w.rect.y + header,
    };
}

pub fn draw(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout) void {
    gfx.clear(theme.bg);
    hits.clear();
    for (ed.window_list.items) |w| {
        drawWindow(ed, font, theme, w);
        drawScrollbar(ed, theme, w);
    }
    // Claude's conversation: above the box to tell it something, if open.
    if (ed.chat_panel.shown) chat_view.drawChat(ed, font, theme, l, panels.panelBottom(ed, l));
    if (ed.pad_panel.shown) chat_view.drawPads(ed, font, theme, l, panels.panelBottom(ed, l));
    if (ed.side.window) |f| panels.drawSideWindow(ed, font, theme, f);
    if (ed.cmd.window) |f| panels.drawCmdFloat(ed, font, theme, f, l);
    // Popups at the focused window's cursor.
    var fl = layoutFor(ed, font, ed.window);
    // (They may use zen mode's empty space on the right.)
    fl.width = ed.window.rect.x + ed.window.rect.w - fl.x0;
    gfx.pushOffset(fl.x0, fl.y0);
    popups.drawHover(ed, font, theme, fl);
    popups.drawDiagHover(ed, font, theme, fl);
    popups.drawCompletion(ed, font, theme, fl, @as(f32, @floatFromInt(popups.signatureRows(ed))) * font.cell_h);
    gfx.popOffset();
    panels.drawPopup(ed, font, theme, l);
    gfx.pushOffset(fl.x0, fl.y0);
    color_picker.drawColorPicker(ed, font, theme, fl);
    gfx.popOffset();
    status.drawStatus(ed, font, theme, l);
    status.drawToasts(ed, font, theme, l);
    status.drawKeyHints(ed, font, theme, l);
    if (ed.picker) |p| {
        if (p.kind == .windows) picker_view.drawWindowNumbers(p, font, theme, l);
        picker_view.draw(p, font, theme, l);
    }
    if (ed.db.grid) |*g| grid_view.drawGrid(g, font, theme, l);
    // A command waiting for one key, and saying so (a bookmark's name).
    if (ed.awaiting_char) |a| if (a.cmd.char_prompt.len > 0) picker_view.drawPromptBox(font, theme, l, a.cmd.char_prompt, "");
    if (ed.search_prompt) |*sp| if (sp.kind.boxed()) {
        if (sp.kind == .replace) {
            if (ed.replace) |r| replace_view.drawReplace(r, font, theme, l, &sp.input);
        } else {
            var title_buf: [160]u8 = undefined;
            picker_view.drawPromptBox(font, theme, l, Editor.prompts.promptTitle(ed, sp.kind, &title_buf), sp.input.items());
        }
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

/// The thumb of `w`'s scroll bar, brighter while it is dragged.
fn drawScrollbar(ed: *Editor, theme: *const Theme, w: *Editor.Windows.Window) void {
    const b = scrollbar.barOf(ed, w) orelse return;
    const held = if (ed.scroll_drag) |d| d.window == w else false;
    // A little in from the edges (in the terminal, the whole cell).
    const gap = @floor(b.w * 0.2);
    rect(b.x + gap, b.thumb_y, b.w - 2 * gap, b.thumb_h, mix(theme.bg, theme.fg, if (held) 0.5 else 0.25));
}

/// One window: its header (when there are several), then its text, clipped
/// to its rectangle.
fn drawWindow(ed: *Editor, font: *const Font, theme: *const Theme, w: *Editor.Windows.Window) void {
    if (w.term) |t| return panels.drawTermWindow(ed, font, theme, w, t);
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
        x = font.drawText(status.projectPath(ed, &path_buf), x, r.y, if (focused) theme.status_fg else theme.status_dim);
        if (ed.buffer.modified) x = font.drawText(" [+]", x, r.y, if (focused) theme.status_fg else theme.status_dim);
    }
    if (r.x > 0) rect(r.x, r.y, 1, r.h, theme.popup_border);

    // The text stays below the header while a scroll glides.
    gfx.endClip();
    gfx.beginClip(wl.x0, wl.y0, wl.width, @max(r.y + r.h - wl.y0, 0));
    gfx.pushOffset(wl.x0, wl.y0);
    defer gfx.popOffset();
    text.drawText(ed, font, theme, wl, focused);
}

/// The inlay hints of the line being drawn (set per line by `drawText`; the
/// helpers below read it so every column on the line allows for them).
pub var line_hints: []const inlay.LineHint = &.{};

/// The part of the line on the row being drawn: visual columns
/// `[win_left, win_right)`, drawn `win_indent` cells in (one row of a
/// wrapped line). Unwrapped: from `view.left` across the window.
pub var win_left: usize = 0;
pub var win_right: usize = std.math.maxInt(usize);
pub var win_indent: usize = 0;

/// The first visual column past what this row shows.
pub fn winEnd(l: Layout) usize {
    return @min(win_right, win_left + (l.cols -| win_indent));
}

/// Where visual column `c` (at or after `win_left`) is drawn.
pub fn colX(font: *const Font, l: Layout, c: usize) f32 {
    return l.text_x + @as(f32, @floatFromInt(c - win_left + win_indent)) * font.cell_w;
}

/// The whole width, from `view.left` (ghost rows, which don't wrap).
pub fn unwrappedWindow(ed: *const Editor) void {
    win_left = ed.view.left;
    win_right = std.math.maxInt(usize);
    win_indent = 0;
}

/// The screen column of byte `off` of the line being drawn: where its
/// character is, after the hints in front of it.
pub fn dcol(bytes: []const u8, off: usize, tab: usize) usize {
    return motions.displayCol(bytes, off, tab) + inlay.hintShift(line_hints, off);
}

/// The screen column where a range ending at byte `off` ends: a hint in
/// front of the next character isn't part of it.
pub fn dcolEnd(bytes: []const u8, off: usize, tab: usize) usize {
    return motions.displayCol(bytes, off, tab) + inlay.hintShiftBefore(line_hints, off);
}

/// The first `cells` codepoints of `s`.
pub fn clip(s: []const u8, max_cells: usize) []const u8 {
    var it = Font.Utf8Lossy{ .bytes = s };
    var n: usize = 0;
    while (n < max_cells) : (n += 1) _ = it.next() orelse return s;
    return s[0..it.i];
}

/// `a` with `share` of `b` in it (a tint that is a colour of its own, as
/// the terminal needs).
pub fn mix(a: rl.Color, b: rl.Color, share: f32) rl.Color {
    const f = struct {
        fn ch(x: u8, y: u8, s: f32) u8 {
            return @intFromFloat(@round(@as(f32, @floatFromInt(x)) * (1 - s) + @as(f32, @floatFromInt(y)) * s));
        }
    }.ch;
    return .{ .r = f(a.r, b.r, share), .g = f(a.g, b.g, share), .b = f(a.b, b.b, share), .a = 255 };
}

pub fn withAlpha(c: rl.Color, a: u8) rl.Color {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = a };
}
