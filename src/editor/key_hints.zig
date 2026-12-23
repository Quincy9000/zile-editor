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
    /// The row's (first) key, for a click on it.
    ev: ?keys.KeyEvent = null,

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

/// The hints are up: a combo is half typed, a surround (`ys`, `ds`, `cs`,
/// visual `gs`/`S`) waits for its pair character, or insert mode's Ctrl-r
/// for a register's name.
pub fn shown(ed: *const Editor) bool {
    return midCombo(ed) or surroundStage(ed) != null or registerStage(ed);
}

const SurroundStage = enum { wrap, find };

/// Which character a surround is waiting for: one to wrap with (`ys`, the
/// new pair of `cs`, visual `gs`/`S`) or the pair to find (`ds`, `cs`).
fn surroundStage(ed: *const Editor) ?SurroundStage {
    const a = ed.awaiting_char orelse return null;
    if (ed.picker != null or ed.popup != null or ed.window.term != null) return null;
    const name = a.cmd.name;
    if (std.mem.eql(u8, name, "surround_delete") or std.mem.eql(u8, name, "surround_change_from")) return .find;
    if (std.mem.eql(u8, name, "surround_add") or std.mem.eql(u8, name, "surround_change_to") or std.mem.eql(u8, name, "surround_visual")) return .wrap;
    return null;
}

fn registerStage(ed: *const Editor) bool {
    return ed.mode == .insert and ed.insert.pending == .register;
}

/// The registers that hold something, and how each begins.
fn registerRows(ed: *const Editor, out: []Row) []Row {
    var n: usize = 0;
    for ("\"0123456789-abcdefghijklmnopqrstuvwxyz+") |name| {
        if (n == out.len) break;
        const label = if (name == '+')
            (if (ed.registers.clipboard != null) "the system clipboard" else "")
        else
            firstWords(ed.registers.peek(name));
        if (label.len == 0) continue;
        out[n] = .{ .label = label, .group = false, .ev = keys.KeyEvent.char(name) };
        out[n].keys_buf[0] = name;
        out[n].keys_len = 1;
        n += 1;
    }
    return out[0..n];
}

/// The start of the first line of `text` that has any (a slice of it).
fn firstWords(text: []const u8) []const u8 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len == 0) return if (text.len > 0) "(blank)" else "";
    return std.mem.sliceTo(t, '\n');
}

const Hint = struct { []const u8, []const u8 };

const wrap_hints = [_]Hint{
    .{ "( b", "(x)" },       .{ ")", "( x )" },
    .{ "[ r", "[x]" },       .{ "]", "[ x ]" },
    .{ "{ B", "{x}" },       .{ "}", "{ x }" },
    .{ "< a", "<x>" },       .{ ">", "< x >" },
    .{ "\" ' `", "quotes" }, .{ "* _ | $", "any punctuation: itself" },
};

const find_hints = [_]Hint{
    .{ "(", "( )" },             .{ ")", "( ) and inner spaces" },
    .{ "[ r", "[ ]" },           .{ "]", "[ ] and inner spaces" },
    .{ "{ B", "{ }" },           .{ "}", "{ } and inner spaces" },
    .{ "< a", "< >" },           .{ ">", "< > and inner spaces" },
    .{ "b", "nearest bracket" }, .{ "\" ' `", "quotes" },
    .{ "q", "nearest quote" },   .{ "t", "tag" },
};

fn hintRows(hints: []const Hint, out: []Row) []Row {
    const n = @min(hints.len, out.len);
    for (hints[0..n], out[0..n]) |h, *r| {
        const first = std.unicode.utf8Decode(h[0][0 .. std.unicode.utf8ByteSequenceLength(h[0][0]) catch 1]) catch h[0][0];
        r.* = .{ .label = h[1], .group = false, .ev = keys.KeyEvent.char(first) };
        @memcpy(r.keys_buf[0..h[0].len], h[0]);
        r.keys_len = h[0].len;
    }
    return out[0..n];
}

/// The rows for the keys typed so far, sorted, keys with the same meaning
/// on one row.
pub fn rows(ed: *const Editor, out: []Row) []Row {
    if (registerStage(ed)) return registerRows(ed, out);
    if (surroundStage(ed)) |stage| return hintRows(switch (stage) {
        .wrap => &wrap_hints,
        .find => &find_hints,
    }, out);
    var conts: [160]km.Continuation = undefined;
    const next = ed.keymap.continuations(ed.mode, ed.pending[0..ed.pending_len], &conts);
    // `ys`: a motion or text object to wrap, or `s` for the whole line;
    // the doubled operators (`yy`, `dd`...) don't apply.
    const surrounding = ed.mode == .operator and ed.pending_len == 0 and ed.pendingOperator() == .surround;
    var n: usize = 0;
    outer: for (next) |c| {
        var key_buf: [16]u8 = undefined;
        var kw: Io.Writer = .fixed(&key_buf);
        keys.formatDisplay(c.key, &kw) catch continue;
        const key = kw.buffered();
        const group = c.kind == .group;
        var label = c.label;
        if (surrounding) {
            if (std.mem.eql(u8, key, "s")) label = "Whole line (yss)" else if (std.mem.eql(u8, label, "Whole line")) continue;
        }
        for (out[0..n]) |*r| if (r.group == group and std.mem.eql(u8, r.label, label)) {
            if (r.keys_len + 1 + key.len > r.keys_buf.len) continue :outer;
            r.keys_buf[r.keys_len] = ' ';
            @memcpy(r.keys_buf[r.keys_len + 1 ..][0..key.len], key);
            r.keys_len += 1 + key.len;
            continue :outer;
        };
        if (n == out.len) break;
        out[n] = .{ .label = label, .group = group, .ev = c.key };
        @memcpy(out[n].keys_buf[0..key.len], key);
        out[n].keys_len = key.len;
        n += 1;
    }
    return out[0..n];
}
