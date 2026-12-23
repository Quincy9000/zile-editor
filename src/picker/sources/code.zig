//! What the language server knows: locations, diagnostics, symbols, code
//! actions.

const std = @import("std");
const Io = std.Io;
const Editor = @import("../../Editor.zig");
const Items = @import("../Items.zig");
const Item = Items.Item;
const lsp_actions = @import("../../editor/lsp_actions.zig");
const Diagnostic = @import("../../lsp/Lsp.zig").Diagnostic;

const sources = @import("../sources.zig");
const Location = sources.Location;
const Preview = sources.Preview;
const StartMode = sources.StartMode;
const detailLocation = sources.detailLocation;

const Files = @import("files.zig").Files;

const jumpToDetail = @import("search.zig").jumpToDetail;
const previewAt = @import("search.zig").previewAt;
const previewDetail = @import("search.zig").previewDetail;

/// Definitions / references from the language server (`ed.locations`).
pub const Locations = struct {
    /// Enter on a row: `n` / `N` go on through the rows after and before it.
    pub const step = .rows;
    pub const title = "Locations";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    pub fn fill(ed: *Editor, items: *Items) !void {
        var detail: [std.fs.max_path_bytes + 32]u8 = undefined;
        for (ed.locations.items) |loc| {
            const text = try lineText(ed, loc.path, loc.line);
            defer ed.gpa.free(text);
            const where = std.fmt.bufPrint(&detail, "{s}:{d}:{d}", .{ loc.path, loc.line + 1, loc.col + 1 }) catch continue;
            try items.append(.{ .text = std.mem.trim(u8, text, " \t"), .detail = where });
        }
    }

    /// The text of one line of a file (open buffer or disk). Caller frees.
    fn lineText(ed: *Editor, path: []const u8, line: usize) ![]u8 {
        for (ed.buffers.items) |b| {
            if (b.path) |bp| if (std.mem.eql(u8, bp, path)) {
                if (line >= b.text.lineCount()) return ed.gpa.dupe(u8, "");
                return ed.gpa.dupe(u8, b.text.lineSlice(line));
            };
        }
        const data = Io.Dir.cwd().readFileAlloc(ed.io, path, ed.gpa, .limited(Files.preview_limit)) catch
            return ed.gpa.dupe(u8, path);
        defer ed.gpa.free(data);
        var it = std.mem.splitScalar(u8, data, '\n');
        var i: usize = 0;
        while (it.next()) |l| : (i += 1) if (i == line) return ed.gpa.dupe(u8, l);
        return ed.gpa.dupe(u8, "");
    }

    pub const accept = jumpToDetail;
    pub const preview = previewDetail;
    pub const location = detailLocation;
};

/// `SPC f x`: language server diagnostics for all files.
pub const Diagnostics = struct {
    pub const title = "Diagnostics";
    pub const prefix: ?u8 = '!';
    pub const start_mode: StartMode = .normal;

    /// Errors first, then warnings, notes and hints, each in the order its
    /// source gave them (a row's id is its severity: the view colours it).
    pub fn fill(ed: *Editor, items: *Items) !void {
        const Row = struct { path: []const u8, d: *const Diagnostic };
        var rows: std.ArrayList(Row) = .empty;
        defer rows.deinit(ed.gpa);
        for (ed.lsps.items) |l| {
            for (l.diagnostics.keys(), l.diagnostics.values()) |path, list| {
                for (list) |*d| try rows.append(ed.gpa, .{ .path = path, .d = d });
            }
        }
        // And what zile's own compile check of a Zig file found (the errors
        // the language server doesn't see): they show in the file too.
        for (ed.check_results.items) |r| {
            const path = r.buffer.path orelse continue;
            for (r.diags) |*d| try rows.append(ed.gpa, .{ .path = path, .d = d });
        }
        std.mem.sort(Row, rows.items, {}, struct {
            fn less(_: void, x: Row, y: Row) bool {
                return @backingInt(x.d.severity) < @backingInt(y.d.severity);
            }
        }.less);
        var detail: [std.fs.max_path_bytes + 32]u8 = undefined;
        for (rows.items) |r| {
            const where = std.fmt.bufPrint(&detail, "{s}:{d}:{d}", .{ r.path, r.d.line + 1, r.d.col + 1 }) catch continue;
            try items.append(.{ .text = std.mem.sliceTo(r.d.message, '\n'), .detail = where, .id = @backingInt(r.d.severity) });
        }
    }

    /// The whole message of a row (it shows the first line only).
    pub fn fullText(ed: *Editor, item: Item) []const u8 {
        var detail: [std.fs.max_path_bytes + 32]u8 = undefined;
        for (ed.lsps.items) |l| {
            for (l.diagnostics.keys(), l.diagnostics.values()) |path, list| {
                if (!std.mem.startsWith(u8, item.detail, path)) continue;
                for (list) |d| if (isRow(&detail, item, path, d)) return d.message;
            }
        }
        for (ed.check_results.items) |r| {
            const path = r.buffer.path orelse continue;
            for (r.diags) |d| if (isRow(&detail, item, path, d)) return d.message;
        }
        return item.text;
    }

    fn isRow(buf: []u8, item: Item, path: []const u8, d: anytype) bool {
        const where = std.fmt.bufPrint(buf, "{s}:{d}:{d}", .{ path, d.line + 1, d.col + 1 }) catch return false;
        return std.mem.eql(u8, where, item.detail) and std.mem.eql(u8, std.mem.sliceTo(d.message, '\n'), item.text);
    }

    /// `n` / `N`: `SPC x n` is a command of its own, to the next error
    /// from the cursor (the list closes), `SPC x N` the one before.
    pub const step = .errors;

    pub const item_actions = sources.copyActions(@This()) ++ [_]sources.Action{
        .{ .label = "next error", .key = 'n', .any = true, .run = sources.command("next_diagnostic") },
        .{ .label = "previous error", .key = 'N', .any = true, .run = sources.command("previous_diagnostic") },
    };

    pub const accept = jumpToDetail;
    pub const preview = previewDetail;
    pub const location = detailLocation;
};

/// `SPC f s`: the current file's symbols (`ed.symbols`), in document order.
pub const Symbols = struct {
    /// Enter on a row: `n` / `N` go on through the rows after and before it.
    pub const step = .rows;
    pub const title = "Symbols";
    pub const prefix: ?u8 = '@';
    pub const start_mode: StartMode = .insert;

    pub fn fill(ed: *Editor, items: *Items) !void {
        var detail: [64]u8 = undefined;
        for (ed.symbols.items, 0..) |sym, i| {
            const label = std.fmt.bufPrint(&detail, "{s}  {d}", .{ sym.kind, sym.line + 1 }) catch sym.kind;
            try items.append(.{ .text = sym.name, .detail = label, .id = @intCast(i) });
        }
    }

    pub fn location(ed: *Editor, item: Item) !?Location {
        if (item.id >= ed.symbols.items.len) return null;
        const path = ed.buffer.path orelse return null;
        const sym = ed.symbols.items[item.id];
        return .{ .path = try ed.gpa.dupe(u8, path), .line = sym.line, .col = sym.col };
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        if (item.id >= ed.symbols.items.len) return;
        const sym = ed.symbols.items[item.id];
        const t = ed.text();
        const line = @min(sym.line, t.lineCount() - 1);
        ed.setCursor(t.lineStart(line) + @min(sym.col, t.lineLen(line)));
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        if (item.id >= ed.symbols.items.len) return;
        const b = ed.buffer;
        try out.setCode(ed.gpa, b.text.slice(0, b.text.len()), b.path);
        out.focus_line = ed.symbols.items[item.id].line;
    }
};

/// `SPC l a`: what the language server offers to do here.
pub const CodeActions = struct {
    pub const title = "Code actions";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    pub fn fill(ed: *Editor, items: *Items) !void {
        for (ed.code_actions.items, 0..) |a, i| try items.append(.{ .text = a.title, .detail = if (a.rank == 0) "preferred fix" else a.kind, .id = @intCast(i) });
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        try lsp_actions.applyCodeAction(ed, item.id);
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        if (item.id >= ed.code_actions.items.len) return;
        const a = ed.code_actions.items[item.id];
        try out.text.print(ed.gpa, "{s}\n\n{s}", .{ a.title, if (a.kind.len > 0) a.kind else "action" });
    }
};

/// `SPC f w`: symbols across the project. The language server searches as
/// you type (`prompts.inputChanged` asks it; its answer refills the list).
pub const WorkspaceSymbols = struct {
    /// Enter on a row: `n` / `N` go on through the rows after and before it.
    pub const step = .rows;
    pub const title = "Project symbols";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .insert;

    pub fn fill(ed: *Editor, items: *Items) !void {
        var detail: [std.fs.max_path_bytes + 48]u8 = undefined;
        for (ed.workspace_symbols.items, 0..) |s, i| {
            const where = std.fmt.bufPrint(&detail, "{s}  {s}:{d}", .{ s.kind, s.path, s.line + 1 }) catch s.path;
            try items.append(.{ .text = s.name, .detail = where, .id = @intCast(i) });
        }
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        if (item.id >= ed.workspace_symbols.items.len) return;
        const s = ed.workspace_symbols.items[item.id];
        const path = try ed.gpa.dupe(u8, s.path);
        defer ed.gpa.free(path);
        try ed.jumpTo(path, s.line, s.col);
    }

    pub fn location(ed: *Editor, item: Item) !?Location {
        if (item.id >= ed.workspace_symbols.items.len) return null;
        const s = ed.workspace_symbols.items[item.id];
        return .{ .path = try ed.gpa.dupe(u8, s.path), .line = s.line, .col = s.col };
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        if (item.id >= ed.workspace_symbols.items.len) return;
        const s = ed.workspace_symbols.items[item.id];
        try previewAt(ed, s.path, s.line, out);
    }
};
