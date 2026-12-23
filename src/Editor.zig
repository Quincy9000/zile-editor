//! All editor state, owned by the main thread. No rendering or platform code:
//! the UI reads this state, and the platform layer feeds `handleKey`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const Buffer = @import("core/Buffer.zig");
const Text = @import("core/Text.zig");
const motions = @import("core/motions.zig");
const keys = @import("input/keys.zig");
pub const KeyEvent = keys.KeyEvent;
const km = @import("input/keymap.zig");
const commands = @import("commands.zig");
const Picker = @import("picker/Picker.zig");
const Registers = @import("editing/Registers.zig");
const search = @import("core/search.zig");
const Regex = @import("core/regex.zig");
const diff = @import("git/diff.zig");
const GitJob = @import("git/Job.zig");
const Lsp = @import("lsp/Lsp.zig");
const Replace = @import("editing/Replace.zig");
const Chat = @import("ai/Chat.zig");
const sources = @import("picker/sources.zig");
const Completion = @import("lsp/Completion.zig");
const syntax_objects = @import("syntax/objects.zig");
const operators = @import("editing/operators.zig");
const tags = @import("editing/tags.zig");
const sql = @import("sql/sql.zig");
const ZigCheck = @import("lsp/ZigCheck.zig");
pub const Claude = @import("ai/Claude.zig");
pub const Windows = @import("core/Windows.zig");
pub const groups = @import("editor/groups.zig");
pub const Project = @import("core/Project.zig");
pub const Terminal = @import("terminal/Terminal.zig");
const Pty = @import("terminal/Pty.zig");
const debugging = @import("debug/debugging.zig");
pub const run_errors_mod = @import("terminal/errors.zig");
const textobjects = @import("core/textobjects.zig");
const Visits = @import("state/Visits.zig");
pub const ColorPicker = @import("editing/ColorPicker.zig");
pub const Session = @import("state/Session.zig");
pub const Blame = @import("git/Blame.zig");
pub const blame = @import("editor/blame.zig");
pub const bracket_jumps = @import("editor/bracket_jumps.zig");
pub const color_wheel = @import("editor/color_wheel.zig");
pub const state_files = @import("editor/state_files.zig");
pub const formatting = @import("editor/formatting.zig");
pub const file_ops = @import("editor/file_ops.zig");
pub const notifications = @import("editor/notifications.zig");
pub const indent_guide = @import("editor/indent_guide.zig");
pub const window_ops = @import("editor/window_ops.zig");
pub const project_ops = @import("editor/project_ops.zig");
pub const smooth_scrolling = @import("editor/smooth_scrolling.zig");
pub const inlay = @import("editor/inlay.zig");
pub const jumplist = @import("editor/jumplist.zig");
pub const indenting = @import("editor/indenting.zig");
pub const browser = @import("editor/browser.zig");
pub const picker_ops = @import("editor/picker_ops.zig");
pub const stepping = @import("editor/stepping.zig");
pub const picker_query = @import("editor/picker_query.zig");
pub const key_dispatch = @import("editor/key_dispatch.zig");
pub const claude_panel = @import("editor/claude_panel.zig");
pub const quickfix_list = @import("editor/quickfix_list.zig");
pub const run_popup = @import("editor/run_popup.zig");
pub const multicursor = @import("editor/multicursor.zig");
pub const borders = @import("editor/borders.zig");
pub const resting = @import("editor/resting.zig");
pub const key_hints = @import("editor/key_hints.zig");
pub const row_model = @import("editor/row_model.zig");
pub const folding = @import("editor/folding.zig");
pub const code_motion = @import("editor/code_motion.zig");
pub const row_search = @import("editor/row_search.zig");
pub const replacing = @import("editor/replacing.zig");
pub const claude_chat = @import("editor/claude_chat.zig");
pub const side_float = @import("editor/side_float.zig");
pub const claude_inline = @import("editor/claude_inline.zig");
pub const pads = @import("editor/pads.zig");
pub const compare = @import("editor/compare.zig");
pub const insert_keys = @import("editor/insert_keys.zig");
pub const commit_marks = @import("editor/commit_marks.zig");
pub const goto_file = @import("editor/goto_file.zig");
pub const filtering = @import("editor/filtering.zig");
pub const last_places = @import("editor/last_places.zig");
pub const git_view = @import("editor/git_view.zig");
pub const prompts = @import("editor/prompts.zig");
pub const git_ops = @import("editor/git_ops.zig");
pub const signature_help = @import("editor/signature_help.zig");
pub const snippet_ops = @import("editor/snippet_ops.zig");
pub const ai_ghost = @import("editor/ai_ghost.zig");
pub const ai_fill = @import("editor/ai_fill.zig");
pub const lsp_actions = @import("editor/lsp_actions.zig");
pub const after_typing = @import("editor/after_typing.zig");
pub const sql_ops = @import("editor/sql_ops.zig");
pub const completion_ops = @import("editor/completion_ops.zig");
pub const lsp_ops = @import("editor/lsp_ops.zig");

const Editor = @This();
pub const RowPos = row_search.RowPos;
pub const GrowStep = code_motion.GrowStep;
pub const CursorRest = resting.CursorRest;
pub const MouseHover = resting.MouseHover;
pub const opensPlaces = picker_ops.opensPlaces;
pub const LineHint = inlay.LineHint;
pub const max_line_hints = inlay.max_line_hints;
pub const hint_debounce_ms = inlay.hint_debounce_ms;
pub const hintShift = inlay.hintShift;
pub const hintShiftBefore = inlay.hintShiftBefore;
pub const hintVisualToText = inlay.hintVisualToText;
pub const Zoom = window_ops.Zoom;
pub const freeDiagnosticList = state_files.freeDiagnosticList;
pub const autosave = state_files.autosave;

pub const Mode = km.Mode;

pub const Options = @import("editor/Options.zig");

pub const View = struct {
    /// Byte offset into the buffer; always on a codepoint boundary.
    cursor: usize = 0,
    /// Sticky display column for vertical motion; null means "use the cursor's".
    want_col: ?usize = null,
    /// First visible line.
    top: usize = 0,
    /// First visible display column.
    left: usize = 0,
    /// Visible text area in cells (set by the UI each frame).
    rows: usize = 24,
    cols: usize = 80,
    /// The other end of the visual selection.
    anchor: usize = 0,
    /// When set, the top row is this ghost line shown before line `top`.
    top_ghost: ?u32 = null,
    /// Which of `top`'s rows is at the top (wrapped lines, code lens).
    top_sub: u16 = 0,
    /// Smooth scrolling: rows the drawn text still is from `top` (positive
    /// after scrolling down: it is drawn that much lower, gliding to 0).
    scroll_offset: f32 = 0,
    /// The part of a line the wheel has scrolled past `top` (touchpads and
    /// smooth wheels move by fractions): shown, so the text follows the
    /// wheel exactly, and settled onto a whole line when the wheel rests.
    scroll_frac: f32 = 0,
    /// Seconds since the wheel last moved.
    scroll_idle: f32 = 0,
    /// The top and buffer `scroll_offset` was last brought up to date for.
    seen_top: usize = 0,
    seen_buffer: ?*const Buffer = null,

    /// How many rows lower than its place the text is drawn right now.
    pub fn drawOffset(v: *const View) f32 {
        return v.scroll_offset - v.scroll_frac;
    }
};

pub const Row = row_model.Row;
pub const Seg = row_model.Seg;
pub const max_segments = row_model.max_segments;
pub const GhostCursor = row_model.GhostCursor;
pub const Jump = jumplist.Jump;
pub const Mark = jumplist.Mark;
pub const CodeAction = lsp_actions.CodeAction;
pub const WorkspaceFile = lsp_actions.WorkspaceFile;
pub const WorkspaceSymbol = lsp_actions.WorkspaceSymbol;
pub const CommandPurpose = run_popup.CommandPurpose;
pub const QuickfixItem = quickfix_list.QuickfixItem;
pub const OpenTarget = picker_ops.OpenTarget;
pub const AiSuggestion = ai_ghost.AiSuggestion;
pub const SignatureHelp = signature_help.SignatureHelp;
pub const SnippetSession = snippet_ops.SnippetSession;
pub const Cursor = multicursor.Cursor;
/// An operator waiting for its motion (`d` in `dw`).
pub const PendingOp = struct {
    op: operators.Operator,
    count: usize,
    has_count: bool,
    register: ?u8,
};

/// A yanked range, flashed (`flash_ms` long, fading) so you can see what
/// was taken.
pub const YankFlash = struct {
    buffer: *Buffer,
    start: usize,
    end: usize,
    linewise: bool,
    born: Io.Timestamp,

    pub const flash_ms = 250;

    /// 1 at the start, 0 when done.
    pub fn strength(f: YankFlash, now: Io.Timestamp) f32 {
        const ms: f32 = @floatFromInt(@divTrunc(f.born.durationTo(now).nanoseconds, std.time.ns_per_ms));
        return std.math.clamp(1 - @max(ms, 0) / flash_ms, 0, 1);
    }
};

pub const SearchPrompt = prompts.SearchPrompt;
pub const SnipeLabel = prompts.SnipeLabel;
pub const snipe_keys = prompts.snipe_keys;
pub const PromptKind = prompts.PromptKind;
/// A command waiting for a character argument (`f` in `fx`, `r`, `q`, `@`).
pub const AwaitingChar = struct {
    cmd: *const commands.Command,
    count: usize,
    has_count: bool,
    register: ?u8,
};

pub const IndentGuide = indent_guide.IndentGuide;
pub const indent_guide_delay_ms = indent_guide.indent_guide_delay_ms;
pub const indent_guide_step_ms = indent_guide.indent_guide_step_ms;
pub const Toast = notifications.Toast;
pub const HistoryEntry = notifications.HistoryEntry;
const max_history = 200;
pub const max_toasts = notifications.max_toasts;
pub const Message = notifications.Message;

gpa: Allocator,
io: Io,
/// Absolute working directory; buffer paths inside it are stored relative.
cwd: [:0]u8,
options: Options = .{},
/// All open buffers (owned). `buffer` is the one being shown.
buffers: std.ArrayList(*Buffer) = .empty,
buffer: *Buffer,
/// Window splits. The focused window's live state is `buffer` and `view`.
windows: Windows,
window: *Windows.Window,
/// Every window in reading order (rebuilt when the layout changes).
window_list: std.ArrayList(*Windows.Window) = .empty,
/// Bumped on every buffer switch, for most-recently-used ordering.
use_counter: u64 = 0,
view: View = .{},
mode: Mode = .normal,
keymap: km.Keymap,

picker: ?*Picker = null,
/// The last closed picker, for `resume_picker`.
resume_kind: ?Picker.Kind = null,
resume_query: std.ArrayList(u8) = .empty,
/// The file browser (`SPC .`).
browse: groups.Browse = .{},
/// Wakes the UI loop from worker threads: the front end's wake-up once it
/// is running (`setFrontEndWake`), a no-op before and in tests.
wake_fn: *const fn () void = wakeFrontEnd,

pending: [km.max_sequence]KeyEvent = undefined,
pending_len: usize = 0,
/// Count typed before a command; 0 means none.
count: usize = 0,

registers: Registers,
/// Register chosen with a `"x` prefix for the next command.
register: ?u8 = null,
awaiting_register: bool = false,
awaiting_char: ?AwaitingChar = null,
/// A menu kept open by a sticky command (`SPC w r` resize mode).
sticky_menu: bool = false,
/// Extra cursors (multicursor); the primary one is `view`. Each command
/// typed at the primary is replayed at each of these (see `replayAtCursors`).
cursors: std.ArrayList(Cursor) = .empty,
/// How commands are replayed at the extra cursors.
multi: groups.MultiCursor = .{},
/// The terminal popup's shell (`SPC r t`), kept running while hidden.
shell: ?*Terminal = null,
/// The last command run's terminal (`SPC r`); the rest of it is `runner`.
run: ?*Terminal = null,
/// The code runner beyond its terminal (`run`): command, when, where.
runner: groups.Runner = .{},
/// Debugging: the session, breakpoints, what to debug (debugging.zig).
dbg: debugging.State = .{},
/// The quickfix list (`SPC f q`).
quickfix: groups.Quickfix = .{},
/// The command editor (`SPC r c`) and a prompt answered in it.
cmd: groups.CommandEditor = .{},
/// Which terminal the popup shows, if open. Keys go to it.
popup: ?enum { shell, run } = null,
/// The popup's size, kept current by the UI (new terminals start at it).
term_size: Pty.Size = .{ .cols = 80, .rows = 24 },
/// Text size: a zoom step the UI applies by reloading the font (+1/-1 pt
/// steps; `zoom_reset` back to the starting size).
zoom_request: i32 = 0,
zoom_reset: bool = false,
/// Terminal default colors (the UI sets them from the theme).
term_fg: ?Terminal.Rgb = null,
term_bg: ?Terminal.Rgb = null,
/// Jumplist (`<C-o>` / `<C-i>`, `SPC f j`): places left by jumps, oldest
/// first. `jump_index` is the entry being visited, or `jumps.len` when not
/// moving through the list.
jumps: std.ArrayList(Jump) = .empty,
jump_index: usize = 0,
/// The language server's last answers for `SPC l a` and `SPC f w`.
code_actions: std.ArrayList(CodeAction) = .empty,
/// Servers asked for code actions that haven't answered yet.
code_actions_waiting: usize = 0,
workspace_symbols: std.ArrayList(WorkspaceSymbol) = .empty,
/// The symbol trees of the files project symbols were found in (asked of
/// the server once per file while the picker is open): a project symbol
/// is named as the file's own list names it (`System.init`, not `init`).
workspace_files: std.ArrayList(WorkspaceFile) = .empty,
/// Bookmarks (`m{key}`, `'{key}`, `SPC m`).
marks: std.ArrayList(Mark) = .empty,
/// Surround in progress: the range `ys` will wrap, the pair `cs` replaces.
surround_range: operators.Range = .{ .start = 0, .end = 0 },
/// `ga{motion}`: the lines to align once the character is typed.
align_range: operators.Range = .{ .start = 0, .end = 0 },
/// `gx`: the first of the two texts to exchange (dropped if the buffer is
/// edited before the second is picked).
exchange_mark: ?struct { buffer: *Buffer, version: u64, range: operators.Range } = null,
/// The colour wheel (`SPC l c`), while it is open: it takes every key.
color_picker: ?ColorPicker = null,
/// The indent scope guide.
guide: groups.Guide = .{},
/// The last f/F/t/T.
find: groups.Find = .{},
/// Snipe (`t`): repeat and its on-screen labels.
snipe: groups.Snipe = .{},
/// What `n` / `N` go through: the last thing stepped through.
step: stepping.State = .{},
/// What was just yanked, lit for a moment.
yank_flash: ?YankFlash = null,
/// The screen column kept while moving up and down through wrapped lines,
/// valid while the cursor is still where that move left it.
wrap_want: ?struct { cursor: usize, screen: usize } = null,
/// A mouse press in progress: where it went down, and whether it has
/// selected anything (copied on release).
mouse_drag: ?struct {
    anchor: usize,
    selected: bool = false,
    /// Pressed on a ghost line: that hunk and line (the selection is whole
    /// ghost lines of that hunk), and the last one the pointer was on.
    ghost: ?struct { line: usize, k: u32, last: u32 } = null,
} = null,
/// The text last changed or yanked (`gV` selects it); edits made by one
/// command add up.
last_changed: ?struct { buffer: *Buffer, start: usize, end: usize, linewise: bool, group: u64 } = null,
/// Counts finished commands (one edit group each, for `last_changed`).
command_seq: u64 = 0,
/// A tag name being edited and its partner's (`tags.zig`): the partner
/// follows.
tag_link: ?tags.Link = null,
/// The partner is being changed (not an edit to link anew).
tag_mirroring: bool = false,
/// The colour scheme and the one before the theme picker.
theme: groups.Themes = .{},
/// Notifications on screen, and every message so far (`SPC f n`).
toasts: std.ArrayList(Toast) = .empty,
history: std.ArrayList(HistoryEntry) = .empty,
/// The time of the current frame (toasts expire against it).
now: Io.Timestamp = .zero,
/// Files visited before, across sessions (`SPC f r`, file picker order).
visits: Visits = .{},
/// `git blame` results per buffer (inline blame, `SPC t b`).
blames: std.ArrayList(struct { buffer: *Buffer, blame: *Blame }) = .empty,
/// Wheel movement not yet a whole line (with smooth scrolling off).
wheel_rest: f32 = 0,
/// Where state files go instead of `$XDG_STATE_HOME/zile` (tests).
state_dir: ?[]const u8 = null,
surround_from: u21 = 0,
op: ?PendingOp = null,
/// Visual mode: line or block, and where it began.
visual: groups.Visual = .{},
/// `Alt-u` grew the selection from these (`Alt-i` goes back), while the
/// selection is still `grown` in this buffer at this text version.
grow_stack: std.ArrayList(GrowStep) = .empty,
grown: ?struct { buffer: *Buffer, version: u64, range: textobjects.Range } = null,
/// Vim editing of the picker's query.
query_edit: groups.QueryEdit = .{},

/// Dot repeat: the keys of the change in progress and of the last one.
dot: groups.DotRepeat = .{},

/// Macros: recording and the last one played.
macro: groups.Macros = .{},
/// Keys to process before new input (macro playback, `.`).
queue: std.ArrayList(KeyEvent) = .empty,

/// The `/` or `?` prompt while it is open.
search_prompt: ?SearchPrompt = null,
/// Find and replace across the project (`SPC c`; `<C-r>` in the grep
/// picker), while its form is open.
replace: ?*Replace = null,
/// Regex and whole-word, as last set in the form (for this run of zile).
replace_options: Replace.Options = .{},
/// The folder it searches (not owned), for going back to the grep picker.
replace_root: []const u8 = ".",
/// Text the terminal pasted (bracketed paste), for `paste_clipboard` to put
/// in place of the clipboard, which a terminal does not let us read.
paste_text: ?[]const u8 = null,
last_search: std.ArrayList(u8) = .empty,
last_search_forward: bool = true,
last_search_whole_word: bool = false,
/// Highlight matches of the last search (cleared with <Esc>).
search_highlight: bool = false,

/// Running language servers, by index into `Lsp.servers`, started on demand.
lsps: std.ArrayList(*Lsp) = .empty,
/// SQL: the schema for completion, the last statement run, its grid.
db: groups.Database = .{},
/// The "Stored data" row `x` was pressed on once (a second `x` clears it).
stored_confirm: ?u32 = null,
/// A JS/TS save in progress (`saveChainNext`).
save_chain: ?struct { buffer: *Buffer, step: enum { start, fix_all, organize, done }, started: Io.Timestamp } = null,
/// Compile checks of standalone Zig files running, and their results by
/// buffer (merged into `diagnostics`).
zig_checks: std.ArrayList(struct { buffer: *Buffer, job: *ZigCheck }) = .empty,
check_results: std.ArrayList(struct { buffer: *Buffer, diags: []Lsp.Diagnostic, libc: bool }) = .empty,
/// Diagnostics of several servers for one file, merged (`diagnostics`).
merged_diagnostics: std.ArrayList(Lsp.Diagnostic) = .empty,
/// Linters looked for per project ("index:root" -> absent there).
linter_checked: std.StringHashMapUnmanaged(bool) = .empty,
/// How each language server has fared (failed, restarted, missing).
lsp_health: groups.LspHealth = .{},
/// Formatters found missing on a save (said once per session).
format_missing_told: std.StringHashMapUnmanaged(void) = .empty,
/// The outline shown by the symbols picker (`SPC f s`).
symbols: std.ArrayList(syntax_objects.Symbol) = .empty,
/// The buffer a Yes/No confirmation (`SPC b x`) is about.
confirm_target: ?*Buffer = null,
/// Results of the last definition/references request, for the picker.
locations: std.ArrayList(Lsp.Location) = .empty,
/// Hover text shown near the cursor until the next key.
hover: ?[]u8 = null,
/// Where the mouse rests (diagnostics under it pop up).
mouse_hover: ?MouseHover = null,
/// Where the text cursor rests (diagnostics under it pop up).
cursor_rest: ?CursorRest = null,
/// The process's environment (a server started with a variable added gets
/// a copy); null in tests.
environ: ?*const std.process.Environ.Map = null,
/// The window border being dragged with the mouse.
border_drag: ?*Windows.Split = null,
/// The scroll bar being dragged with the mouse.
scroll_drag: ?@import("editor/scrollbar.zig").Drag = null,
completion: ?Completion = null,
/// The call the cursor is in (signature help), shown under its line while typing.
signature: ?SignatureHelp = null,
/// Placeholders of an accepted snippet (function arguments) to fill in.
snippet: ?SnippetSession = null,
/// AI ghost completion and completions asked for by hand.
ai: groups.Ai = .{},
/// Claude Code: the connection, its panel's terminal, pending diffs.
claude: ?*Claude = null,
/// The editor window to come back to from a terminal window.
last_editor_window: ?*Windows.Window = null,
/// When Esc last went to a terminal (a second one soon after leaves it).
last_term_esc: Io.Timestamp = .zero,
/// Shells in windows (`SPC r w`); closing a window ends its shell.
shells: std.ArrayList(*Terminal) = .empty,
/// When open buffers were last checked for changes on disk.
last_disk_check: Io.Timestamp = .zero,
/// Claude Code drawn by zile (`SPC a a`): the CLI without its interface
/// (it keeps the conversation), and the panel that shows it.
chat: ?*Chat = null,
chat_panel: claude_chat.Panel = .{},
/// A selection Claude is rewriting in place (`SPC a w`).
inline_edit: claude_inline.State = .{},
/// Lines going through a shell command (`!`).
filter: filtering.State = .{},
/// An edit Claude asks to make, showing in the code window.
chat_proposal: ?claude_chat.Proposal = null,
/// The scratch pads (`SPC t s`): their panel, and the pads there are.
pad_panel: claude_chat.Panel = .{},
pad_list: pads.List = .{},
/// A file beside an older version of itself, while that is up.
comparing: ?compare.Pair = null,
/// What the git pickers list (the diff their rows are of).
git_lists: git_view.State = .{},
/// The changes marked to be committed without the rest.
to_commit: commit_marks.State = .{},
/// A bottom panel's text side gone into with Tab.
side: groups.SideWindow = .{},
/// The question the notification is up for (a hash of its id; 0: none).
chat_asked: u64 = 0,
/// What `SPC a i` was opened on: a file and its selected lines (0-based).
claude_ask: ?struct { path: []u8, lines: ?[2]usize } = null,
/// A selection kept while a box is open on it (`SPC a i`, `SPC a s`): still
/// drawn in its window, and selected again when the box closes.
held_visual: ?struct { window: *Windows.Window, line: bool } = null,
/// Word start a completion was last requested for, and whether its answer
/// is still on the way (so a key doesn't ask again for the same thing).
completion_asked: ?usize = null,
completion_pending: bool = false,

/// Repository root (found the first time a file opens), and whether we looked.
/// Every project seen (owned; buffers point into it).
projects: std.ArrayList(*Project) = .empty,
/// The project last worked in: the current one when the buffer has none.
last_project: ?*const Project = null,
/// Projects opened before, most recent first (`SPC p p`), loaded lazily.
known_projects: ?std.ArrayList([]u8) = null,
/// The folder the open picker lists (files, grep): its project root.
picker_root: []const u8 = ".",
/// Set to make the next picker list another project (`SPC p p`).
next_picker_root: ?[]const u8 = null,
/// A picker choice waiting for the "Open in..." menu (<Tab>) to say where.
pending_choice: ?Picker.Choice = null,
/// The picker the <Tab> action menu was opened from, and its query: an
/// action that keeps it open (close a buffer) brings it back.
action_origin: ?Picker.Kind = null,
action_query: std.ArrayList(u8) = .empty,
/// The picker was opened from visual mode (and how): menus give the
/// selection back to the row they run.
picker_visual: ?struct { line: bool, window: *Windows.Window, buffer: *Buffer, cursor: usize, anchor: usize } = null,
/// A folder chosen to work in (`c` in Files): the project root from then
/// on (owned).
work_dir: ?[]u8 = null,
/// A maximised window's saved sizes (`toggleZoom`).
zoom: ?Zoom = null,
/// Where the file picked next opens (a project opened into a split).
deferred_target: ?OpenTarget = null,
/// Set while the cursor is on a ghost line.
ghost: ?GhostCursor = null,
/// The git command running in the background, if any.
git_job: ?*GitJob = null,

/// Insert mode: pending Ctrl-v/Ctrl-k, what was typed.
insert: groups.Insert = .{},

/// Keys of the command being typed, for the status line (vim's showcmd).
showcmd: [16]KeyEvent = undefined,
showcmd_len: usize = 0,
/// The last keys pressed, in any mode, oldest first (the status line shows
/// them). Replayed keys (macros, `.`) aren't pressed, so not in it.
recent_keys: [5]KeyEvent = undefined,
recent_len: usize = 0,
/// Set by a jump (or a search) at the place it leaves: the next scroll
/// puts the cursor's line in the middle of the view if it moved.
center_from: ?struct { buffer: *Buffer, line: usize } = null,

message: Message = .{},
should_quit: bool = false,

pub fn noWake() void {}

/// The running front end's wake-up (glfw's, the terminal's pipe).
var front_end_wake: std.atomic.Value(?*const fn () void) = .init(null);

/// The front end is up: `wake_fn` reaches it, also for what started before
/// it did and kept `wake_fn` (the start screen's picker, the language
/// server of a file named on the command line). Null when it stops.
pub fn setFrontEndWake(f: ?*const fn () void) void {
    front_end_wake.store(f, .release);
}

fn wakeFrontEnd() void {
    if (front_end_wake.load(.acquire)) |f| f();
}

/// Starts with one empty scratch buffer; `openFile` replaces it while untouched.
pub fn init(gpa: Allocator, io: Io) !Editor {
    var keymap: km.Keymap = .init(gpa);
    errdefer keymap.deinit();
    try keymap.loadDefaults();

    const cwd = try Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
    errdefer gpa.free(cwd);

    const scratch = try gpa.create(Buffer);
    errdefer gpa.destroy(scratch);
    scratch.* = try Buffer.initEmpty(gpa);
    errdefer scratch.deinit(gpa);

    var buffers: std.ArrayList(*Buffer) = .empty;
    try buffers.append(gpa, scratch);
    var windows = try Windows.init(gpa, scratch);
    errdefer windows.deinit();
    var window_list: std.ArrayList(*Windows.Window) = .empty;
    try window_list.append(gpa, windows.root.kind.window);
    var ed: Editor = .{
        .windows = windows,
        .window = windows.root.kind.window,
        .window_list = window_list,
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .buffers = buffers,
        .buffer = scratch,
        .keymap = keymap,
        .registers = .init(gpa),
    };
    // Until a file says otherwise, the project is where we started.
    if (Project.detect(io, cwd)) |f| ed.last_project = project_ops.internProject(&ed, f.root, f.git);
    return ed;
}

pub fn deinit(ed: *Editor) void {
    if (ed.picker) |p| p.destroy();
    if (ed.pending_choice) |c| c.deinit(ed.gpa);
    if (ed.cmd.window) |w| {
        // Its buffer isn't in `buffers`.
        if (w != ed.window) w.buffer.deinit(ed.gpa) else ed.buffer.deinit(ed.gpa);
        ed.gpa.destroy(if (w != ed.window) w.buffer else ed.buffer);
        ed.gpa.destroy(w);
    }
    if (ed.shell) |t| t.destroy();
    debugging.deinit(ed);
    if (ed.cmd.from) |f| ed.gpa.free(f);
    if (ed.run) |t| t.destroy();
    ed.runner.deinit(ed.gpa);
    ed.quickfix.deinit(ed.gpa);
    // First: it lays out the window it goes back to (diagnostics and all).
    side_float.close(ed);
    for (ed.lsps.items) |l| l.deinit();
    ed.lsps.deinit(ed.gpa);
    ed.merged_diagnostics.deinit(ed.gpa);
    for (ed.zig_checks.items) |zc| zc.job.destroy();
    ed.db.deinit(ed.gpa);
    ed.zig_checks.deinit(ed.gpa);
    for (ed.check_results.items) |r| freeDiagnosticList(ed.gpa, r.diags);
    ed.check_results.deinit(ed.gpa);
    var lc = ed.linter_checked.keyIterator();
    while (lc.next()) |key| ed.gpa.free(key.*);
    ed.linter_checked.deinit(ed.gpa);
    lsp_ops.clearLocations(ed);
    ed.locations.deinit(ed.gpa);
    lsp_ops.clearSymbols(ed);
    ed.symbols.deinit(ed.gpa);
    if (ed.hover) |h| ed.gpa.free(h);
    after_typing.closeCompletion(ed);
    signature_help.closeSignature(ed);
    snippet_ops.endSnippet(ed);
    ai_ghost.clearAiSuggestion(ed);
    ed.ai.request.deinit(ed.gpa);
    if (ed.ai.worker) |g| g.destroy();
    if (ed.claude) |c| c.destroy();
    for (ed.shells.items) |t| t.destroy();
    ed.shells.deinit(ed.gpa);
    if (ed.claude_ask) |a| ed.gpa.free(a.path);
    ed.inline_edit.deinit(ed.gpa);
    ed.filter.deinit();
    if (ed.chat_proposal) |p| {
        ed.gpa.free(p.ask);
        ed.gpa.free(p.path);
        ed.gpa.free(p.base);
        ed.gpa.free(p.shown);
    }
    ed.pad_list.deinit(ed.gpa);
    ed.git_lists.deinit(ed.gpa);
    ed.to_commit.deinit(ed.gpa);
    if (ed.chat) |c| c.destroy();
    for (ed.buffers.items) |b| {
        b.deinit(ed.gpa);
        ed.gpa.destroy(b);
    }
    ed.buffers.deinit(ed.gpa);
    ed.windows.deinit();
    ed.window_list.deinit(ed.gpa);
    ed.resume_query.deinit(ed.gpa);
    ed.browse.deinit(ed.gpa);
    ed.registers.deinit();
    if (ed.git_job) |j| j.destroy();
    for (ed.projects.items) |p| {
        ed.gpa.free(p.root);
        ed.gpa.destroy(p);
    }
    ed.projects.deinit(ed.gpa);
    if (ed.known_projects) |*k| {
        for (k.items) |r| ed.gpa.free(r);
        k.deinit(ed.gpa);
    }
    if (ed.search_prompt) |*sp| sp.input.deinit(ed.gpa);
    if (ed.cmd.prompt) |*sp| sp.input.deinit(ed.gpa);
    if (ed.replace) |r| r.destroy();
    ed.grow_stack.deinit(ed.gpa);
    ed.format_missing_told.deinit(ed.gpa);
    if (ed.work_dir) |w| ed.gpa.free(w);
    ed.action_query.deinit(ed.gpa);
    ed.query_edit.deinit(ed.gpa);
    blame.dropAllBlames(ed);
    ed.blames.deinit(ed.gpa);
    state_files.saveVisits(ed);
    ed.visits.deinit(ed.gpa);
    ed.toasts.deinit(ed.gpa);
    for (ed.history.items) |h| ed.gpa.free(h.text);
    ed.history.deinit(ed.gpa);
    ed.last_search.deinit(ed.gpa);
    ed.dot.deinit(ed.gpa);
    ed.cursors.deinit(ed.gpa);
    ed.multi.deinit(ed.gpa);
    ed.insert.deinit(ed.gpa);
    ed.step.deinit(ed.gpa);
    for (ed.jumps.items) |j| if (j.path) |p| ed.gpa.free(p);
    ed.jumps.deinit(ed.gpa);
    for (ed.marks.items) |m| if (m.path) |p| ed.gpa.free(p);
    ed.marks.deinit(ed.gpa);
    lsp_actions.clearCodeActions(ed);
    ed.code_actions.deinit(ed.gpa);
    lsp_actions.clearWorkspaceSymbols(ed);
    ed.workspace_symbols.deinit(ed.gpa);
    lsp_actions.clearWorkspaceFiles(ed);
    ed.workspace_files.deinit(ed.gpa);
    ed.macro.deinit(ed.gpa);
    ed.queue.deinit(ed.gpa);
    ed.gpa.free(ed.cwd);
    ed.keymap.deinit();
    ed.* = undefined;
}

/// Reparses the current buffer and highlights the lines its view shows,
/// and refreshes its git diff (each window calls this before drawing).
pub fn highlightView(ed: *Editor) void {
    git_ops.updateGit(ed);
    if (ed.buffer.syntax) |*s| {
        const t = ed.text();
        s.updateSoon(ed.gpa, t, ed.wake_fn);
        // While a scroll glides, the lines in view are the ones around where
        // the text is drawn, some rows from `top`.
        const off = ed.view.drawOffset();
        const shift: isize = if (off > 0) -@as(isize, @intFromFloat(@ceil(off))) else @intFromFloat(@floor(-off));
        const first = folding.stepVisible(ed, @min(ed.view.top, t.lineCount() - 1), shift);
        // With closed folds the screen reaches past `top + rows` raw lines.
        const last_visible = folding.stepVisible(ed, first, @intCast(ed.view.rows + 2));
        const last = if (folding.foldAt(ed, last_visible)) |f| f.last else last_visible;
        s.highlight(ed.gpa, t, t.lineStart(first), t.lineEnd(last)) catch {};
    }
}

/// State set aside while drawing an unfocused window (`peekWindow`).
pub const Peek = struct {
    buffer: *Buffer,
    view: View,
    ghost: ?GhostCursor,
    mode: Mode,
    cursors: usize,
};

/// Shows `w`'s buffer and view as current, for drawing it. Undo with `unpeekWindow`.
pub fn peekWindow(ed: *Editor, w: *Windows.Window) Peek {
    const saved: Peek = .{ .buffer = ed.buffer, .view = ed.view, .ghost = ed.ghost, .mode = ed.mode, .cursors = ed.cursors.items.len };
    ed.buffer = w.buffer;
    ed.view = w.view;
    ed.view.cursor = @min(ed.view.cursor, ed.text().len());
    ed.ghost = null;
    ed.mode = .normal;
    ed.cursors.items.len = 0;
    return saved;
}

pub fn unpeekWindow(ed: *Editor, p: Peek) void {
    ed.buffer = p.buffer;
    ed.view = p.view;
    ed.ghost = p.ghost;
    ed.mode = p.mode;
    ed.cursors.items.len = p.cursors;
}

/// Per-frame housekeeping: reparses and highlights the visible lines, and
/// picks up picker results from the worker.
pub fn tick(ed: *Editor) void {
    ed.now = Io.Timestamp.now(ed.io, .awake);
    // A boxed prompt opened other than by a key (the mouse): a vim window.
    prompts.promptToEditor(ed);
    // (A terminal's paste comes other than by a key.)
    run_popup.keepPromptOneLine(ed);
    state_files.keepUndoHistories(ed);
    state_files.tickZigChecks(ed);
    state_files.tickSaves(ed);
    file_ops.tickSaveChain(ed);
    if (ed.replace) |r| r.poll();
    claude_chat.tick(ed);
    claude_inline.tick(ed);
    pads.tick(ed);
    compare.tick(ed);
    sql_ops.tickSqlSchema(ed);
    sql_ops.tickSqlResults(ed);
    row_model.tickCodeLens(ed);
    if (ed.yank_flash) |f| if (f.strength(ed.now) <= 0) {
        ed.yank_flash = null;
    };
    notifications.pruneToasts(ed);
    indent_guide.tickIndentGuide(ed);
    resting.tickCursorRest(ed);
    blame.ensureBlame(ed);
    lsp_ops.tickLsp(ed);
    inlay.tickInlayHints(ed);
    git_ops.pollGitJob(ed);
    filtering.poll(ed);
    quickfix_list.pollTerminals(ed);
    debugging.tickSearch(ed);
    debugging.tick(ed);
    ai_ghost.pollAi(ed);
    ai_fill.poll(ed);
    claude_panel.tickClaude(ed);
    window_ops.pollShellWindows(ed);
    ed.highlightView();
    if (ed.picker) |p| {
        p.poll();
        picker_ops.followSelection(ed, p);
        p.updatePreview();
    }
}

/// Whether `cmd` needs a program that isn't installed; if so, says so.
pub fn toolMissing(ed: *Editor, cmd: *const commands.Command) bool {
    if (cmd.needs.len == 0 or sources.onPath(ed.io, cmd.needs)) return false;
    ed.setMessage(.err, "{s} isn't installed", .{cmd.needs});
    return true;
}

/// Runs a command as if its key was pressed with no count (command picker).
pub fn runCommand(ed: *Editor, cmd: *const commands.Command) !void {
    if (ed.toolMissing(cmd)) return;
    if (cmd.takes_char) {
        stepping.note(ed, cmd);
        ed.awaiting_char = .{ .cmd = cmd, .count = 1, .has_count = false, .register = null };
        return;
    }
    stepping.note(ed, cmd);
    try cmd.run(.{ .ed = ed, .count = 1, .has_count = false });
}

pub fn text(ed: *Editor) *Text {
    return &ed.buffer.text;
}

// ---------------------------------------------------------------------------
// Input (`editor/key_dispatch.zig`)

pub const handleKey = key_dispatch.handleKey;
pub const feed = key_dispatch.feed;
pub const queueNotation = key_dispatch.queueNotation;
pub const processKey = key_dispatch.processKey;
pub const isIdle = key_dispatch.isIdle;
pub const afterKey = key_dispatch.afterKey;
pub const resetCommand = key_dispatch.resetCommand;
pub const handleKeyInner = key_dispatch.handleKeyInner;

// ---------------------------------------------------------------------------
// Operators, visual mode, dot repeat, macros

pub fn beginOperator(ed: *Editor, op: operators.Operator, c: commands.Context) void {
    ed.op = .{ .op = op, .count = c.count, .has_count = c.has_count, .register = c.register };
    ed.mode = .operator;
}

/// Applies the pending operator to `r` (called by motions and text objects in
/// operator-pending mode).
pub fn applyPending(ed: *Editor, r: operators.Range) !void {
    const op = ed.op orelse return;
    ed.op = null;
    ed.mode = .normal;
    try operators.apply(ed, op.op, r, op.register);
    // A yank leaves the cursor at the end of what it took: its last
    // character, or the last of its lines.
    if (op.op == .yank and !ed.multi.replaying) {
        const t = ed.text();
        if (r.linewise) {
            const last = t.lineOf(@min(r.end, t.len()));
            if (last != ed.cursorLine()) ed.gotoLine(last);
        } else if (r.end > r.start) ed.setCursor(motions.prevChar(t, @min(r.end, t.len())));
    }
}

/// Waits for the character naming the next step of a surround (`ys`, `ds`,
/// `cs`, visual `S`): runs command `name` with it.
pub fn awaitChar(ed: *Editor, comptime name: []const u8, count: usize) void {
    const cmd = comptime commands.find(name) orelse @compileError("no command " ++ name);
    ed.awaiting_char = .{ .cmd = cmd, .count = count, .has_count = false, .register = null };
}

/// `ga{motion}`: the range is known; the character to align on comes next.
pub fn awaitAlignChar(ed: *Editor, r: operators.Range) void {
    ed.align_range = r;
    ed.awaitChar("align_char", 1);
}

/// `ys{motion}`: the range is known; the pair character comes next.
pub fn awaitSurroundChar(ed: *Editor, r: operators.Range) void {
    ed.surround_range = r;
    ed.awaitChar("surround_add", 1);
}

pub fn pendingOperator(ed: *const Editor) ?operators.Operator {
    return if (ed.op) |o| o.op else null;
}

pub fn enterVisual(ed: *Editor, line: bool) void {
    ed.mode = .visual;
    ed.visual.line = line;
    ed.visual.block = false;
    ed.visual.block_anchor_col = null;
    ed.view.anchor = ed.view.cursor;
    ed.visual.origin = ed.view.cursor;
}

// ---------------------------------------------------------------------------
// Cursor

pub fn cursorLine(ed: *Editor) usize {
    return ed.text().lineOf(ed.view.cursor);
}

pub fn cursorCol(ed: *Editor) usize {
    const t = ed.text();
    const line = t.lineOf(ed.view.cursor);
    return motions.displayCol(t.lineSlice(line), ed.view.cursor - t.lineStart(line), ed.options.tab_width);
}

/// Moves the cursor, clamping it for the current mode. Resets the sticky column.
pub fn setCursor(ed: *Editor, pos: usize) void {
    ed.placeCursor(pos);
    ed.view.want_col = null;
}

pub fn placeCursor(ed: *Editor, pos: usize) void {
    const t = ed.text();
    var p = @min(pos, t.len());
    p = motions.charStart(t, p);
    if (ed.mode != .insert) p = motions.clampNormal(t, p);
    ed.view.cursor = p;
}

/// Moves to `line`, keeping the sticky display column.
pub fn gotoLine(ed: *Editor, line: usize) void {
    const t = ed.text();
    const target = @min(line, t.lineCount() - 1);
    const col = ed.view.want_col orelse ed.cursorCol();
    const off = motions.byteAtCol(t.lineSlice(target), col, ed.options.tab_width);
    ed.placeCursor(t.lineStart(target) + off);
    ed.view.want_col = col;
}

pub fn moveLines(ed: *Editor, delta: isize) void {
    row_model.setCursorRow(ed, row_model.stepRows(ed, row_model.cursorRow(ed), delta));
}

// ---------------------------------------------------------------------------
// Scrolling

pub fn setViewSize(ed: *Editor, rows: usize, cols: usize) void {
    ed.view.rows = @max(rows, 1);
    ed.view.cols = @max(cols, 1);
    // A file just opened: where it was left (or where a jump goes) in the
    // middle of the window, not at its edge.
    if (ed.buffer.center_on_show) {
        ed.buffer.center_on_show = false;
        picker_ops.centerCursor(ed);
    }
    ed.scrollToCursor();
}

pub fn effectiveScrolloff(ed: *const Editor) usize {
    return @min(ed.options.scrolloff, (ed.view.rows -| 1) / 2);
}

/// Adjusts the viewport so the cursor is visible with `scrolloff` margin.
pub fn scrollToCursor(ed: *Editor) void {
    const v = &ed.view;
    const cur = row_model.cursorRow(ed);
    const so = ed.effectiveScrolloff();
    // Keep `top` on a row that exists (folds and hunks change).
    var top = row_model.topRow(ed);
    top.line = folding.visibleLine(ed, @min(top.line, ed.text().lineCount() -| 1));
    if (top.ghost) |k| {
        const h = row_model.ghostHunk(ed, top.line);
        if (h == null or k >= h.?.old_count) top.ghost = null;
    }
    if (top.ghost != null or !row_model.layered(ed)) {
        top.sub = 0;
    } else top.sub = @intCast(@min(top.sub, row_model.subRows(ed, top.line) - 1));
    row_model.setTop(ed, top);
    // After a jump or a search, the line it lands on goes in the middle (not
    // when it didn't move: a search that found nothing).
    const center = if (ed.center_from) |from| from.buffer != ed.buffer or from.line != ed.cursorLine() else false;
    ed.center_from = null;
    if (center) {
        row_model.setTop(ed, row_model.stepRows(ed, cur, -@as(isize, @intCast(v.rows / 2))));
    } else if (cur.before(top) or row_model.rowsFrom(ed, top, cur, so) < so) {
        row_model.setTop(ed, row_model.stepRows(ed, cur, -@as(isize, @intCast(so))));
    } else {
        // Keep `so` rows below the cursor, but only rows that exist: near
        // the end of the text (or when it all fits) there is nothing to
        // scroll for, as in vim.
        const last: Row = .{ .line = folding.visibleLine(ed, ed.text().lineCount() -| 1) };
        const below = @min(so, row_model.rowsFrom(ed, cur, last, so));
        if (row_model.rowsFrom(ed, top, cur, v.rows) + below >= v.rows) {
            row_model.setTop(ed, row_model.stepRows(ed, cur, -@as(isize, @intCast(v.rows -| (below + 1)))));
        }
    }

    // Wrapped lines fit the width: no sideways scrolling.
    if (inlay.wraps(ed) and ed.ghost == null) {
        v.left = 0;
        return;
    }
    const col = if (ed.ghost) |g| g.col else ed.cursorCol();
    if (col < v.left) v.left = col;
    if (col >= v.left + v.cols) v.left = col + 1 - v.cols;
}

/// Scrolls the view by `delta` lines, dragging the cursor along when it
/// would leave the screen (vim's <C-e>/<C-y> and mouse wheel behavior).
pub fn scrollLines(ed: *Editor, delta: isize) void {
    const v = &ed.view;
    row_model.setTop(ed, row_model.stepRows(ed, row_model.topRow(ed), delta));

    const so = ed.effectiveScrolloff();
    while (true) {
        const top = row_model.topRow(ed);
        const cur = row_model.cursorRow(ed);
        const at_start = row_model.prevRow(ed, top).eql(top);
        // Rows the cursor can be on: sent to a row of its own line's error,
        // it would stay where it is and the view would come back to it.
        const lo = row_model.nearestTextRow(ed, if (at_start) top else row_model.stepRows(ed, top, @intCast(so)), .down);
        const hi = row_model.nearestTextRow(ed, row_model.stepRows(ed, top, @intCast(v.rows -| (so + 1))), .up);
        if (!cur.before(lo)) {
            if (hi.before(cur) and !hi.before(lo)) row_model.setCursorRow(ed, hi);
            return;
        }
        row_model.setCursorRow(ed, lo);
        if (!cur.before(row_model.cursorRow(ed))) return;
        // The line it left no longer shows its error: a top among those rows
        // is the line after them, and `lo` is looked for again.
        if (top.ghost == null and top.sub > 0 and top.sub >= row_model.subRows(ed, top.line)) {
            row_model.setTop(ed, row_model.nextRow(ed, row_model.lastRowOf(ed, top.line)));
        }
    }
}

// ---------------------------------------------------------------------------
// Editing primitives

/// Keeps `last_changed` up to date for an edit replacing `[start, end)`
/// with `inserted` bytes: within one command the ranges merge.
fn noteChange(ed: *Editor, start: usize, end: usize, inserted: usize) void {
    if (ed.multi.replaying) return;
    const removed = end - start;
    if (ed.last_changed) |*lc| if (lc.buffer == ed.buffer and lc.group == ed.command_seq and !lc.linewise) {
        // Shift the old range like the text around it, then take in the edit.
        const shift = struct {
            fn at(p: usize, s: usize, e: usize, ins: usize) usize {
                if (p <= s) return p;
                if (p >= e) return p - (e - s) + ins;
                return s + ins;
            }
        }.at;
        lc.start = @min(shift(lc.start, start, end, inserted), start);
        lc.end = @max(shift(lc.end, start, end, inserted), start + inserted);
        return;
    };
    _ = removed;
    ed.last_changed = .{ .buffer = ed.buffer, .start = start, .end = start + inserted, .linewise = false, .group = ed.command_seq };
}

/// A yank is the last change too, for `gV`.
pub fn noteYank(ed: *Editor, start: usize, end: usize, linewise: bool) void {
    ed.last_changed = .{ .buffer = ed.buffer, .start = start, .end = end, .linewise = linewise, .group = ed.command_seq -% 1 };
}

/// `gV`: visual mode over the text last changed or yanked.
pub fn selectLastChange(ed: *Editor) void {
    const lc = ed.last_changed orelse return ed.setMessage(.info, "nothing changed yet", .{});
    if (lc.buffer != ed.buffer) return ed.setMessage(.info, "the last change was in another file", .{});
    const t = ed.text();
    const start = @min(lc.start, t.len());
    const end = @min(lc.end, t.len());
    ed.enterVisual(lc.linewise);
    ed.view.anchor = start;
    ed.view.cursor = if (end > start) motions.prevChar(t, end) else start;
    ed.view.want_col = null;
}

/// Inserts at `pos`, recording it for undo. Leaves the cursor alone.
pub fn insertAt(ed: *Editor, pos: usize, bytes: []const u8) !void {
    if (bytes.len == 0 or ed.buffer.read_only) return;
    tags.beforeEdit(ed, pos, pos, bytes.len);
    ed.noteChange(pos, pos, bytes.len);
    try ed.buffer.history.recordInsert(ed.gpa, pos, bytes, ed.view.cursor);
    try ed.buffer.insert(ed.gpa, pos, bytes);
    ed.buffer.modified = true;
    multicursor.shiftCursors(ed, pos, pos, bytes.len);
}

/// Inserts at the cursor and moves the cursor past the text.
pub fn insertText(ed: *Editor, bytes: []const u8) !void {
    const pos = ed.view.cursor;
    try ed.insertAt(pos, bytes);
    insert_keys.typed(ed, bytes);
    ed.view.cursor = pos + bytes.len;
    ed.view.want_col = null;
}

pub fn insertCodepoint(ed: *Editor, cp: u21) !void {
    var buf: [4]u8 = undefined;
    const n = try std.unicode.utf8Encode(cp, &buf);
    try ed.insertText(buf[0..n]);
}

/// Deletes `[start, end)`, recording it for undo, and puts the cursor at `start`.
pub fn deleteRange(ed: *Editor, start: usize, end: usize) !void {
    try ed.deleteRangeKeepCursor(start, end);
    ed.setCursor(start);
}

/// Deletes `[start, end)`, recording it for undo. The cursor keeps its
/// position relative to the text around it.
pub fn deleteRangeKeepCursor(ed: *Editor, start: usize, end: usize) !void {
    if (start >= end or ed.buffer.read_only) return;
    tags.beforeEdit(ed, start, end, 0);
    ed.noteChange(start, end, 0);
    const t = ed.text();
    try ed.buffer.history.recordDelete(ed.gpa, start, t.slice(start, end), ed.view.cursor);
    ed.buffer.delete(start, end);
    ed.buffer.modified = true;
    multicursor.shiftCursors(ed, start, end, 0);
    const c = ed.view.cursor;
    if (c >= end) ed.view.cursor = c - (end - start) else if (c > start) ed.view.cursor = start;
}

pub fn setMode(ed: *Editor, mode: Mode) void {
    insert_keys.modeChange(ed, mode);
    ed.mode = mode;
    ed.placeCursor(ed.view.cursor);
}

// ---------------------------------------------------------------------------
// Buffers

/// Opens `path` (relative to the cwd or absolute), or switches to it if it is
/// already open. A missing file opens empty and is created on save.
pub fn openFile(ed: *Editor, path: []const u8) !void {
    const norm = try ed.normalizePath(path);
    defer ed.gpa.free(norm);
    for (ed.buffers.items) |b| {
        if (b.path) |bp| if (std.mem.eql(u8, bp, norm)) return ed.switchTo(b);
    }

    var loaded = try Buffer.load(ed.gpa, ed.io, norm);
    loaded.center_on_show = true;
    loaded.line_listener = .{ .ctx = ed, .changed = debugging.breakpointLinesChanged };
    loaded.project = project_ops.projectOf(ed, norm);
    project_ops.enterProject(ed, loaded.project);
    // Replace an untouched scratch buffer instead of keeping it around, like vim.
    const cur = ed.buffer;
    if (cur.path == null and !cur.modified and cur.text.len() == 0) {
        lsp_ops.lspCloseBuffer(ed, cur);
        state_files.restoreFileState(ed, &loaded);
        cur.replaceWith(ed.gpa, loaded);
        ed.use_counter += 1;
        cur.last_used = ed.use_counter;
        git_ops.loadGitBase(ed, cur);
        state_files.restorePlaces(ed, cur);
        ed.activate(cur);
        state_files.recordVisit(ed, cur);
        return;
    }
    errdefer loaded.deinit(ed.gpa);
    state_files.restoreFileState(ed, &loaded);
    const b = try ed.gpa.create(Buffer);
    errdefer ed.gpa.destroy(b);
    b.* = loaded;
    try ed.buffers.append(ed.gpa, b);
    git_ops.loadGitBase(ed, b);
    state_files.restorePlaces(ed, b);
    ed.switchTo(b);
}

/// `relativePath` for paths the user typed (relative or absolute).
pub fn relativePath(ed: *Editor, path: []const u8) Allocator.Error![]u8 {
    return ed.normalizePath(path);
}

/// An owned absolute path for a buffer path.
pub fn absolutePath(ed: *Editor, path: []const u8) Allocator.Error![]u8 {
    // Resolved: no "..", "." or trailing "/" (so "../x" isn't taken to be
    // inside the cwd's project).
    return std.fs.path.resolve(ed.gpa, &.{ ed.cwd, path });
}

/// Opens `path` and puts the cursor at (`line`, `col`), both 0-based.
pub fn jumpTo(ed: *Editor, path: []const u8, line: usize, col: usize) !void {
    jumplist.pushJump(ed);
    try ed.moveTo(path, line, col);
    // (It can come between keys, an answer of the language server's.)
    ed.scrollToCursor();
}

/// `jumpTo` without recording a jump.
pub fn moveTo(ed: *Editor, path: []const u8, line: usize, col: usize) !void {
    try ed.openFile(path);
    const t = ed.text();
    const l = @min(line, t.lineCount() - 1);
    row_model.revealLine(ed, l);
    const before = ed.view.top;
    ed.setCursor(t.lineStart(l) + @min(col, t.lineLen(l)));
    // A line that wasn't in view: in the middle of it, not at its edge.
    if (!ed.buffer.center_on_show and (l < before or l >= before + ed.view.rows)) picker_ops.centerCursor(ed);
}

/// Paths inside the cwd are stored relative to it, without "./".
/// Paths outside it are absolute; "..", "." and trailing "/" are resolved.
pub fn normalizePath(ed: *Editor, path: []const u8) Allocator.Error![]u8 {
    const abs = try ed.absolutePath(path);
    if (abs.len > ed.cwd.len and std.mem.startsWith(u8, abs, ed.cwd) and abs[ed.cwd.len] == '/') {
        defer ed.gpa.free(abs);
        return ed.gpa.dupe(u8, abs[ed.cwd.len + 1 ..]);
    }
    return abs;
}

/// The file named on the command line: a folder opens the explorer there;
/// a file that can't be opened leaves an empty editor with a message
/// (instead of not starting at all).
pub fn openArg(ed: *Editor, path: []const u8) void {
    const abs = ed.absolutePath(path) catch return;
    defer ed.gpa.free(abs);
    const st = Io.Dir.cwd().statFile(ed.io, abs, .{}) catch null;
    if (st != null and st.?.kind == .directory) {
        if (Project.detect(ed.io, abs)) |f| project_ops.enterProject(ed, project_ops.internProject(ed, f.root, f.git));
        browser.setBrowseDir(ed, abs) catch return;
        ed.openPicker(.browse, "") catch |err| ed.failed("show the folder", err);
        return;
    }
    ed.openFile(abs) catch |err| ed.setMessage(.err, "could not open {s}: {s}", .{ path, @errorName(err) });
}

pub fn switchTo(ed: *Editor, b: *Buffer) void {
    if (b == ed.buffer) return;
    // A panel's text side shows its own buffer only: another is for the
    // window it was gone into from.
    if (side_float.focused(ed)) {
        side_float.close(ed);
        if (b == ed.buffer) return;
    }
    // The box (command editor, Tell Claude...) gets out of the way: its
    // window holds only its own text.
    if (ed.cmd.window) |w| if (w == ed.window) {
        run_popup.closeCommandEditor(ed);
        if (b == ed.buffer) return;
    };
    ed.buffer.saved = .{ .cursor = ed.view.cursor, .top = ed.view.top, .left = ed.view.left };
    state_files.leaveBuffer(ed, ed.buffer);
    ed.use_counter += 1;
    b.last_used = ed.use_counter;
    ed.activate(b);
    state_files.recordVisit(ed, b);
}

/// Shows `b` with its saved view, without saving the current one.
fn activate(ed: *Editor, b: *Buffer) void {
    ed.cursors.clearRetainingCapacity();
    project_ops.enterProject(ed, b.project);
    last_places.rememberSelection(ed);
    if (ed.mode == .visual or ed.mode == .operator) ed.mode = .normal;
    ed.op = null;
    ed.buffer = b;
    ed.view.cursor = b.saved.cursor;
    ed.view.top = b.saved.top;
    ed.view.left = b.saved.left;
    ed.view.want_col = null;
    if (ed.mode == .insert) ed.mode = .normal;
    ed.placeCursor(ed.view.cursor);
    ed.scrollToCursor();
}

/// Closes `b`. Refuses (with a message) if it has unsaved changes. Closing the
/// last buffer leaves an empty scratch buffer.
pub fn killBuffer(ed: *Editor, b: *Buffer) !void {
    if (ed.side.window) |f| if (f.buffer == b or (f == ed.window and ed.buffer == b)) side_float.close(ed);
    if (b.modified) {
        ed.setMessage(.err, "\"{s}\" has unsaved changes: SPC s saves it, SPC q x closes it without saving", .{b.displayName()});
        return;
    }
    ed.dropCloseAgain();
    claude_panel.bufferClosed(ed, b);
    lsp_ops.lspCloseBuffer(ed, b);
    blame.dropBlame(ed, b);
    if (ed.exchange_mark) |m| if (m.buffer == b) {
        ed.exchange_mark = null;
    };
    if (ed.buffers.items.len == 1) {
        const fresh = try Buffer.initEmpty(ed.gpa);
        if (b.path) |bp| state_files.savePlaces(ed, bp, b.project);
        inlay.forgetJumps(ed, b);
        jumplist.forgetMarks(ed, b);
        b.replaceWith(ed.gpa, fresh);
        for (ed.window_list.items) |w| w.view = .{ .rows = w.view.rows, .cols = w.view.cols };
        ed.activate(b);
        return;
    }
    _ = ed.buffers.orderedRemove(formatting.bufferIndex(ed, b));
    if (b.path) |bp| state_files.savePlaces(ed, bp, b.project);
    inlay.forgetJumps(ed, b);
    jumplist.forgetMarks(ed, b);
    var next = ed.buffers.items[0];
    for (ed.buffers.items) |o| {
        if (o.last_used > next.last_used) next = o;
    }
    // Windows showing it show the most recent other buffer instead.
    for (ed.window_list.items) |w| if (w != ed.window and w.buffer == b) {
        w.buffer = next;
        w.view = .{ .cursor = next.saved.cursor, .top = next.saved.top, .left = next.saved.left, .rows = w.view.rows, .cols = w.view.cols };
    };
    if (b == ed.buffer) ed.activate(next);
    b.deinit(ed.gpa);
    ed.gpa.destroy(b);
}

/// Closes `b`, its unsaved changes lost.
pub fn discardBuffer(ed: *Editor, b: *Buffer) !void {
    b.modified = false;
    try ed.killBuffer(b);
}

// ---------------------------------------------------------------------------
// Picker

pub fn openPicker(ed: *Editor, kind: Picker.Kind, query: []const u8) !void {
    // From visual mode (`SPC` on a selection): a menu row acts on it.
    ed.picker_visual = if (ed.mode == .visual) .{ .line = ed.visual.line, .window = ed.window, .buffer = ed.buffer, .cursor = ed.view.cursor, .anchor = ed.view.anchor } else null;
    last_places.rememberSelection(ed);
    picker_query.closePicker(ed);
    // The bottom panels are where a picker goes: it takes their place.
    claude_chat.hide(ed);
    pads.hide(ed);
    ed.picker_root = ed.next_picker_root orelse project_ops.projectRoot(ed);
    ed.next_picker_root = null;
    if (kind == .themes) ed.theme.before = ed.theme.index;
    // The errors list starts on the error of the line the cursor is on.
    const on_line: ?[]u8 = if (kind == .diagnostics and query.len == 0)
        if (ed.buffer.path) |path| try std.fmt.allocPrint(ed.gpa, "{s}:{d}:", .{ path, ed.cursorLine() + 1 }) else null
    else
        null;
    errdefer if (on_line) |w| ed.gpa.free(w);
    ed.picker = try Picker.create(ed, kind, query);
    ed.picker.?.want_detail = on_line;
    // The theme picker starts on the theme in use (moving previews).
    if (kind == .themes) ed.picker.?.want_id = @intCast(ed.theme.index);
    // The buffers start on the one you're in (`x` closes it); Enter with no
    // row gone to is still the buffer before this one.
    if (kind == .buffers and query.len == 0) ed.picker.?.want_id = sources.bufferRowId(ed, ed.buffer);
    ed.mode = if (@import("picker/sources.zig").startsNormal(ed, kind)) .picker_normal else .picker;
}

// ---------------------------------------------------------------------------
// Status messages

pub fn setMessage(ed: *Editor, kind: Message.Kind, comptime fmt: []const u8, args: anytype) void {
    ed.message.kind = kind;
    ed.message.again = null;
    const s = std.fmt.bufPrint(&ed.message.buf, fmt, args) catch blk: {
        const ellipsis = "...";
        @memcpy(ed.message.buf[ed.message.buf.len - ellipsis.len ..], ellipsis);
        break :blk ed.message.buf[0..];
    };
    ed.message.len = s.len;
    ed.remember(kind, s);
}

/// Something the user asked for didn't happen: "could not {what}: {error}".
/// For actions whose caller can't return the error to the key loop.
pub fn failed(ed: *Editor, what: []const u8, err: anyerror) void {
    ed.setMessage(.err, "could not {s}: {s}", .{ what, @errorName(err) });
}

pub fn clearMessage(ed: *Editor) void {
    ed.message.len = 0;
    ed.message.again = null;
}

/// "x again closes it" no longer holds (another row, the list closed): the
/// message goes, and the key asks afresh.
pub fn dropCloseAgain(ed: *Editor) void {
    if (ed.message.again != null) ed.clearMessage();
}

/// Keeps a message for the history (`SPC f n`); repeats aren't kept twice.
pub fn remember(ed: *Editor, kind: Message.Kind, s: []const u8) void {
    if (s.len == 0) return;
    if (ed.history.items.len > 0) {
        const last = ed.history.items[ed.history.items.len - 1];
        if (last.kind == kind and std.mem.eql(u8, last.text, s)) return;
    }
    const owned = ed.gpa.dupe(u8, s) catch return;
    if (ed.history.items.len >= max_history) ed.gpa.free(ed.history.orderedRemove(0).text);
    ed.history.append(ed.gpa, .{ .kind = kind, .text = owned }) catch ed.gpa.free(owned);
}
