//! Code actions (`SPC l a`) and workspace symbols (`SPC f w`).

const std = @import("std");
const lsp_docs = @import("../lsp/docs.zig");
const Editor = @import("../Editor.zig");
const lsp_ops = @import("lsp_ops.zig");
const Lsp = @import("../lsp/Lsp.zig");

/// A code action offered by the language server (`SPC l a`). `title`,
/// `kind` and `json` (the action as the server sent it) are owned.
pub const CodeAction = struct {
    title: []u8,
    kind: []u8,
    json: []u8,
    /// The server that offered it (the one to hand it back to).
    server: ?*Lsp,
    /// 0: the fix the server prefers; 1: a fix; 2: anything else.
    rank: u8,
};

/// A project-wide symbol from the language server (`SPC f w`); owned strings.
pub const WorkspaceFile = struct {
    /// As in `WorkspaceSymbol.path`. Owned.
    path: []u8,
    /// Empty until the server answers. Names owned.
    symbols: []@import("../syntax/objects.zig").Symbol = &.{},
};

pub const WorkspaceSymbol = struct {
    name: []u8,
    kind: []const u8,
    path: []u8,
    line: usize,
    col: usize,
};

pub fn clearCodeActions(ed: *Editor) void {
    for (ed.code_actions.items) |a| {
        ed.gpa.free(a.title);
        ed.gpa.free(a.kind);
        ed.gpa.free(a.json);
    }
    ed.code_actions.clearRetainingCapacity();
}

/// `SPC l a`: asks every server that has this file (the language's own,
/// and a linter's: eslint has fixes of its own) for what can be done on
/// lines `first..last`. Their answers fill one list.
pub fn requestCodeActions(ed: *Editor, first: usize, last: usize) !void {
    clearCodeActions(ed);
    ed.code_actions_waiting = 0;
    for (ed.lsps.items) |l| {
        if (!l.wants(ed.buffer) or !l.can_code_action) continue;
        l.requestCodeActions(ed, first, last) catch continue;
        ed.code_actions_waiting += 1;
    }
    if (ed.code_actions_waiting == 0) ed.setMessage(.info, "no language server here offers code actions", .{});
}

/// Adds an action from `server`; `json` is taken over, the rest copied.
/// Fixes come before refactorings, the fix a server prefers first.
pub fn addCodeAction(ed: *Editor, server: ?*Lsp, title: []const u8, kind: []const u8, preferred: bool, json: []u8) !void {
    const t = try ed.gpa.dupe(u8, title);
    errdefer ed.gpa.free(t);
    const k = try ed.gpa.dupe(u8, kind);
    errdefer ed.gpa.free(k);
    const rank: u8 = if (preferred) 0 else if (std.mem.startsWith(u8, kind, "quickfix")) 1 else 2;
    var at = ed.code_actions.items.len;
    while (at > 0 and ed.code_actions.items[at - 1].rank > rank) at -= 1;
    try ed.code_actions.insert(ed.gpa, at, .{ .title = t, .kind = k, .json = json, .server = server, .rank = rank });
}

/// A server answered (its actions are added already): the list is shown,
/// or shown again with what was added; "none" only once all have answered.
pub fn codeActionsArrived(ed: *Editor) !void {
    ed.code_actions_waiting -|= 1;
    if (ed.code_actions.items.len == 0) {
        if (ed.code_actions_waiting == 0) ed.setMessage(.info, "no code actions here", .{});
        return;
    }
    if (ed.picker) |p| {
        if (p.kind == .code_actions) return p.refill();
        return;
    }
    try ed.openPicker(.code_actions, "");
}

pub fn applyCodeAction(ed: *Editor, i: usize) !void {
    if (i >= ed.code_actions.items.len) return;
    const a = ed.code_actions.items[i];
    const server = a.server orelse return;
    // (It may have gone since it offered this.)
    if (std.mem.indexOfScalar(*Lsp, ed.lsps.items, server) == null) return ed.setMessage(.err, "the server that offered this is gone", .{});
    try server.applyCodeAction(ed, a.json);
}

pub fn clearWorkspaceSymbols(ed: *Editor) void {
    for (ed.workspace_symbols.items) |s| {
        ed.gpa.free(s.name);
        ed.gpa.free(s.path);
    }
    ed.workspace_symbols.clearRetainingCapacity();
}

pub fn clearWorkspaceFiles(ed: *Editor) void {
    for (ed.workspace_files.items) |f| {
        for (f.symbols) |s| ed.gpa.free(s.name);
        ed.gpa.free(f.symbols);
        ed.gpa.free(f.path);
    }
    ed.workspace_files.clearRetainingCapacity();
}

fn workspaceFile(ed: *Editor, path: []const u8) ?*Editor.WorkspaceFile {
    for (ed.workspace_files.items) |*f| if (std.mem.eql(u8, f.path, path)) return f;
    return null;
}

/// The name the file's own symbol list has for what starts at `line:col`
/// (`System.init`), if it is known.
fn qualifiedName(ed: *Editor, path: []const u8, line: usize, col: usize) ?[]const u8 {
    const f = workspaceFile(ed, path) orelse return null;
    for (f.symbols) |s| if (s.line == line and s.col == col) return s.name;
    return null;
}

/// Whether the symbol tree of `path` should be asked for: the first time a
/// project symbol is found in it.
pub fn wantWorkspaceFile(ed: *Editor, path: []const u8) !bool {
    if (workspaceFile(ed, path) != null) return false;
    const p = try ed.gpa.dupe(u8, path);
    errdefer ed.gpa.free(p);
    try ed.workspace_files.append(ed.gpa, .{ .path = p });
    return true;
}

/// The server's symbol tree for `path` arrived (`symbols`' names are now
/// the editor's): the project symbols found there take its names.
pub fn workspaceFileArrived(ed: *Editor, path: []const u8, symbols: []@import("../syntax/objects.zig").Symbol) !void {
    const f = workspaceFile(ed, path) orelse {
        for (symbols) |s| ed.gpa.free(s.name);
        ed.gpa.free(symbols);
        return;
    };
    for (f.symbols) |s| ed.gpa.free(s.name);
    ed.gpa.free(f.symbols);
    f.symbols = symbols;
    var renamed = false;
    for (ed.workspace_symbols.items) |*w| {
        if (!std.mem.eql(u8, w.path, path)) continue;
        const q = qualifiedName(ed, path, w.line, w.col) orelse continue;
        if (std.mem.eql(u8, q, w.name)) continue;
        const n = try ed.gpa.dupe(u8, q);
        ed.gpa.free(w.name);
        w.name = n;
        renamed = true;
    }
    if (renamed) try workspaceSymbolsArrived(ed);
}

/// What the server is asked for when `query` is typed: the name only
/// (`system.init` → `init`). Servers match a symbol's own name, not its
/// container's; the picker matches the whole query against the full names.
pub fn workspaceQuery(query: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, query, '.') orelse return query;
    return query[dot + 1 ..];
}

pub fn addWorkspaceSymbol(ed: *Editor, bare: []const u8, kind: []const u8, path: []const u8, line: usize, col: usize) !void {
    const name = qualifiedName(ed, path, line, col) orelse bare;
    const n = try ed.gpa.dupe(u8, name);
    errdefer ed.gpa.free(n);
    const p = try ed.gpa.dupe(u8, path);
    errdefer ed.gpa.free(p);
    try ed.workspace_symbols.append(ed.gpa, .{ .name = n, .kind = kind, .path = p, .line = line, .col = col });
}

/// `SPC f w`: the picker opens at once; the server fills it as you type.
pub fn showWorkspaceSymbols(ed: *Editor) !void {
    const l = lsp_ops.languageServer(ed) orelse return;
    clearWorkspaceSymbols(ed);
    // (The files may have changed since it was last open.)
    clearWorkspaceFiles(ed);
    try ed.openPicker(.workspace_symbols, "");
    try l.requestWorkspaceSymbols("");
}

/// The server answered: the open picker lists the new symbols.
pub fn workspaceSymbolsArrived(ed: *Editor) !void {
    const p = ed.picker orelse return;
    if (p.kind == .workspace_symbols) try p.refill();
}

/// `SPC l y`: the type the hover tells of goes to the register (and the
/// clipboard, as any yank); the hover is shown, to see what it was taken from.
pub fn yankType(ed: *Editor, content: []const u8) !void {
    var buf: [4096]u8 = undefined;
    const t = @import("../lsp/hover_type.zig").of(content, &buf) orelse return ed.setMessage(.info, "no type in what the language server says here", .{});
    try ed.registers.store(null, .yank, t, false);
    try showHover(ed, content);
    const line = t[0 .. std.mem.indexOfScalar(u8, t, '\n') orelse t.len];
    const more: []const u8 = if (line.len < t.len) " ..." else "";
    ed.setMessage(.info, "yanked the type: {s}{s}", .{ line[0..@min(line.len, 90)], more });
}

pub fn showHover(ed: *Editor, content: []const u8) !void {
    // As plain lines: the box doesn't render markdown.
    const plain = try lsp_docs.plain(ed.gpa, content, 78);
    if (ed.hover) |h| ed.gpa.free(h);
    ed.hover = plain;
}
