//! The indent scope guide (mini.indentscope): the line beside the block the
//! cursor is in, drawn once the cursor has settled and grown out from it.

const std = @import("std");
const Io = std.Io;
const Editor = @import("../Editor.zig");
const Buffer = @import("../core/Buffer.zig");
const indents = @import("../core/indent.zig");

pub const IndentGuide = struct {
    buffer: *const Buffer,
    scope: indents.Scope,
    /// The guide is drawn growing out from this line (where the cursor was
    /// when it appeared), since this moment.
    origin: usize = 0,
    born: Io.Timestamp = .zero,

    /// How many rows the guide has grown from its origin by `now`, each way
    /// (a fraction while a row is part drawn).
    pub fn reach(g: IndentGuide, now: Io.Timestamp) f32 {
        const ms: f32 = @floatFromInt(@divTrunc(g.born.durationTo(now).nanoseconds, std.time.ns_per_ms));
        return @max(ms, 0) / indent_guide_step_ms;
    }

    /// Still growing (as far as lines `top..bottom` on screen are concerned).
    pub fn growing(g: IndentGuide, now: Io.Timestamp, top: usize, bottom: usize) bool {
        const up = g.origin -| @max(g.scope.first, top);
        const down = @min(g.scope.last, bottom) -| g.origin;
        return g.reach(now) < @as(f32, @floatFromInt(@max(up, down)));
    }

    /// The same block (it may have grown or shrunk at its end while typing).
    pub fn same(a: ?IndentGuide, b: ?IndentGuide) bool {
        const x = a orelse return b == null;
        const y = b orelse return false;
        return x.buffer == y.buffer and x.scope.first == y.scope.first and x.scope.guide_col == y.scope.guide_col;
    }
};

/// How long the cursor's scope must stay the same before its guide is drawn
/// (mini.indentscope's `draw.delay`).
pub const indent_guide_delay_ms = 100;

/// The guide then grows a row every this many milliseconds (mini's
/// animation: 20 ms a step).
pub const indent_guide_step_ms = 20;

/// Decides which indent scope guide is drawn this frame: the cursor's scope
/// once it has been the same for a moment. Moving on to another block hides
/// the guide at once; the new one appears when the cursor settles.
pub fn tickIndentGuide(ed: *Editor) void {
    const want: ?IndentGuide = blk: {
        if (!ed.options.indent_scope or ed.ghost != null or ed.window.term != null) break :blk null;
        const s = indents.scope(ed.text(), ed.cursorLine(), ed.options.tab_width, true) orelse break :blk null;
        break :blk .{ .buffer = ed.buffer, .scope = s };
    };
    if (IndentGuide.same(want, ed.guide.shown)) {
        if (ed.guide.shown) |*g| g.scope = want.?.scope; // its end may have moved
        ed.guide.candidate = null;
        return;
    }
    ed.guide.shown = null;
    if (want == null) {
        ed.guide.candidate = null;
    } else if (!IndentGuide.same(want, ed.guide.candidate)) {
        ed.guide.candidate = want;
        ed.guide.since = ed.now;
    } else if (ed.guide.since.durationTo(ed.now).nanoseconds >= indent_guide_delay_ms * std.time.ns_per_ms) {
        ed.guide.shown = want;
        ed.guide.shown.?.origin = std.math.clamp(ed.cursorLine(), want.?.scope.first, want.?.scope.last);
        ed.guide.shown.?.born = ed.now;
        ed.guide.candidate = null;
    }
}
