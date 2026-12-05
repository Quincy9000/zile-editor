//! SQL buffers: completion from the schema, running queries, the result grid.

const std = @import("std");
const motions = @import("../core/motions.zig");
const keys = @import("../input/keys.zig");
const KeyEvent = keys.KeyEvent;
const ResultGrid = @import("../sql/ResultGrid.zig");
const sql = @import("../sql/sql.zig");
const inlay = @import("inlay.zig");
const completion_ops = @import("completion_ops.zig");
const after_typing = @import("after_typing.zig");
const Editor = @import("../Editor.zig");

pub fn isSql(ed: *const Editor) bool {
    const syn = ed.buffer.syntax orelse return false;
    return std.mem.eql(u8, syn.lang.name, "sql");
}

/// SQL completion, built here: keywords, the database's tables and columns
/// (after `name.` that table's columns), and the file's words.
pub fn sqlCompletion(ed: *Editor, start: usize) void {
    const t = ed.text();
    const tables: []const sql.Table = if (ed.db.schema) |sc| (if (sc.done.load(.acquire)) sc.tables else &.{}) else &.{};
    const json = sql.completionJson(ed.gpa, tables, t.slice(0, t.len()), start) catch return;
    defer ed.gpa.free(json);
    var parsed = std.json.parseFromSlice(std.json.Value, ed.gpa, json, .{}) catch return;
    defer parsed.deinit();
    completion_ops.showCompletion(ed, ed.buffer, start, parsed.value) catch |err| ed.failed("show the SQL completions", err);
}

/// Where the Postgres server answered with nothing: zile's own columns, if
/// this is a place for them (after `name.`; in `order by`, `group by`,
/// `having`, `returning`; in `insert into t (`). False if it has none
/// either, or this is a comment.
pub fn sqlFallback(ed: *Editor, start: usize) bool {
    const t = ed.text();
    const tables: []const sql.Table = if (ed.db.schema) |sc| (if (sc.done.load(.acquire)) sc.tables else &.{}) else &.{};
    if (tables.len == 0) return false;
    const line_start = t.lineStart(t.lineOf(start));
    if (std.mem.indexOf(u8, t.slice(line_start, start), "--") != null) return false;
    const json = sql.fallbackJson(ed.gpa, tables, t.slice(0, t.len()), start) catch return false;
    defer ed.gpa.free(json);
    var parsed = std.json.parseFromSlice(std.json.Value, ed.gpa, json, .{}) catch return false;
    defer parsed.deinit();
    const items = parsed.value.object.get("items") orelse return false;
    if (items != .array or items.array.items.len == 0) return false;
    completion_ops.showCompletion(ed, ed.buffer, start, parsed.value) catch return false;
    return true;
}

/// A statement's results arrived: its rows in the results picker; an error
/// in a box at the cursor (it points into the statement there).
pub fn tickSqlResults(ed: *Editor) void {
    const r = ed.db.results orelse return;
    if (ed.db.results_seen or !r.done.load(.acquire)) return;
    ed.db.results_seen = true;
    // Tables may have changed: completion reloads them.
    for ([_][]const u8{ "create", "alter", "drop", "rename" }) |w| {
        if (motions.indexOfFold(r.statement, 0, w) != null) {
            ed.db.fresh = false;
            ed.db.checked = null;
        }
    }
    if (r.failed) {
        if (ed.hover) |h| ed.gpa.free(h);
        ed.hover = ed.gpa.dupe(u8, r.err) catch null;
        return ed.setMessage(.err, "{s}", .{std.mem.sliceTo(r.err, '\n')});
    }
    if (r.columns.len == 0) return ed.setMessage(.info, "ran: no rows came back", .{});
    if (r.rows.len == 0) return ed.setMessage(.info, "0 rows", .{});
    // Not over what you're in the middle of (typing, another picker).
    if (ed.mode != .normal or ed.picker != null or ed.popup != null)
        return ed.setMessage(.info, "{d} row{s}: \"SQL results\" in the command picker shows them", .{ r.rows.len, if (r.rows.len == 1) "" else "s" });
    openGrid(ed) catch |err| ed.failed("show the SQL results", err);
}

pub fn openGrid(ed: *Editor) !void {
    const r = ed.db.results orelse return;
    closeGrid(ed);
    ed.db.grid = try ResultGrid.init(ed.gpa, r.columns, r.rows);
    ed.setMessage(.info, "{d} row{s}, {d} column{s}", .{ r.rows.len, if (r.rows.len == 1) "" else "s", r.columns.len, if (r.columns.len == 1) "" else "s" });
}

pub fn closeGrid(ed: *Editor) void {
    if (ed.db.grid) |*g| g.deinit();
    ed.db.grid = null;
}

/// Keys while the results grid is open: all of them are its.
pub fn gridKey(ed: *Editor, ev: KeyEvent) bool {
    const g = &(ed.db.grid orelse return false);
    const out = g.key(ev) catch return true;
    switch (out) {
        .stay => {},
        .close => closeGrid(ed),
        .not_found => ed.setMessage(.info, "not found: {s}", .{g.search.items}),
        .yank => |y| {
            defer ed.gpa.free(y.text);
            ed.registers.store(null, .yank, y.text, false) catch |err| ed.failed("copy", err);
            if (y.n == 1 and std.mem.eql(u8, y.what, "the cell")) {
                const name = if (g.col < g.columns.len) g.columns[g.col] else "the cell";
                ed.setMessage(.info, "yanked {s}", .{name});
            } else ed.setMessage(.info, "yanked {d} {s} (tabs between)", .{ y.n, y.what });
        },
        .table => {
            closeGrid(ed);
            inlay.openSqlTable(ed) catch |err| ed.failed("show the table", err);
        },
    }
    return true;
}

/// The command picker's "SQL results": the last statement's rows again.
pub fn showSqlResults(ed: *Editor) !void {
    const r = ed.db.results orelse return ed.setMessage(.info, "no SQL has run yet (Ctrl-Enter in a SQL file)", .{});
    if (!r.done.load(.acquire)) return ed.setMessage(.info, "the statement is still running", .{});
    if (r.failed) return ed.setMessage(.err, "{s}", .{std.mem.sliceTo(r.err, '\n')});
    if (r.rows.len == 0) return ed.setMessage(.info, "it returned no rows", .{});
    try openGrid(ed);
}

/// The schema for SQL completion: loaded (in the background) when a SQL
/// file is first shown, from the database it would run on; again after a
/// statement that changes tables has run.
pub fn tickSqlSchema(ed: *Editor) void {
    if (ed.db.reload and ed.runner.reported) {
        ed.db.reload = false;
        ed.db.checked = null;
    }
    if (!isSql(ed) or ed.db.checked == ed.buffer) return;
    // A load still running finishes first.
    if (ed.db.schema) |sc| if (!sc.done.load(.acquire)) return;
    ed.db.checked = ed.buffer;
    const folder = after_typing.fileFolder(ed) catch return;
    defer ed.gpa.free(folder);
    const found = sql.findUrl(ed.gpa, ed.io, folder, ed.cwd) orelse return;
    defer ed.gpa.free(found.url);
    defer ed.gpa.free(found.from);
    if (ed.db.schema) |sc| {
        if (std.mem.eql(u8, sc.url, found.url) and !sc.failed and ed.db.fresh) return;
        sc.destroy(ed.gpa);
        ed.db.schema = null;
    }
    ed.db.schema = sql.Schema.load(ed.gpa, ed.io, found.url, ed.wake_fn) catch null;
    ed.db.fresh = true;
}
