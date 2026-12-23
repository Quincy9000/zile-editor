//! Notices files changing on disk while the editor sleeps. The UI loop
//! waits for input, so a file another program rewrites (Claude, a build,
//! git) would go unseen until the next key, its diagnostics meanwhile
//! arriving for text the buffer doesn't show yet. The kernel is asked to
//! watch the folders of the open files, and the whole of a project whose
//! language server has to be told of such changes (`watchTree`:
//! rust-analyzer runs `cargo check` only when told a file was saved), and
//! a thread wakes the loop when something in one is written. Linux only
//! (inotify): elsewhere the check made as input arrives is all there is.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Io = std.Io;

const supported = builtin.os.tag == .linux;
/// The watcher's own: its thread adds to these while the editor reads them.
const gpa = std.heap.smp_allocator;

var fd: c_int = -1;
var failed = false;
var changed: std.atomic.Value(bool) = .init(false);
var the_io: Io = undefined;
var mutex: Io.Mutex = .init;
/// The folder each watch is of (as it was given: relative or not).
var dirs: std.AutoHashMapUnmanaged(i32, []u8) = .empty;
/// The files written, moved or removed since `takePaths`.
var paths: std.ArrayList([]u8) = .empty;
/// The trees `watchTree` has been through (the editor's thread only).
var roots: std.ArrayList([]u8) = .empty;

/// As many folders as are watched, and as many changes as are kept between
/// two looks (more than that is a build or a checkout: one is enough).
const max_dirs = 8192;
const max_paths = 256;

const mask = linux.IN.CLOSE_WRITE | linux.IN.MOVED_TO | linux.IN.MOVED_FROM | linux.IN.CREATE | linux.IN.DELETE;

fn start(io: Io, wake: *const fn () void) bool {
    if (!supported or failed) return false;
    if (fd >= 0) return true;
    the_io = io;
    fd = std.c.inotify_init1(linux.IN.CLOEXEC);
    if (fd < 0) {
        failed = true;
        return false;
    }
    const t = std.Thread.spawn(.{}, run, .{ fd, wake }) catch {
        failed = true;
        return false;
    };
    t.detach();
    return true;
}

/// Watches folder `dir` alone. The lock is held.
fn addDir(dir: []const u8) void {
    if (dirs.count() >= max_dirs) return;
    var buf: [4096]u8 = undefined;
    if (dir.len >= buf.len) return;
    @memcpy(buf[0..dir.len], dir);
    buf[dir.len] = 0;
    const wd = std.c.inotify_add_watch(fd, buf[0..dir.len :0].ptr, mask);
    if (wd < 0) return;
    const slot = dirs.getOrPut(gpa, wd) catch return;
    if (slot.found_existing) return;
    slot.value_ptr.* = gpa.dupe(u8, dir) catch {
        _ = dirs.remove(wd);
        return;
    };
}

/// Watches `dir` and the folders below it, but hidden ones and the ones
/// builds write to (`target`, `node_modules`...). The lock is held.
fn addTree(dir: []const u8, depth: usize) void {
    addDir(dir);
    if (depth >= 24 or dirs.count() >= max_dirs) return;
    var d = Io.Dir.cwd().openDir(the_io, dir, .{ .iterate = true }) catch return;
    defer d.close(the_io);
    var it = d.iterate();
    while (it.next(the_io) catch null) |entry| {
        if (entry.kind != .directory or entry.name[0] == '.' or skipped(entry.name)) continue;
        const child = std.fs.path.join(gpa, &.{ dir, entry.name }) catch return;
        defer gpa.free(child);
        addTree(child, depth + 1);
    }
}

fn skipped(name: []const u8) bool {
    return @import("../picker/sources/files.zig").Files.skip_dirs.has(name);
}

/// Watches the folder `path` is in (watching one again changes nothing).
/// `wake` is called, from the watching thread, when a file in a watched
/// folder is written or moved into place.
pub fn watch(io: Io, path: []const u8, wake: *const fn () void) void {
    if (!start(io, wake)) return;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    addDir(std.fs.path.dirname(path) orelse ".");
}

/// Watches every folder of the project at `root` (once: asking again
/// changes nothing), and the ones made in it later.
pub fn watchTree(io: Io, root: []const u8, wake: *const fn () void) void {
    for (roots.items) |r| if (std.mem.eql(u8, r, root)) return;
    if (!start(io, wake)) return;
    const own = gpa.dupe(u8, root) catch return;
    roots.append(gpa, own) catch return gpa.free(own);
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    addTree(root, 0);
}

/// Whether a watched folder saw a write since this was last asked.
pub fn takeChanged() bool {
    return changed.swap(false, .acq_rel);
}

/// The files changed since this was last asked, each once, as their
/// folders were given (`freePaths` when done with them).
pub fn takePaths() [][]u8 {
    if (fd < 0) return &.{};
    mutex.lockUncancelable(the_io);
    defer mutex.unlock(the_io);
    return paths.toOwnedSlice(gpa) catch &.{};
}

pub fn freePaths(list: [][]u8) void {
    for (list) |p| gpa.free(p);
    gpa.free(list);
}

fn run(watch_fd: c_int, wake: *const fn () void) void {
    var buf: [8192]u8 align(@alignOf(linux.inotify_event)) = undefined;
    while (true) {
        const n = std.c.read(watch_fd, &buf, buf.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) return;
        var written = false;
        mutex.lockUncancelable(the_io);
        var at: usize = 0;
        const len: usize = @intCast(n);
        while (at + @sizeOf(linux.inotify_event) <= len) {
            const ev: *const linux.inotify_event = @ptrCast(@alignCast(buf[at..].ptr));
            const name_at = at + @sizeOf(linux.inotify_event);
            at = name_at + ev.len;
            if (ev.len == 0 or at > len) continue;
            const name = std.mem.sliceTo(buf[name_at..at], 0);
            const dir = dirs.get(ev.wd) orelse continue;
            const full = std.fs.path.join(gpa, &.{ dir, name }) catch continue;
            if (ev.mask & linux.IN.ISDIR != 0) {
                // A new folder of a watched tree is watched too.
                if (ev.mask & (linux.IN.CREATE | linux.IN.MOVED_TO) != 0 and name[0] != '.' and !skipped(name)) addTree(full, 0);
                gpa.free(full);
                continue;
            }
            // (A file just made has nothing in it yet: its write follows.)
            if (ev.mask & (linux.IN.CLOSE_WRITE | linux.IN.MOVED_TO | linux.IN.MOVED_FROM | linux.IN.DELETE) == 0) {
                gpa.free(full);
                continue;
            }
            written = true;
            const dup = for (paths.items) |p| {
                if (std.mem.eql(u8, p, full)) break true;
            } else false;
            if (dup or paths.items.len >= max_paths) gpa.free(full) else paths.append(gpa, full) catch gpa.free(full);
        }
        mutex.unlock(the_io);
        if (!written) continue;
        changed.store(true, .release);
        wake();
    }
}
