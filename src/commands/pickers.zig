//! Opening pickers and menus, and the keys inside a picker, its explorer
//! and its query.

const std = @import("std");
const Editor = @import("../Editor.zig");
const Picker = @import("../picker/Picker.zig");
const formatting = @import("../editor/formatting.zig");
const browser = @import("../editor/browser.zig");
const picker_ops = @import("../editor/picker_ops.zig");
const picker_query = @import("../editor/picker_query.zig");
const quickfix_list = @import("../editor/quickfix_list.zig");
const run_popup = @import("../editor/run_popup.zig");
const code_motion = @import("../editor/code_motion.zig");
const prompts = @import("../editor/prompts.zig");

const cmds = @import("../commands.zig");
const Command = cmds.Command;
const Context = cmds.Context;
const Handler = cmds.Handler;
const all = cmds.all;

const left = @import("motions.zig").left;
const right = @import("motions.zig").right;
const up = @import("motions.zig").up;

const qfCmd = @import("places.zig").qfCmd;

pub const commands = [_]Command{
    .{ .name = "man_pages", .doc = "Manual pages (C functions, system calls)", .run = openPicker(.man), .once = true, .needs = "man" },
    .{ .name = "all_pickers", .doc = "Every picker", .run = openPicker(.pickers), .once = true },
    .{ .name = "leader_menu", .doc = "Leader menu (everything)", .run = openPicker(.leader), .once = true },
    .{ .name = "projects_menu", .doc = "Projects and sessions", .run = openPicker(.leader_projects) },
    .{ .name = "close_menu", .doc = "Quit (smart, save all, kill all)", .run = openPicker(.leader_close) },
    .{ .name = "code_menu", .doc = "Code (rename, actions, format, definitions, symbols...)", .run = openPicker(.code_menu) },
    .{ .name = "command_picker", .doc = "Editor commands", .run = openPicker(.commands) },
    .{ .name = "resume_picker", .doc = "Resume last picker", .run = resumePicker },
    .{ .name = "message_history", .doc = "Messages", .run = openPicker(.messages), .once = true },
    .{ .name = "help_keys", .doc = "Keys and commands", .run = openPicker(.help), .once = true },

    // Inside the picker
    .{ .name = "picker_next", .doc = "Next result", .run = pickerMove(1, .wrap), .hidden = true },
    .{ .name = "picker_previous", .doc = "Previous result", .run = pickerMove(-1, .wrap), .hidden = true },
    .{ .name = "picker_page_down", .doc = "Page down", .run = pickerMove(10, .clamp), .hidden = true },
    .{ .name = "picker_page_up", .doc = "Page up", .run = pickerMove(-10, .clamp), .hidden = true },
    .{ .name = "picker_to_quickfix", .doc = "Send results to quickfix", .run = qfCmd(.from_picker), .hidden = true },
    .{ .name = "picker_scope", .doc = "Picker: the next scope (project, open, file...)", .run = pickerScope, .once = true, .hidden = true },
    .{ .name = "picker_accept", .doc = "Open the selection", .run = pickerAccept, .hidden = true },
    .{ .name = "picker_preview_down", .doc = "Picker: scroll the preview down", .run = previewScroll(3), .hidden = true },
    .{ .name = "picker_preview_up", .doc = "Picker: scroll the preview up", .run = previewScroll(-3), .hidden = true },
    .{ .name = "picker_accept_alt", .doc = "Accept the other way (the runner: under the debugger)", .run = pickerAcceptAlt, .hidden = true },
    .{ .name = "picker_open_menu", .doc = "Open in... (split)", .run = pickerOpen(null), .hidden = true },
    .{ .name = "picker_open_right", .doc = "Open in a split to the right", .run = pickerOpen(.right), .hidden = true },
    .{ .name = "picker_open_below", .doc = "Open in a split below", .run = pickerOpen(.below), .hidden = true },
    .{ .name = "picker_slash", .doc = "Browser: enter folder", .run = browserKey('/'), .hidden = true },
    .{ .name = "picker_tilde", .doc = "Browser: home folder", .run = browserKey('~'), .hidden = true },
    .{ .name = "picker_normal_mode", .doc = "Picker: move through results", .run = pickerMode(.normal), .hidden = true },
    .{ .name = "picker_insert_mode", .doc = "Picker: type the query", .run = pickerMode(.insert), .hidden = true },
    .{ .name = "picker_first", .doc = "First result", .run = pickerMove(-1_000_000, .clamp), .hidden = true },
    .{ .name = "picker_last", .doc = "Last result", .run = pickerMove(1_000_000, .clamp), .hidden = true },
    .{ .name = "picker_browse_up", .doc = "Explorer: up a folder", .run = browseStep(.up), .hidden = true },
    .{ .name = "picker_browse_in", .doc = "Explorer: into the folder / open", .run = browseStep(.in), .hidden = true },
    .{ .name = "picker_close", .doc = "Close the picker", .run = pickerClose, .hidden = true },

    // Acting on the selected row (the file browser, the buffer list).
    .{ .name = "picker_new_folder", .doc = "Browser: new folder (buffers: new buffer)", .run = pickerOp(.new_folder), .hidden = true },
    .{ .name = "picker_new_file", .doc = "Browser: new file (buffers: new buffer)", .run = pickerOp(.new_file), .hidden = true },
    .{ .name = "picker_rename", .doc = "Browser: rename", .run = pickerOp(.rename), .hidden = true },
    .{ .name = "picker_move", .doc = "Browser: move", .run = pickerOp(.move), .hidden = true },
    .{ .name = "picker_delete", .doc = "Browser: delete (buffers: close it)", .run = pickerOp(.delete), .hidden = true },
    .{ .name = "picker_copy", .doc = "Browser: copy", .run = pickerOp(.copy), .hidden = true },
    .{ .name = "picker_paste", .doc = "Browser: paste here", .run = pickerOp(.paste), .hidden = true },

    // Text inputs (picker query, search prompt)
    .{ .name = "input_delete_char", .doc = "Delete a character", .run = inputEdit(.char), .hidden = true },
    .{ .name = "input_delete_word", .doc = "Delete a word", .run = inputEdit(.word), .hidden = true },
    .{ .name = "input_clear", .doc = "Clear the input", .run = inputEdit(.all), .hidden = true },
    .{ .name = "input_left", .doc = "Cursor left in the query", .run = inputMove(.left), .hidden = true },
    .{ .name = "input_right", .doc = "Cursor right in the query", .run = inputMove(.right), .hidden = true },
    .{ .name = "input_home", .doc = "Query start", .run = inputMove(.home), .hidden = true },
    .{ .name = "input_end", .doc = "Query end", .run = inputMove(.end), .hidden = true },
};

fn pickerScope(c: Context) !void {
    try picker_query.pickerNextScope(c.ed);
}

pub fn openPicker(comptime kind: Picker.Kind) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            // From a selection (within one line): it is the query.
            var buf: [200]u8 = undefined;
            var query: []const u8 = "";
            // A menu keeps the selection for the row it runs.
            const menu = @import("../picker/sources.zig").rowKeys(kind).len > 0;
            if (ed.mode == .visual and !menu) {
                const r = code_motion.visualRange(ed);
                const text = std.mem.trim(u8, ed.text().slice(r.start, r.end), " \t");
                if (!r.linewise and text.len > 0 and text.len < buf.len and std.mem.indexOfScalar(u8, text, '\n') == null) {
                    // A first character that would switch pickers (`@import`
                    // is not a request for symbols) stays text behind a space.
                    const guard = @intFromBool(@import("../picker/sources.zig").byPrefix(text[0]) != null);
                    buf[0] = ' ';
                    @memcpy(buf[guard..][0..text.len], text);
                    query = buf[0 .. text.len + guard];
                }
                // The selection stays (drawn; Esc gives it back).
            }
            try ed.openPicker(kind, query);
        }
    }.run;
}

fn resumePicker(c: Context) !void {
    const ed = c.ed;
    const kind = ed.resume_kind orelse {
        ed.setMessage(.info, "no picker to resume", .{});
        return;
    };
    // openPicker copies the query; resume_query is overwritten on close.
    const query = try ed.gpa.dupe(u8, ed.resume_query.items);
    defer ed.gpa.free(query);
    try ed.openPicker(kind, query);
}

fn pickerMode(comptime m: enum { normal, insert }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const p = c.ed.picker orelse return;
            c.ed.mode = if (m == .normal) .picker_normal else .picker;
            // Like vim, <Esc> leaves the cursor on the last character typed.
            if (m == .normal) p.query.cursor = p.query.prev(p.query.cursor);
            c.ed.query_edit.op = null;
            c.ed.query_edit.obj = null;
        }
    }.run;
}

fn browseStep(comptime dir: enum { up, in }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const p = c.ed.picker orelse return;
            if (p.kind != .browse) return;
            switch (dir) {
                .up => try browser.browseUp(c.ed),
                .in => {
                    // Folders: go in, staying in normal mode. Files: open.
                    p.sync();
                    if (p.itemAt(p.selected)) |item| if (std.mem.endsWith(u8, item.text, "/")) {
                        const name = try c.ed.gpa.dupe(u8, item.text);
                        defer c.ed.gpa.free(name);
                        return browser.browseInto(c.ed, name);
                    };
                    try picker_ops.acceptPicker(c.ed);
                },
            }
        }
    }.run;
}

/// Keys that act on the selected row: file operations in the browser, and
/// in the buffer list closing a buffer or starting a new one.
fn pickerOp(comptime op: browser.BrowseOp) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            const p = ed.picker orelse return;
            switch (p.kind) {
                .browse => try browser.browseOp(ed, op),
                .runner => if (op == .delete) try run_popup.pickerForgetCommand(ed),
                // The quickfix list: back to the project's live errors.
                .quickfix => if (op == .delete) {
                    picker_query.closePicker(ed);
                    quickfix_list.resetQuickfix(ed);
                },
                .buffers => switch (op) {
                    .delete => try picker_ops.pickerKillBuffer(ed),
                    .new_folder, .new_file => {
                        picker_query.closePicker(ed);
                        try formatting.newBuffer(ed);
                    },
                    else => {},
                },
                else => {},
            }
        }
    }.run;
}

fn pickerMove(comptime delta: isize, comptime how: enum { wrap, clamp }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const p = c.ed.picker orelse return;
            // Move through the results of what was typed, even if the key
            // came before they were shown (the match pass is quick).
            p.sync();
            switch (how) {
                .wrap => p.move(delta),
                .clamp => p.moveClamped(delta),
            }
        }
    }.run;
}

/// Keys that navigate in the file browser and are plain text elsewhere:
/// `/` enters the selected folder (or the root, on an empty query), `~` on an
/// empty query goes home.
fn browserKey(comptime char: u8) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            const p = ed.picker orelse return;
            if (p.kind == .browse) {
                const empty = p.query.items().len == 0;
                switch (char) {
                    '/' => {
                        // Nothing typed: the start of a path from the root.
                        if (empty) return browser.browseInto(ed, "/");
                        // What you typed names a folder here (`src`,
                        // `src/core`, `~/code`): into it.
                        {
                            const typed = try browser.browsePath(ed, p.query.items());
                            defer ed.gpa.free(typed);
                            if (std.Io.Dir.cwd().openDir(ed.io, typed, .{})) |d| {
                                var dir = d;
                                dir.close(ed.io);
                                const name = try ed.gpa.dupe(u8, p.query.items());
                                defer ed.gpa.free(name);
                                return browser.browseInto(ed, name);
                            } else |_| {}
                        }
                        p.sync();
                        if (p.itemAt(p.selected)) |item| if (std.mem.endsWith(u8, item.text, "/")) {
                            const name = try ed.gpa.dupe(u8, item.text);
                            defer ed.gpa.free(name);
                            return browser.browseInto(ed, name);
                        };
                    },
                    '~' => if (empty) {
                        if (std.c.getenv("HOME")) |h| return browser.browseInto(ed, std.mem.span(h));
                    },
                    else => comptime unreachable,
                }
            }
            try p.query.insert(ed.gpa, char);
            try prompts.inputChanged(ed);
        }
    }.run;
}

fn inputMove(comptime to: enum { left, right, home, end }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const input = prompts.activeInput(c.ed) orelse return;
            input.cursor = switch (to) {
                .left => input.prev(input.cursor),
                .right => input.next(input.cursor),
                .home => 0,
                .end => input.items().len,
            };
        }
    }.run;
}

fn inputEdit(comptime what: enum { char, word, all }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            const input = prompts.activeInput(ed) orelse return;
            if (what == .char and input.items().len == 0) {
                // <BS> on an empty `/` or snipe prompt cancels it, like vim; in
                // the file browser it goes up a folder. Boxed prompts (run a
                // command, rename, commit...) stay open: clearing the text is
                // how you start over, and a held <BS> shouldn't close them.
                if (ed.mode == .search) {
                    if (ed.search_prompt) |sp| if (sp.kind.boxed()) return;
                    return prompts.cancelSearch(ed);
                }
                if (ed.picker) |p| if (p.kind == .browse) return browser.browseUp(ed);
            }
            switch (what) {
                .char => input.deleteChar(),
                .word => input.deleteWord(),
                .all => input.clear(),
            }
            try prompts.inputChanged(ed);
        }
    }.run;
}

fn previewScroll(comptime by: isize) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const p = c.ed.picker orelse return;
            p.scrollPreview(by * @as(isize, @intCast(@max(c.count, 1))));
        }
    }.run;
}

fn pickerAccept(c: Context) !void {
    try picker_ops.acceptPicker(c.ed);
}

fn pickerAcceptAlt(c: Context) !void {
    try picker_ops.acceptPickerAlt(c.ed);
}

/// <Tab>: the "Open in..." menu; <C-v> / <C-s>: straight into a split.
fn pickerOpen(comptime target: ?Editor.OpenTarget) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            if (target) |t| return picker_ops.acceptPickerAs(c.ed, t);
            try picker_ops.pickerOpenMenu(c.ed);
        }
    }.run;
}

fn pickerClose(c: Context) !void {
    picker_query.closePicker(c.ed);
    // A menu opened from a selection (SPC in visual mode) gives it back.
    picker_query.restorePickerVisual(c.ed);
}
