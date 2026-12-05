//! What the server sends: answers to our requests, its notifications
//! (diagnostics, progress, messages) and its own requests; and turning its
//! JSON into the editor's locations, symbols and edits.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Editor = @import("../Editor.zig");
const Buffer = @import("../core/Buffer.zig");
const Client = @import("Client.zig");
const Symbol = @import("../syntax/objects.zig").Symbol;
const state_files = @import("../editor/state_files.zig");
const formatting = @import("../editor/formatting.zig");
const file_ops = @import("../editor/file_ops.zig");
const notifications = @import("../editor/notifications.zig");
const inlay = @import("../editor/inlay.zig");
const row_model = @import("../editor/row_model.zig");
const prompts = @import("../editor/prompts.zig");
const signature_help = @import("../editor/signature_help.zig");
const lsp_actions = @import("../editor/lsp_actions.zig");
const completion_ops = @import("../editor/completion_ops.zig");
const lsp_ops = @import("../editor/lsp_ops.zig");

const Lsp = @import("Lsp.zig");
const Diagnostic = Lsp.Diagnostic;
const Doc = Lsp.Doc;
const Location = Lsp.Location;
const Pending = Lsp.Pending;
const Severity = Lsp.Severity;
const TextEdit = Lsp.TextEdit;
const field = Lsp.field;
const freeDiagnostics = Lsp.freeDiagnostics;
const int = Lsp.int;
const parseInlayHints = Lsp.parseInlayHints;
const shadow_prefix = Lsp.shadow_prefix;
const sortDiagnostics = Lsp.sortDiagnostics;
const str = Lsp.str;

pub fn finishCodeAction(l: *Lsp, ed: *Editor, action: std.json.Value) !void {
    if (field(action, "edit")) |edit| {
        var edits: std.ArrayList(TextEdit) = .empty;
        defer {
            for (edits.items) |e| {
                l.gpa.free(e.path);
                l.gpa.free(e.text);
            }
            edits.deinit(l.gpa);
        }
        try collectWorkspaceEdit(l, ed, edit, &edits);
        try prompts.applyEdits(ed, edits.items);
    }
    const command = if (str(field(action, "command")) != null) action else field(action, "command") orelse return;
    const name = str(field(command, "command")) orelse return;
    const id = try l.client.request("workspace/executeCommand", .{
        .command = name,
        .arguments = field(command, "arguments") orelse std.json.Value{ .array = .init(l.gpa) },
    });
    try l.pending.put(l.gpa, id, .execute_command);
}

pub fn dispatch(l: *Lsp, ed: *Editor, msg: std.json.Value) !void {
    if (msg != .object) return;
    const obj = msg.object;
    if (obj.get("method")) |m| {
        const method = if (m == .string) m.string else return;
        if (obj.get("id")) |id| return answerServerRequest(l, ed, id, method, obj.get("params"));
        return onNotification(l, ed, method, obj.get("params") orelse return);
    }
    const id = obj.get("id") orelse return;
    if (id != .integer) return;
    const req = (l.pending.fetchRemove(id.integer) orelse return).value;
    if (req == .workspace_symbols and id.integer != l.ws_request) return; // a newer query is out
    if (obj.get("error")) |e| return onError(l, ed, req, e);
    try onResult(l, ed, req, obj.get("result") orelse .null);
}

/// A message from the server that wants no answer.
fn onNotification(l: *Lsp, ed: *Editor, method: []const u8, params: std.json.Value) !void {
    if (std.mem.eql(u8, method, "textDocument/publishDiagnostics")) try onDiagnostics(l, ed, params);
    if (std.mem.eql(u8, method, "$/progress")) try onProgress(l, ed, params);
    if (std.mem.eql(u8, method, "window/showMessage")) {
        const message = str(field(params, "message")) orelse return;
        // 1 = error, 2 = warning, 3 = info, 4 = log.
        const level = if (field(params, "type")) |t| (if (t == .integer) t.integer else 3) else 3;
        if (level <= 3) notifications.notify(ed, if (level == 1) .err else .info, "{s}: {s}", .{ l.server().name, std.mem.sliceTo(message, '\n') });
    }
}

/// A request the server couldn't answer: whatever waits on it goes on
/// without it.
fn onError(l: *Lsp, ed: *Editor, req: Pending, e: std.json.Value) !void {
    if (req == .completion) ed.completion_pending = false;
    // A file's tree it won't give: its symbols keep their plain names.
    if (req == .workspace_file) return l.gpa.free(req.workspace_file);
    // A save waiting on this goes on without it.
    if (req == .save_action or req == .save_action_resolve) return file_ops.saveChainNext(ed);
    // A failed hint request isn't repeated until the text changes.
    if (req == .inlay_hints) {
        req.inlay_hints.buffer.hint_pending = false;
        req.inlay_hints.buffer.hint_version = req.inlay_hints.version;
        return;
    }
    // (More about a suggestion that the server won't give: no matter.)
    if (req == .completion_docs or req == .completion_resolve) return;
    // One server with no answer doesn't hold back the others' actions.
    if (req == .code_actions) return lsp_actions.codeActionsArrived(ed);
    if (req != .completion) ed.setMessage(.err, "lsp: {s}", .{str(field(e, "message")) orelse "request failed"});
    // Formatting before a save failed: save anyway.
    if (req == .format and req.format.then_save) file_ops.saveBufferNow(ed, req.format.buffer);
}

/// The server's answer to request `req`.
fn onResult(l: *Lsp, ed: *Editor, req: Pending, result: std.json.Value) !void {
    switch (req) {
        .initialize => try onInitialize(l, field(result, "capabilities")),
        .definition, .references, .implementation => try onLocations(l, ed, req, result),
        .inlay_hints => |ih| try onInlayHints(l, ed, ih, result),
        .code_actions => try onCodeActions(l, ed, result),
        .code_action_resolve => try finishCodeAction(l, ed, result),
        .save_action => try onSaveAction(l, ed, result),
        .save_action_resolve => {
            finishCodeAction(l, ed, result) catch |err| ed.failed("apply the code action", err);
            file_ops.saveChainNext(ed);
        },
        .code_lens => |cl| try onCodeLens(l, ed, cl.buffer, cl.version, result),
        .code_lens_resolve => |cl| {
            if (!state_files.bufferAlive(ed, cl.buffer) or cl.version != cl.buffer.edit_version) return;
            const title = str(field(field(result, "command"), "title")) orelse return;
            try row_model.addLens(ed, cl.buffer, cl.line, title);
            ed.wake_fn();
        },
        .execute_command => {},
        .workspace_symbols => try onWorkspaceSymbols(l, ed, result),
        .hover => {
            const text = hoverText(result) orelse return ed.setMessage(.info, "no hover information", .{});
            try lsp_actions.showHover(ed, text);
        },
        .yank_type => {
            const text = hoverText(result) orelse return ed.setMessage(.info, "the language server says nothing about this", .{});
            try lsp_actions.yankType(ed, text);
        },
        .completion => |cp| try completion_ops.showServerCompletion(ed, cp.buffer, cp.word_start, result),
        .completion_resolve => |b| if (b == ed.buffer) try completion_ops.applyAdditionalEdits(ed, field(result, "additionalTextEdits") orelse .null),
        .completion_docs => |cd| {
            // A string, or `{kind, value}`.
            const doc = if (field(result, "documentation")) |d| (if (d == .string) d.string else str(field(d, "value")) orelse "") else "";
            try completion_ops.docsArrived(ed, cd.serial, cd.index, str(field(result, "detail")) orelse "", doc);
        },
        .signature => |b| try signature_help.showSignature(ed, b, result),
        .format => |f| {
            var edits: std.ArrayList(TextEdit) = .empty;
            defer freeTextEdits(l.gpa, &edits);
            if (l.docs.get(f.buffer)) |doc| try collectTextEdits(l, ed, doc.uri, result, &edits);
            try formatting.applyFormatEdits(ed, f.buffer, edits.items, f.then_save);
        },
        .workspace_file => |path| try onWorkspaceFile(l, ed, path, result),
        .symbols => try onSymbols(l, ed, result),
        .rename => {
            var edits: std.ArrayList(TextEdit) = .empty;
            defer freeTextEdits(l.gpa, &edits);
            try collectWorkspaceEdit(l, ed, result, &edits);
            try prompts.applyEdits(ed, edits.items);
        },
    }
}

/// Where a definition, references or implementations are: listed (or gone to).
fn onLocations(l: *Lsp, ed: *Editor, req: Pending, result: std.json.Value) !void {
    var locs: std.ArrayList(Location) = .empty;
    defer {
        for (locs.items) |loc| l.gpa.free(loc.path);
        locs.deinit(l.gpa);
    }
    try collectLocations(l, ed, result, &locs);
    const what = switch (req) {
        .definition => "definition",
        .implementation => "implementations",
        else => "references",
    };
    try lsp_ops.showLocations(ed, locs.items, what);
}

/// Inlay hints for the lines a view shows.
fn onInlayHints(l: *Lsp, ed: *Editor, ih: @FieldType(Pending, "inlay_hints"), result: std.json.Value) !void {
    var hints: std.ArrayList(Buffer.Hint) = .empty;
    defer {
        for (hints.items) |h| l.gpa.free(h.text);
        hints.deinit(l.gpa);
    }
    try parseInlayHints(l.gpa, &ih.buffer.text, result, &hints);
    try inlay.takeInlayHints(ed, ih.buffer, &hints, ih.first, ih.last, ih.version);
}

/// The code actions on offer (`SPC l a`).
fn onCodeActions(l: *Lsp, ed: *Editor, result: std.json.Value) !void {
    if (result == .array) for (result.array.items) |action| {
        const title = str(field(action, "title")) orelse continue;
        // Kept as the server wrote it, to hand back when picked.
        const json = try std.json.Stringify.valueAlloc(l.gpa, action, .{});
        errdefer l.gpa.free(json);
        const preferred = if (field(action, "isPreferred")) |p| p == .bool and p.bool else false;
        try lsp_actions.addCodeAction(ed, l, title, str(field(action, "kind")) orelse "", preferred, json);
    };
    try lsp_actions.codeActionsArrived(ed);
}

/// The action run on save (organize imports and the like): applied, then
/// the save goes on.
fn onSaveAction(l: *Lsp, ed: *Editor, result: std.json.Value) !void {
    // The first action offered (there is one of each kind, if any).
    const action: ?std.json.Value = if (result == .array and result.array.items.len > 0) result.array.items[0] else null;
    if (action) |a| {
        if (field(a, "edit") == null and str(field(a, "command")) == null and l.can_resolve_action) {
            const rid = try l.client.request("codeAction/resolve", a);
            return l.pending.put(l.gpa, rid, .save_action_resolve);
        }
        finishCodeAction(l, ed, a) catch |err| ed.failed("apply the code action", err);
    }
    file_ops.saveChainNext(ed);
}

/// The symbols of a file in the workspace symbols picker.
fn onWorkspaceFile(l: *Lsp, ed: *Editor, path: []u8, result: std.json.Value) !void {
    defer l.gpa.free(path);
    var list: std.ArrayList(Symbol) = .empty;
    errdefer {
        for (list.items) |s| l.gpa.free(s.name);
        list.deinit(l.gpa);
    }
    try collectSymbols(l, result, "", &list);
    try lsp_actions.workspaceFileArrived(ed, path, try list.toOwnedSlice(l.gpa));
}

/// The current file's symbols.
fn onSymbols(l: *Lsp, ed: *Editor, result: std.json.Value) !void {
    var list: std.ArrayList(Symbol) = .empty;
    errdefer {
        for (list.items) |s| l.gpa.free(s.name);
        list.deinit(l.gpa);
    }
    try collectSymbols(l, result, "", &list);
    defer list.deinit(l.gpa); // the names now belong to the editor
    try lsp_ops.setSymbols(ed, list.items);
}

fn freeTextEdits(gpa: Allocator, edits: *std.ArrayList(TextEdit)) void {
    for (edits.items) |e| {
        gpa.free(e.path);
        gpa.free(e.text);
    }
    edits.deinit(gpa);
}

/// What the server can do, from its answer to `initialize`; then the
/// handshake's end (and our settings, if it has any).
fn onInitialize(l: *Lsp, caps: ?std.json.Value) !void {
    // Remember which characters pop up completion (`.`, `::`, `->`...).
    if (field(field(caps, "completionProvider"), "triggerCharacters")) |tc| if (tc == .array) {
        for (tc.array.items) |s| if (str(s)) |chars| if (chars.len > 0) {
            try l.triggers.append(l.gpa, chars[chars.len - 1]);
        };
    };
    const provides = struct {
        fn f(v: ?std.json.Value) bool {
            const x = v orelse return false;
            return switch (x) {
                .bool => |b| b,
                .null => false,
                else => true,
            };
        }
    }.f;
    l.can_format = provides(field(caps, "documentFormattingProvider"));
    l.can_implement = provides(field(caps, "implementationProvider"));
    l.can_inlay = provides(field(caps, "inlayHintProvider"));
    l.can_lens = field(caps, "codeLensProvider") != null;
    l.can_resolve_lens = provides(field(field(caps, "codeLensProvider"), "resolveProvider"));
    l.can_resolve_action = provides(field(field(caps, "codeActionProvider"), "resolveProvider"));
    l.can_code_action = field(caps, "codeActionProvider") != null and provides(field(caps, "codeActionProvider"));
    l.can_resolve_completion = provides(field(field(caps, "completionProvider"), "resolveProvider"));
    l.can_format_range = provides(field(caps, "documentRangeFormattingProvider"));
    // A number, or an object with the number as `change`.
    const sync_kind = field(caps, "textDocumentSync");
    l.incremental = for ([_]?std.json.Value{ sync_kind, field(sync_kind, "change") }) |v| {
        if (v) |x| if (x == .integer and x.integer == 2) break true;
    } else false;
    const sig = field(caps, "signatureHelpProvider");
    inline for (.{ .{ "triggerCharacters", &l.sig_triggers }, .{ "retriggerCharacters", &l.sig_retriggers } }) |f| {
        if (field(sig, f[0])) |tc| if (tc == .array) {
            for (tc.array.items) |x| if (str(x)) |chars| if (chars.len > 0) try f[1].append(l.gpa, chars[0]);
        };
    }
    // `.{}` would serialize as `[]` (an empty tuple); the spec wants `{}`.
    try l.client.notifyNow("initialized", struct {}{});
    if (l.server().settings) |json| {
        var parsed = try std.json.parseFromSlice(std.json.Value, l.gpa, json, .{});
        defer parsed.deinit();
        try l.client.notifyNow("workspace/didChangeConfiguration", .{ .settings = parsed.value });
    }
    try l.client.markReady();
}

/// A buffer's code lenses (for its text at `version`).
fn onCodeLens(l: *Lsp, ed: *Editor, buffer: *Buffer, version: u64, result: std.json.Value) !void {
    buffer.lens_pending = false;
    if (!state_files.bufferAlive(ed, buffer) or version != buffer.edit_version) return;
    // The new set replaces the old, but a lens still to be resolved
    // keeps its old title meanwhile: rows don't vanish and come back
    // (everything below would jump) on every refresh.
    var old = buffer.lenses;
    buffer.lenses = .empty;
    defer {
        for (old.items) |o| l.gpa.free(o.text);
        old.deinit(l.gpa);
    }
    if (result != .array) return;
    for (result.array.items) |lens| {
        const line = int(field(field(field(lens, "range"), "start"), "line")) orelse continue;
        if (line < 0) continue;
        if (str(field(field(lens, "command"), "title"))) |title| {
            try row_model.addLens(ed, buffer, @intCast(line), title);
        } else if (l.can_resolve_lens) {
            const rid = try l.client.request("codeLens/resolve", lens);
            try l.pending.put(l.gpa, rid, .{ .code_lens_resolve = .{ .buffer = buffer, .version = version, .line = @intCast(line) } });
            try keepOldLens(l.gpa, buffer, old.items, @intCast(line));
        }
    }
    ed.wake_fn();
}

/// A placeholder for `line` while its lens is resolved: the title it had
/// (if any, and none is there yet), marked stale.
fn keepOldLens(gpa: Allocator, b: *Buffer, old: []const Buffer.Lens, line: u32) !void {
    var i: usize = 0;
    while (i < b.lenses.items.len and b.lenses.items[i].line < line) i += 1;
    if (i < b.lenses.items.len and b.lenses.items[i].line == line) return;
    const prev = for (old) |o| {
        if (o.line == line and !o.gone) break o;
    } else return;
    const text = try gpa.dupe(u8, prev.text);
    errdefer gpa.free(text);
    try b.lenses.insert(gpa, i, .{ .line = line, .text = text, .stale = true });
}

/// The symbols matching the workspace query, for its picker.
fn onWorkspaceSymbols(l: *Lsp, ed: *Editor, result: std.json.Value) !void {
    lsp_actions.clearWorkspaceSymbols(ed);
    if (result == .array) for (result.array.items) |sym| {
        const name = str(field(sym, "name")) orelse continue;
        const loc = field(sym, "location") orelse continue;
        const uri = str(field(loc, "uri")) orelse continue;
        const from = field(field(loc, "range"), "start");
        const abs = (try Client.pathFromUri(l.gpa, uri)) orelse continue;
        defer l.gpa.free(abs);
        const path = try ed.relativePath(abs);
        defer l.gpa.free(path);
        const kind: usize = @intCast(int(field(sym, "kind")) orelse 0);
        if (try lsp_actions.wantWorkspaceFile(ed, path)) l.requestWorkspaceFile(abs, path) catch {};
        try lsp_actions.addWorkspaceSymbol(
            ed,
            name,
            if (kind < symbol_kinds.len) symbol_kinds[kind] else "",
            path,
            @intCast(int(field(from, "line")) orelse 0),
            @intCast(int(field(from, "character")) orelse 0),
        );
    };
    try lsp_actions.workspaceSymbolsArrived(ed);
}

/// zls asks for configuration and progress tokens; answer so it never waits.
fn answerServerRequest(l: *Lsp, ed: *Editor, id: std.json.Value, method: []const u8, params: ?std.json.Value) !void {
    // A command the server runs for a code action edits through us.
    if (std.mem.eql(u8, method, "workspace/applyEdit")) {
        var edits: std.ArrayList(TextEdit) = .empty;
        defer {
            for (edits.items) |e| {
                l.gpa.free(e.path);
                l.gpa.free(e.text);
            }
            edits.deinit(l.gpa);
        }
        if (field(params orelse .null, "edit")) |edit| try collectWorkspaceEdit(l, ed, edit, &edits);
        try prompts.applyEdits(ed, edits.items);
        return l.client.respond(id, .{ .applied = true });
    }
    if (std.mem.eql(u8, method, "workspace/codeLens/refresh")) {
        for (ed.buffers.items) |b| b.lens_version = std.math.maxInt(u64);
        ed.wake_fn();
        return l.client.respond(id, null);
    }
    // The server's picture changed (it finished indexing, say): ask again.
    if (std.mem.eql(u8, method, "workspace/inlayHint/refresh")) {
        for (ed.buffers.items) |b| b.hint_version = std.math.maxInt(u64);
        ed.wake_fn();
        return l.client.respond(id, null);
    }
    if (std.mem.eql(u8, method, "workspace/configuration")) {
        const n = if (field(params orelse .null, "items")) |items| (if (items == .array) items.array.items.len else 0) else 0;
        if (std.mem.eql(u8, l.server().name, "eslint")) return respondEslintSettings(l, id, n);
        // A server with settings of ours: each section asked for.
        if (l.server().settings) |json| {
            var parsed = try std.json.parseFromSlice(std.json.Value, l.gpa, json, .{});
            defer parsed.deinit();
            var answers: std.ArrayList(std.json.Value) = .empty;
            defer answers.deinit(l.gpa);
            const items = field(params orelse .null, "items") orelse .null;
            if (items == .array) for (items.array.items) |item| {
                var v: std.json.Value = parsed.value;
                if (str(field(item, "section"))) |section| {
                    var parts = std.mem.splitScalar(u8, section, '.');
                    while (parts.next()) |part| v = field(v, part) orelse .null;
                }
                try answers.append(l.gpa, v);
            };
            return l.client.respond(id, answers.items);
        }
        const nulls: [32]?u8 = @splat(null);
        return l.client.respond(id, nulls[0..@min(n, nulls.len)]);
    }
    try l.client.respond(id, null);
}

/// The settings the eslint server asks for (as nvim-lspconfig gives them;
/// formatting is prettier's).
fn respondEslintSettings(l: *Lsp, id: std.json.Value, n: usize) !void {
    const uri = try Client.uriFromPath(l.gpa, l.root);
    defer l.gpa.free(uri);
    var flat = false;
    for ([_][]const u8{ "eslint.config.js", "eslint.config.mjs", "eslint.config.cjs", "eslint.config.ts" }) |f| {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ l.root, f }) catch continue;
        std.Io.Dir.cwd().access(l.client.io, p, .{}) catch continue;
        flat = true;
    }
    const Settings = struct {
        validate: []const u8 = "on",
        useESLintClass: bool = false,
        experimental: struct { useFlatConfig: bool },
        codeActionOnSave: struct { enable: bool = false, mode: []const u8 = "all" } = .{},
        format: bool = false,
        quiet: bool = false,
        onIgnoredFiles: []const u8 = "off",
        rulesCustomizations: []const struct {} = &.{},
        run: []const u8 = "onType",
        problems: struct { shortenToSingleLine: bool = false } = .{},
        nodePath: []const u8 = "",
        workingDirectory: struct { mode: []const u8 = "location" } = .{},
        codeAction: struct {
            disableRuleComment: struct { enable: bool = true, location: []const u8 = "separateLine" } = .{},
            showDocumentation: struct { enable: bool = true } = .{},
        } = .{},
        workspaceFolder: struct { uri: []const u8, name: []const u8 },
    };
    const one: Settings = .{ .experimental = .{ .useFlatConfig = flat }, .workspaceFolder = .{ .uri = uri, .name = std.fs.path.basename(l.root) } };
    var all: [8]Settings = @splat(one);
    return l.client.respond(id, all[0..@min(@max(n, 1), all.len)]);
}

/// `$/progress`: work the server reports on (indexing, building) becomes a
/// notification that updates in place and goes when the work ends.
fn onProgress(l: *Lsp, ed: *Editor, params: std.json.Value) !void {
    const token = field(params, "token") orelse return;
    var h = std.hash.Wyhash.init(l.index + 1);
    switch (token) {
        .string => |s| h.update(s),
        .integer => |i| h.update(std.mem.asBytes(&i)),
        else => return,
    }
    const key = h.final() | 1;
    const value = field(params, "value") orelse return;
    const kind = str(field(value, "kind")) orelse return;
    const name = l.server().name;
    const message = str(field(value, "message")) orelse "";
    if (std.mem.eql(u8, kind, "begin")) {
        const title = try l.gpa.dupe(u8, str(field(value, "title")) orelse "working");
        if (try l.progress_titles.fetchPut(l.gpa, key, title)) |old| l.gpa.free(old.value);
    }
    const title: []const u8 = l.progress_titles.get(key) orelse "";
    if (std.mem.eql(u8, kind, "end")) {
        notifications.progress(ed, key, false, "{s}: {s} {s}", .{ name, title, if (message.len > 0) message else "done" });
        if (l.progress_titles.fetchRemove(key)) |old| l.gpa.free(old.value);
        return;
    }
    const percent: ?i64 = if (field(value, "percentage")) |p| switch (p) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => null,
    } else null;
    if (percent) |p| {
        notifications.progress(ed, key, true, "{s}: {s} {s} {d}%", .{ name, title, message, p });
    } else notifications.progress(ed, key, true, "{s}: {s} {s}", .{ name, title, message });
}

fn onDiagnostics(l: *Lsp, ed: *Editor, params: std.json.Value) !void {
    const uri = str(field(params, "uri")) orelse return;
    const abs = (try Client.pathFromUri(l.gpa, uri)) orelse return;
    defer l.gpa.free(abs);
    const path = try ed.relativePath(abs);
    errdefer l.gpa.free(path);

    var list: std.ArrayList(Diagnostic) = .empty;
    errdefer {
        for (list.items) |d| l.gpa.free(d.message);
        list.deinit(l.gpa);
    }
    // As sent, for the code actions asked about them later.
    if (field(params, "diagnostics")) |arr| if (arr == .array) keep: {
        const json = std.json.Stringify.valueAlloc(l.gpa, arr, .{}) catch break :keep;
        const gop = l.diag_json.getOrPut(l.gpa, uri) catch {
            l.gpa.free(json);
            break :keep;
        };
        if (gop.found_existing) l.gpa.free(gop.value_ptr.*) else gop.key_ptr.* = l.gpa.dupe(u8, uri) catch {
            _ = l.diag_json.swapRemove(uri);
            l.gpa.free(json);
            break :keep;
        };
        gop.value_ptr.* = json;
    };
    if (field(params, "diagnostics")) |arr| if (arr == .array) for (arr.array.items) |d| {
        const range = field(d, "range") orelse continue;
        const from = field(range, "start") orelse continue;
        const to = field(range, "end") orelse continue;
        const sev = int(field(d, "severity")) orelse 1;
        try list.append(l.gpa, .{
            .line = @intCast(int(field(from, "line")) orelse 0),
            .col = @intCast(int(field(from, "character")) orelse 0),
            .end_line = @intCast(int(field(to, "line")) orelse 0),
            .end_col = @intCast(int(field(to, "character")) orelse 0),
            .severity = std.enums.fromInt(Severity, std.math.cast(u8, sev) orelse 1) orelse .err,
            .message = if (l.server().linter and str(field(d, "code")) != null)
                try std.fmt.allocPrint(l.gpa, "{s} ({s})", .{ str(field(d, "message")) orelse "", str(field(d, "code")).? })
            else
                try l.gpa.dupe(u8, str(field(d, "message")) orelse ""),
        });
    };
    // The shadow document's answer is about the real text.
    const base = std.fs.path.basename(path);
    const is_shadow = std.mem.startsWith(u8, base, shadow_prefix);
    const real_path = if (is_shadow) try std.fs.path.join(l.gpa, &.{ std.fs.path.dirname(path) orelse "", base[shadow_prefix.len..] }) else path;
    if (is_shadow) l.gpa.free(path);
    errdefer if (is_shadow) l.gpa.free(real_path);
    const map = if (is_shadow) &l.raw_shadow else &l.raw_main;
    const gop = try map.getOrPut(l.gpa, real_path);
    if (gop.found_existing) {
        l.gpa.free(real_path);
        freeDiagnostics(l.gpa, gop.value_ptr.*);
    }
    gop.value_ptr.* = try list.toOwnedSlice(l.gpa);
    try mergeDiagnostics(l, ed, gop.key_ptr.*);
}

/// Rebuilds what is shown for `path` from the server's answers. A file
/// missing a bracket is judged twice: closed (types and errors all the way
/// down) and as it really is (its syntax errors); both are shown, and our
/// own "unclosed" note stands in when the server has no syntax error to
/// give.
fn mergeDiagnostics(l: *Lsp, ed: *Editor, path: []const u8) !void {
    var list: std.ArrayList(Diagnostic) = .empty;
    errdefer {
        for (list.items) |d| l.gpa.free(d.message);
        list.deinit(l.gpa);
    }
    var unclosed: @FieldType(Doc, "unclosed") = null;
    var real_lines: u32 = std.math.maxInt(u32);
    for (ed.buffers.items) |b| {
        const bp = b.path orelse continue;
        if (!std.mem.eql(u8, bp, path)) continue;
        if (l.docs.get(b)) |doc| {
            unclosed = doc.unclosed;
            if (doc.unclosed != null) real_lines = doc.real_lines;
        }
        break;
    }
    for (l.raw_main.get(path) orelse &.{}) |d| {
        if (d.line >= real_lines) continue; // on the lines we added
        try list.append(l.gpa, try cloneDiagnostic(l.gpa, d));
    }
    var shadow_error = false;
    if (unclosed != null) for (l.raw_shadow.get(path) orelse &.{}) |d| {
        if (d.severity == .err) shadow_error = true;
        const dup = for (list.items) |e| {
            if (e.line == d.line and e.col == d.col and std.mem.eql(u8, e.message, d.message)) break true;
        } else false;
        if (!dup) try list.append(l.gpa, try cloneDiagnostic(l.gpa, d));
    };
    if (unclosed) |open| if (!shadow_error) {
        const what = switch (open.closer) {
            '}' => "'{'",
            ')' => "'('",
            else => "'['",
        };
        try list.append(l.gpa, .{
            .line = open.line,
            .col = open.col,
            .end_line = open.line,
            .end_col = open.col + 1,
            .severity = .err,
            .message = try std.fmt.allocPrint(l.gpa, "unclosed {s}: missing '{c}'", .{ what, open.closer }),
        });
    };
    sortDiagnostics(list.items);
    const gop = try l.diagnostics.getOrPut(l.gpa, path);
    if (gop.found_existing) {
        freeDiagnostics(l.gpa, gop.value_ptr.*);
    } else {
        gop.key_ptr.* = try l.gpa.dupe(u8, path);
    }
    gop.value_ptr.* = try list.toOwnedSlice(l.gpa);
}

fn cloneDiagnostic(gpa: Allocator, d: Diagnostic) !Diagnostic {
    var c = d;
    c.message = try gpa.dupe(u8, d.message);
    return c;
}

/// Location | Location[] | LocationLink[] | null
fn collectLocations(l: *Lsp, ed: *Editor, result: std.json.Value, out: *std.ArrayList(Location)) !void {
    switch (result) {
        .array => |arr| for (arr.items) |item| try collectLocations(l, ed, item, out),
        .object => {
            const uri = str(field(result, "uri")) orelse str(field(result, "targetUri")) orelse return;
            const range = field(result, "range") orelse field(result, "targetSelectionRange") orelse return;
            const from = field(range, "start") orelse return;
            const abs = (try Client.pathFromUri(l.gpa, uri)) orelse return;
            defer l.gpa.free(abs);
            const path = try ed.relativePath(abs);
            errdefer l.gpa.free(path);
            try out.append(l.gpa, .{
                .path = path,
                .line = @intCast(int(field(from, "line")) orelse 0),
                .col = @intCast(int(field(from, "character")) orelse 0),
            });
        },
        else => {},
    }
}

/// DocumentSymbol[] (nested via `children`) or SymbolInformation[] (flat,
/// with `containerName`), flattened in document order with qualified names.
fn collectSymbols(l: *Lsp, v: std.json.Value, parent: []const u8, out: *std.ArrayList(Symbol)) !void {
    if (v != .array) return;
    for (v.array.items) |sym| {
        const name = str(field(sym, "name")) orelse continue;
        const container = str(field(sym, "containerName")) orelse parent;
        const range = field(sym, "selectionRange") orelse field(sym, "range") orelse
            field(field(sym, "location"), "range") orelse continue;
        const begin = field(range, "start") orelse continue;
        const qualified = try std.mem.concat(l.gpa, u8, &.{ container, if (container.len > 0) "." else "", name });
        errdefer l.gpa.free(qualified);
        const kind: usize = @intCast(int(field(sym, "kind")) orelse 0);
        try out.append(l.gpa, .{
            .name = qualified,
            .kind = if (kind < symbol_kinds.len) symbol_kinds[kind] else "",
            .line = @intCast(int(field(begin, "line")) orelse 0),
            .col = @intCast(int(field(begin, "character")) orelse 0),
        });
        if (field(sym, "children")) |children| try collectSymbols(l, children, qualified, out);
    }
}

/// LSP SymbolKind -> short label (index = kind number).
const symbol_kinds = [_][]const u8{
    "",      "file",   "module", "namespace", "package", "class",  "method", "property", "field",
    "ctor",  "enum",   "iface",  "fn",        "var",     "const",  "string", "number",   "bool",
    "array", "object", "key",    "null",      "member",  "struct", "event",  "operator", "typeparam",
};

/// WorkspaceEdit: `changes: {uri: TextEdit[]}` or
/// `documentChanges: [{textDocument: {uri}, edits: TextEdit[]}]`.
fn collectWorkspaceEdit(l: *Lsp, ed: *Editor, result: std.json.Value, out: *std.ArrayList(TextEdit)) !void {
    if (field(result, "documentChanges")) |dc| if (dc == .array) for (dc.array.items) |change| {
        const uri = str(field(field(change, "textDocument"), "uri")) orelse continue;
        try collectTextEdits(l, ed, uri, field(change, "edits") orelse continue, out);
    };
    if (field(result, "changes")) |ch| if (ch == .object) {
        var it = ch.object.iterator();
        while (it.next()) |e| try collectTextEdits(l, ed, e.key_ptr.*, e.value_ptr.*, out);
    };
}

fn collectTextEdits(l: *Lsp, ed: *Editor, uri: []const u8, edits: std.json.Value, out: *std.ArrayList(TextEdit)) !void {
    if (edits != .array) return;
    const abs = (try Client.pathFromUri(l.gpa, uri)) orelse return;
    defer l.gpa.free(abs);
    for (edits.array.items) |e| {
        const range = field(e, "range") orelse continue;
        const from = field(range, "start") orelse continue;
        const to = field(range, "end") orelse continue;
        const path = try ed.relativePath(abs);
        errdefer l.gpa.free(path);
        try out.append(l.gpa, .{
            .path = path,
            .start_line = @intCast(int(field(from, "line")) orelse 0),
            .start_col = @intCast(int(field(from, "character")) orelse 0),
            .end_line = @intCast(int(field(to, "line")) orelse 0),
            .end_col = @intCast(int(field(to, "character")) orelse 0),
            .text = try l.gpa.dupe(u8, str(field(e, "newText")) orelse ""),
        });
    }
}

/// MarkupContent | MarkedString | MarkedString[]
fn hoverText(result: std.json.Value) ?[]const u8 {
    const contents = field(result, "contents") orelse return null;
    return switch (contents) {
        .string => |s| s,
        .object => str(field(contents, "value")),
        .array => |a| if (a.items.len > 0) (if (a.items[0] == .string) a.items[0].string else str(field(a.items[0], "value"))) else null,
        else => null,
    };
}

// JSON helpers
