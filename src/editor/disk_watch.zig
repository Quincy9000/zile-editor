//! Notices files changing on disk while the editor sleeps. The UI loop
//! waits for input, so a file another program rewrites (Claude, a build,
//! git) would go unseen until the next key, its diagnostics meanwhile
//! arriving for text the buffer doesn't show yet. The kernel is asked to
//! watch the folders of the open files, and a thread wakes the loop when
//! something in one is written. Linux only (inotify): elsewhere the check
//! made as input arrives is all there is.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

const supported = builtin.os.tag == .linux;

var fd: c_int = -1;
var failed = false;
var changed: std.atomic.Value(bool) = .init(false);

/// Watches the folder `path` is in (watching one again changes nothing).
/// `wake` is called, from the watching thread, when a file in a watched
/// folder is written or moved into place.
pub fn watch(path: []const u8, wake: *const fn () void) void {
    if (!supported or failed) return;
    if (fd < 0) {
        fd = std.c.inotify_init1(linux.IN.CLOEXEC);
        if (fd < 0) {
            failed = true;
            return;
        }
        const t = std.Thread.spawn(.{}, run, .{ fd, wake }) catch {
            failed = true;
            return;
        };
        t.detach();
    }
    var buf: [4096]u8 = undefined;
    const dir = std.fs.path.dirname(path) orelse ".";
    if (dir.len >= buf.len) return;
    @memcpy(buf[0..dir.len], dir);
    buf[dir.len] = 0;
    _ = std.c.inotify_add_watch(fd, buf[0..dir.len :0].ptr, linux.IN.CLOSE_WRITE | linux.IN.MOVED_TO);
}

/// Whether a watched folder saw a write since this was last asked.
pub fn takeChanged() bool {
    return changed.swap(false, .acq_rel);
}

fn run(watch_fd: c_int, wake: *const fn () void) void {
    var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
    while (true) {
        const n = std.c.read(watch_fd, &buf, buf.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) return;
        changed.store(true, .release);
        wake();
    }
}
