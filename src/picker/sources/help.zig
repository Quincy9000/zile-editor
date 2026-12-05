//! Commands (`SPC :`), key help and man pages.

const std = @import("std");
const Io = std.Io;
const Editor = @import("../../Editor.zig");
const Engine = @import("../Engine.zig");
const Items = @import("../Items.zig");
const Item = Items.Item;
const commands = @import("../../commands.zig");
const keys = @import("../../input/keys.zig");
const keymap = @import("../../input/keymap.zig");
const inlay = @import("../../editor/inlay.zig");

const sources = @import("../sources.zig");
const Preview = sources.Preview;
const StartMode = sources.StartMode;

const menus = @import("menus.zig").menus;

const streamCommand = @import("search.zig").streamCommand;

/// `SPC l m`: manual pages for C functions and system calls (sections 2
/// and 3). Enter opens the page in a buffer.
pub const ManPages = struct {
    pub const title = "Manual pages";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .insert;

    pub fn produce(e: *Engine) anyerror!void {
        _ = try streamCommand(e, &.{ "apropos", "-s", "2,3", "." }, '\n', {}, add);
    }

    /// "name (3) - what it does"
    pub fn add(_: void, e: *Engine, record: []const u8) !bool {
        const open = std.mem.indexOf(u8, record, " (") orelse return true;
        const close = std.mem.indexOfScalarPos(u8, record, open, ')') orelse return true;
        const section = record[open + 2 .. close];
        // The C library and the kernel, not Perl's modules.
        if (section.len == 0 or (section[0] != '2' and section[0] != '3')) return true;
        if (std.mem.eql(u8, section, "3perl") or std.mem.eql(u8, section, "3pm")) return true;
        var buf: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{s}({s})", .{ record[0..open], section }) catch return true;
        const dash = std.mem.indexOfPos(u8, record, close, "- ");
        try e.items.append(.{ .text = text, .detail = if (dash) |d| std.mem.trim(u8, record[d + 2 ..], " ") else "" });
        return true;
    }

    /// The page's text for "name(section)". Caller frees.
    fn page(ed: *Editor, entry: []const u8) !?[]u8 {
        const open = std.mem.lastIndexOfScalar(u8, entry, '(') orelse return null;
        if (entry.len < open + 3) return null;
        const r = std.process.run(ed.gpa, ed.io, .{ .argv = &.{ "man", entry[open + 1 .. entry.len - 1], entry[0..open] } }) catch return null;
        defer ed.gpa.free(r.stderr);
        errdefer ed.gpa.free(r.stdout);
        if (!r.term.success()) {
            ed.gpa.free(r.stdout);
            return null;
        }
        // Bold and underline arrive as overstrikes ("x\bx"): keep the letters.
        var n: usize = 0;
        for (r.stdout) |b| {
            if (b == 0x08) {
                n -|= 1;
            } else {
                r.stdout[n] = b;
                n += 1;
            }
        }
        return try ed.gpa.realloc(r.stdout, n);
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        const text = try page(ed, item.text) orelse return ed.setMessage(.err, "no manual page for {s}", .{item.text});
        defer ed.gpa.free(text);
        var label: [300]u8 = undefined;
        try inlay.openTextBuffer(ed, std.fmt.bufPrint(&label, "man {s}", .{item.text}) catch "man", text);
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        const text = try page(ed, item.text) orelse return;
        defer ed.gpa.free(text);
        try out.text.appendSlice(ed.gpa, text);
    }
};

pub const Commands = struct {
    pub const title = "Command";
    pub const prefix: ?u8 = '>';
    pub const start_mode: StartMode = .insert;

    pub fn fill(ed: *Editor, items: *Items) !void {
        for (&commands.all, 0..) |*c, i| {
            if (c.hidden) continue;
            var buf: [64]u8 = undefined;
            var w: Io.Writer = .fixed(&buf);
            if (ed.keymap.firstBinding(.normal, c)) |seq| keys.formatSequenceDisplay(seq, &w) catch {};
            try items.append(.{ .text = c.name, .detail = w.buffered(), .id = @intCast(i) });
        }
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        try ed.runCommand(&commands.all[item.id]);
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        const c = &commands.all[item.id];
        try out.text.print(ed.gpa, "{s}\n\n{s}\n", .{ c.name, c.doc });
        if (item.detail.len > 0) try out.text.print(ed.gpa, "\nkey: {s}\n", .{item.detail});
    }
};

/// `SPC f k`: every key binding in every mode, searchable by what it does.
/// Enter runs it (a normal-mode command; others only say their keys).
pub const Help = struct {
    pub const title = "Keys";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .insert;

    const mode_letters = [_]struct { keymap.Mode, []const u8 }{
        .{ .normal, "n" }, .{ .visual, "v" },        .{ .operator, "o" }, .{ .insert, "i" },
        .{ .picker, "p" }, .{ .picker_normal, "P" }, .{ .search, "/" },
    };

    fn sameKeys(a: []const keys.KeyEvent, b: []const keys.KeyEvent) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (!x.eql(y)) return false;
        return true;
    }

    fn commandIndex(cmd: *const commands.Command) u32 {
        return @intCast((@intFromPtr(cmd) - @intFromPtr(&commands.all[0])) / @sizeOf(commands.Command));
    }

    pub fn fill(ed: *Editor, items: *Items) !void {
        var text_buf: [200]u8 = undefined;
        var detail_buf: [96]u8 = undefined;
        for (mode_letters, 0..) |ml, mi| {
            for (ed.keymap.modes.getPtrConst(ml[0]).items) |b| {
                // One row per key and command: the modes it works in together.
                var seen = false;
                for (mode_letters[0..mi]) |earlier| {
                    for (ed.keymap.modes.getPtrConst(earlier[0]).items) |o| {
                        if (o.command == b.command and sameKeys(o.seq, b.seq)) seen = true;
                    }
                }
                if (seen) continue;
                var w: Io.Writer = .fixed(&detail_buf);
                keys.formatSequenceDisplay(b.seq, &w) catch {};
                w.writeAll("  ") catch {};
                for (mode_letters[mi..]) |later| {
                    for (ed.keymap.modes.getPtrConst(later[0]).items) |o| {
                        if (o.command == b.command and sameKeys(o.seq, b.seq)) {
                            w.writeAll(later[1]) catch {};
                            break;
                        }
                    }
                }
                const text = std.fmt.bufPrint(&text_buf, "{s}  ({s})", .{ b.command.doc, b.command.name }) catch b.command.doc;
                try items.append(.{ .text = text, .detail = w.buffered(), .id = commandIndex(b.command) });
            }
        }
        // The menus' rows: `SPC b`, `SPC l r`...
        for (menus) |m| for (m[1]) |e| {
            const cmd = commands.find(e.command) orelse continue;
            const key: []const u8 = if (e.key == ' ') "SPC" else &[_]u8{e.key};
            const detail = std.fmt.bufPrint(&detail_buf, "{s}{s}  menu", .{ m[0], key }) catch continue;
            const text = std.fmt.bufPrint(&text_buf, "{s}  ({s})", .{ e.label, cmd.name }) catch continue;
            try items.append(.{ .text = text, .detail = detail, .id = commandIndex(cmd) });
        };
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        if (item.id >= commands.all.len) return;
        const cmd = &commands.all[item.id];
        // Only what makes sense from here: a command with a normal-mode key,
        // or a menu row.
        const in_menu = std.mem.endsWith(u8, item.detail, "menu");
        if (!in_menu and ed.keymap.firstBinding(.normal, cmd) == null) return ed.setMessage(.info, "{s}: {s}", .{ item.detail, cmd.doc });
        try ed.runCommand(cmd);
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        if (item.id >= commands.all.len) return;
        const cmd = &commands.all[item.id];
        try out.text.print(ed.gpa, "{s}\n\n{s}\n\nkeys (n normal, v visual, o after an operator,\ni insert, p picker, P picker list, / search):\n", .{ cmd.name, cmd.doc });
        for (mode_letters) |ml| {
            for (ed.keymap.modes.getPtrConst(ml[0]).items) |b| {
                if (b.command != cmd) continue;
                var buf: [64]u8 = undefined;
                var w: Io.Writer = .fixed(&buf);
                keys.formatSequenceDisplay(b.seq, &w) catch {};
                try out.text.print(ed.gpa, "  {s}  {s}\n", .{ ml[1], w.buffered() });
            }
        }
    }
};
