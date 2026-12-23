//! Picker sources. Each source is a struct with a fixed set of declarations,
//! dispatched at comptime by `Kind`:
//!
//!   title:   []const u8           prompt label
//!   start_mode: StartMode          typing (.insert) or moving (.normal) first
//!   prefix:  ?u8                  typing this first switches any picker here
//!   fill:    fn (*Editor, *Items)  static items, filled on the main thread
//!   produce: Engine.Producer      dynamic items, produced on the worker thread
//!   accept:  fn (*Editor, Item)    act on the chosen item (main thread)
//!   create:  fn (*Editor, query)   optional "Create <query>" row
//!   preview: fn (*Editor, *const Item, *Preview)
//!   location: fn (*Editor, Item)   optional: the place an item stands for
//!
//! The sources live in sources/, by family (files, git, search...). Adding
//! one = a `Kind` tag, its struct there and its line in `Impl`.

const std = @import("std");
const Io = std.Io;
const Editor = @import("../Editor.zig");
const Engine = @import("Engine.zig");
const Items = @import("Items.zig");
const Item = Items.Item;
const commands = @import("../commands.zig");
const icons = @import("../ui/icons.zig");
const Syntax = @import("../syntax/Syntax.zig");
const languages = @import("../syntax/languages.zig");
const picker_ops = @import("../editor/picker_ops.zig");
const picker_query = @import("../editor/picker_query.zig");

const menus = @import("sources/menus.zig");
const ai = @import("sources/ai.zig");
const windows = @import("sources/windows.zig");
const files = @import("sources/files.zig");
const browse = @import("sources/browse.zig");
const projects = @import("sources/projects.zig");
const history = @import("sources/history.zig");
const help = @import("sources/help.zig");
const search = @import("sources/search.zig");
const code = @import("sources/code.zig");
const run = @import("sources/run.zig");
const git = @import("sources/git.zig");
const stored_data = @import("sources/stored_data.zig");

pub const Kind = enum { files, buffers, commands, lines, grep, locations, diagnostics, symbols, git_actions, git_branches, git_changes, git_hunks, git_log, git_commit_files, confirm_delete, browse, jumps, run_errors, projects, open_in, quickfix, recent, todos, themes, messages, start, confirm_remove, runner, registers, marks, undo, help, pickers, files_anywhere, folders_anywhere, code_actions, workspace_symbols, todo_tags, man, frecent, windows, toggles, code_menu, leader, leader_projects, leader_claude, leader_close, claude_commands, claude_models, claude_modes, claude_efforts, claude_usage, claude_sessions, files_global, debug, stored_data, ai_backends, chat_backends };

fn Impl(comptime kind: Kind) type {
    return switch (kind) {
        .files => files.Files,
        .buffers => files.Buffers,
        .commands => help.Commands,
        .lines => search.Lines,
        .grep => search.Grep,
        .locations => code.Locations,
        .diagnostics => code.Diagnostics,
        .symbols => code.Symbols,
        .git_actions => git.GitActions,
        .git_branches => git.GitBranches,
        .git_changes => git.GitChanges,
        .git_hunks => git.GitHunks,
        .git_log => git.GitLog,
        .git_commit_files => git.GitCommitFiles,
        .confirm_delete => browse.ConfirmDelete,
        .browse => browse.Browse,
        .jumps => history.Jumps,
        .run_errors => run.RunErrors,
        .projects => projects.Projects,
        .open_in => OpenIn,
        .quickfix => history.Quickfix,
        .recent => files.Recent,
        .todos => search.Todos,
        .themes => menus.Themes,
        .messages => history.Messages,
        .start => projects.Start,
        .confirm_remove => browse.ConfirmRemove,
        .runner => run.Runner,
        .registers => history.RegisterList,
        .marks => history.Marks,
        .undo => history.UndoHistory,
        .help => help.Help,
        .pickers => menus.Pickers,
        .files_anywhere => files.Anywhere(false),
        .folders_anywhere => files.Anywhere(true),
        .code_actions => code.CodeActions,
        .workspace_symbols => code.WorkspaceSymbols,
        .todo_tags => search.TodoTags,
        .man => help.ManPages,
        .frecent => files.Frecent,
        .windows => windows.WindowList,
        .toggles => menus.Toggles,
        .code_menu => menus.CodeMenu,
        .leader => menus.Leader,
        .leader_projects => menus.ProjectsMenu,
        .leader_claude => ai.ClaudeMenu,
        .claude_commands => ai.ClaudeList(.commands),
        .claude_models => ai.ClaudeList(.models),
        .claude_modes => ai.ClaudeList(.modes),
        .claude_efforts => ai.ClaudeList(.efforts),
        .ai_backends => ai.AiBackends,
        .chat_backends => ai.ChatBackends,
        .claude_usage => ai.ClaudeList(.usage),
        .claude_sessions => ai.ClaudeList(.sessions),
        .leader_close => menus.CloseMenu,
        .files_global => files.GlobalFiles,
        .debug => run.Debug,
        .stored_data => stored_data.StoredDataList,
    };
}

pub const Preview = struct {
    text: std.ArrayList(u8) = .empty,
    /// Line to scroll to (0-based).
    focus_line: usize = 0,
    /// Show line numbers (file contents, not prose).
    numbered: bool = false,
    /// Syntax style per byte of `text` (empty when not highlighted).
    styles: std.ArrayList(Syntax.Style) = .empty,
    /// The text is a diff: its `+` and `-` lines are coloured as such.
    diff: bool = false,
    /// To be coloured in this language off the main thread (the picker's
    /// `Colorer`), so the rows and the text don't wait for it.
    later: ?*languages.Language = null,

    pub fn clear(p: *Preview) void {
        p.text.clearRetainingCapacity();
        p.styles.clearRetainingCapacity();
        p.focus_line = 0;
        p.numbered = false;
        p.diff = false;
        p.later = null;
    }

    /// Shows a diff (at most `max_diff` of it).
    pub fn setDiff(p: *Preview, gpa: std.mem.Allocator, text: []const u8) !void {
        try p.text.appendSlice(gpa, text[0..@min(text.len, max_diff)]);
        if (text.len > max_diff) try p.text.appendSlice(gpa, "\n(and more)");
        p.diff = true;
    }

    const max_diff = 256 * 1024;

    /// Shows file contents: numbered and, for known languages, highlighted.
    pub fn setCode(p: *Preview, gpa: std.mem.Allocator, text: []const u8, path: ?[]const u8) !void {
        try p.text.appendSlice(gpa, text);
        p.numbered = true;
        if (text.len > max_highlight) return;
        const lang = languages.forPath(path orelse return) orelse return;
        // A small file in a grammar already loaded takes no time: coloured
        // with the text, not a frame after it.
        if (lang.loaded() and text.len <= max_highlight_now)
            return Syntax.highlightText(gpa, lang, p.text.items, &p.styles);
        p.later = lang;
    }

    const max_highlight = 256 * 1024;
    /// About 2 ms in a release build.
    const max_highlight_now = 8 * 1024;
};

pub fn title(kind: Kind) []const u8 {
    return switch (kind) {
        inline else => |k| Impl(k).title,
    };
}

/// The Debug picker's title, with the program's state.
pub fn debugTitle(ed: *Editor) []const u8 {
    return run.Debug.liveTitle(ed);
}

pub fn prefix(kind: Kind) ?u8 {
    return switch (kind) {
        inline else => |k| Impl(k).prefix,
    };
}

/// Sources whose items depend on the query get a fresh engine per query.
pub fn queryDriven(kind: Kind, io: Io) bool {
    return switch (kind) {
        .grep => search.haveRg(io),
        // The whole disk is searched per query, never listed.
        .files_anywhere, .folders_anywhere => true,
        // So is your home, under the explorer's own rows.
        .files_global => true,
        else => false,
    };
}

pub fn canCreate(kind: Kind) bool {
    return switch (kind) {
        inline else => |k| @hasDecl(Impl(k), "create"),
    };
}

/// Sources where the typed text is what Enter takes unless you move to a
/// row (the runner: a new command, not the old one it happens to match).
pub fn createFirst(kind: Kind) bool {
    return switch (kind) {
        inline else => |k| @hasDecl(Impl(k), "create_first"),
    };
}

/// What the "create" row says before the typed text.
pub fn createLabel(kind: Kind) []const u8 {
    return switch (kind) {
        inline else => |k| if (@hasDecl(Impl(k), "create_label")) Impl(k).create_label else "+ Create ",
    };
}

/// The source a query's first byte switches to, if any.
pub fn byPrefix(c: u8) ?Kind {
    inline for (comptime std.meta.tags(Kind)) |k| {
        if (Impl(k).prefix) |p| if (p == c) return k;
    }
    return null;
}

/// Static sources fill `e.items` now; dynamic ones return their producer.
pub fn setup(kind: Kind, ed: *Editor, e: *Engine) !?Engine.Producer {
    switch (kind) {
        inline else => |k| {
            const S = Impl(k);
            if (@hasDecl(S, "fill")) try S.fill(ed, &e.items);
            // The explorer: the folder's entries when nothing is typed; the
            // files below it (visited ones first, then the rest) as you type.
            if (@hasDecl(S, "fillTyped")) {
                e.empty_limit = e.items.count();
                try S.fillTyped(ed, e);
            }
            return if (@hasDecl(S, "produce")) S.produce else null;
        },
    }
}

pub fn accept(kind: Kind, ed: *Editor, item: Item) !void {
    switch (kind) {
        inline else => |k| try Impl(k).accept(ed, item),
    }
}

/// What Enter does while no row was chosen, where that isn't the selected
/// row (the windows: back to the previous one).
pub fn acceptUnchosen(kind: Kind) ?*const fn (ed: *Editor, item: ?Item) anyerror!void {
    return switch (kind) {
        inline else => |k| if (@hasDecl(Impl(k), "acceptUnchosen")) &Impl(k).acceptUnchosen else null,
    };
}

pub fn create(kind: Kind, ed: *Editor, query: []const u8) !void {
    switch (kind) {
        inline else => |k| if (@hasDecl(Impl(k), "create")) try Impl(k).create(ed, query),
    }
}

/// The mode a picker opens in: `.insert` (typing the query) for ones you
/// search, `.normal` (moving with j/k) for short lists you step through.
/// Every source must choose; one can also decide as it opens (`startMode`:
/// the runner moves through its commands, or types when it has none).
pub const StartMode = enum { insert, normal };

pub fn startsNormal(ed: *Editor, kind: Kind) bool {
    return switch (kind) {
        inline else => |k| blk: {
            if (!@hasDecl(Impl(k), "start_mode")) @compileError("picker source " ++ @tagName(k) ++ " must declare start_mode");
            if (@hasDecl(Impl(k), "startMode")) break :blk Impl(k).startMode(ed) == .normal;
            break :blk Impl(k).start_mode == .normal;
        },
    };
}

// ---------------------------------------------------------------------------
// Actions: what a picker does with a row besides Enter. Every picker shows
// its own at the bottom: letters after <Esc>, Ctrl keys while typing, and
// all of them (with the "open in a split" ones) in the <Tab> menu.

pub const Action = struct {
    /// Shown in the bar and the <Tab> menu ("close", "rename...").
    label: []const u8,
    /// Its letter in the picker's normal mode (0: none).
    key: u8 = 0,
    /// Ctrl + this letter, typing or not (0: none).
    ctrl: u8 = 0,
    /// Runs with the picker open, which then lists its rows again (closing a
    /// buffer, flipping a setting); else the picker closes first (a prompt,
    /// a split).
    stay: bool = false,
    /// Needs no row (a new buffer, save all).
    any: bool = false,
    /// With `stay`: the rows don't change, so they aren't listed again.
    keep_rows: bool = false,
    run: *const fn (ed: *Editor, item: ?Item) anyerror!void,
};

/// Ctrl-Enter: a second way to accept (the runner: under the debugger).
pub const AltAccept = struct {
    label: []const u8,
    /// Gets the selected row's text, or the query on the typed row.
    run: *const fn (ed: *Editor, text: []const u8) anyerror!void,
};

pub fn altAccept(kind: Kind) ?AltAccept {
    return switch (kind) {
        inline else => |k| if (@hasDecl(Impl(k), "alt_accept")) Impl(k).alt_accept else null,
    };
}

/// What `n` / `N` go through once a row of this picker is accepted (its
/// source's `step`), if anything: see `editor/stepping.zig`.
pub fn stepKind(kind: Kind) ?Editor.stepping.Kind {
    return switch (kind) {
        inline else => |k| if (@hasDecl(Impl(k), "step")) Impl(k).step else null,
    };
}

pub fn itemActions(kind: Kind) []const Action {
    return switch (kind) {
        inline else => |k| if (@hasDecl(Impl(k), "item_actions")) &Impl(k).item_actions else &.{},
    };
}

/// The id of the row of open buffer `b` (Buffers, and Files' open rows).
pub fn bufferRowId(ed: *Editor, b: *@import("../core/Buffer.zig")) u32 {
    return files.OpenRows.idOf(ed, b);
}

/// The list was filled again after "x again closes it": on the row that is
/// about, wherever it is now, for the second press.
pub fn selectAsked(ed: *Editor) void {
    const p = ed.picker orelse return;
    const again = ed.message.again orelse return;
    if (again.buffer) |b| p.want_id = files.OpenRows.idOf(ed, b);
}

/// Menus: each row's key runs it (shown beside it); `row_keys[id]`.
pub fn rowKeys(kind: Kind) []const u8 {
    return switch (kind) {
        inline else => |k| if (@hasDecl(Impl(k), "row_keys")) Impl(k).row_keys else "",
    };
}

/// `1`-`9` in the picker's normal mode, where its rows are numbered (the
/// windows: go to that one). The picker closes first.
pub fn numberKey(kind: Kind) ?*const fn (ed: *Editor, n: usize) anyerror!void {
    return switch (kind) {
        inline else => |k| if (@hasDecl(Impl(k), "numberKey")) &Impl(k).numberKey else null,
    };
}

/// Enter does the row's thing and the picker stays (the toggles).
pub fn staysOpen(kind: Kind) bool {
    return switch (kind) {
        inline else => |k| @hasDecl(Impl(k), "stays_open"),
    };
}

// ---------------------------------------------------------------------------
// Scopes: pickers that are one picker over different ranges. `C-t` steps
// through a group, keeping what you typed.

const Scope = struct { kind: Kind, name: []const u8, command: []const u8 };

const scope_groups = [_][]const Scope{
    &.{
        .{ .kind = .browse, .name = "folder", .command = "find_file" },
        .{ .kind = .buffers, .name = "buffers", .command = "switch_buffer" },
        .{ .kind = .recent, .name = "recent everywhere", .command = "recent_files" },
        .{ .kind = .files_anywhere, .name = "whole disk", .command = "find_file_anywhere" },
    },
    &.{
        .{ .kind = .grep, .name = "project", .command = "search_project" },
        .{ .kind = .lines, .name = "this file", .command = "search_buffer" },
        .{ .kind = .todos, .name = "todos", .command = "search_todos" },
    },
    &.{
        .{ .kind = .symbols, .name = "this file", .command = "goto_symbol" },
        .{ .kind = .workspace_symbols, .name = "project", .command = "workspace_symbols" },
    },
    &.{
        .{ .kind = .diagnostics, .name = "errors", .command = "list_diagnostics" },
        .{ .kind = .run_errors, .name = "last run", .command = "run_errors" },
        .{ .kind = .quickfix, .name = "saved list", .command = "quickfix_list" },
    },
    &.{
        .{ .kind = .jumps, .name = "jumps", .command = "jump_list" },
        .{ .kind = .marks, .name = "marks", .command = "pick_mark" },
    },
    &.{
        .{ .kind = .git_hunks, .name = "changes", .command = "git_changes" },
        .{ .kind = .git_changes, .name = "files", .command = "git_changed_files" },
        .{ .kind = .git_log, .name = "history", .command = "git_history" },
        .{ .kind = .git_branches, .name = "branches", .command = "git_branches" },
    },
    &.{
        .{ .kind = .commands, .name = "commands", .command = "command_picker" },
        .{ .kind = .help, .name = "keys", .command = "help_keys" },
    },
};

/// The scopes `kind` is one of, if any.
pub fn scopeGroup(kind: Kind) ?[]const Scope {
    for (scope_groups) |g| for (g) |sc| if (sc.kind == kind) return g;
    return null;
}

/// An action that runs command `name` (on whatever is current).
pub fn command(comptime name: []const u8) *const fn (*Editor, ?Item) anyerror!void {
    return &struct {
        fn run(ed: *Editor, _: ?Item) anyerror!void {
            const c = commands.find(name) orelse return;
            picker_query.restorePickerVisual(ed);
            try ed.runCommand(c);
        }
    }.run;
}

/// `y` and `Y` in a list of problems (errors and warnings, a run's errors,
/// the quickfix list): the selected row, or every row listed (what the
/// query leaves), to the clipboard as `path:line:col: message` lines. A
/// source whose rows show less than the whole message gives it in
/// `fullText`.
pub fn copyActions(comptime T: type) [2]Action {
    const Copy = struct {
        fn line(ed: *Editor, out: *std.ArrayList(u8), item: Item) !void {
            const text = if (@hasDecl(T, "fullText")) T.fullText(ed, item) else item.text;
            if (out.items.len > 0) try out.append(ed.gpa, '\n');
            try out.print(ed.gpa, "{s}: {s}", .{ item.detail, std.mem.trimEnd(u8, text, "\n") });
        }

        fn one(ed: *Editor, item: ?Item) anyerror!void {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(ed.gpa);
            try line(ed, &out, item orelse return);
            try ed.registers.store(null, .yank, out.items, false);
            ed.setMessage(.info, "copied: {s}", .{std.mem.sliceTo(out.items, '\n')});
        }

        fn all(ed: *Editor, _: ?Item) anyerror!void {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(ed.gpa);
            var n: usize = 0;
            listed: {
                // The picker is open: its rows, in the order shown.
                const p = ed.picker orelse break :listed;
                switch (p.kind) {
                    inline else => |k| if (Impl(k) != T) break :listed,
                }
                p.sync();
                for (p.snap.slice()) |r| {
                    try line(ed, &out, p.shown.items.get(r.index).*);
                    n += 1;
                }
            }
            if (n == 0) {
                // From the <Tab> menu (the picker is closed): all of them.
                var items: Items = .init(ed.gpa);
                defer items.deinit();
                try T.fill(ed, &items);
                while (n < items.count()) : (n += 1) try line(ed, &out, items.get(n).*);
            }
            if (n == 0) return ed.setMessage(.info, "nothing to copy", .{});
            try ed.registers.store(null, .yank, out.items, n > 1);
            ed.setMessage(.info, "copied {d} row{s}", .{ n, if (n == 1) "" else "s" });
        }
    };
    return .{
        .{ .label = "copy", .key = 'y', .stay = true, .keep_rows = true, .run = Copy.one },
        .{ .label = "copy all", .key = 'Y', .stay = true, .any = true, .keep_rows = true, .run = Copy.all },
    };
}

/// A menu row: its key, what it says, the command it runs.
pub const MenuEntry = struct { key: u8, label: []const u8, command: []const u8, icon: ?icons.Icon = null };

/// A menu row's icon (drawn in front of its text), if it has one.
pub fn itemIcon(kind: Kind, id: u32) ?icons.Icon {
    return switch (kind) {
        inline else => |k| if (@hasDecl(Impl(k), "menu_entries"))
            (if (id < Impl(k).menu_entries.len) Impl(k).menu_entries[id].icon else null)
        else
            null,
    };
}

/// Whether a git row is marked to be committed (a ✓ in front of it).
pub fn itemMarked(kind: Kind, id: u32) @import("../editor/commit_marks.zig").Marked {
    return switch (kind) {
        inline else => |k| if (@hasDecl(Impl(k), "marked")) Impl(k).marked(id) else .none,
    };
}

/// A menu icon: a Nerd Font glyph in one of the theme's accent colours.
pub const ic = icons.make;
pub const blue = "#82aaff";
pub const cyan = "#7fdbca";
pub const green = "#addb67";
pub const yellow = "#ecc48d";
pub const orange = "#f78c6c";
pub const red = "#ef5350";
pub const purple = "#c792ea";
pub const grey = "#8a8da5";

/// A place an item stands for (path owned by the caller, 0-based
/// line/col), for sources whose items are places (`<C-q>` to quickfix).
pub const Location = struct { path: []u8, line: usize, col: usize };

pub fn hasLocations(kind: Kind) bool {
    return switch (kind) {
        inline else => |k| @hasDecl(Impl(k), "location"),
    };
}

pub fn location(kind: Kind, ed: *Editor, item: Item) !?Location {
    switch (kind) {
        inline else => |k| {
            if (@hasDecl(Impl(k), "location")) return Impl(k).location(ed, item);
            return null;
        },
    }
}

/// `location` for items whose detail is "path:line[:col]".
pub fn detailLocation(ed: *Editor, item: Item) !?Location {
    const loc = search.parseLocation(item.detail) orelse return null;
    return .{ .path = try ed.gpa.dupe(u8, loc.path), .line = loc.line, .col = loc.col };
}

pub fn preview(kind: Kind, ed: *Editor, item: *const Item, out: *Preview) !void {
    out.clear();
    switch (kind) {
        inline else => |k| if (comptime hasPreview(k)) try Impl(k).preview(ed, item, out),
    }
}

/// A source without a preview says how many rows it has instead.
pub fn hasPreview(kind: Kind) bool {
    return switch (kind) {
        inline else => |k| !@hasDecl(Impl(k), "fitRows"),
    };
}

/// The rows a picker without a preview is made to fit (null: the usual
/// height).
pub fn fitRows(kind: Kind, ed: *const Editor) ?usize {
    return switch (kind) {
        inline else => |k| if (comptime hasPreview(k)) null else Impl(k).fitRows(ed),
    };
}

// ---------------------------------------------------------------------------

/// The <Tab> menu's own keys in its normal mode (move, type, close): an
/// action on one of these is run from the menu with Enter, not its key.
pub const open_in_keys = "jkiq";

/// <Tab> in a picker: what can be done with the row: its picker's actions
/// (with their keys), and where to open it for pickers of places.
const OpenIn = struct {
    pub const title = "Actions";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    /// Action rows' ids start here (open targets are 0..4).
    const action_base = 100;

    const targets = [_]struct { Editor.OpenTarget, []const u8, []const u8 }{
        .{ .here, "This window", "Enter" },
        .{ .right, "Split right", "Ctrl-v" },
        .{ .below, "Split below", "Ctrl-s" },
        .{ .left, "Split left", "" },
        .{ .above, "Split above", "" },
    };

    pub fn fill(ed: *Editor, items: *Items) !void {
        const origin = ed.action_origin;
        const has_row = if (ed.pending_choice) |c| c != .none else false;
        const places = if (origin) |o| picker_ops.opensPlaces(o) else true;
        if (places and has_row) for (targets, 0..) |t, i| try items.append(.{ .text = t[1], .detail = t[2], .id = @intCast(i) });
        const o = origin orelse return;
        var buf: [16]u8 = undefined;
        for (itemActions(o), 0..) |a, i| {
            if (!has_row and !a.any) continue;
            // Only keys that work here.
            const letter: u8 = if (std.mem.indexOfScalar(u8, open_in_keys, a.key) == null) a.key else 0;
            const key = if (a.ctrl != 0 and letter != 0)
                std.fmt.bufPrint(&buf, "{c}  Ctrl-{c}", .{ letter, a.ctrl }) catch ""
            else if (letter != 0)
                std.fmt.bufPrint(&buf, "{c}", .{letter}) catch ""
            else if (a.ctrl != 0) std.fmt.bufPrint(&buf, "Ctrl-{c}", .{a.ctrl}) catch "" else "";
            try items.append(.{ .text = a.label, .detail = key, .id = @intCast(action_base + i) });
        }
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        if (item.id < targets.len) return picker_ops.openPendingIn(ed, targets[item.id][0]);
        if (item.id >= action_base) try picker_ops.runPendingAction(ed, item.id - action_base);
    }

    pub fn preview(ed: *Editor, _: *const Item, out: *Preview) !void {
        const c = ed.pending_choice orelse return;
        const what = switch (c) {
            .none => "",
            .item => |i| if (i.item.detail.len > 0 and i.kind != .files) i.item.detail else i.item.text,
            .create => |cr| cr.query,
        };
        try out.text.print(ed.gpa, "Opens {s}", .{what});
    }
};

// Used outside the pickers too.
pub const haveRg = search.haveRg;
pub const onPath = search.onPath;
pub const startItemIsFile = projects.startItemIsFile;
