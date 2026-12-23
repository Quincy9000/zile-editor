//! The status line, the key hints and the toasts.

const std = @import("std");
const char_width = @import("../../core/width.zig");
const rl = @import("raylib");
const Editor = @import("../../Editor.zig");
const Font = @import("../Font.zig");
const Theme = @import("../Theme.zig");
const keys = @import("../../input/keys.zig");
const gfx = @import("../gfx.zig");
const hits = @import("../hits.zig");
const formatting = @import("../../editor/formatting.zig");
const row_model = @import("../../editor/row_model.zig");
const code_motion = @import("../../editor/code_motion.zig");

const render = @import("../render.zig");
const Layout = render.Layout;
const cells = render.cells;
const clip = render.clip;
const draw = render.draw;
const prepare = render.prepare;
const rect = render.rect;

/// Notifications (mini.notify): stacked at the top right, newest lowest,
/// fading out as they expire.
pub fn drawToasts(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout) void {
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

pub fn drawStatus(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout) void {
    const y = l.status_y;
    rect(0, y, l.width, font.cell_h, theme.status_bg);

    // Mode pill.
    const mode_name, const mode_color = if (ed.window.term != null and ed.popup == null) .{ " TERM ", theme.mode_insert } else if (ed.popup) |pp| switch (pp) {
        .shell => .{ " TERM ", theme.mode_insert },
        .run => .{ " RUN ", theme.mode_insert },
    } else switch (ed.mode) {
        .normal => .{ " NORMAL ", theme.mode_normal },
        .insert => if (ed.insert.over.on) .{ " REPLACE ", theme.mode_insert } else .{ " INSERT ", theme.mode_insert },
        .picker => .{ " PICKER ", theme.mode_picker },
        .picker_normal => .{ " PICKER ", theme.mode_normal },
        .visual => if (ed.visual.block) .{ " V-BLOCK ", theme.mode_visual } else if (ed.visual.line) .{ " V-LINE ", theme.mode_visual } else .{ " VISUAL ", theme.mode_visual },
        .operator => .{ " NORMAL ", theme.mode_normal },
        .search => switch (if (ed.search_prompt) |sp| sp.kind else .search) {
            .search => .{ " SEARCH ", theme.mode_visual },
            .snipe => .{ " SNIPE ", theme.mode_visual },
            .select_in => .{ " SELECT ", theme.mode_visual },
            .rename => .{ " RENAME ", theme.mode_insert },
            .replace => .{ " REPLACE ", theme.mode_insert },
            .git_commit, .git_remote => .{ " GIT ", theme.mode_insert },
            .run_on_save, .filter => .{ " RUN ", theme.mode_insert },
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
pub fn drawKeyHints(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout) void {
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
pub fn projectPath(ed: *Editor, buf: []u8) []const u8 {
    const b = ed.buffer;
    const path = b.path orelse return b.displayName();
    const p = b.project orelse return path;
    const abs = if (std.fs.path.isAbsolute(path)) path else std.fmt.bufPrint(buf, "{s}/{s}", .{ ed.cwd, path }) catch return path;
    if (abs.len > p.root.len + 1 and std.mem.startsWith(u8, abs, p.root) and abs[p.root.len] == '/') return abs[p.root.len + 1 ..];
    return path;
}

fn writeRight(ed: *Editor, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (ed.macro.register) |r| try w.print("recording @{c}   ", .{r});
    // The conversation at work with its panel hidden: it shows here.
    if (ed.chat) |c| if (!ed.chat_panel.shown) switch (c.state) {
        .idle => {},
        .working => try w.print("{s} working…   ", .{c.backend.title()}),
        .asking => try w.print("{s} asks: SPC a a   ", .{c.backend.title()}),
    };
    if (ed.multi.placing) {
        try w.print("placing: {d} cursors (qp here)   ", .{ed.cursors.items.len});
    } else if (ed.cursors.items.len > 0) try w.print("{d} cursors   ", .{ed.cursors.items.len + 1});
    // A completion asked for by hand: who is asked, or whose is on show.
    var fill_buf: [64]u8 = undefined;
    const filling = Editor.ai_fill.indicator(ed, &fill_buf);
    if (filling.len > 0) try w.print("{s}   ", .{filling});
    // Insert mode's Ctrl-v / Ctrl-k / Ctrl-r waiting for its keys.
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

test "key hints draw over the bottom right corner in a terminal" {
    const Grid = @import("../../tui/Grid.zig");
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
    const theme = Theme.get(ed.theme.index);
    try ed.feed("d");
    const l = prepare(&ed, &font, 80 * Grid.cell_w, 24 * Grid.cell_h);
    draw(&ed, &font, theme, l);
    try std.testing.expect(Editor.key_hints.shown(&ed));
}
