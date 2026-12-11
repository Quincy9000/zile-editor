//! What a picker's rows do: accepting one, its action menu, opening it somewhere.

const std = @import("std");
const Picker = @import("../picker/Picker.zig");
const sources = @import("../picker/sources.zig");
const window_ops = @import("window_ops.zig");
const jumplist = @import("jumplist.zig");
const Editor = @import("../Editor.zig");
const picker_query = @import("picker_query.zig");
const row_model = @import("row_model.zig");
const Windows = @import("../core/Windows.zig");

/// Where a picker opens its choice: this window, or a new split on a side.
pub const OpenTarget = enum {
    here,
    right,
    below,
    left,
    above,

    pub fn dir(t: OpenTarget) ?Windows.Dir {
        return switch (t) {
            .here => null,
            .right => .right,
            .below => .down,
            .left => .left,
            .above => .up,
        };
    }
};

/// `dd` in the buffer picker: its `x` (closes the selected buffer, staying
/// in the list).
pub fn pickerKillBuffer(ed: *Editor) !void {
    const p = ed.picker orelse return;
    for (sources.itemActions(p.kind)) |*a| if (a.key == 'x') return picker_query.runPickerAction(ed, p, a);
}

/// The errors list (`SPC x`): moving through the rows takes the window to
/// each one's place, the list staying open. Not before a row is moved to
/// (opening it moves nothing), and not over a selection, which stays as it
/// is. (A run's errors and the saved list stay put until Enter.)
pub fn followSelection(ed: *Editor, p: *Picker) void {
    if (p.kind != .diagnostics) return;
    if (!p.chosen or ed.picker_visual != null) return;
    const row = p.snap.slice();
    if (p.selected >= row.len) return;
    const index = row[p.selected].index;
    if (p.follow_for == index) return;
    p.follow_for = index;
    const loc = (sources.location(p.kind, ed, p.shown.items.get(index).*) catch return) orelse return;
    defer ed.gpa.free(loc.path);
    if (p.follow_origin == null) p.follow_origin = .{ .window = ed.window, .buffer = ed.buffer, .cursor = ed.view.cursor, .top = ed.view.top };
    const mode = ed.mode;
    defer if (ed.picker == p) {
        ed.mode = mode;
    };
    ed.moveTo(loc.path, loc.line, loc.col) catch return;
    centerCursor(ed);
}

/// The picker closes: the window goes back to where it was before the
/// list moved it (Enter jumps from there, so `C-o` comes back to it).
pub fn unfollow(ed: *Editor, p: *Picker) void {
    const o = p.follow_origin orelse return;
    p.follow_origin = null;
    if (@as(*anyopaque, ed.window) != o.window) return;
    for (ed.buffers.items) |b| if (@as(*anyopaque, b) == o.buffer) {
        ed.switchTo(b);
        if (ed.buffer != b) return;
        ed.setCursor(@min(o.cursor, ed.text().len()));
        ed.view.top = o.top;
        return;
    };
}

/// Accepts the selected row: closes the picker, then acts on the choice
/// (which may open another picker).
pub fn acceptPicker(ed: *Editor) !void {
    return acceptPickerAs(ed, .here);
}

/// Ctrl-Enter: the picker's other way to accept, if it has one (the
/// runner: run the command under the debugger).
pub fn acceptPickerAlt(ed: *Editor) !void {
    const p = ed.picker orelse return;
    const alt = sources.altAccept(p.kind) orelse return acceptPicker(ed);
    const choice = try p.choice();
    defer choice.deinit(ed.gpa);
    const row: []const u8 = switch (choice) {
        .none => return,
        .item => |c| c.item.text,
        .create => |c| c.query,
    };
    picker_query.closePicker(ed);
    try alt.run(ed, row);
}

/// Accepts the selection, opening it in `target` (<C-v>: a split to the
/// right, <C-s>: below).
pub fn acceptPickerAs(ed: *Editor, target: OpenTarget) !void {
    const p = ed.picker orelse return;
    if (!p.chosen) if (sources.acceptUnchosen(p.kind)) |run| {
        picker_query.closePicker(ed);
        return run(ed, null);
    };
    const choice = try p.choice();
    defer choice.deinit(ed.gpa);
    // The toggles: flip the row, list them again with the new states.
    if (sources.staysOpen(p.kind)) {
        switch (choice) {
            .item => |c| try sources.accept(c.kind, ed, c.item),
            else => {},
        }
        if (ed.picker == p) try p.refill();
        return;
    }
    // Nothing to pick where typed text is a new one (the runner, empty):
    // Enter starts typing it.
    if (choice == .none and sources.createFirst(p.kind) and ed.mode == .picker_normal) {
        ed.mode = .picker;
        return;
    }
    const deferred = ed.deferred_target;
    ed.deferred_target = null;
    Editor.stepping.accepting(ed, p);
    picker_query.closePicker(ed);
    try runChoice(ed, choice, if (target == .here) deferred orelse .here else target);
}

/// Sources whose choices open something somewhere (files, places).
pub fn opensPlaces(kind: Picker.Kind) bool {
    return switch (kind) {
        .files, .buffers, .lines, .grep, .locations, .diagnostics, .symbols, .git_changes, .browse, .jumps, .run_errors, .projects, .recent, .frecent, .todos, .quickfix, .files_anywhere, .workspace_symbols, .marks => true,
        else => false,
    };
}

/// <Tab> in a picker: asks where to open the selection.
pub fn pickerOpenMenu(ed: *Editor) !void {
    const p = ed.picker orelse return;
    const has_actions = sources.itemActions(p.kind).len > 0;
    if (!opensPlaces(p.kind) and !has_actions) return;
    const choice = try p.choice();
    if (choice == .none and !has_actions) return;
    if (ed.pending_choice) |old| old.deinit(ed.gpa);
    ed.pending_choice = choice;
    ed.action_origin = p.kind;
    ed.action_query.clearRetainingCapacity();
    try ed.action_query.appendSlice(ed.gpa, p.query.items());
    picker_query.closePicker(ed);
    try ed.openPicker(.open_in, "");
}

/// The <Tab> menu ran action `i` of the picker it came from, on the row
/// waiting in `pending_choice`; one that keeps that picker open brings it
/// back.
pub fn runPendingAction(ed: *Editor, i: usize) !void {
    const origin = ed.action_origin orelse return;
    const list = sources.itemActions(origin);
    if (i >= list.len) return;
    const a = &list[i];
    const choice = ed.pending_choice orelse Picker.Choice.none;
    ed.pending_choice = null;
    defer choice.deinit(ed.gpa);
    const item: ?Picker.ItemsStore.Item = switch (choice) {
        .item => |c| c.item,
        else => null,
    };
    if (item == null and !a.any) return;
    if (a.stay) {
        // Its rows are needed (a buffer's index): reopen it, then act.
        const query = try ed.gpa.dupe(u8, ed.action_query.items);
        defer ed.gpa.free(query);
        try a.run(ed, item);
        try ed.openPicker(origin, query);
        if (ed.picker) |np| np.selected = 0;
        sources.selectAsked(ed);
        if (!sources.startsNormal(ed, origin)) ed.mode = .picker_normal;
        return;
    }
    try a.run(ed, item);
}

/// The "Open in..." menu picked `target` for the waiting choice.
pub fn openPendingIn(ed: *Editor, target: OpenTarget) !void {
    const choice = ed.pending_choice orelse return;
    ed.pending_choice = null;
    defer choice.deinit(ed.gpa);
    try runChoice(ed, choice, target);
}

pub fn runChoice(ed: *Editor, choice: Picker.Choice, target_in: OpenTarget) anyerror!void {
    const kind: ?Picker.Kind = switch (choice) {
        .none => null,
        .item => |c| c.kind,
        .create => |c| c.kind,
    };
    var target = target_in;
    if (kind) |k| {
        if (!opensPlaces(k)) target = .here;
        // A project opens into a split once a file is picked in it.
        if (k == .projects and target != .here) {
            ed.deferred_target = target;
            target = .here;
        }
        // Entering a folder in the explorer isn't opening anything yet.
        if (k == .browse and choice == .item and std.mem.endsWith(u8, choice.item.item.text, "/")) {
            if (target != .here) ed.deferred_target = target;
            target = .here;
        }
    }
    // Pickers that take you somewhere are jumps.
    if (kind) |k| switch (k) {
        .files, .buffers, .lines, .grep, .locations, .diagnostics, .symbols, .git_changes, .recent, .frecent, .todos, .files_anywhere, .files_global, .workspace_symbols => jumplist.pushJump(ed),
        // The explorer: a file opened is one (`;` comes back from it); a
        // folder gone into isn't.
        .browse => if (choice == .item and !std.mem.endsWith(u8, choice.item.item.text, "/")) jumplist.pushJump(ed),
        else => {},
    };
    if (target.dir()) |d| try window_ops.splitWindow(ed, d);
    switch (choice) {
        .none => {},
        .item => |c| try @import("../picker/sources.zig").accept(c.kind, ed, c.item),
        .create => |c| try @import("../picker/sources.zig").create(c.kind, ed, c.query),
    }
    // A picker that took you to a line shows it in the middle of the window,
    // with its surroundings (pickers that open a file leave its view as it was).
    if (choice == .item) switch (choice.item.kind) {
        .lines, .grep, .todos, .locations, .diagnostics, .symbols, .workspace_symbols, .jumps, .marks, .quickfix, .run_errors => centerCursor(ed),
        else => {},
    };
}

/// Scrolls so the cursor's row is in the middle of the window (`zz`).
pub fn centerCursor(ed: *Editor) void {
    row_model.setTop(ed, row_model.stepRows(ed, row_model.cursorRow(ed), -@as(isize, @intCast(ed.view.rows / 2))));
}

/// The wheel, where something over the code takes it: a picker goes
/// through its rows (its preview, under the pointer, scrolls), the SQL
/// results and find and replace move through theirs, the completion list
/// through its suggestions, a bottom panel under the pointer scrolls.
/// What is open over the code (a picker, the results, replace) takes the
/// wheel anywhere. True when it was taken (the code stays where it is).
pub fn wheel(ed: *Editor, x: f32, y: f32, lines: isize) bool {
    const hits = @import("../ui/hits.zig");
    const what: ?hits.Scroll = hits.scrollAt(x, y) orelse
        if (ed.picker != null) .picker_list else if (ed.db.grid != null) .grid else if (ed.replace != null and ed.search_prompt != null) .replace else null;
    if (what) |w| {
        if (lines != 0) scrollIn(ed, w, lines);
        return true;
    }
    return @import("claude_chat.zig").wheel(ed, x, y, lines) or @import("pads.zig").wheel(ed, x, y, lines);
}

/// One wheel step over `what` (`lines`: three a notch, up negative).
fn scrollIn(ed: *Editor, what: @import("../ui/hits.zig").Scroll, lines: isize) void {
    const step: isize = if (lines > 0) 1 else -1;
    switch (what) {
        .picker_list => if (ed.picker) |p| {
            p.sync();
            p.moveClamped(step);
        },
        .picker_preview => if (ed.picker) |p| p.scrollPreview(lines),
        .grid => if (ed.db.grid) |*g| {
            g.row = clampStep(g.row, lines, g.rows.len);
        },
        .replace => if (ed.replace) |r| {
            r.selected = clampStep(r.selected, step, r.matches().len);
        },
        .completion => if (@import("completion_ops.zig").completionShown(ed)) |c| {
            c.selected = clampStep(c.selected, step, c.shown.items.len);
        },
    }
}

/// `i` moved by `by`, kept in 0..n.
fn clampStep(i: usize, by: isize, n: usize) usize {
    if (n == 0) return 0;
    return @intCast(std.math.clamp(@as(isize, @intCast(i)) + by, 0, @as(isize, @intCast(n - 1))));
}
