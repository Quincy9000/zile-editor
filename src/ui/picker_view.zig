//! Draws the picker, docked above the status line: the query line, the
//! result list (matched characters highlighted) and, when wide enough, a
//! preview pane. The other docked panels are drawn beside it
//! (`replace_view.zig`, `grid_view.zig`, `chat_view.zig`) with its `dock`.

const std = @import("std");
const rl = @import("raylib");
const Picker = @import("../picker/Picker.zig");
const sources = @import("../picker/sources.zig");
const Editor = @import("../Editor.zig");
const Engine = @import("../picker/Engine.zig");
const fuzzy = @import("../picker/fuzzy.zig");
const Font = @import("Font.zig");
const Theme = @import("Theme.zig");
const render = @import("render.zig");
const gfx = @import("gfx.zig");
const icons = @import("icons.zig");

const rect = render.rect;
const hits = @import("hits.zig");
const cells = render.cells;

/// Below this many columns the preview pane is hidden.
const preview_min_cols = 90;

/// Where pickers and prompts go: docked full width at the bottom, right
/// above the status line, like telescope's ivy layout; the code stays in
/// view above it. `want_rows` is clamped to what fits.
pub const Dock = struct { bx: f32, by: f32, bw: f32, bh: f32, cols: usize, rows: usize };

pub fn dock(font: *const Font, l: render.Layout, want_rows: usize) Dock {
    const ch = font.cell_h;
    const total_cols: usize = @intFromFloat(l.width / font.cell_w);
    const above: usize = @intFromFloat(l.status_y / ch); // rows above the status line
    const rows = @max(@min(want_rows, above -| 2), @min(above, 3));
    const bh = @as(f32, @floatFromInt(rows)) * ch;
    return .{ .bx = 0, .by = l.status_y - bh, .bw = l.width, .bh = bh, .cols = total_cols, .rows = rows };
}

/// The panel: its background and a line along its top.
pub fn drawPanel(theme: *const Theme, d: Dock) void {
    rect(d.bx, d.by, d.bw, d.bh, theme.popup_bg);
    rect(d.bx, d.by, d.bw, 1, theme.popup_border);
    // (A click in it stays in it; outside puts it away.)
    hits.hit(d.bx, d.by, d.bw, d.bh, .inside);
}

/// A list's height: about 45% of the window, 8 to 24 rows.
pub fn listRows(font: *const Font, l: render.Layout) usize {
    const above: usize = @intFromFloat(l.status_y / font.cell_h);
    return std.math.clamp(above * 45 / 100, 8, 24);
}

/// Where picker `p` goes, as tall as its kind wants.
fn pickerDock(p: *const Picker, font: *const Font, theme: *const Theme, l: render.Layout) Dock {
    const d = dock(font, l, listRows(font, l));
    const menu_rows = sources.rowKeys(p.kind).len;
    const fit = sources.fitRows(p.kind, p.ed);
    if (menu_rows == 0 and fit == null) return d;
    // The query line, the rows, the key bar.
    const bar: usize = if (actionBar(p)) actionBarLines(p, font, theme, d.bx, 0, d.cols, 0) else 0;
    const want = 1 + (fit orelse menu_rows) + bar;
    // A menu is as tall as its rows (when the window has room): no
    // scrolling to find a key. The windows no taller than they need.
    const other = if (fit != null) want < d.rows else want > d.rows;
    return if (other) dock(font, l, want) else d;
}

pub fn draw(p: *Picker, font: *const Font, theme: *const Theme, l: render.Layout) void {
    const cw = font.cell_w;
    const ch = font.cell_h;
    const d = pickerDock(p, font, theme, l);
    const box_cols = d.cols;
    const box_rows = d.rows;
    const bx = d.bx;
    const by = d.by;
    const bw = d.bw;
    const bh = d.bh;
    drawPanel(theme, d);
    // Clicks on it stay in it; the query line goes back to typing.
    hits.hit(bx, by, bw, bh, .inside);
    hits.hit(bx, by, bw, ch, .picker_query);

    drawQueryLine(p, font, theme, bx, by, box_cols);
    rect(bx, by + ch, bw, 1, theme.popup_border);

    const show_preview = box_cols >= preview_min_cols and sources.hasPreview(p.kind);
    const list_cols = if (show_preview) box_cols * 2 / 5 else box_cols;
    // The picker's actions along the bottom, when it has any.
    // As many lines as its keys need: a key that isn't shown isn't found.
    const bar: usize = if (actionBar(p)) @min(actionBarLines(p, font, theme, bx, 0, box_cols, 0), box_rows -| 4) else 0;
    const visible = box_rows - 1 - bar;
    drawList(p, font, theme, bx, by + ch, list_cols, visible);
    // The wheel: anywhere on the picker moves through its rows, but on the
    // preview, where it scrolls that.
    hits.scrollArea(bx, by, bw, bh, .picker_list);

    if (show_preview) {
        const px = bx + @as(f32, @floatFromInt(list_cols)) * cw;
        rect(px, by + ch, 1, @as(f32, @floatFromInt(visible)) * ch, theme.popup_border);
        drawPreview(p, font, theme, px + cw, by + ch, box_cols - list_cols - 2, visible);
        hits.scrollArea(px, by + ch, bx + bw - px, @as(f32, @floatFromInt(visible)) * ch, .picker_preview);
    }
    if (bar > 0) _ = actionBarLines(p, font, theme, bx, by + bh - @as(f32, @floatFromInt(bar)) * ch, box_cols, bar);
}

/// While `SPC w` is open: each window's number (the key that goes there) in
/// a box in its top right corner, yours in the cursor's colour. One that
/// would be behind the picker sits on the picker's top edge instead, left of
/// any box already there. 7 by 3 cells: about square, a cell being twice as
/// tall as wide.
pub fn drawWindowNumbers(p: *const Picker, font: *const Font, theme: *const Theme, l: render.Layout) void {
    const list = p.ed.window_list.items;
    if (list.len < 2) return;
    const cw = font.cell_w;
    const ch = font.cell_h;
    const bw = 7 * cw;
    const bh = 3 * ch;
    const lowest = @max(pickerDock(p, font, theme, l).by - bh, 0);
    var placed: [9][2]f32 = undefined;
    for (list[0..@min(list.len, placed.len)], 0..) |w, i| {
        var x = @max(@floor(w.rect.x + w.rect.w - bw), 0);
        const y = @min(w.rect.y, lowest);
        // Past every box it would cover (each step may meet another).
        var again = true;
        while (again) {
            again = false;
            for (placed[0..i]) |o| if (@abs(o[0] - x) < bw and @abs(o[1] - y) < bh) {
                x = o[0] - bw - cw;
                again = true;
            };
        }
        placed[i] = .{ x, y };
        rect(x, y, bw, bh, if (w == p.ed.window) theme.cursor else theme.mode_normal);
        font.drawCodepoint(@intCast('1' + i), x + 3 * cw, y + ch, theme.mode_text);
    }
}

/// Where the action bar's next part goes: parts flow left to right and
/// onto a new line when one is full.
const Flow = struct {
    font: *const Font,
    theme: *const Theme,
    x0: f32,
    end: f32,
    y0: f32,
    /// Lines there's room for when painting (0 while measuring).
    paint: usize,
    x: f32,
    line: usize = 0,

    fn y(f: *const Flow) f32 {
        return f.y0 + @as(f32, @floatFromInt(f.line)) * f.font.cell_h;
    }

    /// Room for `n` cells on this line, else the start of the next.
    fn fit(f: *Flow, n: usize) void {
        if (f.x > f.x0 and f.x + @as(f32, @floatFromInt(n)) * f.font.cell_w > f.end) {
            f.x = f.x0;
            f.line += 1;
        }
    }

    /// One `key label`; a click on it types `notation` (null: nothing).
    fn put(f: *Flow, key: []const u8, label: []const u8, notation: ?[]const u8) void {
        f.fit(cells(key) + 1 + cells(label));
        const cw = f.font.cell_w;
        if (f.line < f.paint) {
            if (notation) |n| {
                const k = hits.Keys.parse(n);
                if (k.len > 0) hits.hit(f.x, f.y(), @as(f32, @floatFromInt(cells(key) + 1 + cells(label))) * cw, f.font.cell_h, .{ .keys = k });
            }
            _ = f.font.drawText(key, f.x, f.y(), f.theme.whichkey_group);
            _ = f.font.drawText(label, f.x + @as(f32, @floatFromInt(cells(key) + 1)) * cw, f.y(), f.theme.status_dim);
        }
        f.x += @as(f32, @floatFromInt(cells(key) + 1 + cells(label) + 3)) * cw;
    }
};

/// The key that starts typing in a menu: `/`, unless that's a row (the
/// leader's grep), then `i`.
fn filterKey(p: *const Picker) []const u8 {
    return if (std.mem.indexOfScalar(u8, sources.rowKeys(p.kind), '/') != null) "i" else "/";
}

fn actionBar(p: *const Picker) bool {
    return sources.itemActions(p.kind).len > 0 or sources.rowKeys(p.kind).len > 0 or sources.scopeGroup(p.kind) != null or Editor.opensPlaces(p.kind);
}

/// `Tab project · open · recent · disk`, the current scope bright.
fn drawScopes(p: *const Picker, f: *Flow) void {
    const group = sources.scopeGroup(p.kind) orelse return;
    var need: usize = 4;
    for (group) |sc| need += cells(sc.name) + 3;
    f.fit(need);
    if (f.line < f.paint) {
        var x = f.font.drawText("Tab", f.x, f.y(), f.theme.whichkey_group) + f.font.cell_w;
        hits.hit(f.x, f.y(), x - f.x, f.font.cell_h, .{ .keys = hits.Keys.parse("<Tab>") });
        for (group, 0..) |sc, i| {
            if (i > 0) x = f.font.drawText(" · ", x, f.y(), f.theme.status_dim);
            const x0 = x;
            x = f.font.drawText(sc.name, x, f.y(), if (sc.kind == p.kind) f.theme.fg else f.theme.status_dim);
            hits.hit(x0, f.y(), x - x0, f.font.cell_h, .{ .picker_scope = i });
        }
    }
    f.x += @as(f32, @floatFromInt(need + 3)) * f.font.cell_w;
}

/// The bottom lines: the picker's keys. <Tab> and the scopes, where Enter
/// and the split keys open the row, then its actions: after <Esc> their
/// letters, while typing their Ctrl keys (`Esc c` for one with a letter
/// only); <S-Tab> lists them all. Over as many lines as they take. Returns that many; draws
/// `paint` lines of them (0: none, to know the height first).
fn actionBarLines(p: *const Picker, font: *const Font, theme: *const Theme, x0: f32, y: f32, cols: usize, paint: usize) usize {
    const cw = font.cell_w;
    if (paint > 0) rect(x0, y, @as(f32, @floatFromInt(cols)) * cw, 1, theme.popup_border);
    var f: Flow = .{ .font = font, .theme = theme, .x0 = x0 + cw, .x = x0 + cw, .end = x0 + @as(f32, @floatFromInt(cols -| 1)) * cw, .y0 = y, .paint = paint };
    const typing = p.ed.mode == .picker;
    if (sources.rowKeys(p.kind).len > 0) {
        f.put("key", "runs its row", null);
        f.put(filterKey(p), "type to filter", filterKey(p));
        return f.line + 1;
    }
    drawScopes(p, &f);
    const places = Editor.opensPlaces(p.kind);
    const actions = sources.itemActions(p.kind);
    if (!places and actions.len == 0) return f.line + 1;
    var buf: [16]u8 = undefined;
    var nbuf: [16]u8 = undefined;
    if (places) {
        f.put("⏎", "open", "<CR>");
        f.put("C-v", "split right", "<C-v>");
        f.put("C-s", "split below", "<C-s>");
    }
    if (sources.altAccept(p.kind)) |alt| f.put("C-⏎", alt.label, "<C-CR>");
    if (sources.numberKey(p.kind) != null) f.put(if (typing) "Esc 1-9" else "1-9", "go to that one", null);
    for (actions) |a| {
        const key = if (!typing and a.key != 0)
            std.fmt.bufPrint(&buf, "{c}", .{a.key}) catch continue
        else if (a.ctrl != 0)
            std.fmt.bufPrint(&buf, "C-{c}", .{a.ctrl}) catch continue
        else if (a.key != 0)
            std.fmt.bufPrint(&buf, "Esc {c}", .{a.key}) catch continue
        else
            continue;
        const notation = if (!typing and a.key != 0)
            std.fmt.bufPrint(&nbuf, "{c}", .{a.key}) catch continue
        else if (a.ctrl != 0)
            std.fmt.bufPrint(&nbuf, "<C-{c}>", .{a.ctrl}) catch continue
        else
            std.fmt.bufPrint(&nbuf, "<Esc>{c}", .{a.key}) catch continue;
        f.put(key, a.label, notation);
    }
    f.put("S-Tab", "all", "<S-Tab>");
    if (typing) f.put("Esc", "normal mode", "<Esc>");
    return f.line + 1;
}

/// A hint like "  j/k move · Enter run · q close": each part whose key is
/// one key (`q`, `Enter`, `Esc`) is clicked as that key.
fn drawHintKeys(hint: []const u8, font: *const Font, x0: f32, y: f32, color: Theme.Color) f32 {
    var x = x0;
    var parts = std.mem.splitSequence(u8, hint, " · ");
    var first = true;
    while (parts.next()) |part| {
        if (!first) x = font.drawText(" · ", x, y, color);
        first = false;
        const start = x;
        x = font.drawText(part, x, y, color);
        const trimmed = std.mem.trimStart(u8, part, " ");
        const key = trimmed[0 .. std.mem.indexOfScalar(u8, trimmed, ' ') orelse trimmed.len];
        const notation: ?[]const u8 = if (std.mem.eql(u8, key, "Enter"))
            "<CR>"
        else if (std.mem.eql(u8, key, "Esc"))
            "<Esc>"
        else if (key.len == 1 and key[0] != '<')
            key
        else
            null;
        if (notation) |n| {
            const k = hits.Keys.parse(n);
            if (k.len > 0) hits.hit(start, y, x - start, font.cell_h, .{ .keys = k });
        }
    }
    return x;
}

fn drawQueryLine(p: *Picker, font: *const Font, theme: *const Theme, bx: f32, y: f32, box_cols: usize) void {
    const cw = font.cell_w;
    var x = bx + cw;
    x = font.drawText(p.title(), x, y, theme.mode_picker);
    x = font.drawText(" › ", x, y, theme.status_dim);
    const q = p.query.items();
    const qx = x;
    x = font.drawText(q, x, y, theme.fg);
    // The query's cursor: a bar while typing, a block on its character in
    // normal mode (where vim keys edit the query).
    const cur = @min(p.query.cursor, q.len);
    const qcx = qx + @as(f32, @floatFromInt(cells(q[0..cur]))) * cw;
    if (p.ed.mode == .picker) {
        // In a terminal its own cursor is the bar; drawing one too makes two.
        if (gfx.grid == null) rect(qcx, y + 2, 2, font.cell_h - 4, theme.cursor);
        gfx.cursor(qcx, y, .bar);
    } else if (q.len > 0) {
        gfx.cursor(qcx, y, .block);
        if (gfx.grid == null) {
            rect(qcx, y, cw, font.cell_h, theme.cursor);
            var it = Font.Utf8Lossy{ .bytes = q[cur..] };
            if (it.next()) |ch| if (ch != ' ') font.drawCodepoint(ch, qcx, y, theme.cursor_text);
        }
    }
    if (p.ed.mode != .picker) {
        const hint = switch (p.kind) {
            .browse => "  o folder · n file · r rename · m move · x delete · yy p copy · i type",
            .buffers => "  j/k move · Enter open · i type",
            // Its j/k go to the window that way.
            .windows => "  ↑/↓ move · Enter open · i type · q close",
            .runner => "  j/k move · Enter run · i type",
            .quickfix => "  j/k move · Enter open · x clear the list · i type",
            else => if (sources.rowKeys(p.kind).len > 0) blk: {
                // `q` may be a row (the start screen's Quit): then Esc closes.
                const q_row = std.mem.indexOfScalar(u8, sources.rowKeys(p.kind), 'q') != null;
                const slash = std.mem.eql(u8, filterKey(p), "/");
                break :blk if (q_row)
                    (if (slash) "  j/k move · Enter run · / type · Esc close" else "  j/k move · Enter run · i type · Esc close")
                else
                    (if (slash) "  j/k move · Enter run · / type · q close" else "  j/k move · Enter run · i type · q close");
            } else "  j/k move · Enter open · i type · q close",
        };
        x = drawHintKeys(hint, font, x, y, theme.status_dim);
    }

    // "matched/total", with an ellipsis while the source is still producing.
    var buf: [48]u8 = undefined;
    const s = &p.snap;
    const elsewhere = p.globalLen();
    const count = if (elsewhere > 0)
        std.fmt.bufPrint(&buf, "{d}/{d}{s} · {d} elsewhere", .{ s.matched, s.total, if (s.done) "" else "…", elsewhere }) catch ""
    else
        std.fmt.bufPrint(&buf, "{d}/{d}{s}", .{ s.matched, s.total, if (s.done) "" else "…" }) catch "";
    const cx = bx + @as(f32, @floatFromInt(box_cols -| (cells(count) + 1))) * cw;
    _ = font.drawText(count, cx, y, theme.status_dim);
    // A reminder of what else this picker does, before the count.
    const extra: ?[]const u8 = switch (p.kind) {
        .grep => "C-r replace",
        else => null,
    };
    if (extra) |e| {
        const hx = cx - @as(f32, @floatFromInt(cells(e) + 3)) * cw;
        if (hx > x + 2 * cw) {
            const kx = font.drawText("C-r", hx, y, theme.whichkey_group);
            _ = font.drawText(e[3..], kx, y, theme.status_dim);
        }
    }
}

fn drawList(p: *Picker, font: *const Font, theme: *const Theme, x0: f32, y0: f32, list_cols: usize, visible: usize) void {
    const cw = font.cell_w;
    const ch = font.cell_h;
    const rows = p.rowCount();

    // Keep the selection on screen.
    if (p.selected < p.top) p.top = p.selected;
    if (p.selected >= p.top + visible) p.top = p.selected + 1 - visible;

    const query = fuzzy.Query.init(p.activeQuery());
    const create_row = p.createRow();
    var row = p.top;
    while (row < rows and row < p.top + visible) : (row += 1) {
        const y = y0 + @as(f32, @floatFromInt(row - p.top)) * ch;
        const width = @as(f32, @floatFromInt(list_cols)) * cw;
        // Found elsewhere (the explorer's second search): under a line.
        if (row > p.top and p.isGlobalRow(row) and !p.isGlobalRow(row - 1)) rect(x0, y, width, 1, theme.popup_border);
        hits.hit(x0, y, width, ch, .{ .picker_row = row });
        if (row == p.selected) {
            rect(x0, y, width, ch, theme.selection_bg);
            rect(x0, y, 2, ch, theme.cursor);
        }
        const tx = x0 + cw;
        if (create_row == row) {
            const x = font.drawText(sources.createLabel(p.kind), tx, y, theme.whichkey_group);
            _ = font.drawText(p.activeQuery(), x, y, theme.fg);
            continue;
        }
        const item = p.itemAt(row) orelse continue;

        // Marked to be committed: bright (part of a file: dim).
        switch (sources.itemMarked(p.kind, item.id)) {
            .none => {},
            .part => _ = font.drawText("✓", x0, y, theme.status_dim),
            .all => _ = font.drawText("✓", x0, y, theme.whichkey_group),
        }

        // Detail right-aligned (at most 60% of the row); the text gets the
        // rest. Both truncate from the left so file names stay visible.
        const detail_cells = @min(cells(item.detail), list_cols * 3 / 5);
        if (detail_cells > 0) {
            const dx = x0 + @as(f32, @floatFromInt(list_cols -| (detail_cells + 1))) * cw;
            drawHighlighted(font, theme, item.detail, &.{}, dx, y, detail_cells, theme.status_dim, false);
        }
        var avail = list_cols -| (2 + detail_cells + @as(usize, if (detail_cells > 0) 2 else 0));
        var pos_buf: [Engine.max_query_len]usize = undefined;
        const positions = fuzzy.positions(query, item.text, &p.pos_scratch, &pos_buf) orelse &.{};
        const is_folder = p.kind == .browse and std.mem.endsWith(u8, item.text, "/");
        // A file-type icon in front of rows that are files (mini.icons).
        var text_x = tx;
        const is_file = switch (p.kind) {
            .files, .browse, .recent, .frecent, .buffers, .git_changes, .files_anywhere, .folders_anywhere => true,
            .start => sources.startItemIsFile(item.id),
            else => false,
        };
        if (is_file and p.ed.options.icons and font.has_icons and avail > 4) {
            const ic = icons.forPath(item.text);
            font.drawCodepoint(ic.cp, tx, y, .{ .r = ic.color[0], .g = ic.color[1], .b = ic.color[2], .a = 255 });
            text_x += cw * 2;
            avail -= 2;
        } else if (sources.itemIcon(p.kind, item.id)) |mi| if (p.ed.options.icons and font.has_icons and avail > 4) {
            // A menu row's own icon: what the row opens.
            font.drawCodepoint(mi.cp, tx, y, .{ .r = mi.color[0], .g = mi.color[1], .b = mi.color[2], .a = 255 });
            text_x += cw * 2;
            avail -= 2;
        };
        // Prose reads from its start; paths keep their end (the file name).
        const prose = switch (p.kind) {
            .todos, .messages, .quickfix, .registers, .marks, .undo, .help, .runner => true,
            else => false,
        };
        // The errors list: each row in its severity's colour (its id).
        const color = if (is_folder) theme.whichkey_group else if (p.kind == .diagnostics) switch (item.id) {
            1 => theme.diag_error,
            2 => theme.diag_warning,
            3 => theme.diag_info,
            4 => theme.diag_hint,
            else => theme.fg,
        } else theme.fg;
        drawHighlighted(font, theme, item.text, positions, text_x, y, avail, color, prose);
    }

    if (rows == 0 and p.isCurrent() and p.snap.done) {
        _ = font.drawText("no matches", x0 + cw, y0, theme.status_dim);
    }
}

/// Draws `text` in at most `max_cells`, highlighting codepoints whose bytes are
/// in `positions` (sorted byte offsets). Text that doesn't fit loses its
/// start, or its end with `keep_head`.
fn drawHighlighted(font: *const Font, theme: *const Theme, text: []const u8, positions: []const usize, x: f32, y: f32, max_cells: usize, color: rl.Color, keep_head: bool) void {
    if (max_cells == 0) return;
    const total = cells(text);
    var cx = x;
    var skip: usize = 0;
    if (total > max_cells and !keep_head) {
        // Keep the tail (file names), unless that would hide the first match.
        skip = total - (max_cells - 1);
        if (positions.len > 0) {
            const first = cells(text[0..@min(positions[0], text.len)]);
            if (first < skip) skip = first -| 2;
        }
        if (skip > 0) {
            font.drawCodepoint('…', cx, y, theme.status_dim);
            cx += font.cell_w;
        }
    }
    var drawn: usize = if (skip > 0) 1 else 0;
    var it = Font.Utf8Lossy{ .bytes = text };
    var index: usize = 0;
    var pi: usize = 0;
    while (true) : (index += 1) {
        const start = it.i;
        const cp = it.next() orelse break;
        while (pi < positions.len and positions[pi] < start) pi += 1;
        const matched = pi < positions.len and positions[pi] < it.i;
        if (index < skip) continue;
        if (drawn == max_cells) break;
        if (cp != ' ') font.drawCodepoint(cp, cx, y, if (matched) theme.match_fg else color);
        cx += font.cell_w;
        drawn += 1;
    }
}

fn drawPreview(p: *Picker, font: *const Font, theme: *const Theme, x0: f32, y0: f32, cols: usize, visible: usize) void {
    const pv = &p.preview;
    if (pv.text.items.len == 0) {
        if (p.createRow() == p.selected and p.rowCount() > 0) {
            _ = font.drawText("(new file: created when saved)", x0, y0, theme.status_dim);
        }
        return;
    }
    // Show the focus line about a third of the way down.
    const first = (pv.focus_line -| visible / 3) + p.previewScroll();
    const gutter: usize = if (pv.numbered) 5 else 0;
    var lines = std.mem.splitScalar(u8, pv.text.items, '\n');
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        if (n < first) continue;
        if (n >= first + visible) break;
        const y = y0 + @as(f32, @floatFromInt(n - first)) * font.cell_h;
        if (pv.numbered and n == pv.focus_line and pv.focus_line > 0) {
            rect(x0 - font.cell_w, y, @as(f32, @floatFromInt(cols + 2)) * font.cell_w, font.cell_h, theme.cursorline_bg);
        }
        var x = x0;
        if (pv.numbered) {
            var nb: [16]u8 = undefined;
            const num = std.fmt.bufPrint(&nb, "{d: >4} ", .{n + 1}) catch "";
            x = font.drawText(num, x, y, theme.gutter_fg);
        }
        const offset = @intFromPtr(line.ptr) - @intFromPtr(pv.text.items.ptr);
        const styles = if (pv.styles.items.len == pv.text.items.len) pv.styles.items[offset..][0..line.len] else &.{};
        // A diff: added and removed lines in their colours, the rest dimmer.
        if (pv.diff) {
            const color = if (line.len == 0) theme.fg else switch (line[0]) {
                '+' => if (std.mem.startsWith(u8, line, "+++")) theme.status_dim else theme.diff_add,
                '-' => if (std.mem.startsWith(u8, line, "---")) theme.status_dim else theme.diff_delete,
                '@' => theme.diff_change,
                ' ' => theme.status_fg,
                else => theme.fg,
            };
            if (n == pv.focus_line and pv.focus_line > 0) rect(x0 - font.cell_w, y, @as(f32, @floatFromInt(cols + 2)) * font.cell_w, font.cell_h, theme.cursorline_bg);
            _ = font.drawText(clipCells(line, cols), x, y, color);
            continue;
        }
        drawLine(font, theme, line, styles, x, y, cols -| gutter);
    }
}

/// A preview line with tabs expanded, clipped to `max_cells`, colored by
/// `styles` (one per byte) when present.
fn drawLine(font: *const Font, theme: *const Theme, line: []const u8, styles: []const @import("../syntax/highlight.zig").Style, x: f32, y: f32, max_cells: usize) void {
    var it = Font.Utf8Lossy{ .bytes = line };
    var col: usize = 0;
    while (true) {
        const offset = it.i;
        const cp = it.next() orelse break;
        if (col >= max_cells) break;
        if (cp == '\t') {
            col = (col / 4 + 1) * 4;
            continue;
        }
        const color = if (offset < styles.len) theme.syntax.get(styles[offset]) else theme.fg;
        if (cp != ' ' and cp != '\r') font.drawCodepoint(cp, x + @as(f32, @floatFromInt(col)) * font.cell_w, y, color);
        col += 1;
    }
}

/// A one-line prompt (rename, commit message, new file...), docked at the
/// bottom like the pickers: its title, then the input.
pub fn drawPromptBox(font: *const Font, theme: *const Theme, l: render.Layout, title: []const u8, text: []const u8) void {
    const cw = font.cell_w;
    const ch = font.cell_h;
    const d = dock(font, l, 3); // title, gap, input
    const box_cols = d.cols;
    const bx = d.bx;
    const by = d.by;
    const bw = d.bw;
    drawPanel(theme, d);
    _ = font.drawText(title, bx + cw, by, theme.mode_picker);
    rect(bx, by + ch * 1.5, bw, 1, theme.popup_border);

    // The input, scrolled so its end (and the cursor) stays visible.
    const y = by + ch * 2;
    var x = font.drawText("› ", bx + cw, y, theme.status_dim);
    const room = box_cols -| 5;
    const n = cells(text);
    var visible = text;
    if (n > room) {
        var it = Font.Utf8Lossy{ .bytes = text };
        for (0..n - room) |_| _ = it.next();
        visible = text[it.i..];
    }
    x = font.drawText(visible, x, y, theme.fg);
    if (gfx.grid == null) rect(x, y + 2, 2, ch - 4, theme.cursor);
    gfx.cursor(x, y, .bar);
}

pub fn clipCells(s: []const u8, max: usize) []const u8 {
    var it = Font.Utf8Lossy{ .bytes = s };
    var n: usize = 0;
    while (n < max) : (n += 1) _ = it.next() orelse return s;
    return s[0..it.i];
}

test "SPC w: each window's number in a box in its top right corner, gone with the picker" {
    const Grid = @import("../tui/Grid.zig");
    const gpa = std.testing.allocator;
    var ed = try Editor.init(gpa, std.testing.io);
    defer ed.deinit();
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 100, 40);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const theme = Theme.get(ed.theme.index);
    try ed.feed("<cmd:split_right><Space>w");
    for ([_]bool{ true, false }) |open| {
        if (!open) try ed.feed("<Esc>");
        const l = render.prepare(&ed, &font, 100 * Grid.cell_w, 40 * Grid.cell_h);
        render.draw(&ed, &font, theme, l);
        for (ed.window_list.items, '1'..) |w, digit| {
            const right: usize = @intFromFloat((w.rect.x + w.rect.w) / Grid.cell_w);
            const color = if (w == ed.window) theme.cursor else theme.mode_normal;
            for (0..3) |row| for (right - 7..right) |col| {
                const cell = grid.cells[row * grid.cols + col];
                try std.testing.expectEqual(open, std.meta.eql(cell.bg, color));
                if (open) try std.testing.expectEqual(if (row == 1 and col == right - 4) @as(u21, @intCast(digit)) else ' ', cell.cp);
            };
        }
    }
}

test "SPC w: as tall as its rows, and a split behind it has its number on its top edge" {
    const Grid = @import("../tui/Grid.zig");
    const gpa = std.testing.allocator;
    var ed = try Editor.init(gpa, std.testing.io);
    defer ed.deinit();
    var grid: Grid = .{};
    defer grid.deinit(gpa);
    try grid.resize(gpa, 120, 50);
    gfx.grid = &grid;
    defer gfx.grid = null;
    var font = Font.cells();
    const theme = Theme.get(ed.theme.index);
    // Stacked, the lower ones ever shorter: the last start behind the picker.
    try ed.feed("<cmd:split_down><cmd:split_down><cmd:split_down><cmd:split_down><Space>w");
    ed.picker.?.sync();
    const l = render.prepare(&ed, &font, 120 * Grid.cell_w, 50 * Grid.cell_h);
    render.draw(&ed, &font, theme, l);
    const d = pickerDock(ed.picker.?, &font, theme, l);
    try std.testing.expect(d.rows < listRows(&font, l));
    try std.testing.expect(ed.window_list.items[4].rect.y >= d.by);
    // Every number is in view, in a box of its own.
    for (ed.window_list.items, '1'..) |w, digit| {
        const color = if (w == ed.window) theme.cursor else theme.mode_normal;
        var found: usize = 0;
        const above: usize = @intFromFloat(d.by / Grid.cell_h);
        for (grid.cells[0 .. above * grid.cols]) |cell| found += @intFromBool(cell.cp == digit and std.meta.eql(cell.bg, color));
        try std.testing.expectEqual(1, found);
    }
}
