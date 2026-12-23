//! `gf`: opens the file named under the cursor (or selected): at its line
//! when one follows (`src/a.zig:12:5`), a folder in the explorer, a URL
//! outside zile. Nothing is known of any language: a name is looked for
//! beside the file, in the project and in the working folder.

const std = @import("std");
const Io = std.Io;
const Editor = @import("../Editor.zig");
const code_motion = @import("code_motion.zig");
const project_ops = @import("project_ops.zig");

pub const Named = struct { path: []const u8, line: ?usize = null, col: usize = 0 };

/// A character of a file's name (or a URL) in text.
fn isNameByte(b: u8) bool {
    return b >= 0x80 or std.ascii.isAlphanumeric(b) or std.mem.indexOfScalar(u8, "/._-+~@$%#=?&:,", b) != null;
}

/// The name at `col` of `line`, else the first one after it.
pub fn nameAt(line: []const u8, col: usize) ?[]const u8 {
    var at = col;
    while (at < line.len and !isNameByte(line[at])) at += 1;
    if (at >= line.len) return null;
    var start = at;
    var end = at;
    while (start > 0 and isNameByte(line[start - 1])) start -= 1;
    while (end < line.len and isNameByte(line[end])) end += 1;
    // What ends a sentence, or sets a name off, isn't in it.
    const name = std.mem.trim(u8, line[start..end], ",:=?&");
    const cut = std.mem.trimEnd(u8, name, ".");
    const out = if (cut.len > 0) cut else name; // (`..` is one)
    return if (out.len > 0) out else null;
}

pub fn isUrl(name: []const u8) bool {
    const at = std.mem.indexOf(u8, name, "://") orelse return false;
    if (at == 0) return false;
    for (name[0..at]) |b| if (!std.ascii.isAlphabetic(b)) return false;
    return !std.mem.startsWith(u8, name, "file://");
}

/// The path, and the line and column after it (`:12`, `:12:5`).
pub fn parse(name: []const u8) Named {
    var out: Named = .{ .path = name };
    var numbers: [2]?usize = .{ null, null };
    for (&numbers) |*n| {
        const colon = std.mem.lastIndexOfScalar(u8, out.path, ':') orelse break;
        if (colon == 0) break;
        n.* = std.fmt.parseInt(usize, out.path[colon + 1 ..], 10) catch break;
        out.path = out.path[0..colon];
    }
    if (numbers[1]) |line| {
        out.line = line -| 1;
        out.col = numbers[0].? -| 1;
    } else if (numbers[0]) |line| out.line = line -| 1;
    return out;
}

/// `gf`.
pub fn open(ed: *Editor) !void {
    const t = ed.text();
    var name: []const u8 = undefined;
    if (ed.mode == .visual) {
        const r = code_motion.visualRange(ed);
        name = std.mem.trim(u8, t.slice(r.start, r.end), " \t\n\"'`<>()[]");
        if (std.mem.indexOfScalar(u8, name, '\n') != null) return ed.setMessage(.info, "select one file name", .{});
        code_motion.exitVisual(ed);
    } else {
        const line = ed.cursorLine();
        const col = ed.view.cursor - t.lineStart(line);
        name = nameAt(t.lineSlice(line), col) orelse "";
        // Not on a file's name (`import` of an import): one on the line.
        if (try elsewhere(ed, t.lineSlice(line), col, name)) |other| name = other;
    }
    if (name.len == 0) return ed.setMessage(.info, "no file name here", .{});
    // (A copy: opening a file may free the text it is in.)
    const owned = try ed.gpa.dupe(u8, name);
    defer ed.gpa.free(owned);
    if (isUrl(owned)) return openOutside(ed, owned);
    const named = if (std.mem.startsWith(u8, owned, "file://")) parse(owned["file://".len..]) else parse(owned);
    const found = try find(ed, named.path) orelse {
        // The whole of it, if a `:12` was part of the name after all.
        const whole = try find(ed, owned) orelse return ed.setMessage(.info, "no file {s}", .{named.path});
        defer ed.gpa.free(whole);
        return go(ed, .{ .path = whole });
    };
    defer ed.gpa.free(found);
    try go(ed, .{ .path = found, .line = named.line, .col = named.col });
}

/// When `name`, at the cursor, is no file and no link: the first on `line`
/// after the cursor that is, else the first before it. Only what looks
/// like a path (`x.y`, `x/y`), not any word.
fn elsewhere(ed: *Editor, line: []const u8, col: usize, name: []const u8) !?[]const u8 {
    if (try names(ed, name)) return null;
    for ([_][2]usize{ .{ col, line.len }, .{ 0, col } }) |part| {
        var at = part[0];
        while (at < part[1]) {
            const next = nameAt(line, at) orelse break;
            const start = @intFromPtr(next.ptr) - @intFromPtr(line.ptr);
            at = @max(at, start) + next.len;
            if (std.mem.indexOfAny(u8, next, "./") == null) continue;
            if (try names(ed, next)) return next;
        }
    }
    return null;
}

/// Whether `name` is a file that is there, or a link.
fn names(ed: *Editor, name: []const u8) !bool {
    if (isUrl(name)) return true;
    for ([_][]const u8{ parse(name).path, name }) |n| if (try find(ed, n)) |p| {
        ed.gpa.free(p);
        return true;
    };
    return false;
}

fn go(ed: *Editor, to: Named) !void {
    const st = Io.Dir.cwd().statFile(ed.io, to.path, .{}) catch null;
    if (st != null and st.?.kind == .directory) return ed.openArg(to.path);
    if (to.line) |line| return ed.jumpTo(to.path, line, to.col);
    Editor.jumplist.pushJump(ed);
    try ed.openFile(to.path);
}

/// The file `name` means, absolute; null when there is none. Caller frees.
fn find(ed: *Editor, name: []const u8) !?[]u8 {
    if (name.len == 0) return null;
    if (name[0] == '~' and (name.len == 1 or name[1] == '/')) {
        const home = std.mem.span(std.c.getenv("HOME") orelse return null);
        return existing(ed, home, std.mem.trimStart(u8, name[1..], "/"));
    }
    if (std.fs.path.isAbsolute(name)) if (try existing(ed, "/", name)) |p| return p;
    var here: ?[]u8 = null;
    defer if (here) |h| ed.gpa.free(h);
    var own_ext: []const u8 = "";
    if (ed.buffer.path) |p| {
        here = try ed.absolutePath(std.fs.path.dirname(p) orelse ".");
        own_ext = std.fs.path.extension(p);
    }
    const folders = [_][]const u8{ here orelse ed.cwd, project_ops.projectRoot(ed), ed.cwd };
    // As it is; as an import names it (without the extension this file has);
    // as a diff does (`a/src/x`); as the web does (`/x` from the top).
    var with_ext_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const with_ext = std.fmt.bufPrint(&with_ext_buf, "{s}{s}", .{ name, own_ext }) catch name;
    const in_diff = if (name.len > 2 and (name[0] == 'a' or name[0] == 'b') and name[1] == '/') name[2..] else name;
    for ([_][]const u8{ name, with_ext, in_diff }) |n| {
        const rel = std.mem.trimStart(u8, n, "/");
        if (rel.len == 0) continue;
        for (folders) |f| if (try existing(ed, f, rel)) |p| return p;
    }
    return null;
}

fn existing(ed: *Editor, folder: []const u8, name: []const u8) !?[]u8 {
    const p = try std.fs.path.resolve(ed.gpa, &.{ ed.cwd, folder, name });
    Io.Dir.cwd().access(ed.io, p, .{}) catch {
        ed.gpa.free(p);
        return null;
    };
    return p;
}

/// A URL: whatever the desktop opens it with.
fn openOutside(ed: *Editor, url: []const u8) !void {
    if (@import("builtin").is_test) return ed.setMessage(.info, "opening {s}", .{url});
    // (Through the shell, in the background: nothing here waits for a browser.)
    var child = std.process.spawn(ed.io, .{
        .argv = &.{ "/bin/sh", "-c", "command -v xdg-open >/dev/null || exit 1; xdg-open \"$1\" >/dev/null 2>&1 &", "sh", url },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch |err| return ed.failed("open the link", err);
    const term = child.wait(ed.io) catch |err| return ed.failed("open the link", err);
    if (!term.success()) return ed.setMessage(.err, "xdg-open isn't installed", .{});
    ed.setMessage(.info, "opening {s}", .{url});
}

test "names and places in text" {
    const expect = std.testing.expectEqualStrings;
    try expect("src/a.zig:12:5", nameAt("see src/a.zig:12:5, there", 6).?);
    try expect("./b", nameAt("import x from './b';", 0 + 15).?);
    try expect("https://x.org/a?b=1", nameAt("(https://x.org/a?b=1).", 3).?);
    try expect("..", nameAt("cd ..", 3).?);
    try std.testing.expectEqual(null, nameAt("a (", 2));
    try std.testing.expect(isUrl("https://x.org"));
    try std.testing.expect(!isUrl("a/b"));
    const p = parse("src/a.zig:12:5");
    try expect("src/a.zig", p.path);
    try std.testing.expectEqual(11, p.line.?);
    try std.testing.expectEqual(4, p.col);
    try std.testing.expectEqual(6, parse("x:7").line.?);
    try std.testing.expectEqual(null, parse("x:y").line);
}
