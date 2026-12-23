//! The language server: definitions, references, hover, renames, code
//! actions, symbols, and the completion menu's keys.

const prompts = @import("../editor/prompts.zig");
const lsp_actions = @import("../editor/lsp_actions.zig");
const completion_ops = @import("../editor/completion_ops.zig");
const lsp_ops = @import("../editor/lsp_ops.zig");

const cmds = @import("../commands.zig");
const Command = cmds.Command;
const Context = cmds.Context;
const Handler = cmds.Handler;

const insertNewline = @import("insert.zig").insertNewline;
const snippetOrTab = @import("insert.zig").snippetOrTab;

const down = @import("motions.zig").down;
const motion = @import("motions.zig").motion;
const up = @import("motions.zig").up;

const openPicker = @import("pickers.zig").openPicker;

pub const commands = [_]Command{
    .{ .name = "goto_definition", .doc = "Go to definition", .run = lspRequest(.definition) },
    .{ .name = "find_references", .doc = "Find references", .run = lspRequest(.references) },
    .{ .name = "hover", .doc = "Show documentation", .run = lspRequest(.hover) },
    .{ .name = "yank_type", .doc = "Yank the type of what the cursor is on (and show it)", .run = lspRequest(.yank_type) },
    .{ .name = "goto_implementation", .doc = "Go to implementations", .run = lspRequest(.implementation) },
    .{ .name = "code_action", .doc = "Code actions (fixes, refactors)", .run = lspRequest(.code_actions), .once = true },
    .{ .name = "workspace_symbols", .doc = "Symbols in the project", .run = lspRequest(.workspace_symbols), .once = true },
    .{ .name = "rename_symbol", .doc = "Rename symbol", .run = renameSymbol },
    .{ .name = "goto_symbol", .doc = "Go to symbol", .run = gotoSymbol },
    .{ .name = "list_diagnostics", .doc = "List errors", .run = openPicker(.diagnostics) },
    .{ .name = "restart_language_server", .doc = "Restart the language server (of this file)", .run = restartServer, .once = true },
    .{ .name = "completion_next", .doc = "Next completion", .run = completionKey(.next, null), .hidden = true },
    .{ .name = "completion_previous", .doc = "Previous completion", .run = completionKey(.previous, null), .hidden = true },
    .{ .name = "completion_down", .doc = "Next completion or down", .run = completionKey(.next, motion(down, .linewise, .keep)), .hidden = true },
    .{ .name = "completion_up", .doc = "Previous completion or up", .run = completionKey(.previous, motion(up, .linewise, .keep)), .hidden = true },
    .{ .name = "completion_accept_or_tab", .doc = "Accept completion, next placeholder, or tab", .run = completionKey(.accept, snippetOrTab), .hidden = true },
    .{ .name = "completion_accept_or_newline", .doc = "Accept completion or newline", .run = completionKey(.accept, insertNewline), .hidden = true },
    .{ .name = "completion_accept", .doc = "Accept completion", .run = completionKey(.accept, null), .hidden = true },
};

fn gotoSymbol(c: Context) !void {
    try lsp_ops.showSymbols(c.ed);
}

fn restartServer(c: Context) !void {
    lsp_ops.restartServers(c.ed);
}

fn renameSymbol(c: Context) !void {
    try prompts.startRename(c.ed);
}

fn lspRequest(comptime what: enum { definition, references, hover, yank_type, implementation, code_actions, workspace_symbols }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const l = lsp_ops.languageServer(c.ed) orelse return;
            switch (what) {
                .definition => try l.requestDefinition(c.ed),
                .references => try l.requestReferences(c.ed),
                .hover => try l.requestHover(c.ed),
                .yank_type => try l.requestTypeYank(c.ed),
                .implementation => try l.requestImplementation(c.ed),
                .code_actions => {
                    // The cursor's line, or the selected lines.
                    const ed = c.ed;
                    const t = ed.text();
                    var first = ed.cursorLine();
                    var last = first;
                    if (ed.mode == .visual) {
                        first = t.lineOf(@min(ed.view.anchor, ed.view.cursor));
                        last = t.lineOf(@max(ed.view.anchor, ed.view.cursor));
                    }
                    try lsp_actions.requestCodeActions(ed, first, last);
                },
                .workspace_symbols => try lsp_actions.showWorkspaceSymbols(c.ed),
            }
        }
    }.run;
}

/// An insert-mode key that drives the completion popup when it is open and
/// otherwise does `fallback` (or, with none, asks for completions).
fn completionKey(comptime action: enum { next, previous, accept }, comptime fallback: ?Handler) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            if (completion_ops.completionShown(ed)) |comp| return switch (action) {
                .next => comp.move(1),
                .previous => comp.move(-1),
                .accept => completion_ops.acceptCompletion(ed),
            };
            if (fallback) |f| return f(c);
            if (action != .accept) try completion_ops.requestCompletion(ed);
        }
    }.run;
}
