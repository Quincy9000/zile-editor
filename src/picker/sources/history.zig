//! Where you have been and what you did: jumps, the quickfix list, marks,
//! registers, the undo tree and past messages.

const std = @import("std");
const Io = std.Io;
const Editor = @import("../../Editor.zig");
const Items = @import("../Items.zig");
const Item = Items.Item;
const state_files = @import("../../editor/state_files.zig");
const project_ops = @import("../../editor/project_ops.zig");
const inlay = @import("../../editor/inlay.zig");
const jumplist = @import("../../editor/jumplist.zig");
const quickfix_list = @import("../../editor/quickfix_list.zig");

const sources = @import("../sources.zig");
const Action = sources.Action;
const Location = sources.Location;
const Preview = sources.Preview;
const StartMode = sources.StartMode;

const Files = @import("files.zig").Files;

const previewAt = @import("search.zig").previewAt;

/// `SPC f n`: every message and notification so far, newest first. Enter
/// copies one.
pub const Messages = struct {
    pub const title = "Messages";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    pub fn fill(ed: *Editor, items: *Items) !void {
        var i = ed.history.items.len;
        while (i > 0) {
            i -= 1;
            const h = ed.history.items[i];
            try items.append(.{ .text = h.text, .detail = if (h.kind == .err) "error" else "", .id = @intCast(i) });
        }
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        try ed.registers.store(null, .yank, item.text, false);
        ed.setMessage(.info, "copied the message", .{});
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        // Wrapped: messages are one long line.
        var col: usize = 0;
        var words = std.mem.tokenizeScalar(u8, item.text, ' ');
        while (words.next()) |w| {
            if (col > 0 and col + w.len > 60) {
                try out.text.append(ed.gpa, '\n');
                col = 0;
            } else if (col > 0) {
                try out.text.append(ed.gpa, ' ');
                col += 1;
            }
            try out.text.appendSlice(ed.gpa, w);
            col += w.len;
        }
    }
};

/// `SPC f j`: the jumplist, newest first, with the line each jump left.
pub const Jumps = struct {
    pub const title = "Jumplist";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    pub fn fill(ed: *Editor, items: *Items) !void {
        state_files.loadCurrentProjectPlaces(ed);
        var i = ed.jumps.items.len;
        while (i > 0) {
            i -= 1;
            const j = ed.jumps.items[i];
            // Not where the cursor already is: the next place instead.
            if (jumplist.isHere(ed, j)) continue;
            var buf: [512]u8 = undefined;
            const name = if (j.buffer) |b| b.displayName() else j.path orelse "?";
            if (j.buffer) |b| {
                const t = &b.text;
                const line = t.lineOf(@min(j.pos, t.len()));
                const detail = std.fmt.bufPrint(&buf, "{s}:{d}", .{ name, line + 1 }) catch name;
                const text = std.mem.trim(u8, t.lineSlice(line), " \t");
                try items.append(.{ .text = if (text.len > 0) text else "(blank line)", .detail = detail, .id = @intCast(i) });
            } else {
                try items.append(.{ .text = "(closed file)", .detail = name, .id = @intCast(i) });
            }
        }
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        try jumplist.pickJump(ed, item.id);
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        if (item.id >= ed.jumps.items.len) return;
        const j = ed.jumps.items[item.id];
        if (j.buffer) |b| {
            try out.setCode(ed.gpa, b.text.slice(0, b.text.len()), b.path);
            out.focus_line = b.text.lineOf(@min(j.pos, b.text.len()));
        } else if (j.path) |p| try Files.previewPath(ed, p, out);
    }
};

/// `SPC f q`: the quickfix list, a picker like any other: each entry with
/// its file and line number, previewed at that line.
pub const Quickfix = struct {
    pub const step = .quickfix;
    pub const title = "Quickfix";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    pub fn fill(ed: *Editor, items: *Items) !void {
        for (ed.quickfix.list.items, 0..) |q, i| {
            var buf: [512]u8 = undefined;
            const detail = std.fmt.bufPrint(&buf, "{s}:{d}", .{ shortPath(project_ops.projectRoot(ed), q.path), q.line + 1 }) catch q.path;
            try items.append(.{ .text = q.text, .detail = detail, .id = @intCast(i) });
        }
    }

    pub const item_actions = sources.copyActions(@This());

    pub fn accept(ed: *Editor, item: Item) !void {
        try quickfix_list.goQuickfix(ed, item.id);
    }

    pub fn location(ed: *Editor, item: Item) !?Location {
        if (item.id >= ed.quickfix.list.items.len) return null;
        const q = ed.quickfix.list.items[item.id];
        return .{ .path = try ed.gpa.dupe(u8, q.path), .line = q.line, .col = q.col };
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        if (item.id >= ed.quickfix.list.items.len) return;
        const q = ed.quickfix.list.items[item.id];
        try previewAt(ed, q.path, q.line, out);
    }
};

/// A path for display: relative inside `cwd`, else its last two parts.
pub fn shortPath(cwd: []const u8, path: []const u8) []const u8 {
    if (std.mem.startsWith(u8, path, cwd) and path.len > cwd.len + 1 and path[cwd.len] == '/') return path[cwd.len + 1 ..];
    if (!std.fs.path.isAbsolute(path)) return path;
    const base_start = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    const parent_start = std.mem.lastIndexOfScalar(u8, path[0..base_start], '/') orelse return path;
    return path[parent_start + 1 ..];
}

/// Text for one row: the first `max` bytes, line breaks shown as "↵".
fn oneLine(buf: []u8, text: []const u8) []const u8 {
    var n: usize = 0;
    for (text) |b| {
        if (b == '\n') {
            if (n + 3 > buf.len) break;
            @memcpy(buf[n..][0..3], "↵");
            n += 3;
        } else {
            if (n + 1 > buf.len) break;
            buf[n] = if (b == '\t') ' ' else b;
            n += 1;
        }
    }
    return buf[0..n];
}

/// `SPC f y`: every register that holds something; Enter pastes it.
pub const RegisterList = struct {
    pub const title = "Registers";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    const names = "\"0123456789abcdefghijklmnopqrstuvwxyz-";

    pub fn fill(ed: *Editor, items: *Items) !void {
        var buf: [300]u8 = undefined;
        for (names) |name| {
            const v = ed.registers.get(name) orelse continue;
            const label = [_]u8{ '"', name };
            try items.append(.{ .text = oneLine(&buf, v.text), .detail = &label, .id = name });
        }
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        try inlay.pasteRegister(ed, @intCast(item.id));
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        const v = ed.registers.get(@as(u8, @intCast(item.id))) orelse return;
        try out.text.appendSlice(ed.gpa, v.text);
    }
};

/// `SPC m`: the bookmarks (`m` and a key), of every file. Each row starts
/// with its name, so typing it finds the row.
pub const Marks = struct {
    pub const title = "Bookmarks";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .insert;

    fn remove(ed: *Editor, item: ?Item) anyerror!void {
        jumplist.removeMark(ed, (item orelse return).id);
    }

    pub const item_actions = [_]Action{
        .{ .label = "remove", .key = 'd', .stay = true, .run = remove },
    };

    pub fn fill(ed: *Editor, items: *Items) !void {
        state_files.loadCurrentProjectPlaces(ed);
        var buf: [512]u8 = undefined;
        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(ed.gpa);
        // The one longest left alone first (a jump to one puts it last).
        for (ed.marks.items, 0..) |m, i| {
            const name = if (m.buffer) |b| b.displayName() else m.path orelse "?";
            var shown_buf: [4]u8 = undefined;
            row.clearRetainingCapacity();
            try row.print(ed.gpa, "{s}  ", .{m.shown(&shown_buf)});
            if (m.buffer) |b| {
                const t = &b.text;
                const line = t.lineOf(@min(m.pos, t.len()));
                const detail = std.fmt.bufPrint(&buf, "{s}:{d}", .{ name, line + 1 }) catch name;
                const text = std.mem.trim(u8, t.lineSlice(line), " \t");
                try row.appendSlice(ed.gpa, if (text.len > 0) text else "(blank line)");
                try items.append(.{ .text = row.items, .detail = detail, .id = @intCast(i) });
            } else {
                try row.appendSlice(ed.gpa, "(closed file)");
                try items.append(.{ .text = row.items, .detail = name, .id = @intCast(i) });
            }
        }
        if (items.count() == 0) ed.setMessage(.info, "no bookmarks yet (m and a key makes one)", .{});
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        if (item.id >= ed.marks.items.len) return;
        jumplist.pushJump(ed);
        try jumplist.goMark(ed, ed.marks.items[item.id], true);
        jumplist.markVisited(ed, item.id);
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        if (item.id >= ed.marks.items.len) return;
        const m = ed.marks.items[item.id];
        if (m.buffer) |b| {
            try out.setCode(ed.gpa, b.text.slice(0, b.text.len()), b.path);
            out.focus_line = b.text.lineOf(@min(m.pos, b.text.len()));
        } else if (m.path) |p| try Files.previewPath(ed, p, out);
    }
};

/// `SPC f u`: every state of the buffer's undo tree, newest first, branches
/// you undid away from included. Enter takes the buffer there.
pub const UndoHistory = struct {
    pub const title = "Undo history";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    pub fn fill(ed: *Editor, items: *Items) !void {
        const h = &ed.buffer.history;
        try h.commit(ed.gpa);
        var buf: [200]u8 = undefined;
        var detail_buf: [48]u8 = undefined;
        var i = h.nodes.items.len;
        while (i > 0) {
            i -= 1;
            const node = h.nodes.items[i];
            var w: Io.Writer = .fixed(&buf);
            if (i == 0) {
                w.writeAll("the file as opened") catch {};
            } else for (node.ops, 0..) |op, k| {
                if (k > 0) w.writeAll("  ") catch break;
                var text_buf: [80]u8 = undefined;
                w.print("{s}{s}", .{ if (op.kind == .insert) "+ " else "- ", oneLine(&text_buf, op.text) }) catch break;
            }
            const here: []const u8 = if (i == h.current) "now" else if (i == h.saved) "saved" else "";
            const detail = std.fmt.bufPrint(&detail_buf, "{s}  #{d}", .{ here, i }) catch "";
            try items.append(.{ .text = w.buffered(), .detail = detail, .id = @intCast(i) });
        }
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        try inlay.undoTo(ed, item.id);
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        const h = &ed.buffer.history;
        if (item.id >= h.nodes.items.len) return;
        if (item.id == 0) return out.text.appendSlice(ed.gpa, "The file as it was when opened.");
        for (h.nodes.items[item.id].ops) |op| {
            var lines = std.mem.splitScalar(u8, op.text, '\n');
            while (lines.next()) |line| try out.text.print(ed.gpa, "{s} {s}\n", .{ if (op.kind == .insert) "+" else "-", line });
        }
    }
};
