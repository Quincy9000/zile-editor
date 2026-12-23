//! A window's text, a row at a time: the gutter, the highlights under the
//! text, its characters, and what follows them (inlay hints, an AI
//! suggestion, a fold's size, the debugger's values, blame); the sticky
//! context lines at the top.

const std = @import("std");
const char_width = @import("../../core/width.zig");
const debugging = @import("../../debug/debugging.zig");
const rl = @import("raylib");
const Editor = @import("../../Editor.zig");
const motions = @import("../../core/motions.zig");
const Font = @import("../Font.zig");
const Theme = @import("../Theme.zig");
const gfx = @import("../gfx.zig");
const operators = @import("../../editing/operators.zig");
const Syntax = @import("../../syntax/Syntax.zig");
const Lsp = @import("../../lsp/Lsp.zig");
const hipatterns = @import("../../core/hipatterns.zig");
const search = @import("../../core/search.zig");
const Blame = @import("../../git/Blame.zig");
const blame = @import("../../editor/blame.zig");
const state_files = @import("../../editor/state_files.zig");
const inlay = @import("../../editor/inlay.zig");
const row_model = @import("../../editor/row_model.zig");
const jumplist = @import("../../editor/jumplist.zig");
const folding = @import("../../editor/folding.zig");
const code_motion = @import("../../editor/code_motion.zig");
const block_visual = @import("../../editor/block_visual.zig");
const prompts = @import("../../editor/prompts.zig");
const ai_ghost = @import("../../editor/ai_ghost.zig");
const Folds = @import("../../core/Folds.zig");

const render = @import("../render.zig");
const Layout = render.Layout;
const cells = render.cells;
const clip = render.clip;
const colX = render.colX;
const dcol = render.dcol;
const dcolEnd = render.dcolEnd;
const mix = render.mix;
const rect = render.rect;
const unwrappedWindow = render.unwrappedWindow;
const winEnd = render.winEnd;
const withAlpha = render.withAlpha;

const diagColor = @import("diagnostics.zig").diagColor;
const drawDiagPiece = @import("diagnostics.zig").drawDiagPiece;
const drawDiagnostics = @import("diagnostics.zig").drawDiagnostics;

const changedLine = @import("git_rows.zig").changedLine;
const drawGhostCursor = @import("git_rows.zig").drawGhostCursor;
const drawGhostRow = @import("git_rows.zig").drawGhostRow;
const drawGitSign = @import("git_rows.zig").drawGitSign;

const cellPos = @import("popups.zig").cellPos;
const drawSignatureRows = @import("popups.zig").drawSignatureRows;
const signatureRows = @import("popups.zig").signatureRows;

const drawBlockRow = @import("selections.zig").drawBlockRow;
const drawCursorAt = @import("selections.zig").drawCursorAt;
const drawRange = @import("selections.zig").drawRange;
const drawSearchMatches = @import("selections.zig").drawSearchMatches;
const drawSelection = @import("selections.zig").drawSelection;
const drawYankFlash = @import("selections.zig").drawYankFlash;

pub fn drawText(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, focused: bool) void {
    unwrappedWindow(ed);
    defer unwrappedWindow(ed);
    // Breakpoints and the debugger's stop are kept by absolute path
    // (resolved as `Editor.absolutePath` does, so `./a.c` is `a.c`).
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    var abs_fba: std.heap.FixedBufferAllocator = .init(&abs_buf);
    const debug_path: ?[]const u8 = if (ed.dbg.breakpoints.items.len == 0 and ed.dbg.session == null) null else if (ed.buffer.path) |bp|
        (std.fs.path.resolve(abs_fba.allocator(), &.{ ed.cwd, bp }) catch null)
    else
        null;
    const p: TextPass = .init(ed, font, theme, l, focused, debug_path);

    // A gliding scroll: everything is drawn `scroll_offset` rows lower (or
    // higher), with the rows that slide in from beyond the top or bottom.
    const y_off = scrollPx(ed, font);
    const first = firstDrawnRow(ed);
    const area_h = @as(f32, @floatFromInt(l.rows)) * font.cell_h;

    // Rows: text lines (a closed fold is one, the lines it hides are
    // skipped), their lens and diagnostic rows, and ghost lines (old HEAD text).
    var row: usize = 0;
    // Rows taken by an AI suggestion's extra lines and signature help
    // (pushing the text below down, like inserted lines).
    var virtual: usize = 0;
    var r = first.row;
    while (true) : (row += 1) {
        if (row > 0) {
            const next = row_model.nextRow(ed, r);
            if (next.eql(r)) break;
            r = next;
        }
        const y = (@as(f32, @floatFromInt(row + virtual)) + first.index) * font.cell_h + y_off;
        if (y >= area_h) break;
        if (r.ghost) |k| {
            unwrappedWindow(ed);
            drawGhostRow(ed, font, theme, l, r.line, k, y);
            continue;
        }
        if (r.line >= ed.text().lineCount()) break;
        const end = p.drawRow(r, y);
        // Signature help: rows of its own under the line being typed, before
        // a suggestion's (the call being written stays next to its arguments).
        if (end.cursor_line_end and ed.signature != null) {
            const at_x = if (cellPos(ed, font, l, ed.view.cursor)) |c| c.x - font.cell_w else l.text_x;
            const rows_n = signatureRows(ed);
            if (row + virtual + rows_n < l.rows) {
                const yy = @as(f32, @floatFromInt(row + virtual + 1)) * font.cell_h + y_off + first.index * font.cell_h;
                drawSignatureRows(ed, font, theme, l, at_x, yy);
                virtual += rows_n;
            }
        }
        // The suggestion's further lines: rows of their own after signature
        // help's (no line numbers: they aren't in the file yet).
        if (end.ghost_below) |text| {
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |gl| {
                if (row + virtual + 1 >= l.rows) break;
                virtual += 1;
                const yy = @as(f32, @floatFromInt(row + virtual)) * font.cell_h;
                _ = font.drawText(gl, l.text_x - @as(f32, @floatFromInt(ed.view.left)) * font.cell_w, yy, theme.ai_fg);
            }
        }
    }

    drawContext(ed, font, theme, l);

    // Extra cursors: the same shape, a little dimmer.
    var extra = theme.cursor;
    extra.a = 150;
    for (ed.cursors.items) |c| drawCursorAt(ed, font, theme, l, @min(c.pos, ed.text().len()), extra);
    if (ed.ghost) |g| return drawGhostCursor(ed, font, theme, l, g);
    // An unfocused window's cursor is a faint block.
    var cursor_color = theme.cursor;
    if (!focused) cursor_color.a = 70;
    drawCursorAt(ed, font, theme, l, ed.view.cursor, cursor_color);
}

/// The first row in view, and where it is relative to `top`: rows above
/// `top` while a gliding scroll has the text lower, rows below it while it
/// is higher.
fn firstDrawnRow(ed: *Editor) struct { row: Editor.Row, index: f32 } {
    const draw_off = ed.view.drawOffset();
    var first_row = row_model.topRow(ed);
    var first_index: f32 = 0;
    if (draw_off > 0) {
        var n: usize = @intFromFloat(@ceil(draw_off));
        while (n > 0) : (n -= 1) {
            const prev = row_model.prevRow(ed, first_row);
            if (prev.eql(first_row)) break;
            first_row = prev;
            first_index -= 1;
        }
    } else if (draw_off < 0) {
        var n: usize = @intFromFloat(@floor(-draw_off));
        while (n > 0) : (n -= 1) {
            const next = row_model.nextRow(ed, first_row);
            if (next.eql(first_row)) break;
            first_row = next;
            first_index += 1;
        }
    }
    return .{ .row = first_row, .index = first_index };
}

/// Drawing a window's text: what every row needs, worked out once.
const TextPass = struct {
    ed: *Editor,
    font: *const Font,
    theme: *const Theme,
    l: Layout,
    focused: bool,
    block: ?block_visual.Block,
    selection: ?operators.Range,
    syntax: ?*const Syntax,
    cursor_line: usize,
    /// The file's absolute path, while there are breakpoints or a debugger.
    debug_path: ?[]const u8,
    tab_width: usize,
    // mini.nvim decorations.
    cword: ?search.Pattern,
    /// The indent guide appears once the cursor has settled in a scope
    /// (`indent_guide.tickIndentGuide`), so it doesn't flash while travelling.
    guide: ?Editor.IndentGuide,
    guide_reach: f32,
    show_trail: bool,
    find: ?motions.Find,
    exchange: ?operators.Range,

    fn init(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, focused: bool, debug_path: ?[]const u8) TextPass {
        const block: ?block_visual.Block = if (block_visual.active(ed)) block_visual.bounds(ed) else null;
        const guide: ?Editor.IndentGuide = if (focused) (if (ed.guide.shown) |g| (if (g.buffer == ed.buffer) g else null) else null) else null;
        return .{
            .ed = ed,
            .font = font,
            .theme = theme,
            .l = l,
            .focused = focused,
            .block = block,
            .selection = if (code_motion.selectionShown(ed) and block == null) code_motion.visualRange(ed) else null,
            .syntax = if (ed.buffer.syntax) |*s| s else null,
            .cursor_line = ed.cursorLine(),
            .debug_path = debug_path,
            .tab_width = ed.options.tab_width,
            .cword = if (cursorWord(ed, focused)) |w| .{ .needle = w, .case_sensitive = true, .whole_word = true } else null,
            .guide = guide,
            .guide_reach = if (guide) |g| g.reach(ed.now) else 0,
            .show_trail = ed.options.trailing_space and ed.buffer.path != null,
            .find = if (focused and ed.find.shown) ed.find.last else null,
            .exchange = if (ed.exchange_mark) |m| (if (m.buffer == ed.buffer and m.version == ed.buffer.edit_version) m.range else null) else null,
        };
    }

    /// What a row leaves to be drawn under it.
    const RowEnd = struct {
        /// An AI suggestion's lines after its first.
        ghost_below: ?[]const u8 = null,
        /// The cursor's line ends on this row (signature help goes under it).
        cursor_line_end: bool = false,
    };

    /// Text line `r.line`'s row `r.sub`: a code lens above the line, a piece
    /// of the line (one of several when it wraps), or a row of its
    /// diagnostic under it.
    fn drawRow(p: *const TextPass, r: Editor.Row, y: f32) RowEnd {
        const ed = p.ed;
        const line = r.line;
        const lens_n = row_model.lensRows(ed, line);
        if (r.sub < lens_n) {
            p.drawLens(line, y);
            return .{};
        }
        var seg_buf: [Editor.max_segments]Editor.Seg = undefined;
        const segs = row_model.segments(ed, line, &seg_buf);
        const piece = @as(usize, r.sub) - lens_n;
        if (piece >= segs.len) {
            if (row_model.diagText(ed, line, segs)) |d| {
                const k = piece - segs.len + 1;
                if (k < d.n) drawDiagPiece(p.font, p.theme, p.l, d, k, y);
            }
            return .{};
        }
        const first_piece = piece == 0;
        const last_piece = piece + 1 == segs.len;
        if (inlay.wraps(ed)) {
            render.win_left = segs[piece].start;
            render.win_right = segs[piece].end;
            render.win_indent = segs[piece].indent;
        } else unwrappedWindow(ed);
        var hint_buf: [inlay.max_line_hints]inlay.LineHint = undefined;
        render.line_hints = inlay.lineHints(ed, ed.buffer, line, &hint_buf);
        defer render.line_hints = &.{};

        const fold = folding.foldAt(ed, line);
        const is_current = line == p.cursor_line;
        const marks: debugging.Marks = if (p.debug_path) |dp| debugging.marks(ed, dp, line) else .{};
        p.drawBackground(line, y, fold != null, is_current, marks.here);
        const line_diag = row_model.lineDiagnostic(ed, line);
        p.drawGutter(line, y, first_piece, fold != null, is_current, line_diag, marks);
        if (ed.search_highlight) drawSearchMatches(ed, p.font, p.theme, p.l, line, y);
        drawYankFlash(ed, p.font, p.theme, p.l, line, y);

        const t = ed.text();
        const ls = t.lineStart(line);
        const bytes = t.lineSlice(line);
        var hp_buf: [24]hipatterns.Match = undefined;
        const hps = p.drawUnderText(line, ls, bytes, y, is_current, &hp_buf);
        p.drawGuide(line, y, first_piece);
        // An AI suggestion at the cursor: its first line goes inline (the
        // rest of the line moves right), more lines are drawn below.
        const ghost: ?[]const u8 = if (p.focused and is_current) Editor.ai_fill.previewHere(ed) orelse ai_ghost.aiSuggestionHere(ed) else null;
        const ghost_at = if (ghost != null) ed.view.cursor - ls else bytes.len + 1;
        const ghost_first = if (ghost) |g| std.mem.sliceTo(g, '\n') else "";
        p.drawGlyphs(ls, bytes, y, hps, ghost_at, cells(ghost_first), is_current);
        p.drawSnipeLabels(ls, bytes, y);
        p.drawInlayHints(bytes, y);
        var end: RowEnd = .{ .cursor_line_end = p.focused and is_current and last_piece };
        if (ghost) |g| {
            const gc = motions.displayCol(bytes, ghost_at, p.tab_width);
            if (gc >= render.win_left and gc <= winEnd(p.l)) _ = p.font.drawText(ghost_first, colX(p.font, p.l, gc), y, p.theme.ai_fg);
            if (g.len > ghost_first.len) end.ghost_below = g[ghost_first.len + 1 ..];
        }
        p.drawAfterLine(line, bytes, y, fold, last_piece, line_diag != null and ghost == null);
        // Inline blame: who last changed the cursor's line.
        if (last_piece and p.focused and is_current and ed.options.git_blame and fold == null and ghost == null and ed.ghost == null and
            !(line_diag != null and ed.options.diagnostic_text)) drawBlame(ed, p.font, p.theme, p.l, bytes, line, y);
        return end;
    }

    /// A code lens row: the server's note above the line, at its indent.
    fn drawLens(p: *const TextPass, line: usize, y: f32) void {
        const lb = p.ed.text().lineSlice(line);
        const ind = motions.displayCol(lb, std.mem.indexOfNone(u8, lb, " \t") orelse 0, p.tab_width) -| p.ed.view.left;
        const lt = row_model.lensText(p.ed, line) orelse return;
        _ = p.font.drawText(clip(lt, p.l.cols -| ind), p.l.text_x + @as(f32, @floatFromInt(ind)) * p.font.cell_w, y, p.theme.inlay_fg);
    }

    /// The row's tints: a fold, a changed line side by side, the cursor's
    /// line, the debugger's stop; the selections and snippet placeholders.
    fn drawBackground(p: *const TextPass, line: usize, y: f32, folded: bool, is_current: bool, stopped_here: bool) void {
        const ed = p.ed;
        const font = p.font;
        const theme = p.theme;
        const l = p.l;
        if (folded) rect(0, y, l.width, font.cell_h, theme.fold_bg);
        // Side by side: a changed line is tinted (the old side's as
        // removed, the new side's as added).
        const changed = ed.buffer.compare != .none and changedLine(ed, line);
        const diff_color = if (ed.buffer.compare == .old) theme.diff_delete else theme.diff_add;
        if (changed) rect(0, y, l.width, font.cell_h, mix(theme.bg, diff_color, 0.16));
        if (is_current and p.focused) rect(0, y, l.width, font.cell_h, if (changed) mix(theme.cursorline_bg, diff_color, 0.22) else theme.cursorline_bg);
        // Where the debugger stopped: the line tinted.
        if (stopped_here) rect(0, y, l.width, font.cell_h, withAlpha(theme.diag_warning, 40));
        if (p.selection) |sel| drawSelection(ed, font, theme, l, sel, line, y);
        if (p.block) |b| if (line >= b.first and line <= b.last) drawBlockRow(ed, font, theme, l, b, line, y);
        if (p.selection != null) for (ed.cursors.items) |c| {
            drawSelection(ed, font, theme, l, code_motion.selectionRange(ed, c.anchor, c.pos), line, y);
        };
        // Snippet placeholders: the current one (typing replaces it) like a
        // selection, the ones still ahead faintly.
        if (p.focused) if (ed.snippet) |sn| if (sn.buffer == ed.buffer) {
            for (sn.stops, 0..) |stop, i| {
                if (stop[1] <= stop[0] or i < sn.current) continue;
                const current = i == sn.current;
                if (current and !sn.fresh) continue;
                drawRange(ed, font, l, .{ .start = stop[0], .end = stop[1] }, line, y, if (current) theme.selection_bg else theme.fold_bg);
            }
        };
    }

    /// The gutter: the line number (on a line's first row only, later rows
    /// continue it), the git sign, a breakpoint or a bookmark.
    fn drawGutter(p: *const TextPass, line: usize, y: f32, first_piece: bool, folded: bool, is_current: bool, line_diag: ?*const Lsp.Diagnostic, marks: debugging.Marks) void {
        const ed = p.ed;
        const font = p.font;
        const theme = p.theme;
        if (first_piece) {
            // Right-aligned with one cell of padding. Relative numbers: the
            // distance to the cursor line (which keeps its absolute number).
            var num_buf: [24]u8 = undefined;
            const shown = if (ed.options.relative_numbers and !is_current)
                (if (line > p.cursor_line) line - p.cursor_line else p.cursor_line - line)
            else
                line + 1;
            const num = std.fmt.bufPrint(&num_buf, "{d}", .{shown}) catch unreachable;
            const num_x = @as(f32, @floatFromInt(p.l.gutter_cols - 1 - num.len)) * font.cell_w;
            const num_color = if (line_diag) |d| diagColor(theme, d.severity) else if (folded) theme.fold_fg else if (is_current) theme.gutter_current_fg else theme.gutter_fg;
            _ = font.drawText(num, num_x, y, num_color);
        }
        drawGitSign(ed, theme, line, y, font.cell_h);
        if (!first_piece) return;
        if (marks.breakpoint or marks.here) {
            // Breakpoints switched off stay, hollow.
            const glyph = if (marks.here) "▶" else if (ed.dbg.breakpoints_on) "●" else "○";
            _ = font.drawText(glyph, 0, y, if (marks.here) theme.diag_warning else if (ed.dbg.breakpoints_on) theme.diag_error else theme.gutter_fg);
        } else if (jumplist.bookmarkOn(ed, line)) |i| {
            var name_buf: [4]u8 = undefined;
            _ = font.drawText(ed.marks.items[i].shown(&name_buf), 0, y, theme.diag_info);
        }
    }

    /// Backgrounds under the text: the text marked for exchange, the word
    /// under the cursor, f/t targets, trailing whitespace, todo words and
    /// colour literals. Returns the todo words and colours (the text on
    /// them is drawn to read on them).
    fn drawUnderText(p: *const TextPass, line: usize, ls: usize, bytes: []const u8, y: f32, is_current: bool, hp_buf: *[24]hipatterns.Match) []const hipatterns.Match {
        const ed = p.ed;
        const font = p.font;
        const theme = p.theme;
        const l = p.l;
        if (p.exchange) |x| drawRange(ed, font, l, x, line, y, theme.search_match);
        if (p.cword) |pat| {
            var i: usize = 0;
            while (pat.forward(bytes, i)) |m| : (i = m + pat.needle.len) drawSpan(ed, font, l, bytes, m, m + pat.needle.len, y, font.cell_h, theme.cursorword_bg);
        }
        if (p.find) |f| {
            var i: usize = 0;
            while (motions.indexOfFold(bytes, i, f.needle())) |m| : (i = m + f.len) drawSpan(ed, font, l, bytes, m, m + f.len, y, font.cell_h, theme.search_match);
        }
        if (p.show_trail and !(is_current and ed.mode == .insert)) {
            // After text only: a blank line's indentation is left alone.
            const keep = std.mem.trimEnd(u8, bytes, " \t").len;
            if (keep > 0 and keep < bytes.len) drawSpan(ed, font, l, bytes, keep, bytes.len, y, font.cell_h, theme.trail_bg);
        }
        var hps: []hipatterns.Match = if (ed.options.highlight_patterns) hipatterns.scan(bytes, hp_buf) else hp_buf[0..0];
        {
            // Todo words count only in comments (anywhere without a grammar).
            var kept: usize = 0;
            for (hps) |m| {
                if (m.kind == .todo) if (p.syntax) |s| if (s.styleAt(ls + m.start) != .comment) continue;
                hps[kept] = m;
                kept += 1;
            }
            hps = hps[0..kept];
        }
        // The literal under the colour wheel shows the wheel's colour, live.
        if (ed.color_picker) |*cp| if (cp.buffer == ed.buffer) for (hps) |*m| {
            if (ls + m.start != cp.start) continue;
            const c = cp.color();
            const rgb: hipatterns.Rgb = .{ .r = c.r, .g = c.g, .b = c.b };
            m.kind = if (m.kind == .hex_number) .{ .hex_number = rgb } else .{ .color = rgb };
        };
        for (hps) |m| switch (m.kind) {
            .todo => |class| drawSpan(ed, font, l, bytes, m.start, m.end, y, font.cell_h, todoColor(theme, class)),
            .color => |c| drawSpan(ed, font, l, bytes, m.start, m.end, y, font.cell_h, .{ .r = c.r, .g = c.g, .b = c.b, .a = 255 }),
            .hex_number => |c| drawSpan(ed, font, l, bytes, m.start, m.end, y + font.cell_h - 2, 2, .{ .r = c.r, .g = c.g, .b = c.b, .a = 255 }),
        };
        return hps;
    }

    /// The indent scope's guide: a line down the scope at its border's indent.
    /// It grows out from where the cursor was, a row at a time: the rows
    /// it has reached are whole, the one it is in is part drawn.
    fn drawGuide(p: *const TextPass, line: usize, y: f32, first_piece: bool) void {
        const g = p.guide orelse return;
        const left = p.ed.view.left;
        if (!(line >= g.scope.first and line <= g.scope.last and g.scope.guide_col >= left and g.scope.guide_col < left + p.l.cols and
            (first_piece or g.scope.guide_col < render.win_indent))) return;
        const below = line >= g.origin;
        const away: f32 = @floatFromInt(if (below) line - g.origin else g.origin - line);
        // The origin's own row is there from the start.
        var part = std.math.clamp(p.guide_reach - (away - 1), 0, 1);
        // A terminal has whole cells only.
        if (gfx.grid != null) part = @floor(part);
        if (part <= 0) return;
        const h = @round(part * p.font.cell_h);
        const x = p.l.text_x + @as(f32, @floatFromInt(g.scope.guide_col - left)) * p.font.cell_w;
        rect(x, if (below) y else y + p.font.cell_h - h, 1, h, p.theme.indent_guide);
    }

    /// The line's characters, coloured by syntax (on a todo word or a
    /// colour: in a colour that reads on it), with ligatures. Inlay hints
    /// and a suggestion's first line (`ghost_cells` at byte `ghost_at`)
    /// move what follows them right.
    fn drawGlyphs(p: *const TextPass, ls: usize, bytes: []const u8, y: f32, hps: []const hipatterns.Match, ghost_at: usize, ghost_cells: usize, is_current: bool) void {
        const font = p.font;
        const theme = p.theme;
        const hints = render.line_hints;
        var lig_buf: [max_ligature_line]u16 = undefined;
        const cursor_off: ?usize = if (p.focused and is_current) p.ed.view.cursor - ls else null;
        const ligs = if (p.ed.options.ligatures) drawnLigatures(font, bytes, hints, ghost_at, ghost_cells, cursor_off, &lig_buf) else null;
        var hp_i: usize = 0;
        var it = Font.Utf8Lossy{ .bytes = bytes };
        var col: usize = 0;
        var ci: usize = 0; // the codepoint's index, for `ligs`
        while (true) {
            const offset = it.i;
            const cp = it.next() orelse break;
            const next_col = if (cp == '\t') motions.nextTabStop(col, p.tab_width) else col + char_width.of(cp);
            defer col = next_col;
            defer ci += 1;
            const shift: usize = (if (offset >= ghost_at) ghost_cells else 0) + inlay.hintShift(hints, offset);
            if (next_col + shift <= render.win_left) continue;
            if (col + shift >= winEnd(p.l)) break;
            if (cp == '\t' or cp == ' ') continue;
            const x = colX(font, p.l, col + shift);
            const style = if (p.syntax) |s| s.styleAt(ls + offset) else .none;
            var color = theme.syntax.get(style);
            while (hp_i < hps.len and hps[hp_i].end <= offset) hp_i += 1;
            if (hp_i < hps.len and hps[hp_i].start <= offset) switch (hps[hp_i].kind) {
                .todo => color = theme.bg,
                .color => |c| color = Theme.contrast(.{ .r = c.r, .g = c.g, .b = c.b, .a = 255 }),
                .hex_number => {},
            };
            const lig: u16 = if (ligs) |lg| lg[ci] else 0;
            if (lig != 0) font.drawGlyph(lig, x, y, color) else font.drawCodepoint(cp, x, y, color);
        }
    }

    /// A snipe's labels: the key that jumps to a match, just after it.
    fn drawSnipeLabels(p: *const TextPass, ls: usize, bytes: []const u8, y: f32) void {
        if (!p.focused) return;
        for (prompts.snipeLabels(p.ed)) |sl| {
            if (sl.end < ls or sl.end > ls + bytes.len) continue;
            const c = dcol(bytes, sl.end - ls, p.tab_width);
            if (c < render.win_left or c >= winEnd(p.l)) continue;
            const x = colX(p.font, p.l, c);
            rect(x, y, p.font.cell_w, p.font.cell_h, p.theme.mode_visual);
            p.font.drawCodepoint(sl.key, x, y, p.theme.mode_text);
        }
    }

    /// Inlay hints: the server's labels, in front of the text they belong to.
    fn drawInlayHints(p: *const TextPass, bytes: []const u8, y: f32) void {
        const hints = render.line_hints;
        for (hints, 0..) |h, j| {
            const c = motions.displayCol(bytes, @min(h.off, bytes.len), p.tab_width) + inlay.hintShift(hints[0..j], std.math.maxInt(usize));
            const w = h.cells();
            if (c < render.win_left or c >= winEnd(p.l)) continue;
            const hx = colX(p.font, p.l, c);
            rect(hx, y, @as(f32, @floatFromInt(w)) * p.font.cell_w, p.font.cell_h, p.theme.inlay_bg);
            _ = p.font.drawText(clip(h.text, winEnd(p.l) - c), hx, y, p.theme.inlay_fg);
        }
    }

    /// After the line's text: a fold's line count, the debugger's values for
    /// the line, or its diagnostics.
    fn drawAfterLine(p: *const TextPass, line: usize, bytes: []const u8, y: f32, fold: ?Folds.Lines, last_piece: bool, diagnostics: bool) void {
        const font = p.font;
        const l = p.l;
        if (fold) |f| {
            // "… 12 lines" after the fold's first line.
            const end_col = dcol(bytes, bytes.len, p.tab_width) + 2;
            if (end_col >= render.win_left and end_col < winEnd(l)) {
                var buf: [32]u8 = undefined;
                const label = std.fmt.bufPrint(&buf, "… {d} lines", .{f.last - f.first}) catch "…";
                _ = font.drawText(label, colX(font, l, end_col), y, p.theme.fold_fg);
            }
            return;
        }
        // Stopped in the debugger: the values this line uses, after it.
        var values_buf: [256]u8 = undefined;
        if (p.debug_path != null and last_piece) if (inlineValuesAt(p.ed, p.debug_path.?, line, &values_buf)) |vals| {
            const end_col = dcol(bytes, bytes.len, p.tab_width) + 3;
            if (end_col >= render.win_left and end_col < winEnd(l)) _ = font.drawText(clip(vals, winEnd(l) - end_col), colX(font, l, end_col), y, p.theme.inlay_fg);
            return;
        };
        if (diagnostics) drawDiagnostics(p.ed, font, p.theme, l, line, y, last_piece);
    }
};

fn inlineValuesAt(ed: *Editor, abs: []const u8, line: usize, buf: []u8) ?[]const u8 {
    if (!ed.options.debug_values) return null;
    return debugging.inlineValues(ed, abs, line, buf);
}

/// How far (in pixels) a gliding scroll still has the text from its place.
pub fn scrollPx(ed: *Editor, font: *const Font) f32 {
    return @round(ed.view.drawOffset() * font.cell_h);
}

/// The word under the cursor, when its other occurrences should stand out.
fn cursorWord(ed: *Editor, focused: bool) ?[]const u8 {
    if (!focused or !ed.options.cursor_word or ed.ghost != null) return null;
    if (ed.mode != .normal and ed.mode != .operator) return null;
    const t = ed.text();
    const pos = ed.view.cursor;
    if (pos >= t.len() or !search.isWord(t.byteAt(pos))) return null;
    const line = t.lineOf(pos);
    var start = pos;
    var end = pos;
    while (start > t.lineStart(line) and search.isWord(t.byteAt(start - 1))) start -= 1;
    while (end < t.lineEnd(line) and search.isWord(t.byteAt(end))) end += 1;
    // One letter (`i`, `x`) would light up half the file.
    if (end - start < 2) return null;
    return t.slice(start, end);
}

fn todoColor(theme: *const Theme, class: hipatterns.Class) rl.Color {
    return switch (class) {
        .todo => theme.diag_info,
        .fixme => theme.diag_error,
        .hack => theme.diag_warning,
        .note => theme.diff_add,
    };
}

/// A rectangle of height `h` at `y` behind bytes `[a, b)` of the line `bytes`.
fn drawSpan(ed: *Editor, font: *const Font, l: Layout, bytes: []const u8, a: usize, b: usize, y: f32, h: f32, color: rl.Color) void {
    const tab = ed.options.tab_width;
    const c0 = dcol(bytes, a, tab);
    const c1 = @min(dcolEnd(bytes, b, tab), winEnd(l));
    if (c1 <= render.win_left or c0 >= winEnd(l)) return;
    const start = @max(c0, render.win_left);
    rect(colX(font, l, start), y, @as(f32, @floatFromInt(c1 - start)) * font.cell_w, h, color);
}

/// "author, 3 days ago · summary" after the end of the line.
fn drawBlame(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout, bytes: []const u8, line: usize, y: f32) void {
    var buf: [200]u8 = undefined;
    var ago_buf: [32]u8 = undefined;
    const text = switch (blame.blameLine(ed, line)) {
        .unknown => return,
        .uncommitted => "not committed yet",
        .commit => |c| std.fmt.bufPrint(&buf, "{s}, {s} \u{b7} {s}", .{ c.author, Blame.ago(&ago_buf, state_files.unixNow(ed) - c.time), c.summary }) catch return,
    };
    const end_col = dcol(bytes, bytes.len, ed.options.tab_width) + 4;
    if (end_col < render.win_left or end_col >= winEnd(l)) return;
    _ = font.drawText(clip(text, winEnd(l) - end_col), colX(font, l, end_col), y, theme.ai_fg);
}

const max_ligature_line = 1024;

/// A line's ligatures as drawn (per codepoint: a glyph, or 0 for its own):
/// one with the cursor in it is drawn as its characters (as kitty's
/// `disable_ligatures cursor`), and so is one whose cells don't sit side by
/// side (a tab, an inlay hint or a suggestion inside it).
fn drawnLigatures(font: *const Font, bytes: []const u8, hints: []const inlay.LineHint, ghost_at: usize, ghost_cells: usize, cursor_off: ?usize, out: *[max_ligature_line]u16) ?[]const u16 {
    const shaped = font.ligatures(bytes) orelse return null;
    if (shaped.len > out.len) return null;
    const ligs = out[0..shaped.len];
    @memcpy(ligs, shaped);
    // Runs of substituted glyphs, kept or not as a whole.
    var it = Font.Utf8Lossy{ .bytes = bytes };
    var run_start: ?usize = null;
    var run_shift: usize = 0;
    var keep = true;
    var i: usize = 0;
    while (true) : (i += 1) {
        const off = it.i;
        const cp = it.next();
        const in_run = cp != null and ligs[i] != 0;
        if (!in_run) {
            if (run_start) |rs| if (!keep) @memset(ligs[rs..i], 0);
            run_start = null;
            if (cp == null) break;
            continue;
        }
        const shift = (if (off >= ghost_at) ghost_cells else 0) + inlay.hintShift(hints, off);
        if (run_start == null) {
            run_start = i;
            run_shift = shift;
            keep = true;
        }
        if (cp.? == '\t' or shift != run_shift) keep = false;
        if (cursor_off) |c| if (c >= off and c < it.i) {
            keep = false;
        };
    }
    return ligs;
}

/// Sticky context: the first lines of the scopes the top of the window is
/// inside (function, `if`, JSX element...) pinned over its top rows,
/// highlighted, with a line under them.
fn drawContext(ed: *Editor, font: *const Font, theme: *const Theme, l: Layout) void {
    var buf: [3]usize = undefined;
    const lines = code_motion.contextLines(ed, &buf);
    if (lines.len == 0) return;
    const t = ed.text();
    const syntax = ed.buffer.syntax;
    for (lines, 0..) |line, i| {
        const y = @as(f32, @floatFromInt(i)) * font.cell_h;
        rect(0, y, l.width, font.cell_h, theme.fold_bg);
        // Its line number in the gutter.
        var num_buf: [24]u8 = undefined;
        const num = std.fmt.bufPrint(&num_buf, "{d}", .{line + 1}) catch "";
        const nx = l.text_x - @as(f32, @floatFromInt(num.len + 1)) * font.cell_w;
        if (nx >= 0) _ = font.drawText(num, nx, y, theme.gutter_fg);
        // The line, highlighted on its own (tabs as spaces, from `view.left`).
        const text = t.lineSlice(line);
        var styles: std.ArrayList(Syntax.Style) = .empty;
        defer styles.deinit(ed.gpa);
        if (syntax) |sx| Syntax.highlightText(ed.gpa, sx.lang, text, &styles) catch {};
        var it = Font.Utf8Lossy{ .bytes = text };
        var col: usize = 0;
        while (true) {
            const off = it.i;
            const cp = it.next() orelse break;
            if (cp == '\t') {
                col = (col / ed.options.tab_width + 1) * ed.options.tab_width;
                continue;
            }
            defer col += 1;
            if (col < ed.view.left) continue;
            const c = col - ed.view.left;
            if (c >= l.cols) break;
            const color = if (off < styles.items.len) theme.syntax.get(styles.items[off]) else theme.fg;
            if (cp != ' ') font.drawCodepoint(cp, l.text_x + @as(f32, @floatFromInt(c)) * font.cell_w, y, color);
        }
    }
    const bottom = @as(f32, @floatFromInt(lines.len)) * font.cell_h;
    rect(0, bottom - 1, l.width, 1, theme.popup_border);
}

test "ligatures: drawn but for the one with the cursor in it, or one spread apart" {
    const gpa = std.testing.allocator;
    var font = Font.cells();
    font.lig = Font.Ligatures.load(gpa, std.testing.io, "/usr/share/fonts/TTF/JetBrainsMono-Regular.ttf", 16) orelse return error.SkipZigTest;
    defer font.lig.?.destroy();
    const line = "a -> b != c";
    var buf: [max_ligature_line]u16 = undefined;
    const none = std.math.maxInt(usize);
    var ligs = drawnLigatures(&font, line, &.{}, none, 0, null, &buf).?;
    try std.testing.expect(ligs[2] != 0 and ligs[3] != 0); // ->
    try std.testing.expect(ligs[7] != 0 and ligs[8] != 0); // !=
    try std.testing.expect(ligs[0] == 0 and ligs[5] == 0);
    // The cursor on the `>`: that one is drawn as `-` `>`, the other stays.
    ligs = drawnLigatures(&font, line, &.{}, none, 0, 3, &buf).?;
    try std.testing.expect(ligs[2] == 0 and ligs[3] == 0);
    try std.testing.expect(ligs[7] != 0 and ligs[8] != 0);
    // An inlay hint between `!` and `=`: drawn as its characters.
    const hints = [_]inlay.LineHint{.{ .off = 8, .text = ": T" }};
    ligs = drawnLigatures(&font, line, &hints, none, 0, null, &buf).?;
    try std.testing.expect(ligs[2] != 0 and ligs[7] == 0 and ligs[8] == 0);
    // Plain text has none.
    try std.testing.expectEqual(null, drawnLigatures(&font, "plain text", &.{}, none, 0, null, &buf));
}
