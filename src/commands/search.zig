//! Searching: / and ?, n and N, * and #, snipe, the search pickers, and
//! replacing across the project.

const Editor = @import("../Editor.zig");
const multicursor = @import("../editor/multicursor.zig");
const row_model = @import("../editor/row_model.zig");
const row_search = @import("../editor/row_search.zig");
const replacing = @import("../editor/replacing.zig");
const prompts = @import("../editor/prompts.zig");

const cmds = @import("../commands.zig");
const Command = cmds.Command;
const Context = cmds.Context;
const Handler = cmds.Handler;

const Target = @import("motions.zig").Target;
const motion = @import("motions.zig").motion;

const openPicker = @import("pickers.zig").openPicker;

pub const commands = [_]Command{
    .{ .name = "search_next", .doc = "Next match", .run = searchNextCmd(false), .ghost = true, .jump = true },
    .{ .name = "search_previous", .doc = "Previous match", .run = searchNextCmd(true), .ghost = true, .jump = true },
    .{ .name = "search_forward", .doc = "Search forward", .run = startSearch(true, .search) },
    .{ .name = "search_backward", .doc = "Search backward", .run = startSearch(false, .search) },
    .{ .name = "snipe", .doc = "Jump to text on screen", .run = startSearch(true, .snipe) },
    .{ .name = "search_word_forward", .doc = "Search word under cursor", .run = searchWord(true), .jump = true },
    .{ .name = "search_word_backward", .doc = "Search word under cursor backward", .run = searchWord(false), .jump = true },
    .{ .name = "clear_search_highlight", .doc = "Clear search highlight", .run = clearSearchHighlight, .once = true },
    .{ .name = "search_accept", .doc = "Go to the match", .run = searchAccept, .hidden = true },
    .{ .name = "search_cancel", .doc = "Cancel the search", .run = searchCancel, .hidden = true },
    .{ .name = "search_buffer", .doc = "Search buffer lines", .run = openPicker(.lines) },
    .{ .name = "search_project", .doc = "Search project", .run = openPicker(.grep) },
    .{ .name = "search_todos", .doc = "Todo comments in project", .run = openPicker(.todos), .once = true },
    .{ .name = "picker_replace", .doc = "Grep picker: replace the matches across the project", .run = replaceCmd(.start), .once = true, .hidden = true },
    .{ .name = "replace_next", .doc = "Replace: next line", .run = replaceCmd(.next), .once = true, .hidden = true },
    .{ .name = "replace_previous", .doc = "Replace: previous line", .run = replaceCmd(.previous), .once = true, .hidden = true },
    .{ .name = "replace_project", .doc = "Find and replace across the project", .run = replaceCmd(.project), .once = true },
    .{ .name = "replace_skip_line", .doc = "Replace: skip (or take back) the line", .run = replaceCmd(.skip_line), .once = true, .hidden = true },
    .{ .name = "replace_other_field", .doc = "Replace: the other field", .run = replaceCmd(.other_field), .once = true, .hidden = true },
    .{ .name = "replace_regex", .doc = "Replace: regex on / off", .run = replaceCmd(.regex), .once = true, .hidden = true },
    .{ .name = "replace_word", .doc = "Replace: whole words only, on / off", .run = replaceCmd(.word), .once = true, .hidden = true },
    .{ .name = "replace_skip_file", .doc = "Replace: skip (or take back) the whole file", .run = replaceCmd(.skip_file), .once = true, .hidden = true },
};

/// n / N: over ghost lines too (from normal mode), else the text motion.
pub fn searchNextCmd(comptime reverse: bool) Handler {
    const text_motion = motion(searchNext(reverse), .exclusive, .reset);
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            if (ed.mode == .normal and row_search.usesRows(ed)) {
                if (row_search.searchNextRows(ed, reverse, c.count)) |rp| row_search.setRowPos(ed, rp);
                return;
            }
            return text_motion(c);
        }
    }.run;
}

fn replaceCmd(comptime action: enum { start, project, next, previous, skip_line, skip_file, other_field, regex, word }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            if (action == .start) return replacing.startReplace(ed);
            if (action == .project) return replacing.replaceProject(ed);
            const r = ed.replace orelse return;
            switch (action) {
                .start, .project => unreachable,
                .next => r.move(1),
                .previous => r.move(-1),
                .skip_line => r.toggle(),
                .skip_file => r.toggleFile(),
                .other_field => replacing.otherField(ed),
                .regex => try replacing.toggleOption(ed, .regex),
                .word => try replacing.toggleOption(ed, .word),
            }
        }
    }.run;
}

pub fn startSearch(comptime forward: bool, comptime kind: Editor.PromptKind) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            prompts.startSearch(c.ed, forward, kind);
        }
    }.run;
}

fn searchNext(comptime reverse: bool) Target {
    return struct {
        fn target(ed: *Editor, from: usize, c: Context) ?usize {
            const pos = row_search.searchNext(ed, from, reverse, c.count) orelse return null;
            row_model.revealLine(ed, ed.text().lineOf(pos));
            return pos;
        }
    }.target;
}

fn searchWord(comptime forward: bool) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            try row_search.searchWord(c.ed, forward, c.count);
        }
    }.run;
}

fn clearSearchHighlight(c: Context) !void {
    // With extra cursors, <Esc> removes them first.
    if (c.ed.cursors.items.len > 0) return multicursor.clearCursors(c.ed);
    c.ed.search_highlight = false;
    if (c.ed.exchange_mark != null) {
        c.ed.exchange_mark = null;
        c.ed.setMessage(.info, "exchange cancelled", .{});
    }
}

fn searchAccept(c: Context) !void {
    try prompts.acceptSearch(c.ed);
}

fn searchCancel(c: Context) !void {
    prompts.cancelSearch(c.ed);
}
