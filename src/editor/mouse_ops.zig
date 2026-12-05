//! Clicks on what is drawn over the windows: pickers and menus, the key
//! hints, completion, the SQL results, the Claude and pads panels, the
//! run popup, messages. Each draw says where its parts are (`ui/hits`);
//! a click goes to the one on top. A click outside a picker, the results
//! or the popup puts it away (as Esc), so it gets out of the way.

const std = @import("std");
const Editor = @import("../Editor.zig");
const hits = @import("../ui/hits.zig");
const keys = @import("../input/keys.zig");
const sources = @import("../picker/sources.zig");
const commands = @import("../commands.zig");
const picker_query = @import("picker_query.zig");
const completion_ops = @import("completion_ops.zig");
const sql_ops = @import("sql_ops.zig");
const run_popup = @import("run_popup.zig");
const key_hints = @import("key_hints.zig");
const claude_chat = @import("claude_chat.zig");
const pads = @import("pads.zig");
const window_ops = @import("window_ops.zig");

const enter: keys.KeyEvent = .special(.enter);
const escape: keys.KeyEvent = .special(.escape);

pub const Press = union(enum) {
    /// Done with here.
    taken,
    /// For the windows (their text, borders).
    passed,
    /// For the text of this window outside the splits (focused now).
    text: *Editor.Windows.Window,
};

/// A press of the left button at (x, y), `clicks` in a row (2: a double
/// click).
pub fn press(ed: *Editor, x: f32, y: f32, clicks: u8) Press {
    const action = hits.at(x, y) orelse return if (outside(ed)) .taken else .passed;
    switch (action) {
        .text => |ptr| {
            const w: *Editor.Windows.Window = @ptrCast(@alignCast(ptr));
            if (ed.window != w) window_ops.focusWindow(ed, w);
            return .{ .text = w };
        },
        .inside => {},
        .keys => |k| for (k.slice()) |ev| ed.handleKey(ev),
        .picker_row => |row| {
            const p = ed.picker orelse return .taken;
            p.sync();
            if (row >= p.rowCount()) return .taken;
            p.selected = row;
            // A menu's row runs on one click; a list's opens on two.
            if (clicks >= 2 or sources.rowKeys(p.kind).len > 0) ed.handleKey(enter);
        },
        .picker_query => if (ed.picker != null) {
            ed.mode = .picker;
        },
        .picker_scope => |i| scope(ed, i),
        .completion => |row| if (completion_ops.completionShown(ed)) |c| {
            if (row < c.shown.items.len) {
                c.selected = row;
                completion_ops.acceptCompletion(ed) catch |err| ed.failed("take the completion", err);
            }
        },
        .grid_cell => |cell| if (ed.db.grid) |*g| {
            g.row = cell.row;
            g.col = cell.col;
        },
        .pane_row => |r| switch (r.panel) {
            .chat => claude_chat.clickRow(ed, r.row, clicks),
            .pads => pads.clickRow(ed, r.row, clicks),
        },
        .pane_text => |panel| switch (panel) {
            .chat => claude_chat.clickText(ed),
            .pads => pads.clickText(ed),
        },
        .toast => |i| if (i < ed.toasts.items.len) {
            _ = ed.toasts.orderedRemove(i);
        },
        .popup_half => |shell| if (run_popup.splitShown(ed)) {
            ed.runner.split_keys_shell = shell;
        },
    }
    ed.afterKey();
    return .taken;
}

/// A click on none of them: what is open over the windows goes away. A
/// picker, the results and the popup take the click; a half typed combo
/// or a panel's keyboard just let go of it (the click goes on to the code).
fn outside(ed: *Editor) bool {
    if (ed.picker != null) {
        if (commands.find("picker_close")) |cmd| ed.runCommand(cmd) catch |err| ed.failed("close the picker", err);
        return true;
    }
    if (ed.db.grid != null) {
        sql_ops.closeGrid(ed);
        return true;
    }
    if (run_popup.popupTerminal(ed) != null) {
        ed.popup = null;
        return true;
    }
    // (The command editor keeps what is typed in it: Esc closes it.)
    if (ed.cmd.window != null) return true;
    if (ed.search_prompt != null or (ed.awaiting_char != null and ed.awaiting_char.?.cmd.char_prompt.len > 0)) {
        ed.handleKey(escape);
        return true;
    }
    if (key_hints.shown(ed)) ed.handleKey(escape);
    ed.chat_panel.focus = false;
    ed.pad_panel.focus = false;
    return false;
}

/// To scope `i` of the picker's group (as `C-t` until it is that one).
fn scope(ed: *Editor, i: usize) void {
    const p = ed.picker orelse return;
    const group = sources.scopeGroup(p.kind) orelse return;
    if (i >= group.len) return;
    const want = group[i].kind;
    for (0..group.len) |_| {
        const now = ed.picker orelse return;
        if (now.kind == want) return;
        picker_query.pickerNextScope(ed) catch return;
    }
}
