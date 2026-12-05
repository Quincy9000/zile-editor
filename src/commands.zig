//! The command registry: every user-facing action is a named, documented
//! command. Keymaps bind keys to these, the command picker lists them, and help
//! is generated from their docs.
//!
//! The commands live in commands/, by family (motions, ops, editing, files,
//! pickers...): each file has its table and the handlers it runs. Adding one
//! = its line in that table; `all` joins the tables.
//!
//! Most commands are generated at comptime from small building blocks:
//!   motion(target, kind, col)     a cursor motion; also an operator's range
//!   operator(op)                  d c y > < gu gU g~
//!   textObject(kind, scope)       iw aw i" a( ip ...  (generated from a table)
//!   opMotion(op, target, kind)    shortcuts like x = dl, D = d$
//! so each family is written once and every motion works with every operator.

const std = @import("std");
const Editor = @import("Editor.zig");

const motions = @import("commands/motions.zig");
const search = @import("commands/search.zig");
const lsp = @import("commands/lsp.zig");
const view = @import("commands/view.zig");
const ops = @import("commands/ops.zig");
const editing = @import("commands/editing.zig");
const visual = @import("commands/visual.zig");
const settings = @import("commands/settings.zig");
const git = @import("commands/git.zig");
const insert = @import("commands/insert.zig");
const cursors = @import("commands/cursors.zig");
const ai = @import("commands/ai.zig");
const files = @import("commands/files.zig");
const tools = @import("commands/tools.zig");
const places = @import("commands/places.zig");
const pickers = @import("commands/pickers.zig");
const text_objects = @import("commands/text_objects.zig");

pub const Context = struct {
    ed: *Editor,
    /// The typed count, or 1.
    count: usize,
    has_count: bool,
    /// Register from a `"x` prefix.
    register: ?u8 = null,
    /// The character argument of `takes_char` commands.
    char: u21 = 0,
};

pub const Handler = *const fn (Context) anyerror!void;

pub const Command = struct {
    name: []const u8,
    /// One line; doubles as the which-key label.
    doc: []const u8,
    run: Handler,
    /// Not listed in the command picker (internal keys like picker navigation).
    hidden: bool = false,
    /// A change that `.` repeats.
    repeat: bool = false,
    /// Reads one more key into `Context.char` (f, t, r, q, @).
    takes_char: bool = false,
    /// With several cursors, runs at the primary only instead of at each one
    /// (undo, `.`, macros, cursor management). Leader commands always are.
    once: bool = false,
    /// A jump: the place it leaves goes on the jumplist (`<C-o>` returns),
    /// and the view centers on where it lands.
    jump: bool = false,
    /// A jump to a place on the screen (H, M, L): the view stays.
    in_view: bool = false,
    /// Run from a menu (`SPC w r l`), the menu stays open for the next key
    /// (`l l h`), until a key it doesn't have (that key then acts as usual).
    sticky: bool = false,
    /// Works while the cursor is on a ghost line (otherwise the cursor
    /// returns to the text first, or the command is refused if it edits).
    ghost: bool = false,
    /// A program it runs: when that isn't installed, running the command
    /// just says so ("git isn't installed").
    needs: []const u8 = "",
    /// With `takes_char`: asked in a box while the key is waited for (no
    /// <CR>: the key pressed is the answer, <Esc> gives up).
    char_prompt: []const u8 = "",
};

pub const all =
    motions.commands ++
    search.commands ++
    lsp.commands ++
    view.commands ++
    ops.commands ++
    editing.commands ++
    visual.commands ++
    settings.commands ++
    git.commands ++
    insert.commands ++
    cursors.commands ++
    ai.commands ++
    files.commands ++
    tools.commands ++
    places.commands ++
    pickers.commands ++
    text_objects.commands;

const by_name: std.StaticStringMap(*const Command) = .initComptime(blk: {
    @setEvalBranchQuota(all.len * all.len * 100);
    var kvs: [all.len]struct { []const u8, *const Command } = undefined;
    for (&all, 0..) |*c, i| {
        for (all[0..i]) |prev| {
            if (std.mem.eql(u8, prev.name, c.name)) @compileError("duplicate command name: " ++ c.name);
        }
        kvs[i] = .{ c.name, c };
    }
    const result = kvs;
    break :blk result;
});

/// Runtime lookup, e.g. for user keymaps and the command picker.
/// The index of command `name` in `all`.
pub fn indexOf(name: []const u8) ?usize {
    for (&all, 0..) |*c, i| if (std.mem.eql(u8, c.name, name)) return i;
    return null;
}

pub fn find(name: []const u8) ?*const Command {
    return by_name.get(name);
}

/// Comptime lookup: an unknown name is a compile error.
pub fn get(comptime name: []const u8) *const Command {
    return comptime by_name.get(name) orelse @compileError("unknown command: " ++ name);
}
