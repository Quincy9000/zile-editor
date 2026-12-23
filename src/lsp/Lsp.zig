//! A language server for one language: document sync, diagnostics, and
//! definition / references / hover / completion / rename / symbols.
//!
//! The servers are a built-in table (no configuration yet). The editor runs
//! at most one instance of each, started when a file of its language opens.
//! Main thread only. `Editor.tick` calls `sync` and `poll` every frame;
//! what `poll` reads from the server is handled in responses.zig.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Editor = @import("../Editor.zig");
const Buffer = @import("../core/Buffer.zig");
const Client = @import("Client.zig");
const Text = @import("../core/Text.zig");

const Lsp = @This();
const balance = @import("balance.zig");
const text_change = @import("../core/text_change.zig");
const config = @import("../config/config.zig");
const indenting = @import("../editor/indenting.zig");
const completion_ops = @import("../editor/completion_ops.zig");
const responses = @import("responses.zig");

gpa: Allocator,
client: *Client,
/// Index into `servers`.
index: usize,
/// The project root this server works in (borrowed from the editor's
/// project list), and the editor's cwd for buffers without a project.
root: []const u8 = "",
cwd: []const u8 = "",
/// Characters that should pop up completion (from the server's capabilities).
triggers: std.ArrayList(u8) = .empty,
sig_triggers: std.ArrayList(u8) = .empty,
/// The server formats whole documents / ranges.
can_format: bool = false,
can_format_range: bool = false,
can_implement: bool = false,
can_inlay: bool = false,
/// The server offers code lens (and fills them in on request).
can_lens: bool = false,
can_resolve_lens: bool = false,
can_resolve_action: bool = false,
can_code_action: bool = false,
can_resolve_completion: bool = false,
/// The server takes changes as edits (`textDocumentSync` 2), not whole texts.
incremental: bool = false,
/// The latest workspace-symbol request: answers to older ones are stale.
ws_request: i64 = -1,
sig_retriggers: std.ArrayList(u8) = .empty,
pending: std.AutoHashMapUnmanaged(i64, Pending) = .empty,
/// Titles of the server's work in progress, by notification key (owned).
progress_titles: std.AutoHashMapUnmanaged(u64, []u8) = .empty,
/// Open documents.
docs: std.AutoHashMapUnmanaged(*Buffer, Doc) = .empty,
/// Diagnostics by buffer-style path (relative to the cwd when inside it).
diagnostics: std.StringArrayHashMapUnmanaged([]Diagnostic) = .empty,
/// What the server said about the file as it is sent, and about the real
/// text when that differs (a shadow document); `diagnostics` is both, merged.
raw_main: std.StringArrayHashMapUnmanaged([]Diagnostic) = .empty,
/// Each document's diagnostics as the server last sent them (JSON, by
/// uri): handed back whole with a code-action request, since servers find
/// their fixes by a diagnostic's `code` and `data`, which we don't keep.
diag_json: std.StringArrayHashMapUnmanaged([]u8) = .empty,
raw_shadow: std.StringArrayHashMapUnmanaged([]Diagnostic) = .empty,

pub const Doc = struct {
    uri: []u8,
    version: i32,
    /// `Buffer.edit_version` last sent.
    synced: u64,
    /// The file is missing a closing bracket: the server is sent it closed
    /// (else it can't parse it, and loses types and errors from there on),
    /// and this is the bracket left open, for our own error.
    unclosed: ?struct { line: u32, col: u32, closer: u8 } = null,
    /// Lines the buffer really has (the server's copy may have an extra).
    real_lines: u32 = 0,
    /// The real text is also open under `shadowUri`, so its own syntax
    /// errors are reported too.
    shadow: bool = false,
    shadow_version: i32 = 0,
    /// The texts the server has (owned), for sending only what changed.
    sent: []u8 = &.{},
    shadow_sent: []u8 = &.{},

    fn deinit(d: *Doc, gpa: Allocator) void {
        gpa.free(d.uri);
        gpa.free(d.sent);
        gpa.free(d.shadow_sent);
    }
};

pub const Severity = enum(u8) { err = 1, warning = 2, info = 3, hint = 4 };

pub const Diagnostic = struct {
    line: u32,
    col: u32,
    end_line: u32,
    end_col: u32,
    severity: Severity,
    message: []u8,
};

pub const Pending = union(enum) {
    initialize,
    definition,
    references,
    hover,
    /// `SPC l y`: the hover is shown, and its type yanked.
    yank_type,
    rename,
    symbols,
    completion: struct { buffer: *Buffer, word_start: usize },
    /// A completion that was taken, sent back for the edits that go with
    /// it (its import line).
    completion_resolve: *Buffer,
    /// The selected completion, sent back for its signature and
    /// documentation: item `index` of list `serial`.
    completion_docs: struct { serial: u64, index: u32 },
    signature: *Buffer,
    format: struct { buffer: *Buffer, then_save: bool },
    implementation,
    /// Inlay hints for lines `first..last` of a buffer, as it was at `version`.
    inlay_hints: struct { buffer: *Buffer, version: u64, first: usize, last: usize },
    code_actions,
    /// A code action sent back for its edit (`codeAction/resolve`).
    code_action_resolve,
    /// `workspace/executeCommand`: the server answers with its own
    /// `workspace/applyEdit` request; this reply carries nothing.
    execute_command,
    workspace_symbols,
    /// The symbol tree of a file project symbols were found in (its path
    /// as the editor has it, owned).
    workspace_file: []u8,
    /// A source action asked for before saving (fix all, organize imports).
    save_action,
    save_action_resolve,
    /// Code lens for a buffer as it was at `version`, and one filled in.
    code_lens: struct { buffer: *Buffer, version: u64 },
    code_lens_resolve: struct { buffer: *Buffer, version: u64, line: u32 },
};

/// One edit of a WorkspaceEdit, by file (0-based positions).
pub const TextEdit = struct {
    path: []u8,
    start_line: u32,
    start_col: u32,
    end_line: u32,
    end_col: u32,
    text: []u8,
};

pub const Location = struct {
    path: []u8,
    line: u32,
    col: u32,
};

pub const Server = struct {
    /// Tree-sitter language names of the files it serves, each with its LSP
    /// `languageId` (for didOpen).
    languages: []const struct { []const u8, []const u8 },
    /// For messages.
    name: []const u8,
    command: []const []const u8,
    /// JSX in a `.js`/`.jsx` file is `javascriptreact` to the server.
    react_ids: bool = false,
    /// Runs beside a file's main server, for its diagnostics only (eslint).
    linter: bool = false,
    /// A linter runs only in projects with one of these files at the root.
    markers: []const []const u8 = &.{},
    /// Settings sent once it has started (`workspace/didChangeConfiguration`),
    /// as JSON.
    settings: ?[]const u8 = null,
    /// A notification that makes it check the project again, sent when a
    /// file of the project that isn't open here was changed by another
    /// program (Claude, git): rust-analyzer runs `cargo check` only when
    /// told of a save, and such a file is saved by nobody it hears from.
    outside_check: ?[]const u8 = null,
    /// Files that count for it besides those of its languages.
    outside_files: []const []const u8 = &.{},
    /// A Postgres server: started for a SQL file whose database (its
    /// `ZILE_DATABASE_URL`, the environment's or a `.env`'s) is Postgres, with
    /// that URL in its environment. Other SQL keeps the editor's own list.
    postgres: bool = false,
};

/// The built-in servers. One row per server; one server for a project
/// serves all of its languages.
const builtin_servers = [_]Server{
    .{ .languages = &.{.{ "zig", "zig" }}, .name = "zls", .command = &.{"zls"} },
    .{ .languages = &.{.{ "c", "c" }}, .name = "clangd", .command = &.{"clangd"} },
    .{ .languages = &.{.{ "rust", "rust" }}, .name = "rust-analyzer", .command = &.{"rust-analyzer"}, .outside_check = "rust-analyzer/runFlycheck", .outside_files = &.{"Cargo.toml"} },
    .{ .languages = &.{.{ "lua", "lua" }}, .name = "lua-language-server", .command = &.{"lua-language-server"} },
    .{ .languages = &.{.{ "go", "go" }}, .name = "gopls", .command = &.{"gopls"} },
    .{
        .languages = &.{.{ "python", "python" }},
        .name = "basedpyright",
        .command = &.{ "basedpyright-langserver", "--stdio" },
        // Real mistakes, not every missing type (its own default): a
        // project's pyproject.toml can still ask for more.
        .settings =
        \\{"basedpyright":{"analysis":{"typeCheckingMode":"standard","diagnosticMode":"openFilesOnly"}},"python":{}}
        ,
    },
    .{
        .languages = &.{ .{ "javascript", "javascript" }, .{ "typescript", "typescript" }, .{ "tsx", "typescriptreact" } },
        .name = "vtsls",
        .command = &.{ "vtsls", "--stdio" },
        .react_ids = true,
        // As the nvim config: reference and implementation counts (code
        // lens), function calls completed with their arguments.
        .settings =
        \\{"typescript":{"referencesCodeLens":{"enabled":true,"showOnAllFunctions":true},"implementationsCodeLens":{"enabled":true},"suggest":{"completeFunctionCalls":true}},
        \\ "javascript":{"referencesCodeLens":{"enabled":true,"showOnAllFunctions":true},"suggest":{"completeFunctionCalls":true}}}
        ,
    },
    .{ .languages = &.{.{ "sql", "sql" }}, .name = "postgres-language-server", .command = &.{ "postgres-language-server", "lsp-proxy" }, .postgres = true },
    .{ .languages = &.{.{ "html", "html" }}, .name = "html", .command = &.{ "vscode-html-language-server", "--stdio" } },
    .{ .languages = &.{.{ "css", "css" }}, .name = "css", .command = &.{ "vscode-css-language-server", "--stdio" } },
    .{ .languages = &.{.{ "dockerfile", "dockerfile" }}, .name = "docker-langserver", .command = &.{ "docker-langserver", "--stdio" } },
    .{
        .languages = &.{.{ "json", "json" }},
        .name = "json",
        .command = &.{ "vscode-json-language-server", "--stdio" },
        // The schemas the nvim config gives it: completion, hover and
        // checking for these files.
        .settings =
        \\{"json":{"validate":{"enable":true},"schemas":[
        \\{"fileMatch":["package.json"],"url":"https://json.schemastore.org/package.json"},
        \\{"fileMatch":["tsconfig.json","tsconfig.*.json"],"url":"https://json.schemastore.org/tsconfig.json"},
        \\{"fileMatch":["app.json","app.config.json"],"url":"https://www.schemastore.org/expo-53.0.0.json"},
        \\{"fileMatch":["eas.json"],"url":"https://raw.githubusercontent.com/expo/eas-cli/main/packages/eas-json/schema/eas.schema.json"}
        \\]}}
        ,
    },
    .{
        .languages = &.{ .{ "javascript", "javascript" }, .{ "typescript", "typescript" }, .{ "tsx", "typescriptreact" } },
        .name = "eslint",
        .command = &.{ "vscode-eslint-language-server", "--stdio" },
        .react_ids = true,
        .linter = true,
        .markers = &.{
            "eslint.config.js", "eslint.config.mjs", "eslint.config.cjs", "eslint.config.ts", ".eslintrc",
            ".eslintrc.js",     ".eslintrc.cjs",     ".eslintrc.json",    ".eslintrc.yml",    ".eslintrc.yaml",
        },
    },
};

/// Every server: the built-in ones, then the config's (`config.zig`),
/// which win for their languages.
pub const max_servers = 48;
var server_buf: [max_servers]Server = blk: {
    var b: [max_servers]Server = undefined;
    for (builtin_servers, 0..) |srv, i| b[i] = srv;
    break :blk b;
};
pub var servers: []const Server = server_buf[0..builtin_servers.len];

/// Adds a server (from the config), before any has started.
pub fn addServer(srv: Server) error{TooManyServers}!void {
    if (servers.len == max_servers) return error.TooManyServers;
    server_buf[servers.len] = srv;
    servers = server_buf[0 .. servers.len + 1];
}

/// The server for a buffer's language, if any (index into `servers`).
pub fn serverFor(b: *const Buffer) ?usize {
    // The last one for the language: the config's over a built-in one.
    var i = servers.len;
    while (i > 0) {
        i -= 1;
        if (!servers[i].linter and serves(i, b)) return i;
    }
    return null;
}

/// Whether server `index` is for `b`'s language (main server or linter).
pub fn serves(index: usize, b: *const Buffer) bool {
    const s = b.syntax orelse return false;
    const path = b.path orelse return false;
    // A shell server would check `.env` files as scripts.
    if (@import("../syntax/languages.zig").isEnvFile(path)) return false;
    for (servers[index].languages) |lang| if (std.mem.eql(u8, lang[0], s.lang.name)) return true;
    return false;
}

/// The `languageId` this server knows `b` by.
pub fn languageId(l: *const Lsp, b: *const Buffer) []const u8 {
    const name = if (b.syntax) |s| s.lang.name else "";
    const srv = l.server();
    if (srv.react_ids and std.mem.eql(u8, name, "javascript")) {
        if (b.path) |p| if (std.mem.endsWith(u8, p, ".jsx")) return "javascriptreact";
    }
    for (srv.languages) |lang| if (std.mem.eql(u8, lang[0], name)) return lang[1];
    return srv.languages[0][1];
}

pub fn server(l: *const Lsp) *const Server {
    return &servers[l.index];
}

/// Whether `b` belongs to this server: its language, in its project.
pub fn wants(l: *const Lsp, b: *const Buffer) bool {
    return serves(l.index, b) and std.mem.eql(u8, bufferRoot(b, l.cwd), l.root);
}

/// The project root a buffer's server works in.
pub fn bufferRoot(b: *const Buffer, cwd: []const u8) []const u8 {
    return if (b.project) |p| p.root else cwd;
}

pub fn isTrigger(l: *const Lsp, cp: u21) bool {
    return cp < 0x80 and std.mem.indexOfScalar(u8, l.triggers.items, @intCast(cp)) != null;
}

/// Characters that open signature help (`(`), and ones that update it while
/// open (`,`), from the server's capabilities.
pub fn isSignatureTrigger(l: *const Lsp, cp: u21, open: bool) bool {
    if (cp >= 0x80) return false;
    const c: u8 = @intCast(cp);
    if (std.mem.indexOfScalar(u8, l.sig_triggers.items, c) != null) return true;
    return open and std.mem.indexOfScalar(u8, l.sig_retriggers.items, c) != null;
}

/// Starts server `index` for the project at `root_path` (which must outlive
/// it). `database_url`: given to it as `DATABASE_URL` (a Postgres server's).
pub fn start(ed: *Editor, index: usize, root_path: []const u8, database_url: ?[]const u8) !*Lsp {
    const gpa = ed.gpa;
    const log = logPath(gpa, index);
    defer if (log) |p| gpa.free(p);
    // Our environment, with the database's URL in it.
    var env: ?std.process.Environ.Map = null;
    defer if (env) |*e| e.deinit();
    if (database_url) |url| if (ed.environ) |ours| {
        env = try ours.clone(gpa);
        try env.?.put("DATABASE_URL", url);
    };
    const client = try Client.start(gpa, ed.io, servers[index].command, ed.wake_fn, log, if (env) |*e| e else null);
    errdefer client.deinit();
    const l = try gpa.create(Lsp);
    l.* = .{ .gpa = gpa, .client = client, .index = index, .root = root_path, .cwd = ed.cwd };
    errdefer gpa.destroy(l);

    const root = try Client.uriFromPath(gpa, root_path);
    defer gpa.free(root);
    const id = try client.request("initialize", .{
        .rootUri = root,
        .workspaceFolders = &[_]struct { uri: []const u8, name: []const u8 }{.{ .uri = root, .name = std.fs.path.basename(root_path) }},
        .capabilities = .{
            .general = .{ .positionEncodings = &[_][]const u8{"utf-8"} },
            // Indexing and the like show as notifications.
            .window = .{ .workDoneProgress = true },
            .workspace = .{ .inlayHint = .{ .refreshSupport = true }, .codeLens = .{ .refreshSupport = true } },
            .textDocument = .{
                .inlayHint = .{ .dynamicRegistration = false },
                .codeLens = .{ .dynamicRegistration = false },
                .synchronization = .{ .didSave = true },
                // Snippets: function arguments arrive as placeholders.
                // Where a name is from (`labelDetails`), and the import that
                // comes with taking it (asked for when it is taken).
                .completion = .{ .completionItem = .{
                    .snippetSupport = true,
                    .labelDetailsSupport = true,
                    .resolveSupport = .{ .properties = &[_][]const u8{"additionalTextEdits"} },
                } },
                .signatureHelp = .{ .signatureInformation = .{
                    .documentationFormat = &[_][]const u8{ "plaintext", "markdown" },
                    .parameterInformation = .{ .labelOffsetSupport = true },
                    .activeParameterSupport = true,
                } },
                .hover = .{ .contentFormat = &[_][]const u8{ "plaintext", "markdown" } },
                .publishDiagnostics = .{ .relatedInformation = false, .dataSupport = true },
                // Actions come as actions (with their kind, and whether one
                // is the fix to prefer), their edits asked for when picked.
                .codeAction = .{
                    .dynamicRegistration = false,
                    .isPreferredSupport = true,
                    .dataSupport = true,
                    .resolveSupport = .{ .properties = &[_][]const u8{"edit"} },
                    .codeActionLiteralSupport = .{ .codeActionKind = .{ .valueSet = &[_][]const u8{
                        "",                 "quickfix",      "refactor", "refactor.extract",       "refactor.inline",
                        "refactor.rewrite", "refactor.move", "source",   "source.organizeImports", "source.fixAll",
                    } } },
                },
                .documentSymbol = .{ .hierarchicalDocumentSymbolSupport = true },
            },
        },
    });
    try l.pending.put(gpa, id, .initialize);
    return l;
}

/// `$XDG_CACHE_HOME/zile/lsp/<server>.log`: the server's error output from
/// its last start (none in tests). Caller frees.
pub fn logPath(gpa: Allocator, index: usize) ?[]u8 {
    if (@import("builtin").is_test) return null;
    var buf: [128]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "lsp/{s}.log", .{servers[index].name}) catch return null;
    return config.dir(gpa, .cache, name);
}

pub fn deinit(l: *Lsp) void {
    const gpa = l.gpa;
    l.client.deinit();
    l.triggers.deinit(gpa);
    l.sig_triggers.deinit(gpa);
    l.sig_retriggers.deinit(gpa);
    var pit = l.pending.valueIterator();
    while (pit.next()) |v| switch (v.*) {
        .workspace_file => |path| gpa.free(path),
        else => {},
    };
    l.pending.deinit(gpa);
    var titles = l.progress_titles.valueIterator();
    while (titles.next()) |t| gpa.free(t.*);
    l.progress_titles.deinit(gpa);
    var docs = l.docs.valueIterator();
    while (docs.next()) |d| d.deinit(gpa);
    l.docs.deinit(gpa);
    for (l.diagnostics.keys(), l.diagnostics.values()) |k, v| {
        gpa.free(k);
        freeDiagnostics(gpa, v);
    }
    l.diagnostics.deinit(gpa);
    for ([_]*std.StringArrayHashMapUnmanaged([]Diagnostic){ &l.raw_main, &l.raw_shadow }) |m| {
        for (m.keys(), m.values()) |k, v| {
            gpa.free(k);
            freeDiagnostics(gpa, v);
        }
        m.deinit(gpa);
    }
    for (l.diag_json.keys(), l.diag_json.values()) |k, v| {
        gpa.free(k);
        gpa.free(v);
    }
    l.diag_json.deinit(gpa);
    gpa.destroy(l);
}

pub fn freeDiagnostics(gpa: Allocator, list: []Diagnostic) void {
    for (list) |d| gpa.free(d.message);
    gpa.free(list);
}

/// By line, the most severe first within a line: how every list of
/// diagnostics is kept.
pub fn sortDiagnostics(list: []Diagnostic) void {
    std.mem.sort(Diagnostic, list, {}, struct {
        fn lessThan(_: void, a: Diagnostic, b: Diagnostic) bool {
            return if (a.line != b.line) a.line < b.line else @backingInt(a.severity) < @backingInt(b.severity);
        }
    }.lessThan);
}

/// The diagnostics on `line` in a sorted list.
pub fn diagnosticsOnLine(list: []const Diagnostic, line: usize) []const Diagnostic {
    const Cmp = struct {
        fn order(l: usize, d: Diagnostic) std.math.Order {
            return std.math.order(l, d.line);
        }
    };
    const lo = std.sort.lowerBound(Diagnostic, list, line, Cmp.order);
    const hi = std.sort.upperBound(Diagnostic, list, line, Cmp.order);
    return list[lo..hi];
}

pub fn diagnosticsFor(l: *const Lsp, path: []const u8) []const Diagnostic {
    return l.diagnostics.get(path) orelse &.{};
}

// ---------------------------------------------------------------------------
// Document sync

/// Opens new documents and sends what changed in the others.
pub fn sync(l: *Lsp, ed: *Editor) !void {
    for (ed.buffers.items) |b| {
        if (!l.wants(b)) continue;
        if (l.docs.getPtr(b)) |doc| {
            if (doc.synced == b.edit_version) continue;
            doc.version += 1;
            doc.synced = b.edit_version;
            try l.sendChange(doc.uri, doc.version, &doc.sent, try serverText(l.gpa, b, doc));
            try l.syncShadow(b, doc);
        } else {
            const abs = try ed.absolutePath(b.path.?);
            defer l.gpa.free(abs);
            var doc: Doc = .{ .uri = try Client.uriFromPath(l.gpa, abs), .version = 1, .synced = b.edit_version };
            {
                // Until the map has it.
                errdefer doc.deinit(l.gpa);
                doc.sent = try serverText(l.gpa, b, &doc);
                try l.docs.put(l.gpa, b, doc);
            }
            try l.syncShadow(b, l.docs.getPtr(b).?);
            try l.client.notify("textDocument/didOpen", .{
                .textDocument = .{ .uri = doc.uri, .languageId = l.languageId(b), .version = 1, .text = doc.sent },
            });
        }
    }
}

pub const shadow_prefix = "zile-real-";

/// The URI the real text is opened under: the same folder (so imports
/// resolve), the name prefixed.
fn shadowUri(gpa: Allocator, uri: []const u8) ![]u8 {
    const slash = (std.mem.lastIndexOfScalar(u8, uri, '/') orelse return error.OutOfMemory) + 1;
    return std.mem.concat(gpa, u8, &.{ uri[0..slash], shadow_prefix, uri[slash..] });
}

/// Keeps the shadow document in step: open while the file is missing a
/// bracket, closed once it isn't.
fn syncShadow(l: *Lsp, b: *Buffer, doc: *Doc) !void {
    if (doc.unclosed == null) {
        if (!doc.shadow) return;
        doc.shadow = false;
        l.gpa.free(doc.shadow_sent);
        doc.shadow_sent = &.{};
        const uri = try shadowUri(l.gpa, doc.uri);
        defer l.gpa.free(uri);
        try l.client.notify("textDocument/didClose", .{ .textDocument = .{ .uri = uri } });
        return;
    }
    const uri = try shadowUri(l.gpa, doc.uri);
    defer l.gpa.free(uri);
    const text = try fullText(l.gpa, b);
    doc.shadow_version += 1;
    if (doc.shadow) return l.sendChange(uri, doc.shadow_version, &doc.shadow_sent, text);
    l.gpa.free(doc.shadow_sent);
    doc.shadow_sent = text;
    doc.shadow = true;
    try l.client.notify("textDocument/didOpen", .{
        .textDocument = .{ .uri = uri, .languageId = l.languageId(b), .version = doc.shadow_version, .text = text },
    });
}

/// Tells the server document `uri` is now `text` (taken), and keeps that as
/// `sent.*`, the text it had: only the part between what the two start and
/// end with goes, when the server takes edits.
fn sendChange(l: *Lsp, uri: []const u8, version: i32, sent: *[]u8, text: []u8) !void {
    // Not sent: the server still has the old text.
    errdefer l.gpa.free(text);
    const id = .{ .uri = uri, .version = version };
    if (l.incremental) try l.client.notify("textDocument/didChange", .{
        .textDocument = id,
        .contentChanges = &[_]text_change.Change{text_change.between(sent.*, text)},
    }) else try l.client.notify("textDocument/didChange", .{
        .textDocument = id,
        .contentChanges = &[_]struct { text: []const u8 }{.{ .text = text }},
    });
    l.gpa.free(sent.*);
    sent.* = text;
}

/// What the server is sent: the document, closed at the end if it is
/// missing brackets (`doc` notes which one is left open).
fn serverText(gpa: Allocator, b: *const Buffer, doc: *Doc) ![]u8 {
    const body = b.text.slice(0, b.text.len());
    doc.real_lines = @intCast(b.text.lineOf(body.len) + 1);
    doc.unclosed = null;
    // Markup is prose as much as code: a `(` in a sentence is no mistake.
    if (b.syntax) |syn| if (std.mem.eql(u8, syn.lang.name, "html")) return fullText(gpa, b);
    const r = try balance.scan(gpa, body);
    defer gpa.free(r.closers);
    if (r.closers.len == 0) return fullText(gpa, b);
    const open = b.text.lineStart(b.text.lineOf(r.innermost));
    doc.unclosed = .{
        .line = @intCast(b.text.lineOf(r.innermost)),
        .col = @intCast(r.innermost - open),
        .closer = r.closers[0],
    };
    return std.mem.concat(gpa, u8, &.{ body, "\n", r.closers, "\n" });
}

/// The document as the server should see it (with the final newline).
fn fullText(gpa: Allocator, b: *const Buffer) ![]u8 {
    const body = b.text.slice(0, b.text.len());
    return std.mem.concat(gpa, u8, &.{ body, if (b.final_newline and body.len > 0) "\n" else "" });
}

/// A file of the project that isn't open here was changed by another
/// program: the server checks the project again, if it has to be told
/// (`Server.outside_check`). Whether `path` (absolute) was one that counts.
pub fn outsideChange(l: *Lsp, path: []const u8) bool {
    const s = l.server();
    const method = s.outside_check orelse return false;
    if (!(path.len > l.root.len + 1 and std.mem.startsWith(u8, path, l.root) and path[l.root.len] == '/')) return false;
    const base = std.fs.path.basename(path);
    const counts = for (s.outside_files) |f| {
        if (std.mem.eql(u8, f, base)) break true;
    } else if (@import("../syntax/languages.zig").forPath(path)) |lang| for (s.languages) |x| {
        if (std.mem.eql(u8, x[0], lang.name)) break true;
    } else false else false;
    if (!counts) return false;
    l.client.notify(method, .{ .textDocument = @as(?u8, null) }) catch {};
    return true;
}

pub fn didSave(l: *Lsp, b: *Buffer) void {
    const doc = l.docs.get(b) orelse return;
    l.client.notify("textDocument/didSave", .{ .textDocument = .{ .uri = doc.uri } }) catch {};
}

/// Call before a buffer is destroyed or reused for another file.
pub fn closeBuffer(l: *Lsp, b: *Buffer) void {
    var doc = l.docs.fetchRemove(b) orelse return;
    defer doc.value.deinit(l.gpa);
    l.client.notify("textDocument/didClose", .{ .textDocument = .{ .uri = doc.value.uri } }) catch {};
    if (doc.value.shadow) if (shadowUri(l.gpa, doc.value.uri)) |su| {
        defer l.gpa.free(su);
        l.client.notify("textDocument/didClose", .{ .textDocument = .{ .uri = su } }) catch {};
    } else |_| {};
    // A completion for this buffer can no longer be applied.
    var stale: ?i64 = null;
    var it = l.pending.iterator();
    while (it.next()) |e| switch (e.value_ptr.*) {
        .completion => |cp| if (cp.buffer == b) {
            stale = e.key_ptr.*;
        },
        .signature => |sb| if (sb == b) {
            stale = e.key_ptr.*;
        },
        .format => |f| if (f.buffer == b) {
            stale = e.key_ptr.*;
        },
        else => {},
    };
    if (stale) |k| _ = l.pending.remove(k);
}

// ---------------------------------------------------------------------------
// Requests

fn position(ed: *Editor) struct { line: usize, character: usize } {
    const t = ed.text();
    const line = ed.cursorLine();
    return .{ .line = line, .character = ed.view.cursor - t.lineStart(line) };
}

fn docUri(l: *Lsp, ed: *Editor) ?[]const u8 {
    const doc = l.docs.get(ed.buffer) orelse {
        ed.setMessage(.err, "no language server for this file", .{});
        return null;
    };
    return doc.uri;
}

pub fn requestDefinition(l: *Lsp, ed: *Editor) !void {
    const uri = l.docUri(ed) orelse return;
    const id = try l.client.request("textDocument/definition", .{ .textDocument = .{ .uri = uri }, .position = position(ed) });
    try l.pending.put(l.gpa, id, .definition);
}

/// Asks for the inlay hints of lines `first..last` of `b` (type and
/// parameter labels). The answer replaces the hints in that range.
pub fn requestInlayHints(l: *Lsp, ed: *Editor, b: *Buffer, first: usize, last: usize) !void {
    _ = ed;
    const doc = l.docs.get(b) orelse return;
    // Only once the server has the text these lines are of.
    if (doc.synced != b.edit_version) return;
    const id = try l.client.request("textDocument/inlayHint", .{
        .textDocument = .{ .uri = doc.uri },
        .range = .{ .start = .{ .line = first, .character = 0 }, .end = .{ .line = last + 1, .character = 0 } },
    });
    b.hint_pending = true;
    try l.pending.put(l.gpa, id, .{ .inlay_hints = .{ .buffer = b, .version = b.edit_version, .first = first, .last = last } });
}

/// The code lens of `b` (its text as the server has it).
pub fn requestCodeLens(l: *Lsp, b: *Buffer) !void {
    const doc = l.docs.get(b) orelse return;
    if (doc.synced != b.edit_version) return;
    const id = try l.client.request("textDocument/codeLens", .{ .textDocument = .{ .uri = doc.uri } });
    b.lens_pending = true;
    b.lens_version = b.edit_version;
    try l.pending.put(l.gpa, id, .{ .code_lens = .{ .buffer = b, .version = b.edit_version } });
}

/// The hints of an inlay-hint answer, as labels at byte offsets of `t`. A
/// label is a string or a list of parts (their texts joined); padding the
/// server asks for becomes a space. The caller owns the texts.
pub fn parseInlayHints(gpa: Allocator, t: *const Text, result: std.json.Value, out: *std.ArrayList(Buffer.Hint)) !void {
    if (result != .array) return;
    for (result.array.items) |item| {
        const from = field(item, "position") orelse continue;
        const line: usize = @intCast(@max(int(field(from, "line")) orelse continue, 0));
        if (line >= t.lineCount()) continue;
        const col: usize = @intCast(@max(int(field(from, "character")) orelse 0, 0));
        const pos = t.lineStart(line) + @min(col, t.lineLen(line));
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(gpa);
        const pad_left = if (field(item, "paddingLeft")) |p| p == .bool and p.bool else false;
        const pad_right = if (field(item, "paddingRight")) |p| p == .bool and p.bool else false;
        if (pad_left) try text.append(gpa, ' ');
        const label = field(item, "label") orelse continue;
        switch (label) {
            .string => |s| try text.appendSlice(gpa, s),
            .array => |parts| for (parts.items) |part| {
                try text.appendSlice(gpa, str(field(part, "value")) orelse "");
            },
            else => {},
        }
        // Nothing to show (padding alone doesn't count).
        if (text.items.len == @intFromBool(pad_left)) {
            text.deinit(gpa);
            continue;
        }
        if (pad_right) try text.append(gpa, ' ');
        // A hint is one line; whatever a label says, it doesn't break it.
        for (text.items) |*c| if (c.* == '\n' or c.* == '\r' or c.* == '\t') {
            c.* = ' ';
        };
        try out.append(gpa, .{ .pos = pos, .text = try text.toOwnedSlice(gpa) });
    }
}

/// Implementations of the symbol at the cursor; a server without them
/// gets asked for the definition instead.
pub fn requestImplementation(l: *Lsp, ed: *Editor) !void {
    if (!l.can_implement) {
        ed.setMessage(.info, "{s} has no implementations: going to the definition", .{l.server().name});
        return l.requestDefinition(ed);
    }
    const uri = l.docUri(ed) orelse return;
    const id = try l.client.request("textDocument/implementation", .{ .textDocument = .{ .uri = uri }, .position = position(ed) });
    try l.pending.put(l.gpa, id, .implementation);
}

/// Fixes and refactors for lines `first..last` (inclusive) of the buffer.
pub fn requestCodeActions(l: *Lsp, ed: *Editor, first: usize, last: usize) !void {
    const doc = l.docs.get(ed.buffer) orelse return error.NotOpen;
    try l.sync(ed);
    const t = ed.text();
    const Pos = struct { line: usize, character: usize };
    const Range = struct { start: Pos, end: Pos };
    // The diagnostics on those lines go along, as the server sent them
    // (with their `code` and `data`): its fixes are found by those.
    var arena: std.heap.ArenaAllocator = .init(l.gpa);
    defer arena.deinit();
    var diags: std.json.Array = .init(arena.allocator());
    if (l.diag_json.get(doc.uri)) |json| {
        const all = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{}) catch std.json.Value.null;
        if (all == .array) for (all.array.items) |d| {
            const range = field(d, "range");
            const from = int(field(field(range, "start"), "line")) orelse continue;
            const to = int(field(field(range, "end"), "line")) orelse from;
            if (to < first or from > last) continue;
            try diags.append(d);
        };
    }
    const id = try l.client.request("textDocument/codeAction", .{
        .textDocument = .{ .uri = doc.uri },
        .range = Range{ .start = .{ .line = first, .character = 0 }, .end = .{ .line = last, .character = t.lineLen(@min(last, t.lineCount() - 1)) } },
        // (1: asked for, not offered in passing.)
        .context = .{ .diagnostics = std.json.Value{ .array = diags }, .triggerKind = 1 },
    });
    try l.pending.put(l.gpa, id, .code_actions);
}

/// Before saving `b`: the whole-file action of `kind` (`source.fixAll.eslint`,
/// `source.organizeImports`); the answer moves the editor's save on.
pub fn requestSourceAction(l: *Lsp, ed: *Editor, b: *Buffer, kind: []const u8) !void {
    const doc = l.docs.get(b) orelse return error.NotOpen;
    try l.sync(ed);
    const Pos = struct { line: usize, character: usize };
    const last = b.text.lineCount() - 1;
    const id = try l.client.request("textDocument/codeAction", .{
        .textDocument = .{ .uri = doc.uri },
        .range = .{ .start = Pos{ .line = 0, .character = 0 }, .end = Pos{ .line = last, .character = b.text.lineLen(last) } },
        .context = .{ .diagnostics = &[_]u8{}, .only = &[_][]const u8{kind} },
    });
    try l.pending.put(l.gpa, id, .save_action);
}

/// Carries out a code action (its JSON as the server sent it): applies its
/// edit, asking the server for it first if it came without one, then runs
/// its command.
pub fn applyCodeAction(l: *Lsp, ed: *Editor, json: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, l.gpa, json, .{});
    defer parsed.deinit();
    const action = parsed.value;
    const has_edit = field(action, "edit") != null;
    // A bare Command has its name where an action has a command object.
    const is_command = str(field(action, "command")) != null;
    if (!has_edit and !is_command and l.can_resolve_action) {
        const id = try l.client.request("codeAction/resolve", action);
        return l.pending.put(l.gpa, id, .code_action_resolve);
    }
    try responses.finishCodeAction(l, ed, action);
}

/// Symbols matching `query` across the project (answered into the editor's
/// workspace-symbol list; only the latest request counts).
pub fn requestWorkspaceSymbols(l: *Lsp, query: []const u8) !void {
    const id = try l.client.request("workspace/symbol", .{ .query = query });
    l.ws_request = id;
    try l.pending.put(l.gpa, id, .workspace_symbols);
}

/// The symbol tree of the file at `abs` (`path` as the editor has it): to
/// name the project symbols found there as its own list does.
pub fn requestWorkspaceFile(l: *Lsp, abs: []const u8, path: []const u8) !void {
    const uri = try Client.uriFromPath(l.gpa, abs);
    defer l.gpa.free(uri);
    const owned = try l.gpa.dupe(u8, path);
    errdefer l.gpa.free(owned);
    const id = try l.client.request("textDocument/documentSymbol", .{ .textDocument = .{ .uri = uri } });
    try l.pending.put(l.gpa, id, .{ .workspace_file = owned });
}

pub fn requestReferences(l: *Lsp, ed: *Editor) !void {
    const uri = l.docUri(ed) orelse return;
    const id = try l.client.request("textDocument/references", .{
        .textDocument = .{ .uri = uri },
        .position = position(ed),
        .context = .{ .includeDeclaration = true },
    });
    try l.pending.put(l.gpa, id, .references);
}

pub fn requestHover(l: *Lsp, ed: *Editor) !void {
    const uri = l.docUri(ed) orelse return;
    const id = try l.client.request("textDocument/hover", .{ .textDocument = .{ .uri = uri }, .position = position(ed) });
    try l.pending.put(l.gpa, id, .hover);
}

/// `SPC l y`: the hover of what the cursor is on, for the type in it.
pub fn requestTypeYank(l: *Lsp, ed: *Editor) !void {
    const uri = l.docUri(ed) orelse return;
    const id = try l.client.request("textDocument/hover", .{ .textDocument = .{ .uri = uri }, .position = position(ed) });
    try l.pending.put(l.gpa, id, .yank_type);
}

pub fn requestSymbols(l: *Lsp, ed: *Editor) !void {
    const uri = l.docUri(ed) orelse return;
    try l.sync(ed);
    const id = try l.client.request("textDocument/documentSymbol", .{ .textDocument = .{ .uri = uri } });
    try l.pending.put(l.gpa, id, .symbols);
}

pub fn requestRename(l: *Lsp, ed: *Editor, pos: usize, new_name: []const u8) !void {
    const uri = l.docUri(ed) orelse return;
    try l.sync(ed);
    const t = ed.text();
    const line = t.lineOf(pos);
    const id = try l.client.request("textDocument/rename", .{
        .textDocument = .{ .uri = uri },
        .position = .{ .line = line, .character = pos - t.lineStart(line) },
        .newName = new_name,
    });
    try l.pending.put(l.gpa, id, .rename);
}

/// Asks for the current buffer's formatting (lines `range`, inclusive, if
/// given and supported). `then_save`: save once it's applied.
pub fn requestFormat(l: *Lsp, ed: *Editor, range: ?[2]usize, then_save: bool) !void {
    const doc = l.docs.get(ed.buffer) orelse return error.NotOpen;
    try l.sync(ed);
    const options = .{ .tabSize = indenting.indentWidth(ed), .insertSpaces = !indenting.usesTabs(ed) };
    const id = if (range != null and l.can_format_range)
        try l.client.request("textDocument/rangeFormatting", .{
            .textDocument = .{ .uri = doc.uri },
            .range = .{ .start = .{ .line = range.?[0], .character = 0 }, .end = .{ .line = range.?[1] + 1, .character = 0 } },
            .options = options,
        })
    else
        try l.client.request("textDocument/formatting", .{ .textDocument = .{ .uri = doc.uri }, .options = options });
    try l.pending.put(l.gpa, id, .{ .format = .{ .buffer = ed.buffer, .then_save = then_save } });
}

/// Asks what call the cursor is in, and which argument.
pub fn requestSignature(l: *Lsp, ed: *Editor) !void {
    const doc = l.docs.get(ed.buffer) orelse return;
    try l.sync(ed);
    const id = try l.client.request("textDocument/signatureHelp", .{ .textDocument = .{ .uri = doc.uri }, .position = position(ed) });
    try l.pending.put(l.gpa, id, .{ .signature = ed.buffer });
}

pub fn requestCompletion(l: *Lsp, ed: *Editor, word_start: usize) !void {
    const doc = l.docs.get(ed.buffer) orelse return;
    // Send pending edits first so the server sees what was just typed.
    try l.sync(ed);
    const id = try l.client.request("textDocument/completion", .{ .textDocument = .{ .uri = doc.uri }, .position = position(ed) });
    try l.pending.put(l.gpa, id, .{ .completion = .{ .buffer = ed.buffer, .word_start = word_start } });
}

/// The selected completion (`item`, as the server sent it) is asked about:
/// its signature and documentation, for beside the list.
pub fn requestCompletionDocs(l: *Lsp, item: []const u8, serial: u64, index: u32) !void {
    if (!l.can_resolve_completion) return;
    var parsed = try std.json.parseFromSlice(std.json.Value, l.gpa, item, .{});
    defer parsed.deinit();
    const id = try l.client.request("completionItem/resolve", parsed.value);
    try l.pending.put(l.gpa, id, .{ .completion_docs = .{ .serial = serial, .index = index } });
}

/// A completion was taken that brings something with it: its edits are
/// applied if it has them, else the server is asked for them (`item` is the
/// completion item as it sent it).
pub fn completionTaken(l: *Lsp, ed: *Editor, item: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, l.gpa, item, .{});
    defer parsed.deinit();
    if (field(parsed.value, "additionalTextEdits")) |edits| {
        if (edits == .array and edits.array.items.len > 0) return completion_ops.applyAdditionalEdits(ed, edits);
    }
    if (!l.can_resolve_completion) return;
    // (After our edit: the server answers about the text as it is now.)
    try l.sync(ed);
    const id = try l.client.request("completionItem/resolve", parsed.value);
    try l.pending.put(l.gpa, id, .{ .completion_resolve = ed.buffer });
}

// ---------------------------------------------------------------------------
// Incoming messages

/// Handles everything the server sent. Returns false if the server is gone.
pub fn poll(l: *Lsp, ed: *Editor) bool {
    var msgs: std.ArrayList([]u8) = .empty;
    defer msgs.deinit(l.gpa);
    const alive = l.client.takeMessages(&msgs);
    for (msgs.items) |body| {
        defer l.gpa.free(body);
        var parsed = std.json.parseFromSlice(std.json.Value, l.gpa, body, .{}) catch continue;
        defer parsed.deinit();
        responses.dispatch(l, ed, parsed.value) catch |err| ed.setMessage(.err, "lsp: {s}", .{@errorName(err)});
    }
    return alive;
}

pub fn field(v: ?std.json.Value, name: []const u8) ?std.json.Value {
    const val = v orelse return null;
    if (val != .object) return null;
    return val.object.get(name);
}

pub fn str(v: ?std.json.Value) ?[]const u8 {
    const val = v orelse return null;
    return if (val == .string) val.string else null;
}

pub fn int(v: ?std.json.Value) ?i64 {
    const val = v orelse return null;
    return if (val == .integer) val.integer else null;
}
