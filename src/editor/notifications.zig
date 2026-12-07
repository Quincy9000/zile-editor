//! Notifications (mini.notify): toasts at the top right for things that happen in the background.

const std = @import("std");
const Io = std.Io;
const Editor = @import("../Editor.zig");
const Buffer = @import("../core/Buffer.zig");
const inlay = @import("inlay.zig");

/// A notification shown at the top right for a few seconds (mini.notify):
/// things that happen on their own (a language server's progress, a git
/// command finishing), as opposed to the status line's answer to a key.
pub const Toast = struct {
    kind: Message.Kind = .info,
    /// Progress toasts are found again by key and updated in place.
    key: u64 = 0,
    /// Still in progress: stays up until it is done.
    busy: bool = false,
    expires: Io.Timestamp = .zero,
    buf: [160]u8 = undefined,
    len: usize = 0,

    pub const lifetime_ms = 4000;
    pub const fade_ms = 500;

    pub fn text(t: *const Toast) []const u8 {
        return t.buf[0..t.len];
    }

    pub fn set(t: *Toast, comptime fmt: []const u8, args: anytype) void {
        var w: Io.Writer = .fixed(&t.buf);
        w.print(fmt, args) catch {};
        t.len = w.buffered().len;
    }
};

/// A past message or notification (`SPC f n`). `text` is owned.
pub const HistoryEntry = struct {
    kind: Message.Kind,
    text: []u8,
};

pub const max_toasts = 6;

pub const Message = struct {
    pub const Kind = enum { info, err };
    kind: Kind = .info,
    buf: [256]u8 = undefined,
    len: usize = 0,
    /// It says "x again closes it without saving": what the same key does
    /// now. Gone with the message, so unsaved text is only ever dropped
    /// while the screen says it will be.
    again: ?CloseAgain = null,

    pub fn text(m: *const Message) []const u8 {
        return m.buf[0..m.len];
    }
};

/// Closing buffers with unsaved changes, asked once: `buffer`, all but
/// `buffer`, or all of them.
pub const CloseAgain = struct {
    what: enum { one, others, all },
    buffer: ?*Buffer = null,
};

pub fn timeAfter(ed: *const Editor, ms: i64) Io.Timestamp {
    const now = Io.Timestamp.now(ed.io, .awake);
    return .{ .nanoseconds = now.nanoseconds + @as(i96, ms) * std.time.ns_per_ms };
}

pub fn pushToast(ed: *Editor, t: Toast) void {
    if (ed.toasts.items.len >= max_toasts) _ = ed.toasts.orderedRemove(0);
    ed.toasts.append(ed.gpa, t) catch return;
    ed.wake_fn();
}

pub fn notify(ed: *Editor, kind: Message.Kind, comptime fmt: []const u8, args: anytype) void {
    var t: Toast = .{ .kind = kind, .expires = timeAfter(ed, Toast.lifetime_ms) };
    t.set(fmt, args);
    ed.remember(kind, t.text());
    pushToast(ed, t);
}

/// A notification for work in progress, updated in place: the same `key`
/// changes its text; `busy` false ends it (it lingers a moment, then goes).
pub fn progress(ed: *Editor, key: u64, busy: bool, comptime fmt: []const u8, args: anytype) void {
    for (ed.toasts.items) |*t| if (t.key == key and key != 0) {
        t.set(fmt, args);
        t.busy = busy;
        t.expires = timeAfter(ed, 1500);
        return ed.wake_fn();
    };
    if (!busy) return;
    var t: Toast = .{ .key = key, .busy = true };
    t.set(fmt, args);
    pushToast(ed, t);
}

pub fn pruneToasts(ed: *Editor) void {
    var i: usize = 0;
    while (i < ed.toasts.items.len) {
        const t = ed.toasts.items[i];
        if (!t.busy and t.expires.nanoseconds <= ed.now.nanoseconds) {
            _ = ed.toasts.orderedRemove(i);
        } else i += 1;
    }
}

/// Something on screen is moving (a gliding scroll, a fading toast): the UI
/// should keep drawing frames instead of sleeping until the next key.
pub fn wantsFrames(ed: *const Editor) bool {
    if (ed.view.scroll_offset != 0 or ed.view.scroll_frac != 0) return true;
    for (ed.window_list.items) |w| if (w != ed.window and (w.view.scroll_offset != 0 or w.view.scroll_frac != 0)) return true;
    for (ed.toasts.items) |t| if (!t.busy) return true;
    if (ed.yank_flash != null) return true;
    // Text on its way to Claude's prompt (its Enter follows a moment later).
    if (ed.claude) |c| if (c.saying()) return true;
    // Hints waiting out their debounce: a frame has to come to ask for them.
    if (inlay.inlayHintsDue(ed)) return true;
    // A guide is waiting out its delay, or growing: frames have to come.
    if (ed.guide.candidate != null) return true;
    if (ed.guide.shown) |g| if (g.growing(ed.now, ed.view.top, ed.view.top + ed.view.rows)) return true;
    // The pointer resting on a diagnostic: a frame has to come to show it.
    if (ed.mouse_hover) |h| if (h.rest.waiting(ed)) return true;
    if (ed.cursor_rest) |c| if (ed.mode == .normal and c.rest.waiting(ed)) return true;
    return false;
}
