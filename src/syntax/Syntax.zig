//! Tree-sitter state for one buffer: the parser, the syntax tree, and the
//! highlight styles of the visible region.
//!
//! Edits are reported (`noteInsert`/`noteDelete`) before they are applied, so
//! the tree can be adjusted with `ts_tree_edit`; `update` then reparses
//! incrementally, at most once per frame.
//!
//! A big text's first parse runs on a thread of its own (`updateSoon`): the
//! file shows at once, and its colours come when the parse is done.

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("tree_sitter");
const Text = @import("../core/Text.zig");
const languages = @import("languages.zig");
const text_change = @import("../core/text_change.zig");

pub const Style = languages.Style;

const Syntax = @This();

lang: *languages.Language,
parser: *c.TSParser,
cursor: *c.TSQueryCursor,
tree: ?*c.TSTree = null,
/// Edited since the last parse.
dirty: bool = true,
/// Bumped on every parse.
version: u64 = 0,
/// The first parse, while it runs on its own thread (`updateSoon`).
background: ?*Background = null,

/// The languages inside this one (markdown's text and code fences), parsed
/// for `injected_version`: only highlighting needs them.
injected: std.ArrayList(Injected) = .empty,
injected_version: u64 = std.math.maxInt(u64),

/// Styles for bytes `[hl_start, hl_start + styles.len)`, valid for `hl_version`.
styles: std.ArrayList(Style) = .empty,
hl_start: usize = 0,
hl_version: u64 = std.math.maxInt(u64),

pub fn forPath(path: []const u8) ?Syntax {
    const lang = languages.forPath(path) orelse return null;
    return init(lang);
}

/// By the file's name, else by its `#!` line.
pub fn forFile(path: []const u8, text: []const u8) ?Syntax {
    if (forPath(path)) |s| return s;
    const first = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    return init(languages.forShebang(first) orelse return null);
}

pub fn init(lang: *languages.Language) ?Syntax {
    // No grammar installed for it: plain text.
    const grammar = lang.ts() orelse return null;
    const parser = c.ts_parser_new() orelse return null;
    if (!c.ts_parser_set_language(parser, grammar)) {
        c.ts_parser_delete(parser);
        return null;
    }
    const cursor = c.ts_query_cursor_new() orelse {
        c.ts_parser_delete(parser);
        return null;
    };
    return .{ .lang = lang, .parser = parser, .cursor = cursor };
}

pub fn deinit(s: *Syntax, gpa: Allocator) void {
    if (s.background) |job| {
        job.cancel.store(true, .monotonic);
        job.thread.join();
        job.destroy();
    }
    freeInjected(gpa, &s.injected);
    if (s.tree) |t| c.ts_tree_delete(t);
    c.ts_query_cursor_delete(s.cursor);
    c.ts_parser_delete(s.parser);
    s.styles.deinit(gpa);
    s.* = undefined;
}

fn point(t: *const Text, pos: usize) c.TSPoint {
    const line = t.lineOf(pos);
    return .{ .row = @intCast(line), .column = @intCast(pos - t.lineStart(line)) };
}

/// Call before inserting `bytes` at `pos`.
pub fn noteInsert(s: *Syntax, t: *const Text, pos: usize, bytes: []const u8) void {
    s.dirty = true;
    const tree = s.tree orelse return;
    const start = point(t, pos);
    var end = start;
    if (std.mem.lastIndexOfScalar(u8, bytes, '\n')) |last_nl| {
        end.row += @intCast(std.mem.count(u8, bytes, "\n"));
        end.column = @intCast(bytes.len - last_nl - 1);
    } else end.column += @intCast(bytes.len);
    const edit: c.TSInputEdit = .{
        .start_byte = @intCast(pos),
        .old_end_byte = @intCast(pos),
        .new_end_byte = @intCast(pos + bytes.len),
        .start_point = start,
        .old_end_point = start,
        .new_end_point = end,
    };
    c.ts_tree_edit(tree, &edit);
}

/// Call before deleting `[start, end)`.
pub fn noteDelete(s: *Syntax, t: *const Text, start: usize, end: usize) void {
    s.dirty = true;
    const tree = s.tree orelse return;
    const sp = point(t, start);
    const edit: c.TSInputEdit = .{
        .start_byte = @intCast(start),
        .old_end_byte = @intCast(end),
        .new_end_byte = @intCast(start),
        .start_point = sp,
        .old_end_point = point(t, end),
        .new_end_point = sp,
    };
    c.ts_tree_edit(tree, &edit);
}

/// Reparses if the text changed (incrementally, reusing the edited tree),
/// first waiting for a parse running on its own thread.
pub fn update(s: *Syntax, t: *const Text) void {
    if (s.background) |job| {
        s.background = null;
        s.adopt(job, t);
    }
    if (!s.dirty) return;
    const bytes = t.slice(0, t.len());
    const new = c.ts_parser_parse_string(s.parser, s.tree, bytes.ptr, @intCast(bytes.len)) orelse return;
    if (s.tree) |old| c.ts_tree_delete(old);
    s.tree = new;
    s.dirty = false;
    s.version += 1;
}

/// Texts this big or bigger get their first parse on a thread of their own
/// by `updateSoon`: some 20 ms of parsing (a 6 MB file takes half a second).
pub const background_min = 256 * 1024;

/// `update` for drawing, which needn't wait for the tree: a big text's
/// first parse goes to a thread of its own (no tree, so no colours, until
/// then), which calls `wake` when it is done, for the next call to take it.
pub fn updateSoon(s: *Syntax, gpa: Allocator, t: *const Text, wake: *const fn () void) void {
    if (s.background) |job| {
        if (!job.done.load(.acquire)) return;
    } else if (s.tree == null and s.dirty and t.len() >= background_min) {
        if (Background.start(gpa, s.lang, t.slice(0, t.len()), wake)) |job| {
            s.background = job;
            return;
        } else |_| {} // Parsed here instead.
    }
    s.update(t);
}

/// Whether the first parse is still running on its own thread: what is
/// drawn every frame does without the tree rather than wait for it.
pub fn parsing(s: *const Syntax) bool {
    return s.background != null;
}

/// A parse on its own thread: its own parser, its own copy of the text.
const Background = struct {
    gpa: Allocator,
    parser: *c.TSParser,
    text: []u8,
    wake: *const fn () void,
    thread: std.Thread = undefined,
    /// Set by the thread: `tree` is in (null if given up on).
    done: std.atomic.Value(bool) = .init(false),
    tree: ?*c.TSTree = null,
    cancel: languages.Cancel = .init(false),

    fn start(gpa: Allocator, lang: *languages.Language, text: []const u8, wake: *const fn () void) !*Background {
        const parser = c.ts_parser_new() orelse return error.OutOfMemory;
        errdefer c.ts_parser_delete(parser);
        if (!c.ts_parser_set_language(parser, lang.ts() orelse return error.LanguageRefused)) return error.LanguageRefused;
        const copy = try gpa.dupe(u8, text);
        errdefer gpa.free(copy);
        const job = try gpa.create(Background);
        errdefer gpa.destroy(job);
        job.* = .{ .gpa = gpa, .parser = parser, .text = copy, .wake = wake };
        job.thread = try std.Thread.spawn(.{}, run, .{job});
        return job;
    }

    fn run(job: *Background) void {
        job.tree = parseUnless(job.parser, job.text, &job.cancel);
        job.done.store(true, .release);
        job.wake();
    }

    /// After the thread is joined.
    fn destroy(job: *Background) void {
        if (job.tree) |tree| c.ts_tree_delete(tree);
        c.ts_parser_delete(job.parser);
        job.gpa.free(job.text);
        job.gpa.destroy(job);
    }
};

/// Takes the tree `job` parses (waiting for it), moved on by the edits made
/// since it copied the text: as one edit, from the first change to the last.
fn adopt(s: *Syntax, job: *Background, t: *const Text) void {
    job.thread.join();
    defer job.destroy();
    const tree = job.tree orelse return;
    job.tree = null;
    const now = t.slice(0, t.len());
    const d = text_change.span(job.text, now);
    const edited = d.old_end != d.start or d.new_end != d.start;
    if (edited) {
        const old_end = text_change.position(job.text, d.old_end);
        c.ts_tree_edit(tree, &.{
            .start_byte = @intCast(d.start),
            .old_end_byte = @intCast(d.old_end),
            .new_end_byte = @intCast(d.new_end),
            // The lines before the change are the same in both.
            .start_point = point(t, d.start),
            .old_end_point = .{ .row = @intCast(old_end.line), .column = @intCast(old_end.character) },
            .new_end_point = point(t, d.new_end),
        });
    }
    if (s.tree) |old| c.ts_tree_delete(old);
    s.tree = tree;
    s.dirty = edited;
    s.version += 1;
}

/// Parses `text` from scratch; null if `cancel` is set part way.
fn parseUnless(parser: *c.TSParser, text: []const u8, cancel: ?*const languages.Cancel) ?*c.TSTree {
    return c.ts_parser_parse_with_options(parser, null, .{
        .payload = @ptrCast(@constCast(&text)),
        .read = readSlice,
        .encoding = c.TSInputEncodingUTF8,
        .decode = null,
    }, .{
        .payload = if (cancel) |flag| @ptrCast(@constCast(flag)) else null,
        .progress_callback = if (cancel != null) languages.stopWhenCanceled(c.TSParseState) else null,
    });
}

/// Computes styles for `[start, end)` unless already cached.
pub fn highlight(s: *Syntax, gpa: Allocator, t: *const Text, start: usize, end: usize) Allocator.Error!void {
    if (s.hl_version == s.version and s.hl_start == start and s.styles.items.len == end - start) return;
    const tree = s.tree orelse return;
    const q = s.lang.highlights() orelse return;
    const text = t.slice(0, t.len());
    try s.styles.resize(gpa, end - start);
    languages.run(q, s.cursor, c.ts_tree_root_node(tree), text, start, end, s.styles.items, null);
    if (s.lang.injections() != null) {
        if (s.injected_version != s.version) {
            freeInjected(gpa, &s.injected);
            try parseInjected(gpa, s.lang, c.ts_tree_root_node(tree), text, &s.injected);
            s.injected_version = s.version;
        }
        overlayInjected(s.injected.items, s.cursor, text, start, end, s.styles.items, null);
    }
    s.hl_start = start;
    s.hl_version = s.version;
}

// ---------------------------------------------------------------------------
// Injections: languages inside the text (markdown's inline text in its
// blocks, code fences in their language, a Dockerfile's shell). Each
// language found is parsed once over all its ranges
// (`ts_parser_set_included_ranges`), or each range on its own where the
// pattern says `(#set! injection.separate)`, and its highlights go over the
// host's. One level deep.

pub const Injected = struct { lang: *languages.Language, tree: *c.TSTree };

fn freeInjected(gpa: Allocator, list: *std.ArrayList(Injected)) void {
    for (list.items) |inj| c.ts_tree_delete(inj.tree);
    list.clearAndFree(gpa);
}

/// Parses the languages `lang`'s injection query finds under `root`.
fn parseInjected(gpa: Allocator, lang: *languages.Language, root: c.TSNode, text: []const u8, out: *std.ArrayList(Injected)) Allocator.Error!void {
    const q = lang.injections() orelse return;
    const cursor = c.ts_query_cursor_new() orelse return;
    defer c.ts_query_cursor_delete(cursor);
    c.ts_query_cursor_exec(cursor, q.ts, root);

    const Group = struct { lang: *languages.Language, separate: bool, ranges: std.ArrayList(c.TSRange) = .empty };
    var groups: std.ArrayList(Group) = .empty;
    defer {
        for (groups.items) |*g| g.ranges.deinit(gpa);
        groups.deinit(gpa);
    }
    var m: c.TSQueryMatch = undefined;
    while (c.ts_query_cursor_next_match(cursor, &m)) {
        if (!q.matches(m, text)) continue;
        var content: ?c.TSNode = null;
        var name = q.set_language[m.pattern_index];
        for (m.captures[0..m.capture_count]) |cap| {
            if (q.content == cap.index) content = cap.node;
            if (q.language == cap.index) {
                const a = c.ts_node_start_byte(cap.node);
                const b = c.ts_node_end_byte(cap.node);
                if (b <= text.len and a < b) name = text[a..b];
            }
        }
        const node = content orelse continue;
        const inner = languages.forInjection(name orelse continue) orelse continue;
        if (inner == lang or inner.highlights() == null) continue;
        const separate = q.separate[m.pattern_index];
        const group = for (groups.items) |*g| {
            if (g.lang == inner and g.separate == separate) break g;
        } else blk: {
            try groups.append(gpa, .{ .lang = inner, .separate = separate });
            break :blk &groups.items[groups.items.len - 1];
        };
        try group.ranges.append(gpa, .{
            .start_point = c.ts_node_start_point(node),
            .end_point = c.ts_node_end_point(node),
            .start_byte = c.ts_node_start_byte(node),
            .end_byte = c.ts_node_end_byte(node),
        });
    }
    for (groups.items) |*g| {
        // In order and not overlapping, as tree-sitter wants them.
        std.mem.sort(c.TSRange, g.ranges.items, {}, struct {
            fn lessThan(_: void, a: c.TSRange, b: c.TSRange) bool {
                return a.start_byte < b.start_byte;
            }
        }.lessThan);
        var kept: usize = 0;
        for (g.ranges.items) |r| {
            if (kept > 0 and r.start_byte < g.ranges.items[kept - 1].end_byte) continue;
            g.ranges.items[kept] = r;
            kept += 1;
        }
        const parser = c.ts_parser_new() orelse continue;
        defer c.ts_parser_delete(parser);
        if (!c.ts_parser_set_language(parser, g.lang.ts() orelse continue)) continue;
        if (g.separate) {
            for (g.ranges.items[0..kept]) |*r| try parseRanges(gpa, parser, g.lang, r[0..1], text, out);
        } else try parseRanges(gpa, parser, g.lang, g.ranges.items[0..kept], text, out);
    }
}

/// `text` parsed as `lang` over `ranges` only, onto `out`.
fn parseRanges(gpa: Allocator, parser: *c.TSParser, lang: *languages.Language, ranges: []const c.TSRange, text: []const u8, out: *std.ArrayList(Injected)) Allocator.Error!void {
    if (!c.ts_parser_set_included_ranges(parser, ranges.ptr, @intCast(ranges.len))) return;
    const tree = c.ts_parser_parse_string(parser, null, text.ptr, @intCast(text.len)) orelse return;
    out.append(gpa, .{ .lang = lang, .tree = tree }) catch |err| {
        c.ts_tree_delete(tree);
        return err;
    };
}

fn overlayInjected(list: []const Injected, cursor: *c.TSQueryCursor, text: []const u8, start: usize, end: usize, out: []Style, cancel: ?*const languages.Cancel) void {
    for (list) |inj| {
        const q = inj.lang.highlights() orelse continue;
        languages.overlay(q, cursor, c.ts_tree_root_node(inj.tree), text, start, end, out, cancel);
    }
}

pub fn styleAt(s: *const Syntax, pos: usize) Style {
    if (s.hl_version != s.version or pos < s.hl_start) return .none;
    const i = pos - s.hl_start;
    return if (i < s.styles.items.len) s.styles.items[i] else .none;
}

/// Highlights standalone text (picker previews): parses it from scratch and
/// fills `out` with one style per byte.
pub fn highlightText(gpa: Allocator, lang: *languages.Language, text: []const u8, out: *std.ArrayList(Style)) Allocator.Error!void {
    _ = try highlightTextUnless(gpa, lang, text, out, null);
}

/// `highlightText`, given up part way (false, `out` half done) once
/// `cancel` is set: a picker's preview, coloured on its own thread.
pub fn highlightTextUnless(gpa: Allocator, lang: *languages.Language, text: []const u8, out: *std.ArrayList(Style), cancel: ?*const languages.Cancel) Allocator.Error!bool {
    const q = lang.highlights() orelse return true;
    var s = init(lang) orelse return true;
    defer s.deinit(gpa);
    const canceled = struct {
        fn f(flag: ?*const languages.Cancel) bool {
            return if (flag) |x| x.load(.monotonic) else false;
        }
    }.f;
    const tree = parseUnless(s.parser, text, cancel) orelse return !canceled(cancel);
    defer c.ts_tree_delete(tree);
    try out.resize(gpa, text.len);
    const root = c.ts_tree_root_node(tree);
    languages.run(q, s.cursor, root, text, 0, text.len, out.items, cancel);
    if (canceled(cancel)) return false;
    var injected: std.ArrayList(Injected) = .empty;
    defer freeInjected(gpa, &injected);
    try parseInjected(gpa, lang, root, text, &injected);
    overlayInjected(injected.items, s.cursor, text, 0, text.len, out.items, cancel);
    return !canceled(cancel);
}

/// `TSInput.read` over a `[]const u8` (the payload).
fn readSlice(payload: ?*anyopaque, byte: u32, _: c.TSPoint, len: [*c]u32) callconv(.c) [*c]const u8 {
    const text: *const []const u8 = @ptrCast(@alignCast(payload.?));
    const rest = text.*[@min(byte, text.len)..];
    len.* = @intCast(rest.len);
    return rest.ptr;
}

test "incremental reparse after edits" {
    const gpa = std.testing.allocator;
    var t = try Text.init(gpa, "const x = 1;");
    defer t.deinit(gpa);
    var s = forPath("a.zig").?;
    defer s.deinit(gpa);
    s.update(&t);
    try s.highlight(gpa, &t, 0, t.len());
    try std.testing.expectEqual(.keyword, s.styleAt(0)); // const
    try std.testing.expectEqual(.number, s.styleAt(10)); // 1

    // Insert a string literal, report it, reparse.
    const insert = "\"hi\" ++ ";
    s.noteInsert(&t, 10, insert);
    try t.insert(gpa, 10, insert);
    s.update(&t);
    try s.highlight(gpa, &t, 0, t.len());
    try std.testing.expectEqual(.string, s.styleAt(11));

    s.noteDelete(&t, 0, 6);
    t.delete(0, 6);
    s.update(&t);
    try s.highlight(gpa, &t, 0, t.len());
    try std.testing.expect(s.styleAt(0) != .keyword);
}

/// A Zig text just big enough for `updateSoon` to parse it on its own thread.
fn bigText(gpa: Allocator) !Text {
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    while (big.items.len < background_min) try big.appendSlice(gpa, "const x = 1;\n");
    return Text.init(gpa, big.items);
}

test "a big file's first parse is on its own thread, and keeps what was typed meanwhile" {
    const gpa = std.testing.allocator;
    var t = try bigText(gpa);
    defer t.deinit(gpa);
    var s = forPath("a.zig").?;
    defer s.deinit(gpa);
    const Woken = struct {
        var flag: std.atomic.Value(bool) = .init(false);
        fn wake() void {
            flag.store(true, .release);
        }
    };
    s.updateSoon(gpa, &t, Woken.wake);
    try std.testing.expect(s.tree == null); // not waited for
    try s.highlight(gpa, &t, 0, 20);
    try std.testing.expectEqual(.none, s.styleAt(0));

    // Typed while it parses, at both ends.
    const insert = "\"hi\" ++ ";
    s.noteInsert(&t, 10, insert);
    try t.insert(gpa, 10, insert);
    s.noteDelete(&t, t.len() - 13, t.len());
    t.delete(t.len() - 13, t.len());

    while (!Woken.flag.load(.acquire)) std.Thread.yield() catch {};
    s.updateSoon(gpa, &t, Woken.wake);
    try std.testing.expect(s.background == null);
    try s.highlight(gpa, &t, 0, t.len());
    try std.testing.expectEqual(.keyword, s.styleAt(0));
    try std.testing.expectEqual(.string, s.styleAt(11));
    try std.testing.expectEqual(.keyword, s.styleAt(t.lineStart(1000)));
    // The tree is the text's: the same as parsing it afresh.
    var fresh = forPath("a.zig").?;
    defer fresh.deinit(gpa);
    fresh.update(&t);
    const sexp = struct {
        fn f(tree: *c.TSTree) [*c]u8 {
            return c.ts_node_string(c.ts_tree_root_node(tree));
        }
    }.f;
    const ours = sexp(s.tree.?);
    defer std.c.free(ours);
    const theirs = sexp(fresh.tree.?);
    defer std.c.free(theirs);
    try std.testing.expectEqualStrings(std.mem.span(theirs), std.mem.span(ours));
}

test "a big file's first parse: what needs the tree waits for it, closing stops it" {
    const gpa = std.testing.allocator;
    var t = try bigText(gpa);
    defer t.deinit(gpa);
    const noWake = struct {
        fn f() void {}
    }.f;
    {
        var s = forPath("a.zig").?;
        defer s.deinit(gpa);
        s.updateSoon(gpa, &t, noWake);
        s.update(&t);
        try std.testing.expect(s.tree != null and !s.dirty);
    }
    var s = forPath("a.zig").?;
    s.updateSoon(gpa, &t, noWake);
    s.deinit(gpa);
}

test "config files: toml, yaml and json are highlighted" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { path: []const u8, text: []const u8, at: usize, style: Style }{
        .{ .path = "Cargo.toml", .text = "[package]\nname = \"zile\"\n", .at = 18, .style = .string },
        .{ .path = "Cargo.toml", .text = "# note\nx = 1", .at = 0, .style = .comment },
        .{ .path = "ci.yml", .text = "name: build\non: [push]\n", .at = 0, .style = .property },
        .{ .path = "ci.yaml", .text = "# hi\nretries: 3\n", .at = 0, .style = .comment },
        .{ .path = "tsconfig.jsonc", .text = "{\"strict\": true}", .at = 1, .style = .string },
    };
    for (cases) |cs| {
        var out: std.ArrayList(Style) = .empty;
        defer out.deinit(gpa);
        var s = forPath(cs.path) orelse return error.TestUnexpectedResult;
        defer s.deinit(gpa);
        try highlightText(gpa, s.lang, cs.text, &out);
        std.testing.expectEqual(cs.style, out.items[cs.at]) catch |err| {
            std.debug.print("{s}: byte {d}\n", .{ cs.path, cs.at });
            return err;
        };
    }
}

test "JSX and HTML: tags, props and brackets have their own colours" {
    const gpa = std.testing.allocator;
    const tsx = "const a = <View style={s}><Text msg=\"hi\" /></View>;";
    const html = "<div class=\"x\"></div>";
    const Case = struct { path: []const u8, text: []const u8, needle: []const u8, style: Style };
    const cases = [_]Case{
        .{ .path = "a.tsx", .text = tsx, .needle = "View style", .style = .tag },
        .{ .path = "a.tsx", .text = tsx, .needle = "style=", .style = .tag_attribute },
        .{ .path = "a.tsx", .text = tsx, .needle = "<View", .style = .tag_delimiter },
        .{ .path = "a.tsx", .text = tsx, .needle = "Text msg", .style = .tag },
        .{ .path = "a.tsx", .text = tsx, .needle = "msg=", .style = .tag_attribute },
        .{ .path = "a.tsx", .text = tsx, .needle = "/>", .style = .tag_delimiter },
        .{ .path = "a.tsx", .text = tsx, .needle = "</View", .style = .tag_delimiter },
        .{ .path = "a.tsx", .text = tsx, .needle = "View>;", .style = .tag },
        .{ .path = "a.tsx", .text = tsx, .needle = "\"hi\"", .style = .string },
        .{ .path = "a.jsx", .text = tsx, .needle = "View style", .style = .tag },
        .{ .path = "a.jsx", .text = tsx, .needle = "msg=", .style = .tag_attribute },
        .{ .path = "a.html", .text = html, .needle = "div class", .style = .tag },
        .{ .path = "a.html", .text = html, .needle = "class=", .style = .tag_attribute },
        .{ .path = "a.html", .text = html, .needle = "<div", .style = .tag_delimiter },
        // The rest of TypeScript still highlights (the queries compile).
        .{ .path = "a.tsx", .text = tsx, .needle = "const", .style = .keyword },
    };
    for (cases) |cs| {
        var out: std.ArrayList(Style) = .empty;
        defer out.deinit(gpa);
        var s = forPath(cs.path) orelse return error.TestUnexpectedResult;
        defer s.deinit(gpa);
        try highlightText(gpa, s.lang, cs.text, &out);
        const at = std.mem.indexOf(u8, cs.text, cs.needle).?;
        std.testing.expectEqual(cs.style, out.items[at]) catch |err| {
            std.debug.print("{s}: \"{s}\" is {s}\n", .{ cs.path, cs.needle, @tagName(out.items[at]) });
            return err;
        };
    }
}

test ".env files: shell highlighting, by name" {
    const gpa = std.testing.allocator;
    const langs = @import("languages.zig");
    for ([_][]const u8{ ".env", "/proj/.env.local", ".env.production", "app.env" }) |p| {
        try std.testing.expect(langs.isEnvFile(p));
        try std.testing.expectEqualStrings("bash", forPath(p).?.lang.name);
    }
    for ([_][]const u8{ ".venv", "env.zig", "environment.ts" }) |p| try std.testing.expect(!langs.isEnvFile(p));
    const text = "# database\nDATABASE_URL=\"postgres://x\"\nexport PORT=3000\n";
    var out: std.ArrayList(Style) = .empty;
    defer out.deinit(gpa);
    var s = forPath(".env.local").?;
    defer s.deinit(gpa);
    try highlightText(gpa, s.lang, text, &out);
    try std.testing.expectEqual(.comment, out.items[0]);
    try std.testing.expectEqual(.string, out.items[std.mem.indexOf(u8, text, "\"postgres").?]);
    try std.testing.expectEqual(.keyword, out.items[std.mem.indexOf(u8, text, "export").?]);
    try std.testing.expect(out.items[std.mem.indexOf(u8, text, "DATABASE_URL").?] != .none);
}

test "lua: highlighted, by name and by #!" {
    const gpa = std.testing.allocator;
    const text = "local function greet(name)\n  -- say it\n  return \"hi \" .. name\nend\n";
    var out: std.ArrayList(Style) = .empty;
    defer out.deinit(gpa);
    var s = forPath("init.lua").?;
    defer s.deinit(gpa);
    try highlightText(gpa, s.lang, text, &out);
    try std.testing.expectEqual(.keyword, out.items[std.mem.indexOf(u8, text, "local").?]);
    try std.testing.expectEqual(.function, out.items[std.mem.indexOf(u8, text, "greet").?]);
    try std.testing.expectEqual(.comment, out.items[std.mem.indexOf(u8, text, "-- say").?]);
    try std.testing.expectEqual(.string, out.items[std.mem.indexOf(u8, text, "\"hi").?]);
    try std.testing.expectEqualStrings("lua", forFile("script", "#!/usr/bin/env lua5.4\nprint(1)").?.lang.name);
}

test "markdown: headings, code spans, links, and code fences in their language" {
    const gpa = std.testing.allocator;
    const src = "# Title\n\nSome `code` and a [link](http://x.y) and *it*.\n\n```zig\nconst x = 1;\n```\n";
    var t = try Text.init(gpa, src);
    defer t.deinit(gpa);
    var s = forPath("README.md").?;
    defer s.deinit(gpa);
    s.update(&t);
    try s.highlight(gpa, &t, 0, t.len());
    const at = struct {
        fn f(needle: []const u8) usize {
            return std.mem.indexOf(u8, src, needle).?;
        }
    }.f;
    try std.testing.expectEqual(.keyword, s.styleAt(at("Title"))); // the heading
    try std.testing.expectEqual(.punctuation, s.styleAt(0)); // its `#`
    try std.testing.expectEqual(.string, s.styleAt(at("code`"))); // a code span (inline)
    try std.testing.expectEqual(.function, s.styleAt(at("link]"))); // a link's text
    try std.testing.expectEqual(.module, s.styleAt(at("http"))); // its url
    try std.testing.expectEqual(.parameter, s.styleAt(at("it*"))); // emphasis
    try std.testing.expectEqual(.keyword, s.styleAt(at("const"))); // zig, in the fence
    try std.testing.expectEqual(.number, s.styleAt(at("1;")));
    try std.testing.expectEqual(.none, s.styleAt(at("Some")));
}

test "Dockerfile: by name, instructions, and each RUN's shell highlighted as bash" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "Dockerfile", "ops/Containerfile", "Dockerfile.dev", "app.dockerfile", "dockerfile" }) |p|
        try std.testing.expectEqualStrings("dockerfile", forPath(p).?.lang.name);
    try std.testing.expect(forPath("Dockerfiles.md").?.lang != forPath("Dockerfile").?.lang);
    const src =
        \\# build stage
        \\ARG VERSION=1.0
        \\FROM golang:1.22 AS build
        \\ENV CGO_ENABLED=0
        \\RUN --mount=type=cache,target=/root/.cache go build -o /app && \
        \\    echo "done"
        \\RUN echo "open
        \\RUN true && make
        \\RUN <<EOS
        \\apt-get update
        \\EOS
        \\EXPOSE 8080/tcp
        \\CMD ["/app"]
        \\
    ;
    var t = try Text.init(gpa, src);
    defer t.deinit(gpa);
    var s = forPath("Dockerfile").?;
    defer s.deinit(gpa);
    s.update(&t);
    try s.highlight(gpa, &t, 0, t.len());
    const at = struct {
        fn f(needle: []const u8) usize {
            return std.mem.indexOf(u8, src, needle).?;
        }
    }.f;
    try std.testing.expectEqual(.comment, s.styleAt(0));
    try std.testing.expectEqual(.keyword, s.styleAt(at("ARG")));
    try std.testing.expectEqual(.property, s.styleAt(at("VERSION")));
    try std.testing.expectEqual(.type, s.styleAt(at("golang")));
    try std.testing.expectEqual(.label, s.styleAt(at("build\n")));
    try std.testing.expectEqual(.property, s.styleAt(at("CGO_ENABLED")));
    try std.testing.expectEqual(.attribute, s.styleAt(at("--mount")));
    try std.testing.expectEqual(.function, s.styleAt(at("go build"))); // bash
    try std.testing.expectEqual(.string, s.styleAt(at("\"done\"")));
    // Each RUN parsed on its own: one's open quote doesn't run into the next.
    try std.testing.expectEqual(.function, s.styleAt(at("make")));
    try std.testing.expectEqual(.function, s.styleAt(at("apt-get"))); // a RUN heredoc
    try std.testing.expectEqual(.number, s.styleAt(at("8080")));
    try std.testing.expectEqual(.string, s.styleAt(at("\"/app\"")));
}

test "Zig: f80 is a builtin type like f64 (the grammar's list leaves it out)" {
    const gpa = std.testing.allocator;
    const text = "const a: f80 = 1; const b: f64 = 2; const f8 = 3;";
    var s = forPath("a.zig") orelse return error.TestUnexpectedResult;
    defer s.deinit(gpa);
    var out: std.ArrayList(Style) = .empty;
    defer out.deinit(gpa);
    try highlightText(gpa, s.lang, text, &out);
    try std.testing.expectEqual(.builtin, out.items[std.mem.indexOf(u8, text, "f80").?]);
    try std.testing.expectEqual(.builtin, out.items[std.mem.indexOf(u8, text, "f64").?]);
    try std.testing.expect(out.items[std.mem.indexOf(u8, text, "f8 ").?] != .builtin);
}
