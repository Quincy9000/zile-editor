//! Files, buffers, windows, sessions and quitting.

const Editor = @import("../Editor.zig");
const state_files = @import("../editor/state_files.zig");
const formatting = @import("../editor/formatting.zig");
const file_ops = @import("../editor/file_ops.zig");
const window_ops = @import("../editor/window_ops.zig");
const project_ops = @import("../editor/project_ops.zig");
const browser = @import("../editor/browser.zig");
const git_ops = @import("../editor/git_ops.zig");
const lsp_ops = @import("../editor/lsp_ops.zig");

const cmds = @import("../commands.zig");
const Command = cmds.Command;
const Context = cmds.Context;
const Handler = cmds.Handler;

const openPicker = @import("pickers.zig").openPicker;

pub const commands = [_]Command{
    .{ .name = "find_file_anywhere", .doc = "Find a file anywhere on disk", .run = openPicker(.files_anywhere), .once = true },
    .{ .name = "find_folder", .doc = "Find a folder anywhere (work there)", .run = openPicker(.folders_anywhere), .once = true },
    .{ .name = "pick_windows", .doc = "Windows (split, close, resize, focus)", .run = openPicker(.windows) },
    .{ .name = "save_file", .doc = "Save file", .run = saveFile },
    .{ .name = "browse_files", .doc = "Explore files (current folder)", .run = browseFiles },
    .{ .name = "new_file", .doc = "New file...", .run = fileCmd(.new) },
    .{ .name = "save_file_as", .doc = "Save file as...", .run = fileCmd(.save_as) },
    .{ .name = "rename_file", .doc = "Rename / move file...", .run = fileCmd(.rename) },
    .{ .name = "copy_file", .doc = "Copy file to...", .run = fileCmd(.copy) },
    .{ .name = "delete_file", .doc = "Delete file from disk", .run = fileCmd(.delete) },
    .{ .name = "yank_file_path", .doc = "Copy file path", .run = fileCmd(.yank_path) },
    .{ .name = "yank_absolute_path", .doc = "Copy absolute file path", .run = fileCmd(.yank_absolute_path) },
    .{ .name = "find_file", .doc = "Files (the project's folder; type to search below it)", .run = findFile },
    .{ .name = "switch_buffer", .doc = "Switch buffer", .run = openPicker(.buffers) },
    .{ .name = "kill_buffer", .doc = "Kill buffer", .run = killBuffer },
    .{ .name = "kill_buffer_without_saving", .doc = "Kill buffer without saving", .run = killBufferWithoutSaving, .once = true },
    .{ .name = "next_buffer", .doc = "Next buffer", .run = cycleBuffer(1), .jump = true },
    .{ .name = "previous_buffer", .doc = "Previous buffer", .run = cycleBuffer(-1), .jump = true },
    .{ .name = "switch_project", .doc = "Switch project", .run = openPicker(.projects), .once = true },
    .{ .name = "new_buffer", .doc = "New empty buffer", .run = bufferCmd(.new) },
    .{ .name = "last_buffer", .doc = "Other buffer (flip back)", .run = bufferCmd(.last), .jump = true },
    .{ .name = "kill_other_buffers", .doc = "Kill other buffers", .run = bufferCmd(.kill_others) },
    .{ .name = "revert_buffer", .doc = "Revert from disk", .run = bufferCmd(.revert) },
    .{ .name = "save_all", .doc = "Save all buffers", .run = bufferCmd(.save_all) },

    // Windows (SPC w): s + direction splits, the direction alone moves.
    .{ .name = "split_left", .doc = "Split left", .run = windowCmd(.{ .split = .left }), .once = true },
    .{ .name = "split_down", .doc = "Split below", .run = windowCmd(.{ .split = .down }), .once = true },
    .{ .name = "split_up", .doc = "Split above", .run = windowCmd(.{ .split = .up }), .once = true },
    .{ .name = "split_right", .doc = "Split right", .run = windowCmd(.{ .split = .right }), .once = true },
    .{ .name = "window_left", .doc = "Window left", .run = windowCmd(.{ .focus = .left }), .once = true },
    .{ .name = "window_down", .doc = "Window below", .run = windowCmd(.{ .focus = .down }), .once = true },
    .{ .name = "window_up", .doc = "Window above", .run = windowCmd(.{ .focus = .up }), .once = true },
    .{ .name = "window_right", .doc = "Window right", .run = windowCmd(.{ .focus = .right }), .once = true },
    .{ .name = "window_next", .doc = "Next window", .run = windowCmd(.next), .once = true },
    .{ .name = "window_previous", .doc = "Previous window (the other way round)", .run = windowCmd(.previous), .once = true },
    .{ .name = "window_close", .doc = "Close window", .run = windowCmd(.close), .once = true },
    .{ .name = "window_only", .doc = "Close other windows", .run = windowCmd(.only), .once = true },
    .{ .name = "window_balance", .doc = "Equal sizes", .run = windowCmd(.balance), .once = true },
    .{ .name = "window_border_left", .doc = "Border left", .run = windowCmd(.{ .border = .left }), .once = true, .sticky = true },
    .{ .name = "window_border_down", .doc = "Border down", .run = windowCmd(.{ .border = .down }), .once = true, .sticky = true },
    .{ .name = "window_border_up", .doc = "Border up", .run = windowCmd(.{ .border = .up }), .once = true, .sticky = true },
    .{ .name = "window_border_right", .doc = "Border right", .run = windowCmd(.{ .border = .right }), .once = true, .sticky = true },
    .{ .name = "window_balance_stay", .doc = "Equal sizes", .run = windowCmd(.balance), .once = true, .sticky = true },
    .{ .name = "smart_close", .doc = "Close (window, else buffer, else quit)", .run = smartClose, .once = true },
    .{ .name = "quit", .doc = "Quit", .run = quit },
    .{ .name = "save_and_quit", .doc = "Save all and quit", .run = saveAndQuit },
    .{ .name = "quit_without_saving", .doc = "Quit without saving", .run = quitWithoutSaving },
    .{ .name = "recent_files", .doc = "Recent files", .run = openPicker(.recent), .once = true },
    .{ .name = "frecent_files", .doc = "Frecent files (most used lately)", .run = openPicker(.frecent), .once = true },
    .{ .name = "start_screen", .doc = "Start screen", .run = openPicker(.start), .once = true },
    .{ .name = "save_session", .doc = "Save session", .run = sessionCmd(.save), .once = true },
    .{ .name = "load_session", .doc = "Restore session", .run = sessionCmd(.load), .once = true },
};

fn sessionCmd(comptime what: enum { save, load }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            switch (what) {
                .save => state_files.saveSession(ed, true),
                .load => if (!state_files.restoreSession(ed, project_ops.projectRoot(ed))) ed.setMessage(.info, "no saved session for this project", .{}),
            }
        }
    }.run;
}

/// `SPC SPC`: the explorer at the project's root; typing searches every
/// file below it as well as its own entries.
fn findFile(c: Context) !void {
    const root = try c.ed.gpa.dupe(u8, project_ops.projectRoot(c.ed));
    defer c.ed.gpa.free(root);
    try browser.setBrowseDir(c.ed, root);
    try openPicker(.browse)(c);
}

fn bufferCmd(comptime action: enum { new, last, kill_others, revert, save_all }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            switch (action) {
                .new => try formatting.newBuffer(ed),
                .last => try formatting.lastBuffer(ed),
                .kill_others => try formatting.killOtherBuffers(ed),
                .revert => {
                    git_ops.reloadBuffer(ed, ed.buffer) catch |err| return ed.setMessage(.err, "could not revert: {s}", .{@errorName(err)});
                    ed.setMessage(.info, "reverted \"{s}\" from disk", .{ed.buffer.displayName()});
                },
                .save_all => formatting.saveAll(ed),
            }
        }
    }.run;
}

const WindowAction = union(enum) {
    split: Editor.Windows.Dir,
    focus: Editor.Windows.Dir,
    next,
    previous,
    close,
    only,
    balance,
    border: Editor.Windows.Dir,
};

fn windowCmd(comptime action: WindowAction) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            switch (action) {
                .split => |d| try window_ops.splitWindow(ed, d),
                .focus => |d| for (0..c.count) |_| window_ops.focusDirection(ed, d),
                .next => for (0..c.count) |_| window_ops.focusNext(ed),
                .previous => for (0..c.count) |_| window_ops.focusPrevious(ed),
                .close => window_ops.closeWindow(ed),
                .only => try window_ops.onlyWindow(ed),
                .balance => ed.windows.balance(),
                .border => |d| {
                    // Two columns (or one row) per press.
                    const cells: f32 = if (d == .left or d == .right) 2 else 1;
                    if (!ed.windows.moveBorder(ed.window, d, cells * @as(f32, @floatFromInt(c.count))))
                        ed.setMessage(.info, "no border that way", .{});
                },
            }
        }
    }.run;
}

fn browseFiles(c: Context) !void {
    try browser.browse(c.ed);
}

fn saveFile(c: Context) !void {
    try file_ops.saveCurrent(c.ed);
}

fn fileCmd(comptime action: enum { new, save_as, rename, copy, delete, yank_path, yank_absolute_path }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            switch (action) {
                .new => try file_ops.filePrompt(ed, .new_file),
                .save_as => try file_ops.filePrompt(ed, .save_as),
                .rename => try file_ops.filePrompt(ed, .rename_file),
                .copy => try file_ops.filePrompt(ed, .copy_file),
                .delete => try file_ops.deleteFilePrompt(ed),
                .yank_path => try file_ops.yankPath(ed, false),
                .yank_absolute_path => try file_ops.yankPath(ed, true),
            }
        }
    }.run;
}

/// `SPC q q`: closes the focused window if there are several code windows (or
/// it's a terminal panel), else hides the panel, else closes the current
/// buffer if there are several, else the editor.
fn smartClose(c: Context) !void {
    const ed = c.ed;
    // A terminal panel (Claude) closes like a window, but doesn't count as
    // one of the code windows: the last code window hides the panel first.
    if (ed.window.term != null or window_ops.codeWindowCount(ed) > 1) return window_ops.closeWindow(ed);
    for (ed.window_list.items) |w| if (w.term) |t| {
        const claude = window_ops.isClaudeTerm(ed, t);
        window_ops.focusWindow(ed, w);
        window_ops.closeWindow(ed);
        if (claude) ed.setMessage(.info, "Claude Code's terminal hidden (SPC a t shows it again)", .{}) else ed.setMessage(.info, "terminal closed", .{});
        return;
    };
    if (ed.buffers.items.len > 1) {
        const name = try ed.gpa.dupe(u8, ed.buffer.displayName());
        defer ed.gpa.free(name);
        const before = ed.buffers.items.len;
        try ed.killBuffer(ed.buffer);
        if (ed.buffers.items.len < before) ed.setMessage(.info, "closed {s}", .{name});
        return;
    }
    try quit(c);
}

fn quit(c: Context) !void {
    const ed = c.ed;
    for (ed.buffers.items) |b| if (b.modified) {
        ed.setMessage(.err, "\"{s}\" has unsaved changes: SPC q s saves all and quits, SPC q k discards", .{b.displayName()});
        return;
    };
    ed.should_quit = true;
}

/// Saves every modified buffer, then quits. Refuses if one has no file name.
fn saveAndQuit(c: Context) !void {
    const ed = c.ed;
    for (ed.buffers.items) |b| if (b.modified and b.path == null) {
        ed.setMessage(.err, "a modified buffer has no file name; save or discard it first", .{});
        return;
    };
    for (ed.buffers.items) |b| if (b.modified) {
        _ = b.save(ed.gpa, ed.io) catch |err| {
            ed.setMessage(.err, "could not save \"{s}\": {s}", .{ b.displayName(), @errorName(err) });
            return;
        };
        if (lsp_ops.lspFor(ed, b)) |l| l.didSave(b);
    };
    ed.should_quit = true;
}

pub fn quitWithoutSaving(c: Context) !void {
    c.ed.should_quit = true;
}

fn killBuffer(c: Context) !void {
    try c.ed.killBuffer(c.ed.buffer);
}

/// `SPC q x`: closes the current buffer, its unsaved changes lost.
fn killBufferWithoutSaving(c: Context) !void {
    const ed = c.ed;
    // (The file under a terminal isn't what is being looked at.)
    if (ed.window.term != null) return ed.setMessage(.info, "this is a terminal: SPC q q closes it", .{});
    const unsaved = ed.buffer.modified;
    const name = try ed.gpa.dupe(u8, ed.buffer.displayName());
    defer ed.gpa.free(name);
    try ed.discardBuffer(ed.buffer);
    ed.setMessage(.info, "closed \"{s}\"{s}", .{ name, if (unsaved) " without saving" else "" });
}

fn cycleBuffer(comptime delta: isize) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            formatting.cycleBuffer(c.ed, delta * @as(isize, @intCast(c.count)));
        }
    }.run;
}
