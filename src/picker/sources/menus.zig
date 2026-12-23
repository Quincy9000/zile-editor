//! The leader menu and its submenus (Find, Code, Projects, Quit), the
//! toggles and the themes.

const std = @import("std");
const Editor = @import("../../Editor.zig");
const Items = @import("../Items.zig");
const Item = Items.Item;
const commands = @import("../../commands.zig");
const state_files = @import("../../editor/state_files.zig");
const picker_query = @import("../../editor/picker_query.zig");

const sources = @import("../sources.zig");
const MenuEntry = sources.MenuEntry;
const Preview = sources.Preview;
const StartMode = sources.StartMode;
const blue = sources.blue;
const cyan = sources.cyan;
const green = sources.green;
const grey = sources.grey;
const ic = sources.ic;
const orange = sources.orange;
const purple = sources.purple;
const red = sources.red;
const yellow = sources.yellow;

const ClaudeMenu = @import("ai.zig").ClaudeMenu;

/// A menu as a picker: every row is a command; its key (shown beside it)
/// runs it at once, or type to filter and Enter.
pub fn Menu(comptime menu_title: []const u8, comptime entries: []const MenuEntry) type {
    return struct {
        pub const title = menu_title;
        pub const prefix: ?u8 = null;
        pub const start_mode: StartMode = .normal;
        pub const menu_entries = entries;
        pub const row_keys: []const u8 = blk: {
            var k: [entries.len]u8 = undefined;
            for (entries, 0..) |e, i| k[i] = e.key;
            const r = k;
            break :blk &r;
        };

        pub fn fill(_: *Editor, items: *Items) !void {
            inline for (entries, 0..) |e, i| try items.append(.{ .text = e.label, .detail = if (e.key == ' ') "SPC" else &[_]u8{e.key}, .id = i });
        }

        pub fn accept(ed: *Editor, item: Item) !void {
            if (item.id >= entries.len) return;
            const c = commands.find(entries[item.id].command) orelse return;
            // Opened from visual mode: the row acts on the selection.
            picker_query.restorePickerVisual(ed);
            try ed.runCommand(c);
        }

        pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
            if (item.id >= entries.len) return;
            const c = commands.find(entries[item.id].command) orelse return;
            try out.text.print(ed.gpa, "{s}\n\n(command: {s})", .{ c.doc, c.name });
        }
    };
}

/// `SPC`: the leader is a menu. Every row's key is the key it always had, so
/// `SPC b` is still buffers; `/` here is a row (grep), so `i` filters.
pub const Leader = Menu("Leader", &.{
    .{ .key = ' ', .label = "Files", .command = "find_file", .icon = ic(0xF0C5, blue) },
    .{ .key = 'b', .label = "Buffers", .command = "switch_buffer", .icon = ic(0xF03A, blue) },
    .{ .key = '/', .label = "Search the project (grep, C-r replace)", .command = "search_project", .icon = ic(0xF002, cyan) },
    .{ .key = 'c', .label = "Change across the project (find and replace, regex)", .command = "replace_project", .icon = ic(0xF0EC, cyan) },
    .{ .key = '.', .label = "Explore this folder", .command = "browse_files", .icon = ic(0xF07C, yellow) },
    .{ .key = 'f', .label = "Find: every other picker", .command = "all_pickers", .icon = ic(0xF0B0, cyan) },
    .{ .key = 'l', .label = "Code", .command = "code_menu", .icon = ic(0xF121, purple) },
    .{ .key = 'r', .label = "Run (under gdb with breakpoints; C-Enter: always)", .command = "run_runner", .icon = ic(0xF04B, green) },
    .{ .key = 'd', .label = "Debug (stack, stepping, breakpoints)", .command = "debug_menu", .icon = ic(0xF188, red) },
    .{ .key = ';', .label = "Run a shell command", .command = "run_shell", .icon = ic(0xF120, green) },
    .{ .key = 'g', .label = "Git (changes; C-t: files, history, branches)", .command = "git_changes", .icon = ic(0xF1D3, orange) },
    .{ .key = 'w', .label = "Windows", .command = "pick_windows", .icon = ic(0xF2D2, blue) },
    .{ .key = 't', .label = "Toggles", .command = "pick_toggles", .icon = ic(0xF205, green) },
    .{ .key = 'o', .label = "Options: your config.zon (saving it applies it)", .command = "settings", .icon = ic(0xF013, grey) },
    .{ .key = 'p', .label = "Projects (and their sessions)", .command = "switch_project", .icon = ic(0xF0B1, yellow) },
    .{ .key = 'a', .label = "AI (Claude, DeepSeek)", .command = "claude_menu", .icon = ic(0xF06A9, purple) },
    .{ .key = 'n', .label = "Notes: the scratch pads", .command = "toggle_scratch", .icon = ic(0xF249, yellow) },
    .{ .key = 'm', .label = "Bookmarks (m and a key makes one)", .command = "pick_mark", .icon = ic(0xF02E, orange) },
    .{ .key = 'j', .label = "Jumps (the places you jumped from)", .command = "jump_list", .icon = ic(0xF064, cyan) },
    .{ .key = 'x', .label = "Errors and warnings in the project", .command = "list_diagnostics", .icon = ic(0xF071, red) },
    .{ .key = '\'', .label = "Resume the last picker", .command = "resume_picker", .icon = ic(0xF1DA, grey) },
    .{ .key = ',', .label = "Last jump (again: back)", .command = "jump_toggle", .icon = ic(0xF0E2, cyan) },
    .{ .key = 's', .label = "Save", .command = "save_file", .icon = ic(0xF0C7, green) },
    .{ .key = 'q', .label = "Quit (q smart, x buffer, s save all, k kill)", .command = "close_menu", .icon = ic(0xF011, red) },
});

/// `SPC p`.
pub const ProjectsMenu = Menu("Projects", &.{
    .{ .key = 'p', .label = "Switch project", .command = "switch_project" },
    .{ .key = 's', .label = "Save this session", .command = "save_session" },
    .{ .key = 'l', .label = "Restore the session", .command = "load_session" },
});

/// `SPC q`.
pub const CloseMenu = Menu("Quit", &.{
    .{ .key = 'q', .label = "Smart quit (window, else buffer, else zile)", .command = "smart_close", .icon = ic(0xF0EB, yellow) },
    .{ .key = 'x', .label = "Close this buffer (unsaved changes are lost)", .command = "kill_buffer_without_saving", .icon = ic(0xF00D, orange) },
    .{ .key = 's', .label = "Save all and quit", .command = "save_and_quit", .icon = ic(0xF0C7, green) },
    .{ .key = 'k', .label = "Kill all and quit (unsaved changes are lost)", .command = "quit_without_saving", .icon = ic(0xF068C, red) },
});

/// The menus and the keys that reach them, for the keys picker.
pub const menus = [_]struct { []const u8, []const MenuEntry }{
    .{ "SPC ", Leader.menu_entries },
    .{ "SPC f ", Pickers.menu_entries },
    .{ "SPC l ", CodeMenu.menu_entries },
    .{ "SPC a ", ClaudeMenu.menu_entries },
    .{ "SPC q ", CloseMenu.menu_entries },
};

/// `SPC l`: everything about the code under the cursor.
pub const CodeMenu = Menu("Code", &.{
    .{ .key = '.', .label = "Rename symbol", .command = "rename_symbol" },
    .{ .key = 'a', .label = "Code actions (fixes, refactors)", .command = "code_action" },
    .{ .key = 'f', .label = "Format the file", .command = "format_buffer" },
    .{ .key = 'd', .label = "Go to definition", .command = "goto_definition" },
    .{ .key = 'i', .label = "Go to implementations", .command = "goto_implementation" },
    .{ .key = 'r', .label = "Find references", .command = "find_references" },
    .{ .key = 'k', .label = "Documentation", .command = "hover" },
    .{ .key = 'y', .label = "Yank the type here (and show it)", .command = "yank_type" },
    .{ .key = 'l', .label = "Symbols (C-t: project)", .command = "goto_symbol" },
    .{ .key = 'w', .label = "Symbols in the project", .command = "workspace_symbols" },
    .{ .key = 'x', .label = "Errors and warnings", .command = "list_diagnostics" },
    .{ .key = 'c', .label = "Colour wheel (the colour here)", .command = "pick_color" },
    .{ .key = 'm', .label = "Manual pages", .command = "man_pages" },
    .{ .key = 't', .label = "Write a todo tag", .command = "todo_tag" },
    .{ .key = 'R', .label = "Restart the language server", .command = "restart_language_server" },
    .{ .key = 'W', .label = "Trim trailing whitespace", .command = "trim_trailing_whitespace" },
});

/// `SPC t`: every setting with its state; Enter flips it and the list
/// stays (the colour scheme and text size are here too).
pub const Toggles = struct {
    pub const title = "Toggles";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .insert;
    pub const stays_open = true;

    /// Rows that aren't on/off settings.
    const extra = [_]struct { []const u8, []const u8 }{
        .{ "Colour scheme...", "pick_theme" },
        .{ "Bigger text", "zoom_in" },
        .{ "Smaller text", "zoom_out" },
        .{ "Normal text size", "zoom_reset" },
    };

    pub fn fill(ed: *Editor, items: *Items) !void {
        for (&commands.all, 0..) |*c, i| {
            if (!std.mem.startsWith(u8, c.name, "toggle_")) continue;
            const state: []const u8 = if (picker_query.optionState(ed, c.name["toggle_".len..])) |on| (if (on) "on" else "off") else "";
            try items.append(.{ .text = c.doc, .detail = state, .id = @intCast(i) });
        }
        for (extra) |e| {
            const i = commands.indexOf(e[1]) orelse continue;
            try items.append(.{ .text = e[0], .detail = "", .id = @intCast(i) });
        }
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        if (item.id >= commands.all.len) return;
        const c = &commands.all[item.id];
        // These leave the list: a picker of their own, a buffer.
        if (std.mem.eql(u8, c.name, "pick_theme") or std.mem.eql(u8, c.name, "toggle_scratch")) picker_query.closePicker(ed);
        try ed.runCommand(c);
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        if (item.id >= commands.all.len) return;
        const c = &commands.all[item.id];
        try out.text.print(ed.gpa, "{s}\n\n(command: {s})", .{ c.doc, c.name });
    }
};

/// `SPC t t`: colour schemes. Moving through them previews each on the whole
/// editor; Enter keeps one (remembered for next time), Esc goes back.
pub const Themes = struct {
    pub const title = "Colour scheme";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    const sample =
        \\//! A sample, in the selected colours.
        \\const std = @import("std");
        \\
        \\/// TODO: colours like #e6c384 show too.
        \\pub fn main() !void {
        \\    const answer: usize = 42;
        \\    for (0..answer) |i| {
        \\        std.debug.print("{d}: {s}\n", .{ i, "hello" });
        \\    }
        \\}
        \\
    ;

    pub fn fill(ed: *Editor, items: *Items) !void {
        for (ed.theme.names, 0..) |name, i| {
            try items.append(.{ .text = name, .detail = if (i == ed.theme.before) "current" else "", .id = @intCast(i) });
        }
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        state_files.setTheme(ed, item.id);
        if (item.id < ed.theme.names.len) ed.setMessage(.info, "colour scheme: {s}", .{ed.theme.names[item.id]});
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        if (item.id < ed.theme.names.len) ed.theme.index = item.id;
        try out.setCode(ed.gpa, sample, "sample.zig");
    }
};

/// `SPC f SPC`: every picker there is, by what it lists.
/// `SPC f`: every picker, few of them: each has its scopes on `C-t`
/// (Files: project, open, recent, whole disk; Search: project, this file,
/// todos...).
pub const Pickers = Menu("Find", &.{
    .{ .key = 'f', .label = "Files (C-t: buffers, recent, whole disk)", .command = "find_file" },
    .{ .key = 'b', .label = "Buffers", .command = "switch_buffer" },
    .{ .key = 'r', .label = "Recent files (everywhere, latest first)", .command = "recent_files" },
    .{ .key = 'g', .label = "Search (C-t: this file, todos)", .command = "search_project" },
    .{ .key = 'x', .label = "Problems (C-t: last run, saved list)", .command = "list_diagnostics" },
    .{ .key = 'j', .label = "Places (C-t: marks)", .command = "jump_list" },
    .{ .key = 'c', .label = "Commands (C-t: keys)", .command = "command_picker" },
    .{ .key = 'e', .label = "Explore folders", .command = "browse_files" },
    .{ .key = 'p', .label = "Projects", .command = "switch_project" },
    .{ .key = 'y', .label = "Registers", .command = "pick_register" },
    .{ .key = 'u', .label = "Undo history", .command = "undo_history" },
    .{ .key = 'n', .label = "Notifications", .command = "message_history" },
    .{ .key = 'h', .label = "Start screen", .command = "start_screen" },
    .{ .key = 'T', .label = "Colour scheme", .command = "pick_theme" },
    .{ .key = 'M', .label = "Manual pages", .command = "man_pages" },
});
