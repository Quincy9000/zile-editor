//! The parts of `Editor`'s state that belong to one feature, each kept
//! together as one field (`ed.runner`, `ed.quickfix.list`, `ed.visual`...).

const std = @import("std");
const Io = std.Io;
const Editor = @import("../Editor.zig");
const Buffer = @import("../core/Buffer.zig");
const Terminal = @import("../terminal/Terminal.zig");
const Picker = @import("../picker/Picker.zig");
const Lsp = @import("../lsp/Lsp.zig");
const ResultGrid = @import("../sql/ResultGrid.zig");
const Ghost = @import("../ai/Ghost.zig");
const sql = @import("../sql/sql.zig");
const motions = @import("../core/motions.zig");
const run_errors = @import("../terminal/errors.zig");
const insert_keys = @import("insert_keys.zig");
const ai_fill = @import("ai_fill.zig");

const KeyEvent = Editor.KeyEvent;
const Cursor = Editor.Cursor;
const Mode = Editor.Mode;

/// The code runner (`SPC r`): the last command run (its terminal is
/// `ed.run`), and when and where it ran.
pub const Runner = struct {
    command: ?[]u8 = null,
    started: Io.Timestamp = .zero,
    /// Where the last run ran (its project root; borrowed).
    root: []const u8 = ".",
    /// The memory `root` points into, once a command has run.
    root_owned: ?[]u8 = null,
    /// The end of the run was reported (printed under its output).
    reported: bool = true,
    /// The last run was under the debugger (`r` in its popup debugs it again).
    debug: bool = false,
    /// The last run was started with a terminal (the runner's `s`): its popup
    /// shows the shell under its output, to try it (curl a server) while it
    /// runs. Again (`r`, `.`) keeps it; a plain run from the runner doesn't.
    split: bool = false,
    /// In that popup the keys go to the shell (else to the run); Ctrl-\ swaps.
    split_keys_shell: bool = true,
    /// The run was ended by leaving its terminal (reported as that, not as a
    /// failure).
    stopped: bool = false,
    /// Errors found in the last run's output (`E` in the runner).
    errors: std.ArrayList(run_errors.Error) = .empty,
    /// Where the code runner remembers commands (null: the default location).
    memory_path: ?[]u8 = null,

    pub fn deinit(r: *Runner, gpa: std.mem.Allocator) void {
        if (r.command) |c| gpa.free(c);
        if (r.root_owned) |o| gpa.free(o);
        for (r.errors.items) |e| e.deinit(gpa);
        r.errors.deinit(gpa);
        if (r.memory_path) |p| gpa.free(p);
    }
};

/// The quickfix list (`SPC f q`): places to step through, from a run's
/// errors or a picker's results (`<C-q>`).
pub const Quickfix = struct {
    list: std.ArrayList(Editor.QuickfixItem) = .empty,
    title: std.ArrayList(u8) = .empty,
    /// The entry last visited, if any.
    index: ?usize = null,
    /// Where the list came from. With none of your own (`none`, `live`) it is
    /// the project's errors as the language server reports them right now,
    /// rebuilt each time it is used; a run's errors or a picker's results
    /// (`<C-q>`) stay until replaced or cleared (`x in the quickfix picker`).
    origin: enum { none, live, run, picked } = .none,
    /// Stands in for the language servers' diagnostics (tests).
    live_override: ?[]const Editor.QuickfixItem = null,

    pub fn deinit(q: *Quickfix, gpa: std.mem.Allocator) void {
        for (q.list.items) |item| item.deinit(gpa);
        q.list.deinit(gpa);
        q.title.deinit(gpa);
    }
};

/// The command editor (`SPC r c`): a small floating window with its own
/// scratch buffer, focused while open. Full vim editing works in it.
pub const CommandEditor = struct {
    window: ?*Editor.Windows.Window = null,
    /// The window to return to when the command editor closes.
    return_to: ?*Editor.Windows.Window = null,
    /// What Enter in the command editor does with the command.
    purpose: Editor.CommandPurpose = .run,
    /// For `.debug`: the runner command this is the debugger's version of
    /// (owned).
    from: ?[]u8 = null,
    /// A boxed prompt answered in the command editor: parked here while it's
    /// open; Enter puts the text back and answers it.
    prompt: ?Editor.SearchPrompt = null,
};

/// SQL: completion's tables and columns, the SQL buffer they were last
/// looked up for, and whether a statement that changes tables has run;
/// the last statement run and its results grid.
pub const Database = struct {
    schema: ?*sql.Schema = null,
    /// The last statement run with Ctrl-Enter: running, or its rows (kept for
    /// the results picker to come back to).
    results: ?*sql.Results = null,
    /// `results` has finished and was shown (or said).
    results_seen: bool = true,
    /// The results grid over the code (Ctrl-Enter's rows), while it is open.
    grid: ?ResultGrid = null,
    checked: ?*const Buffer = null,
    reload: bool = false,
    fresh: bool = false,

    pub fn deinit(d: *Database, gpa: std.mem.Allocator) void {
        if (d.schema) |sc| sc.destroy(gpa);
        if (d.grid) |*g| g.deinit();
        if (d.results) |r| r.destroy(gpa);
    }
};

/// How the language servers have fared, by index into `Lsp.servers`.
pub const LspHealth = struct {
    /// A server could not be started or exited; don't keep retrying it.
    failed: [Lsp.max_servers]bool = @splat(false),
    /// Times each server was restarted after exiting (given up after a few).
    restarts: [Lsp.max_servers]u8 = @splat(0),
    /// The server's program isn't installed (said when an action needs it).
    missing: [Lsp.max_servers]bool = @splat(false),
};

/// AI ghost completion: the worker (started on first use), the latest
/// request, and the suggestion shown at the cursor.
pub const Ai = struct {
    worker: ?*Ghost = null,
    gen: u64 = 0,
    asked: ?struct { buffer: *Buffer, pos: usize, version: u64 } = null,
    suggestion: ?Editor.AiSuggestion = null,
    /// The model couldn't be reached: off until toggled again.
    out_of_reach: bool = false,
    /// A completion asked for by hand: the question on its way, what came.
    request: ai_fill.State = .{},
    /// Tests never ask a model (they mustn't depend on one running).
    offline: bool = @import("builtin").is_test,
};

/// Dot repeat: the keys of the change in progress and of the last one.
pub const DotRepeat = struct {
    capturing: bool = false,
    repeatable: bool = false,
    count: usize = 0,
    keys: std.ArrayList(KeyEvent) = .empty,
    last: std.ArrayList(KeyEvent) = .empty,
    last_count: usize = 0,

    pub fn deinit(d: *DotRepeat, gpa: std.mem.Allocator) void {
        d.keys.deinit(gpa);
        d.last.deinit(gpa);
    }
};

/// Macros: the register being recorded into and its keys, and the last
/// one played (`@@`).
pub const Macros = struct {
    register: ?u8 = null,
    keys: std.ArrayList(KeyEvent) = .empty,
    last: ?u8 = null,

    pub fn deinit(m: *Macros, gpa: std.mem.Allocator) void {
        m.keys.deinit(gpa);
    }
};

/// Visual mode's kind and where it began.
pub const Visual = struct {
    /// Whole lines (`V`).
    line: bool = false,
    /// A rectangle of columns (`<C-v>`).
    block: bool = false,
    /// The block's anchor column when it is past the end of its line.
    block_anchor_col: ?usize = null,
    /// Where the cursor was when visual mode began: a yank goes back there.
    origin: usize = 0,
};

/// Insert mode's own state.
pub const Insert = struct {
    /// Ctrl-v, Ctrl-k or Ctrl-r waiting for its keys (`insert_keys.zig`).
    pending: insert_keys.Pending = .none,
    /// What this insert has typed so far, and what the one before it typed
    /// (Ctrl-a types that again).
    typed: std.ArrayList(u8) = .empty,
    last: std.ArrayList(u8) = .empty,
    /// Where the cursor was left by a `0` that was the last thing typed (`0`
    /// Ctrl-d takes that 0 and all of the indentation).
    zero: ?usize = null,
    /// A count typed before it (`3i`).
    repeat: insert_keys.Repeat = .{},
    /// `R`: typing over the text.
    over: insert_keys.Overtype = .{},

    pub fn deinit(i: *Insert, gpa: std.mem.Allocator) void {
        i.over.text.deinit(gpa);
        i.over.lens.deinit(gpa);
        i.typed.deinit(gpa);
        i.last.deinit(gpa);
    }
};

/// Multicursor: how a command typed at the primary cursor is replayed at the
/// extra ones (`ed.cursors`, see `replayAtCursors`).
pub const MultiCursor = struct {
    /// Keys of the command in progress at the primary, and the mode it began in.
    keys: std.ArrayList(KeyEvent) = .empty,
    start: struct { mode: Mode = .normal, visual_line: bool = false, version: u64 = 0 } = .{},
    /// Placing cursors (`qp` drops one): the cursors already placed stay where
    /// they are while you move on to where the next goes. It ends with the
    /// first key that changes the text or the mode, which all of them get.
    placing: bool = false,
    /// The command in progress runs at the primary only (undo, pickers, ...).
    once: bool = false,
    /// Replaying a command at the extra cursors.
    replaying: bool = false,
    /// The primary cursor, set aside while replaying (edits still shift it).
    primary_saved: ?Cursor = null,
    /// The selections are the matches `s` (or <Tab> in a search) put cursors
    /// on: `i` / `a` / `o` / `O` then type at each (`multicursor.matchKey`),
    /// where in a selection of your own they begin a text object or swap ends.
    matches_selected: bool = false,

    pub fn deinit(m: *MultiCursor, gpa: std.mem.Allocator) void {
        m.keys.deinit(gpa);
    }
};

/// The indent scope guide: the scope drawn, and the one waiting to be (a
/// scope has to hold still for `indent_guide_delay_ms` before its guide
/// appears, so travelling through a file doesn't flash one per block).
pub const Guide = struct {
    shown: ?Editor.IndentGuide = null,
    candidate: ?Editor.IndentGuide = null,
    since: Io.Timestamp = .zero,
};

/// f/F/t/T: the last one (for `;` and `,`), and whether it is still the
/// thing `.` repeats and its targets are highlighted.
pub const Find = struct {
    last: ?motions.Find = null,
    /// The last key was an f/t jump: its other targets are highlighted.
    shown: bool = false,
    /// The last thing done was a find (`f`, `t`, `,`...), no change since: `.`
    /// repeats the find instead of the last change.
    dot: bool = false,
};

/// A snipe (`t`): whether `.` / `,` go to its next / previous match, and the
/// keys that jump to its matches on screen, nearest match first
/// (`snipeLabels`).
pub const Snipe = struct {
    dot: bool = false,
    label_buf: [Editor.snipe_keys.len]Editor.SnipeLabel = undefined,
    label_count: usize = 0,
};

/// The colour scheme: an index into `names` (set by the UI, which owns the
/// themes), and the one to go back to if the theme picker is cancelled.
pub const Themes = struct {
    index: usize = 0,
    names: []const []const u8 = &.{},
    before: usize = 0,
};

/// The text side of a bottom panel gone into with Tab (`side_float.zig`): a
/// window outside the splits, and the window to go back to.
pub const SideWindow = struct {
    window: ?*Editor.Windows.Window = null,
    return_to: ?*Editor.Windows.Window = null,
    /// Its buffer is its own (a copy of a row), freed with it.
    owned: bool = false,
};

/// Vim editing of the picker's query in its normal mode: an operator
/// waiting (`d` `c` `y`), then `i` / `a` waiting for its object, and the
/// query as it was before each change (`u`).
pub const QueryEdit = struct {
    op: ?u8 = null,
    obj: ?u8 = null,
    undo: std.ArrayList(struct { text: []u8, cursor: usize }) = .empty,

    pub fn deinit(q: *QueryEdit, gpa: std.mem.Allocator) void {
        for (q.undo.items) |u| gpa.free(u.text);
        q.undo.deinit(gpa);
    }
};

/// The file browser (`SPC .`).
pub const Browse = struct {
    /// The folder it shows: absolute, no trailing slash (except the root),
    /// and its display form ("~/src/").
    dir: std.ArrayList(u8) = .empty,
    label: std.ArrayList(u8) = .empty,
    /// The entry being renamed, moved or deleted, and the one copied with
    /// `yy` (absolute paths; owned).
    target: ?[]u8 = null,
    clip: ?[]u8 = null,

    pub fn deinit(b: *Browse, gpa: std.mem.Allocator) void {
        b.dir.deinit(gpa);
        b.label.deinit(gpa);
        if (b.target) |t| gpa.free(t);
        if (b.clip) |c| gpa.free(c);
    }
};
