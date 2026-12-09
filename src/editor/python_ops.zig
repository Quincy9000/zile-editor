//! Ctrl-Enter in a Python file: the SQL string at the cursor on the
//! project's database, else the script in the run popup.

const std = @import("std");
const Editor = @import("../Editor.zig");
const embedded = @import("../sql/embedded.zig");
const formatting = @import("formatting.zig");
const python_strings = @import("../syntax/python_strings.zig");
const run_popup = @import("run_popup.zig");
const sources = @import("../picker/sources.zig");
const sql = @import("../sql/sql.zig");

pub fn isPython(ed: *const Editor) bool {
    const syn = ed.buffer.syntax orelse return false;
    return std.mem.eql(u8, syn.lang.name, "python");
}

pub fn runHere(ed: *Editor) !void {
    if (ed.buffer.syntax) |*syn| switch (try python_strings.sqlAt(ed.gpa, syn, ed.text(), ed.view.cursor)) {
        .none => {},
        .built => return ed.setMessage(.info, "can't run this SQL here: the script puts it together", .{}),
        .sql => |found| {
            defer ed.gpa.free(found.text);
            const statement = sql.statementNear(found.text, found.at);
            if (embedded.cannotRun(statement)) |why| return ed.setMessage(.info, "can't run this SQL here: {s}", .{why});
            return run_popup.runStatement(ed, statement, false);
        },
    };
    const path = ed.buffer.path orelse return ed.setMessage(.info, "save the script first, then it can run", .{});
    const abs = try ed.absolutePath(path);
    defer ed.gpa.free(abs);
    const t = ed.text();
    const cmd = try scriptCommand(ed, abs, t.slice(0, t.len()));
    defer ed.gpa.free(cmd);
    try run_popup.startRun(ed, cmd);
}

/// The command that runs the script at `abs`: `uv run` when it lists its own
/// packages (`# /// script`) or is in a uv project, else its virtual
/// environment's Python (the nearest above it, up to the project's root),
/// else `python3`. Caller frees.
pub fn scriptCommand(ed: *Editor, abs: []const u8, text: []const u8) ![]u8 {
    const gpa = ed.gpa;
    const script = try shellQuoted(gpa, abs);
    defer gpa.free(script);
    const have_uv = sources.onPath(ed.io, "uv");
    if (have_uv and listsPackages(text)) return std.fmt.allocPrint(gpa, "uv run --script {s}", .{script});
    const root: []const u8 = if (ed.buffer.project) |p| p.root else "";
    var dir = std.fs.path.dirname(abs);
    while (dir) |d| : (dir = std.fs.path.dirname(d)) {
        if (have_uv and try has(ed, d, "uv.lock")) return std.fmt.allocPrint(gpa, "uv run {s}", .{script});
        for ([_][]const u8{ ".venv/bin/python", "venv/bin/python" }) |name| if (try has(ed, d, name)) {
            const python = try std.fs.path.join(gpa, &.{ d, name });
            defer gpa.free(python);
            const quoted = try shellQuoted(gpa, python);
            defer gpa.free(quoted);
            return std.fmt.allocPrint(gpa, "{s} {s}", .{ quoted, script });
        };
        if (d.len <= root.len or root.len == 0) break;
    }
    return std.fmt.allocPrint(gpa, "python3 {s}", .{script});
}

/// `# /// script`, on a line of its own: packages listed in the script
/// (PEP 723).
fn listsPackages(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (std.mem.eql(u8, std.mem.trimEnd(u8, line, " \t\r"), "# /// script")) return true;
    return false;
}

fn has(ed: *Editor, dir: []const u8, name: []const u8) !bool {
    const path = try std.fs.path.join(ed.gpa, &.{ dir, name });
    defer ed.gpa.free(path);
    return formatting.fileExists(ed, path);
}

/// `s` as one word of a shell command; as it is when it needs no quotes.
fn shellQuoted(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    for (s) |b| {
        if (!std.ascii.isAlphanumeric(b) and std.mem.indexOfScalar(u8, "/._-+", b) == null) break;
    } else return gpa.dupe(u8, s);
    const inner = try std.mem.replaceOwned(u8, gpa, s, "'", "'\\''");
    defer gpa.free(inner);
    return std.fmt.allocPrint(gpa, "'{s}'", .{inner});
}

test "shell words" {
    const gpa = std.testing.allocator;
    for ([_][2][]const u8{ .{ "/a/b.py", "/a/b.py" }, .{ "/a b/it's.py", "'/a b/it'\\''s.py'" } }) |case| {
        const got = try shellQuoted(gpa, case[0]);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(case[1], got);
    }
}
