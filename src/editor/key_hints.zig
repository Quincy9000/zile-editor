//! Key hints: half way through a key combo (`vi`, `d`, `g`, `z`...), a small
//! box of every key that can come next, up at once.

const std = @import("std");
const Io = std.Io;
const Editor = @import("../Editor.zig");
const km = @import("../input/keymap.zig");
const keys = @import("../input/keys.zig");

/// One row of the box: the keys (those that do the same thing share it,
/// `( ) b`) and what they do.
pub const Row = struct {
    keys_buf: [24]u8 = undefined,
    keys_len: usize = 0,
    label: []const u8,
    group: bool,

    pub fn keyText(r: *const Row) []const u8 {
        return r.keys_buf[0..r.keys_len];
    }
};

/// A combo is half typed: keys of a longer binding, or an operator waiting
/// for its motion. Not a count, a register or a character argument alone.
fn midCombo(ed: *const Editor) bool {
    if (ed.mode != .normal and ed.mode != .visual and ed.mode != .operator) return false;
    if (ed.awaiting_char != null or ed.awaiting_register) return false;
    if (ed.picker != null or ed.popup != null or ed.window.term != null) return false;
    return ed.pending_len > 0 or ed.mode == .operator;
}

/// The hints are up: a combo is half typed.
pub fn shown(ed: *const Editor) bool {
    return midCombo(ed);
}

/// The rows for the keys typed so far, sorted, keys with the same meaning
/// on one row.
pub fn rows(ed: *const Editor, out: []Row) []Row {
    var conts: [160]km.Continuation = undefined;
    const next = ed.keymap.continuations(ed.mode, ed.pending[0..ed.pending_len], &conts);
    var n: usize = 0;
    outer: for (next) |c| {
        var key_buf: [16]u8 = undefined;
        var kw: Io.Writer = .fixed(&key_buf);
        keys.formatDisplay(c.key, &kw) catch continue;
        const key = kw.buffered();
        const group = c.kind == .group;
        for (out[0..n]) |*r| if (r.group == group and std.mem.eql(u8, r.label, c.label)) {
            if (r.keys_len + 1 + key.len > r.keys_buf.len) continue :outer;
            r.keys_buf[r.keys_len] = ' ';
            @memcpy(r.keys_buf[r.keys_len + 1 ..][0..key.len], key);
            r.keys_len += 1 + key.len;
            continue :outer;
        };
        if (n == out.len) break;
        out[n] = .{ .label = c.label, .group = group };
        @memcpy(out[n].keys_buf[0..key.len], key);
        out[n].keys_len = key.len;
        n += 1;
    }
    return out[0..n];
}
