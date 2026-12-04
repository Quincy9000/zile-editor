//! Colours a picker's preview on its own thread, so the rows and the text
//! never wait for tree-sitter: a grammar's first query compile, a big file.
//! The newest preview wins: one sent while another is being coloured stops
//! that one part way, as does closing the picker.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Syntax = @import("../syntax/Syntax.zig");
const languages = @import("../syntax/languages.zig");

const Colorer = @This();

gpa: Allocator,
io: Io,
wake: *const fn () void,
thread: std.Thread,
mutex: Io.Mutex = .init,
work: Io.Condition = .init,
/// The preview being coloured is no longer wanted: stop it.
cancel: languages.Cancel = .init(false),

// Guarded by `mutex`.
stop: bool = false,
/// The preview to colour next (its text owned).
job: ?Job = null,
/// The latest preview coloured, for `take`.
done: ?Done = null,

const Job = struct { gen: u32, lang: *languages.Language, text: []u8 };
const Done = struct { gen: u32, styles: []Syntax.Style };

pub fn create(gpa: Allocator, io: Io, wake: *const fn () void) !*Colorer {
    const k = try gpa.create(Colorer);
    errdefer gpa.destroy(k);
    k.* = .{ .gpa = gpa, .io = io, .wake = wake, .thread = undefined };
    k.thread = try std.Thread.spawn(.{}, run, .{k});
    return k;
}

pub fn destroy(k: *Colorer) void {
    k.mutex.lockUncancelable(k.io);
    k.stop = true;
    k.cancel.store(true, .monotonic);
    k.mutex.unlock(k.io);
    k.work.signal(k.io);
    k.thread.join();
    if (k.job) |j| k.gpa.free(j.text);
    if (k.done) |d| k.gpa.free(d.styles);
    k.gpa.destroy(k);
}

/// Colours `text` (copied) in `lang` for preview `gen`, instead of whatever
/// it was colouring.
pub fn send(k: *Colorer, gen: u32, lang: *languages.Language, text: []const u8) Allocator.Error!void {
    const copy = try k.gpa.dupe(u8, text);
    k.mutex.lockUncancelable(k.io);
    if (k.job) |old| k.gpa.free(old.text);
    k.job = .{ .gen = gen, .lang = lang, .text = copy };
    k.cancel.store(true, .monotonic);
    k.mutex.unlock(k.io);
    k.work.signal(k.io);
}

/// Preview `gen`'s colours (owned by the caller) once they're in.
pub fn take(k: *Colorer, gen: u32) ?[]Syntax.Style {
    k.mutex.lockUncancelable(k.io);
    defer k.mutex.unlock(k.io);
    const d = k.done orelse return null;
    if (d.gen != gen) return null;
    k.done = null;
    return d.styles;
}

fn run(k: *Colorer) void {
    while (true) {
        k.mutex.lockUncancelable(k.io);
        while (!k.stop and k.job == null) k.work.waitUncancelable(k.io, &k.mutex);
        if (k.stop) {
            k.mutex.unlock(k.io);
            return;
        }
        const job = k.job.?;
        k.job = null;
        k.cancel.store(false, .monotonic);
        k.mutex.unlock(k.io);

        defer k.gpa.free(job.text);
        var styles: std.ArrayList(Syntax.Style) = .empty;
        const whole = Syntax.highlightTextUnless(k.gpa, job.lang, job.text, &styles, &k.cancel) catch false;
        if (!whole or styles.items.len != job.text.len) {
            styles.deinit(k.gpa);
            continue;
        }
        const owned = styles.toOwnedSlice(k.gpa) catch {
            styles.deinit(k.gpa);
            continue;
        };
        k.mutex.lockUncancelable(k.io);
        if (k.done) |old| k.gpa.free(old.styles);
        k.done = .{ .gen = job.gen, .styles = owned };
        k.mutex.unlock(k.io);
        k.wake();
    }
}
