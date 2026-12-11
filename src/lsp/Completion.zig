//! The completion popup's state: the server's items and the ones matching
//! what has been typed since `word_start`, fuzzy-ranked.

const std = @import("std");
const Allocator = std.mem.Allocator;
const fuzzy = @import("../picker/fuzzy.zig");
const Lsp = @import("Lsp.zig");
const emmet = @import("../editing/emmet.zig");
const snippets = @import("../editing/snippets.zig");
const docs = @import("docs.zig");

const Completion = @This();

pub const Item = struct {
    label: []const u8,
    /// What typed text is matched against (`filterText`, else the label).
    filter: []const u8,
    /// Text to insert in place of the typed word.
    insert: []const u8,
    detail: []const u8,
    /// `insert` is a snippet (`${1:arg}` placeholders).
    snippet: bool = false,
    /// A function, method or constructor (CompletionItemKind 2, 3, 4):
    /// accepting it makes a call, which <Tab> can end with `;`.
    call: bool = false,
    /// A class, struct, enum, interface or type parameter (kinds 7, 8, 13,
    /// 22, 25).
    is_type: bool = false,
    /// A word of the file, not the server's.
    from_buffer: bool = false,
    /// An element for between tags (`<div>`), ours.
    markup: bool = false,
    /// One of our snippets (`snippets.zig`): first when its trigger is typed
    /// in full, otherwise after the server's items.
    user_snippet: bool = false,
    /// The server's documentation for it, as sent (markdown); `docText`
    /// is the one to show.
    doc: []const u8 = "",
    /// Taking it should open the suggestions again (the server says so: a
    /// CSS property, completed to `name: `, is followed by its values).
    again: bool = false,
    /// Taking it brings something in from elsewhere: an import line for a
    /// name of another module (`detail` then says which).
    brings: bool = false,
    /// The item as the server sent it (JSON), kept when the server has more
    /// to say about it on request (`completionItem/resolve`): its signature
    /// and documentation while it is selected, the edits that come with it
    /// (an import) when it is taken.
    raw: []const u8 = "",
    /// The server was asked for the rest of it (once).
    resolved: bool = false,
    /// The server's `CompletionItemKind` (0 when it gives none, and for our
    /// own items): what `kindTag` names.
    kind: i64 = 0,
};

/// What the list says an item is, in a few letters, before its name: a
/// function, a variable, a type... "" when there is nothing to say.
pub fn kindTag(item: Item) []const u8 {
    if (item.user_snippet) return "snip";
    if (item.markup) return "tag";
    if (item.from_buffer) return "word";
    return switch (item.kind) {
        2, 3, 4 => "fn",
        5, 10 => "field",
        6 => "var",
        7, 8, 22, 25 => "type",
        9 => "mod",
        11, 12 => "value",
        13 => "enum",
        14 => "kw",
        15 => "snip",
        16 => "color",
        17 => "file",
        18 => "ref",
        19 => "dir",
        20 => "case",
        21 => "const",
        23 => "event",
        24 => "op",
        else => "",
    };
}

/// What a `CompletionItemKind` is called, for a server that says nothing
/// else about an item in its list (the TypeScript server: the signature
/// comes when the item is selected). "" for plain text and unknown kinds.
pub fn kindName(kind: i64) []const u8 {
    return switch (kind) {
        2 => "method",
        3 => "function",
        4 => "constructor",
        5 => "field",
        6 => "variable",
        7 => "class",
        8 => "interface",
        9 => "module",
        10 => "property",
        11 => "unit",
        12 => "value",
        13 => "enum",
        14 => "keyword",
        15 => "snippet",
        16 => "color",
        17 => "file",
        18 => "reference",
        19 => "folder",
        20 => "enum member",
        21 => "constant",
        22 => "struct",
        23 => "event",
        24 => "operator",
        25 => "type parameter",
        else => "",
    };
}

arena: std.heap.ArenaAllocator,
items: []Item,
/// Where the word being completed starts; it is replaced on accept.
word_start: usize,
/// Indices into `items` that match, best first.
shown: std.ArrayList(u32) = .empty,
selected: usize = 0,
/// The first row of `shown` the list shows (see `scrollTo`).
top: usize = 0,
/// Where on the line the server says the replaced text starts (byte column
/// of the items' `textEdit` range), when it says. It knows better than a
/// guess from the text: zls completes `@import` from after the `@`.
edit_col: ?usize = null,
/// How much of the text from `word_start` is before the name itself: the
/// server's edits begin there (the `.` of a member, for the TypeScript
/// server), so it is not something typed of the name.
lead: usize = 0,
/// The server cut the list short (`isIncomplete`): it has to be asked again
/// as the text changes, since what was left out might be what matches.
incomplete: bool = false,
/// What `shown` was last ranked against (a hash of the typed text).
ranked_for: ?u64 = null,
/// Which list this is, for an answer about one of its items that comes
/// back later (the list may be another by then).
serial: u64 = 0,

/// The documentation last shown: item `index`'s, as plain text.
doc_shown: ?struct { index: u32, text: []const u8 } = null,

pub const max_shown = 100;
/// Columns the documentation beside the list is wrapped to.
pub const doc_cols = 64;

/// The selected item's documentation as plain wrapped lines; "" for none.
pub fn docText(c: *Completion) []const u8 {
    if (c.shown.items.len == 0) return "";
    const index = c.shown.items[c.selected];
    if (c.doc_shown) |d| if (d.index == index) return d.text;
    const raw = c.items[index].doc;
    const text = if (raw.len == 0) "" else docs.plain(c.arena.allocator(), raw, doc_cols) catch "";
    c.doc_shown = .{ .index = index, .text = text };
    return text;
}

/// Builds the popup from a `textDocument/completion` result.
var last_serial: u64 = 0;

pub fn fromJson(gpa: Allocator, result: std.json.Value, word_start: usize) !Completion {
    last_serial += 1;
    var c: Completion = .{ .arena = .init(gpa), .items = &.{}, .word_start = word_start, .serial = last_serial };
    errdefer c.arena.deinit();
    const a = c.arena.allocator();
    const list = switch (result) {
        .array => result,
        .object => Lsp.field(result, "items") orelse .null,
        else => .null,
    };
    if (result == .object) if (Lsp.field(result, "isIncomplete")) |inc| {
        c.incomplete = inc == .bool and inc.bool;
    };
    // A server with nothing to say is asked again as well: zls has no fields
    // for a bare `.` in a struct literal inside that struct's own method (the
    // struct does not parse), but has them once a letter follows.
    if (list != .array or list.array.items.len == 0) c.incomplete = true;
    if (list != .array) return c;
    var items: std.ArrayList(Item) = .empty;
    for (list.array.items) |it| {
        // clangd prefixes labels with a space or "•" (header insertion).
        const raw_label = Lsp.str(Lsp.field(it, "label")) orelse continue;
        const label = std.mem.trimStart(u8, std.mem.trimStart(u8, raw_label, " "), "\u{2022}");
        if (c.edit_col == null) {
            const edit = Lsp.field(it, "textEdit");
            // A plain TextEdit has `range`; an InsertReplaceEdit `insert`.
            const range = Lsp.field(edit, "range") orelse Lsp.field(edit, "insert");
            if (Lsp.field(Lsp.field(range, "start"), "character")) |col| if (col == .integer and col.integer >= 0) {
                c.edit_col = @intCast(col.integer);
            };
        }
        const insert = Lsp.str(Lsp.field(Lsp.field(it, "textEdit"), "newText")) orelse
            Lsp.str(Lsp.field(it, "insertText")) orelse label;
        // A name from another module: the server says where it is from
        // (`labelDetails`), and has edits to go with it (the import), here
        // or to be asked for.
        const details = Lsp.field(it, "labelDetails");
        const source = std.mem.trim(u8, Lsp.str(Lsp.field(details, "description")) orelse Lsp.str(Lsp.field(details, "detail")) orelse "", " ");
        const edits = Lsp.field(it, "additionalTextEdits");
        const has_edits = if (edits) |e| e == .array and e.array.items.len > 0 else false;
        const has_data = Lsp.field(it, "data") != null;
        const brings = has_edits or (source.len > 0 and has_data);
        // What the list's second column says: where it is from, else what
        // the server says of it, else at least what kind of thing it is.
        const said = Lsp.str(Lsp.field(it, "detail")) orelse "";
        const kind = if (Lsp.field(it, "kind")) |k| (if (k == .integer) k.integer else 0) else 0;
        try items.append(a, .{
            .kind = kind,
            .brings = brings,
            .raw = if (brings or has_data) try std.json.Stringify.valueAlloc(a, it, .{}) else "",
            .label = try a.dupe(u8, label),
            .filter = try a.dupe(u8, Lsp.str(Lsp.field(it, "filterText")) orelse label),
            .insert = try a.dupe(u8, insert),
            .detail = try a.dupe(u8, if (source.len > 0) source else if (said.len > 0) said else kindName(kind)),
            .snippet = if (Lsp.field(it, "insertTextFormat")) |f| f == .integer and f.integer == 2 else false,
            .is_type = if (Lsp.field(it, "kind")) |k| k == .integer and switch (k.integer) {
                7, 8, 13, 22, 25 => true,
                else => false,
            } else false,
            .call = if (Lsp.field(it, "kind")) |k| k == .integer and k.integer >= 2 and k.integer <= 4 else false,
            // A string, or `{kind, value}`.
            .doc = try a.dupe(u8, if (Lsp.field(it, "documentation")) |d| (if (d == .string) d.string else Lsp.str(Lsp.field(d, "value")) orelse "") else ""),
            .again = if (Lsp.str(Lsp.field(Lsp.field(it, "command"), "command"))) |cmd| std.mem.eql(u8, cmd, "editor.action.triggerSuggest") else false,
        });
    }
    c.items = try items.toOwnedSlice(a);
    return c;
}

/// The first row to show in a list of `max_rows` rows: the selection moves
/// inside the list, which only scrolls when it would leave by the top or
/// the bottom.
pub fn scrollTo(c: *Completion, max_rows: usize) usize {
    const rows = @min(c.shown.items.len, max_rows);
    if (c.selected < c.top) c.top = c.selected;
    if (c.selected >= c.top + rows) c.top = c.selected + 1 - rows;
    c.top = @min(c.top, c.shown.items.len - rows);
    return c.top;
}

/// Adds the words of the file itself that the server did not offer, after
/// its items: a server that can't parse the file (a syntax error somewhere)
/// answers with little or nothing, and typing should still get suggestions.
/// The word at `word_start` is the one being typed (it would only suggest
/// itself).
pub fn addWords(c: *Completion, text: []const u8, word_start: usize) !void {
    // After a `.` only names used that way elsewhere (fields, methods).
    const member = word_start > 0 and text[word_start - 1] == '.';
    const a = c.arena.allocator();
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(a);
    for (c.items) |it| try seen.put(a, it.label, {});
    var extra: std.ArrayList(Item) = .empty;
    var i: usize = 0;
    while (i < text.len and extra.items.len < 2000) {
        if (!isWordByte(text[i])) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < text.len and isWordByte(text[i])) i += 1;
        const w = text[start..i];
        if (w.len < 3 or w.len > 64 or start == word_start or std.ascii.isDigit(w[0])) continue;
        if (member and (start == 0 or text[start - 1] != '.')) continue;
        if (seen.contains(w)) continue;
        const owned = try a.dupe(u8, w);
        try seen.put(a, owned, {});
        try extra.append(a, .{ .label = owned, .filter = owned, .insert = owned, .detail = "buffer", .from_buffer = true });
    }
    if (extra.items.len == 0) return;
    const merged = try a.alloc(Item, c.items.len + extra.items.len);
    @memcpy(merged[0..c.items.len], c.items);
    @memcpy(merged[c.items.len..], extra.items);
    c.items = merged;
    c.ranked_for = null;
}

fn isWordByte(b: u8) bool {
    return b == '_' or std.ascii.isAlphanumeric(b) or b >= 0x80;
}

/// Elements to complete between tags: HTML's, and in JSX the components
/// named in the file (capitalized words), each inserting its tags.
pub fn addMarkup(c: *Completion, text: []const u8, word_start: usize, jsx: bool, unit: []const u8) !void {
    const a = c.arena.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(a);
    if (jsx) {
        // As the nvim config's `jsx_tags`: the common React Native
        // components, names imported, and components defined here.
        for (snippets.rn_components) |n| if (!(try seen.getOrPut(a, n)).found_existing) try names.append(a, n);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trimStart(u8, line, " \t");
            if (std.mem.startsWith(u8, trimmed, "import ")) {
                var i: usize = 0;
                while (i < trimmed.len) {
                    if (!std.ascii.isUpper(trimmed[i]) or (i > 0 and isWordByte(trimmed[i - 1]))) {
                        i += 1;
                        continue;
                    }
                    const start = i;
                    while (i < trimmed.len and isWordByte(trimmed[i])) i += 1;
                    const w = trimmed[start..i];
                    if (!(try seen.getOrPut(a, w)).found_existing) try names.append(a, w);
                }
                continue;
            }
            for ([_][]const u8{ "function ", "const " }) |kw| {
                const at = std.mem.indexOf(u8, line, kw) orelse continue;
                const rest = line[at + kw.len ..];
                if (rest.len == 0 or !std.ascii.isUpper(rest[0])) continue;
                var e: usize = 0;
                while (e < rest.len and isWordByte(rest[e])) e += 1;
                const after = std.mem.trimStart(u8, rest[e..], " ");
                const ok = if (std.mem.eql(u8, kw, "function ")) std.mem.startsWith(u8, after, "(") else after.len > 0 and (after[0] == '=' or after[0] == ':');
                if (ok and !(try seen.getOrPut(a, rest[0..e])).found_existing) try names.append(a, rest[0..e]);
            }
        }
    }
    _ = word_start;
    for (emmet.elements) |e| try names.append(a, e);
    const items = try a.alloc(Item, c.items.len + names.items.len);
    @memcpy(items[0..c.items.len], c.items);
    for (names.items, c.items.len..) |n, k| {
        const snippet = (try emmet.expand(a, n, .{ .jsx = jsx, .unit = unit })) orelse n;
        items[k] = .{
            .label = n,
            .filter = n,
            .insert = snippet,
            .detail = try std.fmt.allocPrint(a, "<{s}>", .{n}),
            .snippet = true,
            .markup = true,
        };
    }
    c.items = items;
    c.ranked_for = null;
}

/// Our snippets for this file type (`snippets.zig`), written for a line
/// indented by `indent`.
pub fn addSnippets(c: *Completion, lists: [3][]const snippets.Snippet, indent: []const u8, unit: []const u8) !void {
    const a = c.arena.allocator();
    var n: usize = 0;
    for (lists) |l| n += l.len;
    if (n == 0) return;
    const items = try a.alloc(Item, c.items.len + n);
    @memcpy(items[0..c.items.len], c.items);
    var k = c.items.len;
    for (lists) |l| for (l) |sn| {
        items[k] = .{
            .label = sn.prefix,
            .filter = sn.prefix,
            .insert = try snippets.render(a, sn.body, indent, unit),
            .detail = sn.desc,
            .snippet = true,
            .user_snippet = true,
        };
        k += 1;
    };
    c.items = items;
    c.ranked_for = null;
}

/// The rest of item `index`, from the server (`completionItem/resolve`):
/// its signature (`detail`) and documentation (markdown). They become what
/// is shown beside the list while it is selected.
pub fn takeDocs(c: *Completion, index: usize, detail: []const u8, doc: []const u8) !void {
    if (index >= c.items.len) return;
    const a = c.arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    const sig = std.mem.trim(u8, detail, " \t\r\n");
    if (sig.len > 0) {
        // As code, and wrapped here: code blocks keep their lines, and a
        // signature is often one long one.
        try out.appendSlice(a, "```\n");
        var lines = std.mem.splitScalar(u8, sig, '\n');
        while (lines.next()) |line| try wrapCode(a, &out, line, doc_cols - 2);
        try out.appendSlice(a, "```\n");
    }
    const text = std.mem.trim(u8, doc, " \t\r\n");
    if (text.len > 0) {
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, text);
    }
    if (out.items.len == 0) return;
    c.items[index].doc = out.items;
    if (c.doc_shown) |d| if (d.index == index) {
        c.doc_shown = null;
    };
}

/// `line` in pieces of at most `width` bytes, broken after a space or a
/// comma where there is one, the pieces after the first indented.
fn wrapCode(a: Allocator, out: *std.ArrayList(u8), line: []const u8, width: usize) !void {
    var rest = line;
    var first = true;
    while (true) {
        const room = if (first) width else width -| 4;
        if (!first) try out.appendSlice(a, "    ");
        if (rest.len <= room) {
            try out.appendSlice(a, rest);
            try out.append(a, '\n');
            return;
        }
        var cut = room;
        while (cut > room / 2 and rest[cut - 1] != ' ' and rest[cut - 1] != ',') cut -= 1;
        if (cut <= room / 2) cut = room;
        // (Never inside a character of several bytes.)
        while (cut > 1 and rest[cut] & 0xC0 == 0x80) cut -= 1;
        try out.appendSlice(a, std.mem.trimEnd(u8, rest[0..cut], " "));
        try out.append(a, '\n');
        rest = std.mem.trimStart(u8, rest[cut..], " ");
        first = false;
    }
}

pub fn deinit(c: *Completion, gpa: Allocator) void {
    c.shown.deinit(gpa);
    c.arena.deinit();
}

/// Re-ranks the items against `typed` (the text since `word_start`).
/// `types_first`: a type is expected here (after `name: `), so types rank
/// above everything else.
pub fn filter(c: *Completion, gpa: Allocator, typed: []const u8, types_first: bool) !void {
    // The same text as last time (a key that moved the selection, not one
    // that typed): the list and the selection stay as they are.
    const hash = std.hash.Wyhash.hash(@intFromBool(types_first), typed);
    if (c.ranked_for == hash) return;
    c.ranked_for = hash;
    c.shown.clearRetainingCapacity();
    c.selected = 0;
    // Never case-sensitive (pickers are, once the query has a capital):
    // `Arr` should still offer `arrayList`, and `arr` `ArrayList`.
    var q = fuzzy.Query.init(typed);
    q.case_sensitive = false;
    var scratch: fuzzy.Scratch = .{};
    const Scored = struct { index: u32, score: i32, len: usize, exact: bool, same_case: bool, prefix: bool, buffer: bool, type_wanted: bool, snippet_exact: bool, brings: bool };
    var scored: std.ArrayList(Scored) = .empty;
    defer scored.deinit(gpa);
    // Nothing typed yet (after `.`, or `justify-content: `): what the server
    // offers here, in its order, without the file's words and our snippets
    // (those are every word there is until a letter narrows them).
    const from_server = for (c.items) |item| {
        if (!item.from_buffer and !item.user_snippet and !item.markup) break true;
    } else false;
    // (What the server's edit starts with, the `.` of a member, isn't
    // something typed of the name: right after it nothing is, yet.)
    const named = typed.len -| c.lead;
    const only_server = named == 0 and from_server;
    for (c.items, 0..) |item, i| {
        const ours = item.from_buffer or item.user_snippet or item.markup;
        // Ours go in place of the name alone: not where the server's
        // edits replace more than that.
        if (ours and (only_server or c.lead > 0)) continue;
        const s = fuzzy.score(q, item.filter, &scratch) orelse continue;
        try scored.append(gpa, .{
            .index = @intCast(i),
            .score = s,
            .len = if (named == 0) 0 else item.filter.len,
            .exact = typed.len > 0 and std.ascii.eqlIgnoreCase(typed, item.filter),
            .same_case = std.mem.eql(u8, typed, item.filter),
            .prefix = typed.len > 0 and item.filter.len >= typed.len and std.ascii.eqlIgnoreCase(typed, item.filter[0..typed.len]),
            .buffer = item.from_buffer or item.user_snippet,
            .snippet_exact = item.user_snippet and std.mem.eql(u8, typed, item.filter),
            .type_wanted = types_first and item.is_type,
            .brings = item.brings,
        });
    }
    // What was typed in full comes first (`drawtext` is `DrawText`, not the
    // `DrawTexture` it is also the start of); then the better match; among
    // equal matches the shorter name (the more specific one: `DrawText`
    // before `DrawTextEx` before `DrawTexture`); then the server's order.
    std.mem.sort(Scored, scored.items, {}, struct {
        fn lessThan(_: void, a: Scored, b: Scored) bool {
            // A snippet's trigger typed in full: that snippet.
            if (a.snippet_exact != b.snippet_exact) return a.snippet_exact;
            if (a.type_wanted != b.type_wanted) return a.type_wanted;
            if (a.exact != b.exact) return a.exact;
            if (a.same_case != b.same_case) return a.same_case;
            // Names that start with what was typed come before ones that
            // only contain it; the server's before the file's own words.
            if (a.prefix != b.prefix) return a.prefix;
            if (a.score != b.score) return a.score > b.score;
            // What is in reach already, before what an import would bring.
            if (a.brings != b.brings) return b.brings;
            if (a.buffer != b.buffer) return b.buffer;
            if (a.len != b.len) return a.len < b.len;
            return a.index < b.index;
        }
    }.lessThan);
    for (scored.items[0..@min(scored.items.len, max_shown)]) |s| try c.shown.append(gpa, s.index);
}

pub fn current(c: *const Completion) ?*const Item {
    if (c.shown.items.len == 0) return null;
    return &c.items[c.shown.items[c.selected]];
}

pub fn move(c: *Completion, delta: isize) void {
    const n: isize = @intCast(c.shown.items.len);
    if (n == 0) return;
    c.selected = @intCast(@mod(@as(isize, @intCast(c.selected)) + delta, n));
}

test "each item says what it is: a function, a variable, a type" {
    const json =
        \\{"items":[{"label":"run","kind":3},{"label":"count","kind":6},{"label":"Writer","kind":22},{"label":"max","kind":21},{"label":"len","kind":5},{"label":"plain"}]}
    ;
    const gpa = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
    defer parsed.deinit();
    var c = try fromJson(gpa, parsed.value, 0);
    defer c.deinit(gpa);
    const want = [_][]const u8{ "fn", "var", "type", "const", "field", "" };
    for (want, c.items) |w, item| try std.testing.expectEqualStrings(w, kindTag(item));
}

test "the list scrolls only when the selection reaches its top or bottom" {
    const gpa = std.testing.allocator;
    var c: Completion = .{ .arena = .init(gpa), .items = &.{}, .word_start = 0 };
    defer c.shown.deinit(gpa);
    for (0..30) |i| try c.shown.append(gpa, @intCast(i));
    const steps = [_][2]usize{
        .{ 0, 0 }, .{ 9, 0 }, .{ 10, 1 }, .{ 15, 6 }, // down: scrolls past the bottom row
        .{ 14, 6 }, .{ 6, 6 }, .{ 5, 5 }, // up: moves inside, then scrolls at the top row
        .{ 12, 5 }, .{ 14, 5 }, .{ 15, 6 }, // and down again the same
        .{ 29, 20 }, .{ 0, 0 }, // wrapping to either end
    };
    for (steps) |st| {
        c.selected = st[0];
        try std.testing.expectEqual(st[1], c.scrollTo(10));
    }
    c.shown.shrinkRetainingCapacity(4); // filtered down to fewer rows than it had scrolled
    c.selected = 0;
    try std.testing.expectEqual(0, c.scrollTo(10));
}

test "filtering ranks prefix matches first" {
    const gpa = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa,
        \\{"items":[{"label":"deinit"},{"label":"append","detail":"fn"},{"label":"appendSlice"},{"label":"items"}]}
    , .{});
    defer parsed.deinit();
    var c = try fromJson(gpa, parsed.value, 0);
    defer c.deinit(gpa);
    try c.filter(gpa, "app", false);
    try std.testing.expectEqual(2, c.shown.items.len);
    try std.testing.expectEqualStrings("append", c.current().?.label);
    try c.filter(gpa, "", false);
    try std.testing.expectEqual(4, c.shown.items.len);
}

test "locals and a type with the same letters all match" {
    const gpa = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa,
        \\{"items":[{"label":"Actor"},{"label":"actors"},{"label":"actor"}]}
    , .{});
    defer parsed.deinit();
    var c = try fromJson(gpa, parsed.value, 0);
    defer c.deinit(gpa);
    try c.filter(gpa, "actor", false);
    try std.testing.expectEqual(3, c.shown.items.len);
    try std.testing.expectEqualStrings("actor", c.current().?.label);
}

test "the file's own words fill in when the server has nothing" {
    const gpa = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, "null", .{});
    defer parsed.deinit();
    var c = try fromJson(gpa, parsed.value, 0);
    defer c.deinit(gpa);
    try c.addWords("var actors = 1; actor.x; actors.len; ac", 37);
    try c.filter(gpa, "ac", false);
    try std.testing.expectEqual(2, c.shown.items.len);
    try std.testing.expectEqualStrings("actor", c.current().?.label);
}

test "after a dot only the names used after dots" {
    const gpa = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, "null", .{});
    defer parsed.deinit();
    var c = try fromJson(gpa, parsed.value, 0);
    defer c.deinit(gpa);
    const src = "pub fn f() void { a.append(1); pubx.len; a.p";
    try c.addWords(src, src.len - 1);
    try c.filter(gpa, "pub", false);
    try std.testing.expectEqual(0, c.shown.items.len);
    try c.filter(gpa, "", false);
    try std.testing.expectEqual(2, c.shown.items.len); // append, len
}

test "where a type is expected, types come first" {
    const gpa = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa,
        \\{"items":[{"label":"actor","kind":21},{"label":"Actor","kind":22}]}
    , .{});
    defer parsed.deinit();
    var c = try fromJson(gpa, parsed.value, 0);
    defer c.deinit(gpa);
    try c.filter(gpa, "actor", false);
    try std.testing.expectEqualStrings("actor", c.current().?.label);
    try c.filter(gpa, "actor", true);
    try std.testing.expectEqualStrings("Actor", c.current().?.label);
}
