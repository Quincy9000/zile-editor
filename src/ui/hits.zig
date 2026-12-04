//! Where the mouse can click: each frame, as things are drawn, the parts
//! that answer a click put their rectangle here with what a click does
//! (`hit`). The mouse asks `at` which was drawn last (on top) under it.
//! Coordinates are the drawing's: pixels in the window, the grid's fake
//! pixels in the terminal (where the mouse reports the cell's middle).

const std = @import("std");
const keys = @import("../input/keys.zig");

pub const Action = union(enum) {
    /// Part of something open: the click stops here and does nothing.
    inside,
    /// As if these keys were typed (a key in a bar of keys, a key hint).
    keys: Keys,
    /// A picker's row: selects it; a double click (a menu's row: one)
    /// takes it.
    picker_row: usize,
    /// A picker's query line: back to typing.
    picker_query,
    /// One of a picker's scopes (`Tab project · open · ...`): to it.
    picker_scope: usize,
    /// A suggestion of the completion list: selected; again, taken.
    completion: usize,
    /// A cell of the SQL results.
    grid_cell: struct { row: usize, col: usize },
    /// A row of the Claude panel or the scratch pads.
    pane_row: struct { panel: Panel, row: usize },
    /// The text side of one of them.
    pane_text: Panel,
    /// A message in the corner: gone.
    toast: usize,
    /// The run popup's halves: which one has the keys (the shell's: true).
    popup_half: bool,
    /// A window outside the splits (the command editor, a panel's text
    /// side; a `*Windows.Window`): the click goes to its text.
    text: *anyopaque,
};

pub const Panel = enum { chat, pads };

/// What the wheel scrolls over a part of the screen.
pub const Scroll = enum {
    /// A picker's rows.
    picker_list,
    /// A picker's preview of the selected row.
    picker_preview,
    /// The SQL results.
    grid,
    /// Find and replace's matches.
    replace,
    /// The completion list.
    completion,
};

const ScrollArea = struct { x: f32, y: f32, w: f32, h: f32, what: Scroll };
var areas: [64]ScrollArea = undefined;
var areas_len: usize = 0;

/// The rectangle (in the current offset) scrolls `what` under the wheel.
pub fn scrollArea(x: f32, y: f32, w: f32, h: f32, what: Scroll) void {
    if (areas_len == areas.len or w <= 0 or h <= 0) return;
    areas[areas_len] = .{ .x = x + off[0], .y = y + off[1], .w = w, .h = h, .what = what };
    areas_len += 1;
}

/// What the wheel at (x, y) scrolls: the last drawn there.
pub fn scrollAt(x: f32, y: f32) ?Scroll {
    var i = areas_len;
    while (i > 0) {
        i -= 1;
        const a = areas[i];
        if (x >= a.x and x < a.x + a.w and y >= a.y and y < a.y + a.h) return a.what;
    }
    return null;
}

/// The middle of where `what` was drawn last, if it was.
pub fn findScroll(what: Scroll) ?[2]f32 {
    var i = areas_len;
    while (i > 0) {
        i -= 1;
        const a = areas[i];
        if (a.what == what) return .{ a.x + a.w / 2, a.y + a.h / 2 };
    }
    return null;
}

/// Up to two keys (`Esc x`: a picker's letter while typing in it).
pub const Keys = struct {
    evs: [2]keys.KeyEvent = undefined,
    len: u8 = 0,

    pub fn one(ev: keys.KeyEvent) Keys {
        var k: Keys = .{};
        k.evs[0] = ev;
        k.len = 1;
        return k;
    }

    pub fn two(a: keys.KeyEvent, b: keys.KeyEvent) Keys {
        return .{ .evs = .{ a, b }, .len = 2 };
    }

    /// From vim notation (`<C-v>`, `<Esc>x`); none if it isn't any.
    pub fn parse(notation: []const u8) Keys {
        var k: Keys = .{};
        const seq = keys.parseSequence(notation, &k.evs) catch return k;
        k.len = @intCast(seq.len);
        return k;
    }

    pub fn slice(k: *const Keys) []const keys.KeyEvent {
        return k.evs[0..k.len];
    }
};

pub const Hit = struct { x: f32, y: f32, w: f32, h: f32, action: Action };

const max_hits = 1024;
var list: [max_hits]Hit = undefined;
var len: usize = 0;

/// The drawing's offset (`gfx.pushOffset`), so a hit is where it shows.
var off: [2]f32 = .{ 0, 0 };
var offs: [8][2]f32 = undefined;
var depth: usize = 0;

/// A new frame: nothing to click until it is drawn.
pub fn clear() void {
    len = 0;
    areas_len = 0;
    off = .{ 0, 0 };
    depth = 0;
}

pub fn pushOffset(x: f32, y: f32) void {
    if (depth < offs.len) offs[depth] = off;
    depth += 1;
    off = .{ off[0] + x, off[1] + y };
}

pub fn popOffset() void {
    if (depth == 0) return;
    depth -= 1;
    if (depth < offs.len) off = offs[depth];
}

/// The rectangle (in the current offset) does `action` when clicked.
pub fn hit(x: f32, y: f32, w: f32, h: f32, action: Action) void {
    if (len == max_hits or w <= 0 or h <= 0) return;
    list[len] = .{ .x = x + off[0], .y = y + off[1], .w = w, .h = h, .action = action };
    len += 1;
}

/// What a click at (x, y) does: the last drawn of what is there.
pub fn at(x: f32, y: f32) ?Action {
    var i = len;
    while (i > 0) {
        i -= 1;
        const h = list[i];
        if (x >= h.x and x < h.x + h.w and y >= h.y and y < h.y + h.h) return h.action;
    }
    return null;
}

fn sameKeys(a: Keys, b: Keys) bool {
    if (a.len != b.len) return false;
    for (a.slice(), b.slice()) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}

/// Where `action` was drawn last (its middle), if it was.
pub fn find(action: Action) ?[2]f32 {
    var i = len;
    while (i > 0) {
        i -= 1;
        const h = list[i];
        const same = if (action == .keys)
            h.action == .keys and sameKeys(h.action.keys, action.keys)
        else
            std.meta.activeTag(h.action) == std.meta.activeTag(action) and h.action != .keys and std.meta.eql(h.action, action);
        if (same) return .{ h.x + h.w / 2, h.y + h.h / 2 };
    }
    return null;
}

/// Where a key of a bar of keys (`<C-v>`) was drawn, if it was.
pub fn findKeys(notation: []const u8) ?[2]f32 {
    const want = Keys.parse(notation);
    var i = len;
    while (i > 0) {
        i -= 1;
        const h = list[i];
        if (h.action == .keys and sameKeys(h.action.keys, want)) return .{ h.x + h.w / 2, h.y + h.h / 2 };
    }
    return null;
}

test "the last drawn wins; offsets move hits with the drawing" {
    clear();
    hit(0, 0, 100, 100, .inside);
    pushOffset(10, 20);
    hit(0, 0, 10, 10, .{ .picker_row = 3 });
    popOffset();
    try std.testing.expectEqual(Action.inside, at(5, 5).?);
    try std.testing.expectEqual(@as(usize, 3), at(15, 25).?.picker_row);
    try std.testing.expectEqual(null, at(200, 5));
    clear();
    try std.testing.expectEqual(null, at(5, 5));
}
