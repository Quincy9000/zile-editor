//! AI ghost completion: after typing in insert mode, a local model suggests what comes next.

const std = @import("std");
const Ghost = @import("../ai/Ghost.zig");
const snippet_ops = @import("snippet_ops.zig");
const Editor = @import("../Editor.zig");
const Buffer = @import("../core/Buffer.zig");

/// A gray suggestion at `pos`: `text` is what Tab would insert.
pub const AiSuggestion = struct {
    buffer: *Buffer,
    pos: usize,
    /// Owned.
    text: []u8,

    /// What's still ahead of the cursor (typing the suggestion keeps it).
    pub fn remaining(s: AiSuggestion, cursor: usize) []const u8 {
        return s.text[@min(cursor - s.pos, s.text.len)..];
    }
};

/// Where Ollama is and which model to ask ($OLLAMA_HOST, $ZILE_AI_MODEL).
pub fn aiConfig() struct { host: []const u8, model: []const u8 } {
    const host: []const u8 = if (std.c.getenv("OLLAMA_HOST")) |h| std.mem.span(h) else "http://localhost:11434";
    const model: []const u8 = if (std.c.getenv("ZILE_AI_MODEL")) |m| std.mem.span(m) else "qwen2.5-coder:1.5b-base";
    return .{ .host = host, .model = model };
}

pub fn clearAiSuggestion(ed: *Editor) void {
    const s = ed.ai.suggestion orelse return;
    ed.gpa.free(s.text);
    ed.ai.suggestion = null;
}

/// The suggestion as it stands at the cursor, if it is still valid there.
pub fn aiSuggestionHere(ed: *Editor) ?[]const u8 {
    const s = ed.ai.suggestion orelse return null;
    if (s.buffer != ed.buffer or ed.mode != .insert) return null;
    const c = ed.view.cursor;
    if (c < s.pos or c - s.pos > s.text.len) return null;
    if (!std.mem.eql(u8, ed.text().slice(s.pos, c), s.text[0 .. c - s.pos])) return null;
    const rest = s.remaining(c);
    return if (rest.len > 0) rest else null;
}

/// After each key: keep a suggestion that is being typed out, otherwise
/// drop it and (at a line's end) ask for a new one.
pub fn updateAi(ed: *Editor) void {
    if (!ed.options.ai_complete or ed.ai.out_of_reach or ed.mode != .insert or
        ed.multi.replaying or ed.cursors.items.len > 0 or ed.cmd.window != null or
        // A completion asked for by hand is being fetched or shown.
        Editor.ai_fill.busy(ed))
    {
        clearAiSuggestion(ed);
        return;
    }
    if (aiSuggestionHere(ed) != null) return;
    clearAiSuggestion(ed);
    const b = ed.buffer;
    const c = ed.view.cursor;
    if (ed.ai.asked) |a| if (a.buffer == b and a.pos == c and a.version == b.edit_version) return;
    // Only at the end of a line (or before closing brackets/quotes/;):
    // mid-line guesses from a small model are mostly noise.
    const rest = snippet_ops.restOfLine(ed);
    for (rest) |ch| if (std.mem.indexOfScalar(u8, ")]}\"';,", ch) == null) return;
    if (ed.ai.offline) return;
    const t = ed.text();
    if (ed.ai.worker == null) {
        const cfg = aiConfig();
        ed.ai.worker = Ghost.create(ed.gpa, ed.io, ed.wake_fn, cfg.host, cfg.model) catch return;
    }
    const w = window(ed, c);
    const from = w.from;
    const to = w.to;
    const tail: []const u8 = if (to == t.len() and b.final_newline) "\n" else "";
    const suffix = std.mem.concat(ed.gpa, u8, &.{ t.slice(c, to), tail }) catch return;
    defer ed.gpa.free(suffix);
    ed.ai.gen += 1;
    ed.ai.worker.?.submit(ed.ai.gen, t.slice(from, c), suffix) catch return;
    ed.ai.asked = .{ .buffer = b, .pos = c, .version = b.edit_version };
}

/// What the local model is given of the file: a window around the cursor
/// `c`, from a line start ~6KB back to ~2KB ahead.
pub fn window(ed: *Editor, c: usize) struct { from: usize, to: usize } {
    const t = ed.text();
    var from = c -| 6000;
    if (from > 0) from = t.lineStart(t.lineOf(from));
    return .{ .from = from, .to = @min(t.len(), c + 2000) };
}

/// Picks up the model's reply, if it still fits where the cursor is.
pub fn pollAi(ed: *Editor) void {
    const g = ed.ai.worker orelse return;
    const r = g.take() orelse return;
    defer if (r.text) |t| ed.gpa.free(t);
    if (r.failed) {
        ed.ai.out_of_reach = true;
        clearAiSuggestion(ed);
        ed.setMessage(.err, "AI completion is off: no answer from Ollama at {s} (SPC t a to try again)", .{g.url});
        return;
    }
    if (r.gen != ed.ai.gen or ed.mode != .insert) return;
    const a = ed.ai.asked orelse return;
    if (a.buffer != ed.buffer or a.pos != ed.view.cursor or a.version != ed.buffer.edit_version) return;
    const tidied = Ghost.tidy(r.text.?, snippet_ops.restOfLine(ed), 8);
    // Drop lines that only repeat what's already around the cursor.
    const t = ed.text();
    const line = ed.cursorLine();
    const ctx_from = t.lineStart(line -| 40);
    const ctx_to = t.lineEnd(@min(line + 40, t.lineCount() - 1));
    const prefix_on_line = t.slice(t.lineStart(line), ed.view.cursor);
    const suggestion = Ghost.dropRepeats(tidied, prefix_on_line, t.slice(ctx_from, ctx_to));
    if (suggestion.len == 0) return;
    // Chinese or Japanese in a file that has none: the model drifting.
    const w = window(ed, a.pos);
    if (Ghost.foreignScript(suggestion, t.slice(w.from, w.to))) return;
    clearAiSuggestion(ed);
    ed.ai.suggestion = .{ .buffer = ed.buffer, .pos = a.pos, .text = ed.gpa.dupe(u8, suggestion) catch return };
}

pub const AiPart = enum { all, line, char };

/// The start of `rest` (not empty) that `part` takes: all of it, its
/// current line (at a line break, the break and the next line), or one
/// character.
pub fn partOf(rest: []const u8, part: AiPart) []const u8 {
    const n = switch (part) {
        .all => rest.len,
        .line => blk: {
            const start: usize = if (rest[0] == '\n') 1 else 0;
            break :blk start + (std.mem.indexOfScalar(u8, rest[start..], '\n') orelse rest.len - start);
        },
        .char => std.unicode.utf8ByteSequenceLength(rest[0]) catch 1,
    };
    return rest[0..@min(n, rest.len)];
}

/// Takes the suggestion (<A-;>), its current line (<A-l>; at a line break,
/// the break and the next line), or one character (<A-Right>). What's left
/// stays offered. False when there is none.
pub fn acceptAiSuggestion(ed: *Editor, part: AiPart) !bool {
    const rest = aiSuggestionHere(ed) orelse return false;
    const taken = try ed.gpa.dupe(u8, partOf(rest, part));
    defer ed.gpa.free(taken);
    // Typing it in keeps the rest of the suggestion on offer.
    try ed.insertText(taken);
    if (aiSuggestionHere(ed) == null) clearAiSuggestion(ed);
    return true;
}
