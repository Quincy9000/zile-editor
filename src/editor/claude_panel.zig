//! Claude Code (`SPC a`): `claude` in a side panel, connected to the editor.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Buffer = @import("../core/Buffer.zig");
const Text = @import("../core/Text.zig");
const motions = @import("../core/motions.zig");
const Git = @import("../git/Git.zig");
const Lsp = @import("../lsp/Lsp.zig");
const Claude = @import("../ai/Claude.zig");
const Syntax = @import("../syntax/Syntax.zig");
const Windows = @import("../core/Windows.zig");
const Terminal = @import("../terminal/Terminal.zig");
const formatting = @import("formatting.zig");
const notifications = @import("notifications.zig");
const window_ops = @import("window_ops.zig");
const project_ops = @import("project_ops.zig");
const Editor = @import("../Editor.zig");
const row_model = @import("row_model.zig");
const code_motion = @import("code_motion.zig");
const prompts = @import("prompts.zig");
const run_popup = @import("run_popup.zig");
const claude_chat = @import("claude_chat.zig");
const Chat = @import("../ai/Chat.zig");
const git_ops = @import("git_ops.zig");
const disk_watch = @import("disk_watch.zig");
const lsp_ops = @import("lsp_ops.zig");
const diagnostics = lsp_ops.diagnostics;

pub fn tickClaude(ed: *Editor) void {
    // Files changed by other programs (Claude, a build, git) reload when
    // they have no unsaved edits; checked at most once a second, and as
    // soon as a write is seen in one of their folders (which also wakes
    // the loop: it would sleep through the change otherwise).
    const now = Io.Timestamp.now(ed.io, .awake);
    if (ed.last_disk_check.durationTo(now).nanoseconds > std.time.ns_per_s) {
        ed.last_disk_check = now;
        _ = disk_watch.takeChanged();
        checkDiskChanges(ed);
        git_ops.checkHeads(ed);
        lsp_ops.watchProjects(ed);
    } else if (disk_watch.takeChanged()) checkDiskChanges(ed);
    lsp_ops.outsideChanges(ed);
    const c = ed.claude orelse return;
    c.tick(ed);
    if (c.term) |t| if (!t.isRunning()) {
        // `claude` exited: its window closes.
        while (window_ops.windowShowing(ed, t)) |w| {
            window_ops.focusWindow(ed, w);
            window_ops.closeWindow(ed);
        }
        t.destroy();
        c.term = null;
        ed.setMessage(.info, "Claude Code exited (SPC a a starts it again)", .{});
    };
}

/// Reloads buffers whose files changed on disk (when they have no unsaved
/// edits of their own).
pub fn checkDiskChanges(ed: *Editor) void {
    for (ed.buffers.items) |b| {
        const path = b.path orelse continue;
        disk_watch.watch(ed.io, path, ed.wake_fn);
        const known = b.disk_mtime orelse continue;
        if (b.modified) continue;
        const st = Io.Dir.cwd().statFile(ed.io, path, .{}) catch continue;
        if (st.mtime.nanoseconds == known.nanoseconds) continue;
        git_ops.reloadBuffer(ed, b) catch continue;
        notifications.notify(ed, .info, "reloaded {s} (changed on disk)", .{b.displayName()});
    }
}

/// `SPC a a`: shows Claude Code in a panel on the right (starting it, and
/// the connection, the first time), focuses it, or hides it if focused.
pub fn toggleClaude(ed: *Editor) !void {
    if (ed.claude == null) ed.claude = try Claude.start(ed);
    const c = ed.claude.?;
    if (c.term) |t| if (window_ops.windowShowing(ed, t)) |w| {
        if (w == ed.window) {
            window_ops.closeWindow(ed); // hidden; it keeps running
        } else window_ops.focusWindow(ed, w);
        return;
    };
    try showClaude(ed);
}

/// Makes sure the panel is open (and focused).
pub fn showClaude(ed: *Editor) !void {
    if (ed.claude == null) ed.claude = try Claude.start(ed);
    const c = ed.claude.?;
    if (c.term) |t| if (window_ops.windowShowing(ed, t)) |w| return window_ops.focusWindow(ed, w);
    if (c.term == null) {
        var env_buf: [64]u8 = undefined;
        const env = c.env(&env_buf);
        const backend = ed.options.chat_backend;
        if (!claude_chat.backendAvailable(ed, backend)) return error.NoApiKey;
        const cmd = try Chat.shellCommand(ed.gpa, backend);
        defer ed.gpa.free(cmd);
        c.term = try Terminal.create(ed.gpa, ed.io, .{
            .argv = &.{ "/bin/sh", "-c", cmd },
            .cwd = project_ops.projectRoot(ed),
            .cols = 80,
            .rows = 24,
            .fg = ed.term_fg,
            .bg = ed.term_bg,
            .env = &.{env},
            .wake = ed.wake_fn,
        });
    }
    window_ops.focusEditorWindow(ed);
    try window_ops.splitWindow(ed, .right);
    ed.window.term = c.term;
    ed.window.term_normal = false;
    // The panel takes about 40% of the width.
    Windows.resize(ed.window, .horizontal, -0.1);
}

/// Shows a proposed edit of `path` as a diff: a buffer holding the proposal
/// with the file as it is now as its base (removed lines show as ghost
/// lines, new ones are marked). The user can edit it before accepting.
pub fn openProposal(ed: *Editor, path: []const u8, contents: []const u8) !*Buffer {
    const b = try ed.gpa.create(Buffer);
    errdefer ed.gpa.destroy(b);
    b.* = try Buffer.initEmpty(ed.gpa);
    errdefer b.deinit(ed.gpa);
    const norm = try Git.normalize(ed.gpa, contents);
    defer ed.gpa.free(norm);
    try b.text.insert(ed.gpa, 0, norm);
    b.final_newline = contents.len == 0 or contents[contents.len - 1] == '\n';
    b.syntax = Syntax.forPath(path);
    b.project = project_ops.projectOf(ed, path);
    const rel = try ed.normalizePath(path);
    defer ed.gpa.free(rel);
    b.label = try std.fmt.allocPrint(ed.gpa, "{s}: {s}", .{ claude_chat.who(ed), rel });
    // The base: the file as the editor has it (unsaved edits included), else on disk.
    const base: []u8 = if (bufferForPath(ed, path)) |open| try ed.gpa.dupe(u8, open.text.slice(0, open.text.len())) else blk: {
        const raw = Io.Dir.cwd().readFileAlloc(ed.io, path, ed.gpa, .limited(64 << 20)) catch break :blk try ed.gpa.dupe(u8, "");
        defer ed.gpa.free(raw);
        break :blk try Git.normalize(ed.gpa, raw);
    };
    defer ed.gpa.free(base);
    b.git = .{ .base = try Text.init(ed.gpa, base) };
    try ed.buffers.append(ed.gpa, b);
    window_ops.focusEditorWindow(ed);
    ed.switchTo(b);
    git_ops.updateGit(ed);
    // Start at the first change.
    if (b.git.?.hunks.items.len > 0) {
        const line = @min(b.git.?.hunks.items[0].new_start, b.text.lineCount() - 1);
        row_model.revealLine(ed, line);
        ed.setCursor(motions.firstNonBlank(&b.text, line));
    }
    ed.setMessage(.info, "{s} proposes changes to {s}: Enter takes it, Esc drops it (change it first if you like)", .{ claude_chat.who(ed), rel });
    return b;
}

/// Removes a proposal; windows showing it go back to the file.
pub fn closeProposal(ed: *Editor, b: *Buffer, path: []const u8) void {
    var still_open = false;
    for (ed.buffers.items) |o| still_open = still_open or o == b;
    if (!still_open) return;
    if (ed.buffer == b) ed.openFile(path) catch |err| ed.failed("open the file", err);
    b.modified = false;
    ed.killBuffer(b) catch |err| ed.failed("close the proposal", err);
}

/// `b` is being closed (`x` in the buffers, not Enter / Esc on it): if it
/// shows a proposal, that is dropped, and Claude told so (it waits for the
/// answer).
pub fn bufferClosed(ed: *Editor, b: *Buffer) void {
    if (ed.claude) |c| c.bufferClosed(b);
    if (ed.inline_edit.proposal == b) ed.inline_edit.proposal = null;
}

/// The open buffer for `path` (absolute or relative), if any.
pub fn bufferForPath(ed: *Editor, path: []const u8) ?*Buffer {
    const norm = ed.normalizePath(path) catch return null;
    defer ed.gpa.free(norm);
    return formatting.findBuffer(ed, norm);
}

/// Claude's `openFile`: in an editor window, at `start_text` if given.
pub fn openFromClaude(ed: *Editor, path: []const u8, start_text: ?[]const u8) !void {
    window_ops.focusEditorWindow(ed);
    try ed.openFile(path);
    const s0 = start_text orelse return;
    if (s0.len == 0) return;
    const t = ed.text();
    if (std.mem.indexOf(u8, t.slice(0, t.len()), s0)) |at| {
        row_model.revealLine(ed, t.lineOf(at));
        ed.setCursor(at);
    }
}

/// The current selection for Claude (`selection_changed`), as JSON; null
/// when no file is focused. Lines and characters are 0-based, the end
/// exclusive.
pub fn selectionJson(ed: *Editor, gpa: Allocator) ?[]u8 {
    if (ed.window.term != null) return null;
    const path = ed.buffer.path orelse return null;
    const abs = ed.absolutePath(path) catch return null;
    defer ed.gpa.free(abs);
    const t = ed.text();
    var start = ed.view.cursor;
    var end = ed.view.cursor;
    if (ed.mode == .visual) {
        const r = code_motion.visualRange(ed);
        start = r.start;
        end = @min(r.end, t.len());
    }
    const pos = struct {
        fn of(x: *const Text, p: usize) struct { line: usize, character: usize } {
            const l = x.lineOf(p);
            return .{ .line = l, .character = p - x.lineStart(l) };
        }
    }.of;
    const url = std.fmt.allocPrint(gpa, "file://{s}", .{abs}) catch return null;
    defer gpa.free(url);
    return std.json.Stringify.valueAlloc(gpa, .{
        .text = t.slice(start, @min(end, start + (100 << 10))),
        .filePath = abs,
        .fileUrl = url,
        .selection = .{ .start = pos(t, start), .end = pos(t, end), .isEmpty = start == end },
    }, .{}) catch null;
}

/// Open files, for Claude's `getOpenEditors`.
pub fn openEditorsJson(ed: *Editor, gpa: Allocator) ![]u8 {
    const Tab = struct { uri: []const u8, isActive: bool, label: []const u8, isDirty: bool };
    var tabs: std.ArrayList(Tab) = .empty;
    defer {
        for (tabs.items) |tab| gpa.free(tab.uri);
        tabs.deinit(gpa);
    }
    for (ed.buffers.items) |b| {
        const path = b.path orelse continue;
        const abs = try ed.absolutePath(path);
        defer ed.gpa.free(abs);
        try tabs.append(gpa, .{ .uri = try std.fmt.allocPrint(gpa, "file://{s}", .{abs}), .isActive = b == ed.buffer, .label = std.fs.path.basename(path), .isDirty = b.modified });
    }
    return std.json.Stringify.valueAlloc(gpa, .{ .tabs = tabs.items }, .{});
}

/// Language server diagnostics, for Claude's `getDiagnostics` (one file's,
/// by `file://` URI, or all).
pub fn diagnosticsJson(ed: *Editor, gpa: Allocator, uri: ?[]const u8) ![]u8 {
    const Pos = struct { line: u32, character: u32 };
    const D = struct { message: []const u8, severity: []const u8, range: struct { start: Pos, end: Pos }, source: []const u8 };
    const F = struct { uri: []u8, diagnostics: []D };
    var files: std.ArrayList(F) = .empty;
    defer {
        for (files.items) |f| {
            gpa.free(f.uri);
            gpa.free(f.diagnostics);
        }
        files.deinit(gpa);
    }
    const want: ?[]const u8 = if (uri) |u| (if (std.mem.startsWith(u8, u, "file://")) u[7..] else u) else null;
    for (ed.lsps.items) |l| {
        for (l.diagnostics.keys(), l.diagnostics.values()) |path, list| {
            const abs = try ed.absolutePath(path);
            defer ed.gpa.free(abs);
            if (want) |w| if (!std.mem.eql(u8, w, abs)) continue;
            const ds = try gpa.alloc(D, list.len);
            for (list, ds) |d, *o| o.* = .{
                .message = d.message,
                .severity = switch (d.severity) {
                    .err => "Error",
                    .warning => "Warning",
                    .info => "Information",
                    .hint => "Hint",
                },
                .range = .{ .start = .{ .line = d.line, .character = d.col }, .end = .{ .line = d.end_line, .character = d.end_col } },
                .source = Lsp.servers[l.index].name,
            };
            try files.append(gpa, .{ .uri = try std.fmt.allocPrint(gpa, "file://{s}", .{abs}), .diagnostics = ds });
        }
    }
    return std.json.Stringify.valueAlloc(gpa, files.items, .{});
}

/// `SPC a s`: mentions the selected lines (visual mode) or the file in
/// Claude's prompt, and shows the panel.
/// `SPC a s`: the selection (or file) goes to the conversation on hand: the
/// one zile draws (the last one picked, `SPC a r`), through the box to say
/// something about it; Claude Code's own terminal when that is on screen.
pub fn claudeMention(ed: *Editor) !void {
    const term_shown = if (ed.claude) |c| (if (c.term) |t| window_ops.windowShowing(ed, t) != null else false) else false;
    if (!term_shown) return claudeAskPrompt(ed);
    const target = try claudeTarget(ed) orelse return;
    defer ed.gpa.free(target.path);
    try showClaude(ed);
    ed.claude.?.mention(target.path, target.lines);
}

pub const ClaudeTarget = struct { path: []u8, lines: ?[2]usize };

/// The file (absolute) and lines (the visual selection's) to send.
pub fn claudeTarget(ed: *Editor) !?ClaudeTarget {
    if (ed.window.term != null) return null;
    const path = ed.buffer.path orelse {
        ed.setMessage(.info, "save the file first: {s} refers to files by path", .{claude_chat.who(ed)});
        return null;
    };
    const abs = try ed.absolutePath(path);
    var lines: ?[2]usize = null;
    if (ed.mode == .visual) {
        const t = ed.text();
        lines = .{ t.lineOf(@min(ed.view.anchor, ed.view.cursor)), t.lineOf(@max(ed.view.anchor, ed.view.cursor)) };
        code_motion.exitVisual(ed);
    }
    return .{ .path = abs, .lines = lines };
}

/// `SPC a i`: a floating vim buffer for something to tell Claude, without
/// going to its panel. Enter sends it and closes the box (the cursor stays
/// in the code); Esc is normal mode, and there closes it. Opened on a
/// selection, the message starts with those lines (`@path#L3-9`).
pub fn claudeAskPrompt(ed: *Editor) !void {
    if (ed.cmd.window != null) return;
    if (ed.claude_ask) |a| ed.gpa.free(a.path);
    ed.claude_ask = null;
    if (ed.mode == .visual) {
        if (ed.window.term == null) if (ed.buffer.path) |path| {
            const t = ed.text();
            const lines: [2]usize = .{ t.lineOf(@min(ed.view.anchor, ed.view.cursor)), t.lineOf(@max(ed.view.anchor, ed.view.cursor)) };
            ed.claude_ask = .{ .path = try ed.absolutePath(path), .lines = lines };
        };
        code_motion.holdVisual(ed);
    }
    try run_popup.editCommand(ed, "", .claude, null);
}

/// The box, started with `text` (a slash command taken from the picker),
/// to go on typing after it.
pub fn claudeAskWith(ed: *Editor, text: []const u8) !void {
    if (ed.cmd.window != null) run_popup.closeCommandEditor(ed);
    if (ed.claude_ask) |a| ed.gpa.free(a.path);
    ed.claude_ask = null;
    try run_popup.editCommand(ed, text, .claude, null);
    ed.setMode(.insert);
    ed.setCursor(ed.text().len());
}

/// The box's title: what it is, and the lines it was opened on.
pub fn tellTitle(ed: *const Editor, buf: []u8) []const u8 {
    const who = claude_chat.who(ed);
    const plain = std.fmt.bufPrint(buf, "Tell {s}", .{who}) catch "Tell";
    const ask = ed.claude_ask orelse return plain;
    const lines = ask.lines orelse return plain;
    const name = std.fs.path.basename(ask.path);
    return (if (lines[0] == lines[1])
        std.fmt.bufPrint(buf, "Tell {s} about {s}:{d}", .{ who, name, lines[0] + 1 })
    else
        std.fmt.bufPrint(buf, "Tell {s} about {s}:{d}-{d}", .{ who, name, lines[0] + 1, lines[1] + 1 })) catch "Tell";
}

/// What is typed into Claude's prompt for `text`: after the lines the box
/// was opened on, as Claude writes them itself (`@src/a.zig#L3-9`, the path
/// from the folder Claude runs in). Caller frees.
pub fn tellMessage(ed: *Editor, text: []const u8) ![]u8 {
    const ask = ed.claude_ask orelse return ed.gpa.dupe(u8, text);
    const lines = ask.lines orelse return ed.gpa.dupe(u8, text);
    const root = project_ops.projectRoot(ed);
    const path = if (ask.path.len > root.len + 1 and std.mem.startsWith(u8, ask.path, root) and ask.path[root.len] == '/') ask.path[root.len + 1 ..] else ask.path;
    if (lines[0] == lines[1]) return std.fmt.allocPrint(ed.gpa, "@{s}#L{d} {s}", .{ path, lines[0] + 1, text });
    return std.fmt.allocPrint(ed.gpa, "@{s}#L{d}-{d} {s}", .{ path, lines[0] + 1, lines[1] + 1, text });
}

/// Enter in the box: `text` goes to Claude and is sent. The panel is shown
/// (started, if need be) but the window the box was opened from keeps the
/// keyboard.
pub fn tellClaude(ed: *Editor, text: []const u8) !void {
    defer {
        if (ed.claude_ask) |a| ed.gpa.free(a.path);
        ed.claude_ask = null;
    }
    // Claude's own terminal, if that is what is on screen; else the
    // conversation zile draws.
    const term_shown = if (ed.claude) |c| (if (c.term) |t| window_ops.windowShowing(ed, t) != null else false) else false;
    if (!term_shown) {
        // (What is said as typed; the lines go with it, their text too.)
        const about: ?claude_chat.About = if (ed.claude_ask) |a| (if (a.lines) |l| .{ .path = a.path, .lines = l } else null) else null;
        return claude_chat.tell(ed, text, about);
    }
    const message = try tellMessage(ed, text);
    defer ed.gpa.free(message);
    const back = ed.window;
    try showClaude(ed);
    for (ed.window_list.items) |w| if (w == back) window_ops.focusWindow(ed, back);
    try ed.claude.?.say(ed, message);
}

/// A proposal changed by hand that Esc was pressed on once (and the edit it
/// was at): a second Esc drops it, the changes too.
var drop_armed: ?struct { buffer: *const Buffer, version: u64 } = null;

/// Enter / Esc in normal mode while a rewrite (`SPC a w`) or a change
/// proposed from Claude Code's terminal is the buffer showing: takes it,
/// or drops it. One changed by hand takes a second Esc to drop. True when
/// the key was for that.
pub fn proposalKey(ed: *Editor, take: bool) bool {
    const rewrite = if (ed.inline_edit.proposal) |p| p == ed.buffer else false;
    const diff: ?usize = if (rewrite) null else if (ed.claude) |c| c.diffFor(ed.buffer) else null;
    if (!rewrite and diff == null) return false;
    if (!take and ed.buffer.modified) {
        const armed = if (drop_armed) |d| d.buffer == ed.buffer and d.version == ed.buffer.edit_version else false;
        if (!armed) {
            drop_armed = .{ .buffer = ed.buffer, .version = ed.buffer.edit_version };
            ed.setMessage(.info, "Esc again drops it, your changes to it too (Enter takes it)", .{});
            return true;
        }
    }
    drop_armed = null;
    if (rewrite) {
        _ = @import("claude_inline.zig").resolve(ed, take);
    } else ed.claude.?.resolve(ed, diff.?, take);
    return true;
}

/// The accept / reject commands (in the command picker): accepts or
/// rejects the proposal shown (or shows the first one waiting, if another
/// buffer is shown).
pub fn claudeResolve(ed: *Editor, accept: bool) void {
    // A rewrite of a selection that is showing comes first.
    if (@import("claude_inline.zig").resolve(ed, accept)) return;
    // A tool of the conversation's waiting for permission comes first.
    if (claude_chat.answer(ed, accept)) return;
    const c = ed.claude orelse return ed.setMessage(.info, "no proposed changes", .{});
    if (c.diffFor(ed.buffer)) |i| return c.resolve(ed, i, accept);
    if (c.diffs.items.len == 0) return ed.setMessage(.info, "no proposed changes", .{});
    window_ops.focusEditorWindow(ed);
    ed.switchTo(c.diffs.items[0].buffer);
    ed.setMessage(.info, "{s}'s proposal for {s}: Enter takes it, Esc drops it", .{ claude_chat.who(ed), std.fs.path.basename(c.diffs.items[0].path) });
}
