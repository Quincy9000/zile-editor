//! What both front ends (the window, `main.zig`, and the terminal,
//! `tui/Tui.zig`) do with the pointer the same way: count double and triple
//! clicks, and press or drag on a window's text. Where each event goes first
//! (and how the wheel scrolls) is their own.

const Editor = @import("../Editor.zig");
const Font = @import("Font.zig");
const render = @import("render.zig");
const row_model = @import("../editor/row_model.zig");

/// Double and triple clicks: presses on the same cell close together.
pub const ClickCounter = struct {
    last_time: f64 = -10,
    row: usize = 0,
    col: usize = 0,
    n: u8 = 0,

    /// How many times in a row the cell `row`, `col` was pressed (1 to 3);
    /// `now` in seconds.
    pub fn count(c: *ClickCounter, row: usize, col: usize, now: f64) u8 {
        const again = now - c.last_time < 0.4 and row == c.row and col == c.col;
        c.n = if (again) @min(c.n + 1, 3) else 1;
        c.last_time = now;
        c.row = row;
        c.col = col;
        return c.n;
    }
};

/// A press at pixel `x`, `y` on the text laid out as `l`, clicked `n_clicks`
/// times in a row: the cursor goes there (a word, a line at 2 and 3). In
/// zen mode's empty space, to that end of the row.
pub fn pressText(ed: *Editor, font: *const Font, l: render.Layout, x: f32, y: f32, n_clicks: u8) void {
    if (l.cellAt(font, @min(x - l.x0, l.width - 1), y - l.y0)) |cell| row_model.mousePress(ed, cell.row, cell.col, n_clicks);
}

/// The pointer dragged to `x`, `y` after a press on the focused window's
/// text: the selection follows it.
pub fn dragText(ed: *Editor, font: *const Font, x: f32, y: f32) void {
    const l = render.layoutFor(ed, font, ed.window);
    if (l.cellAt(font, x - l.x0, y - l.y0)) |cell| row_model.mouseDrag(ed, cell.row, cell.col);
}
