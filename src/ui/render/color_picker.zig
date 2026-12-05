//! The colour wheel over a colour literal.

const std = @import("std");
const rl = @import("raylib");
const Editor = @import("../../Editor.zig");
const Font = @import("../Font.zig");
const Theme = @import("../Theme.zig");
const gfx = @import("../gfx.zig");

const render = @import("../render.zig");
const Layout = render.Layout;
const cells = render.cells;
const rect = render.rect;

const cellPos = @import("popups.zig").cellPos;
const popupBox = @import("popups.zig").popupBox;

fn rlColor(c: Editor.ColorPicker.Rgba) rl.Color {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = 255 };
}

/// The colour wheel (`SPC l c`), next to the literal it edits: hue around
/// the wheel, saturation from centre to rim, brightness on the bar beside
/// it; the old and new colours, the literal as it will be written, and the
/// keys. In a terminal (no circles there) the three are strips.
pub fn drawColorPicker(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout) void {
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

    if (tui)
        drawStrips(font, theme, box.x, x0, y0, wheel_cols, hsv, now)
    else
        drawWheel(x0, y0, wheel_px, cw, hsv, now);

    // Old and new, the literal, and the numbers.
    drawColorValues(p, font, theme, x0 + @as(f32, @floatFromInt(wheel_cols + gap)) * cw, y0, text_cols, now);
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

/// In a terminal: hue, saturation and brightness as strips of cells `n`
/// wide, each with the other two as they are, and where the colour is on it.
fn drawStrips(font: *const Font, theme: *const Theme, box_x: f32, x0: f32, y0: f32, n: usize, hsv: Editor.ColorPicker.Hsv, now: Editor.ColorPicker.Rgba) void {
    const cw = font.cell_w;
    const ch = font.cell_h;
    const strips = [_]struct { []const u8, f32 }{ .{ "H", hsv.h / 360 }, .{ "S", hsv.s }, .{ "V", hsv.v } };
    for (strips, 0..) |s, row| {
        const y = y0 + @as(f32, @floatFromInt(row * 2)) * ch;
        _ = font.drawText(s[0], box_x + cw * 0.5, y, theme.status_dim);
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
}

/// In the window: the wheel (hue around, saturation out) at the current
/// brightness, `wheel_px` across, and the brightness bar beside it.
fn drawWheel(x0: f32, y0: f32, wheel_px: f32, cw: f32, hsv: Editor.ColorPicker.Hsv, now: Editor.ColorPicker.Rgba) void {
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

/// The colour before and now, its literal, and its numbers with their keys,
/// `text_cols` wide from `tx`.
fn drawColorValues(p: *const Editor.ColorPicker, font: *const Font, theme: *const Theme, tx: f32, y0: f32, text_cols: usize, now: Editor.ColorPicker.Rgba) void {
    const cw = font.cell_w;
    const ch = font.cell_h;
    const hsv = p.hsv;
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
}
