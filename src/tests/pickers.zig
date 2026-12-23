//! Editor tests: pickers.

const std = @import("std");
const testing = std.testing;
const notifications = @import("../editor/notifications.zig");
const lsp_actions = @import("../editor/lsp_actions.zig");
const Editor = @import("../Editor.zig");
const Mode = Editor.Mode;
const support = @import("support.zig");
const testEditor = support.testEditor;
const expectText = support.expectText;
const settlePicker = support.settlePicker;

test "leader menu: rows keep their keys; a selection survives the menus" {
    var ed = try testEditor("hello world");
    defer ed.deinit();
    try ed.feed("<Space>");
    try testing.expectEqual(.leader, ed.picker.?.kind);
    try testing.expectEqual(Mode.picker_normal, ed.mode);
    try ed.feed("t"); // SPC t: the toggles
    try testing.expectEqual(.toggles, ed.picker.?.kind);
    try ed.feed("<Esc><Esc>");
    // Visual, through two menus (SPC f f): the selection is the query.
    try ed.feed("0viw<Space>ff");
    try testing.expectEqual(.browse, ed.picker.?.kind);
    try testing.expectEqualStrings("hello", ed.picker.?.query.items());
    try ed.feed("<Esc><Esc>");
    // i filters the leader menu (its / is grep).
    try ed.feed("<Space>iwindo");
    settlePicker(&ed);
    try testing.expectEqualStrings("Windows", ed.picker.?.itemAt(0).?.text);
    try ed.feed("<Esc><Esc>");
}

test "the start screen, opened before the window or terminal is up, wakes it when its rows are in" {
    const Woken = struct {
        var n: std.atomic.Value(u32) = .init(0);
        fn wake() void {
            _ = n.fetchAdd(1, .monotonic);
        }
    };
    var ed = try testEditor("");
    defer ed.deinit();
    // main.zig opens it first; the front end comes up after.
    try ed.openPicker(.start, "");
    Editor.setFrontEndWake(Woken.wake);
    defer Editor.setFrontEndWake(null);
    try ed.feed("iFind");
    settlePicker(&ed);
    try testing.expect(Woken.n.load(.monotonic) > 0);
}

/// Ticks the picker until its preview's colours are in (they come from
/// another thread).
fn settleColors(ed: *Editor) !void {
    const p = ed.picker.?;
    var waited: usize = 0;
    while (p.preview.later != null) : (waited += 1) {
        if (waited == 20_000) return error.ColorsNeverCame;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
        p.updatePreview();
    }
}

fn expectColored(ed: *Editor) !void {
    const pv = &ed.picker.?.preview;
    try testing.expectEqual(pv.text.items.len, pv.styles.items.len);
    for (pv.styles.items) |st| {
        if (st != .none) return;
    }
    return error.NotColored;
}

test "a picker's preview shows a big file's text at once, its colours come from another thread" {
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(testing.allocator);
    for (0..1000) |_| try big.appendSlice(testing.allocator, "const x = 1;\n");
    var ed = try support.testEditorAs("x.zig", big.items);
    defer ed.deinit();
    try ed.openPicker(.buffers, "");
    settlePicker(&ed);
    const p = ed.picker.?;
    p.updatePreview();
    try testing.expectEqualStrings(big.items, p.preview.text.items);
    try testing.expect(p.preview.numbered);
    try settleColors(&ed);
    try testing.expectEqualStrings(big.items, p.preview.text.items);
    try expectColored(&ed);
}

test "a small file in a loaded grammar is coloured with its text" {
    var ed = try support.testEditorAs("x.zig", "const x = 1;\n");
    defer ed.deinit();
    _ = @import("../syntax/languages.zig").forPath("x.zig").?.highlights();
    try ed.openPicker(.buffers, "");
    settlePicker(&ed);
    const p = ed.picker.?;
    p.updatePreview();
    try testing.expectEqual(null, p.preview.later);
    try expectColored(&ed);
}

test "moving on before a preview is coloured: the new one gets its own colours" {
    var ed = try testEditor("");
    defer ed.deinit();
    try ed.openFile("src/picker/sources.zig");
    try ed.openFile("src/commands.zig");
    try ed.openPicker(.buffers, "");
    settlePicker(&ed);
    const p = ed.picker.?;
    p.selected = 1; // (the list opens on the buffer you're in, the first row)
    p.updatePreview();
    const first = p.preview.text.items.len;
    p.move(-1);
    p.updatePreview();
    try testing.expect(p.preview.text.items.len != first);
    try settleColors(&ed);
    try expectColored(&ed);
    // Closing it while one is being coloured stops that.
    p.move(1);
    p.updatePreview();
    try testing.expect(p.preview.later != null);
    try ed.feed("<Esc>");
    try testing.expectEqual(null, ed.picker);
}

test "escape leaves the leader menu" {
    var ed = try testEditor("abc");
    defer ed.deinit();
    try ed.feed("<Space>f<Esc>");
    try testing.expectEqual(0, ed.pending_len);
    try testing.expectEqual(null, ed.picker);
    try ed.feed("x"); // a plain command works again
    try expectText(&ed, "bc");
}

test "SPC q: a quit menu; q is smart quit, k kills all and quits" {
    var ed = try testEditor("x");
    defer ed.deinit();
    try ed.feed("ia<Esc><Space>q");
    try testing.expectEqual(.leader_close, ed.picker.?.kind);
    try ed.feed("q"); // smart quit: unsaved, so it refuses
    try testing.expect(!ed.should_quit);
    try ed.feed("<Space>qk"); // kill all: quits anyway
    try testing.expect(ed.should_quit);
}

test "command picker: fuzzy search and accept" {
    var ed = try testEditor("x");
    defer ed.deinit();
    try ed.feed("ia<Esc>"); // modified, so quit_without_saving is observable
    try ed.feed("<Space>fc");
    try testing.expectEqual(.picker, ed.mode);
    try ed.feed("quitwo<CR>");
    try testing.expectEqual(null, ed.picker);
    try testing.expect(ed.should_quit);
}

test "prefix switches sources; Esc closes and resume restores" {
    var ed = try testEditor("");
    defer ed.deinit();
    try ed.feed("<Space><Space>");
    try testing.expectEqual(.browse, ed.picker.?.kind);
    try ed.feed(">savefi");
    try testing.expectEqual(.commands, ed.picker.?.kind);
    try testing.expectEqualStrings("savefi", ed.picker.?.activeQuery());
    ed.picker.?.sync();
    try testing.expectEqualStrings("save_file", ed.picker.?.itemAt(0).?.text);
    try ed.feed("<Esc><Esc>");
    try testing.expectEqual(.normal, ed.mode);
    try ed.feed("<Space>'");
    try testing.expectEqualStrings(">savefi", ed.picker.?.query.items());
}

test "picker: vim keys edit the query in normal mode" {
    var ed = try testEditor("");
    defer ed.deinit();
    try ed.openPicker(.commands, "");
    try ed.feed("open file here");
    const q = &ed.picker.?.query;
    try ed.feed("<Esc>");
    try testing.expectEqual(Mode.picker_normal, ed.mode);
    try testing.expectEqual(13, q.cursor); // on the last `e`, like vim
    try ed.feed("bdw");
    try testing.expectEqualStrings("open file ", q.items());
    try ed.feed("0wciwthe<Esc>");
    try testing.expectEqualStrings("open the ", q.items());
    try ed.feed("u");
    try testing.expectEqualStrings("open file ", q.items());
    try ed.feed("0x");
    try testing.expectEqualStrings("pen file ", q.items());
    try ed.feed("Io<Esc>");
    try testing.expectEqualStrings("open file ", q.items());
    try ed.feed("$D");
    try testing.expectEqualStrings("open file", q.items());
    try ed.feed("0yiw$p");
    try testing.expectEqualStrings("open fileopen", q.items());
    try ed.feed("S");
    try testing.expectEqual(Mode.picker, ed.mode);
    try testing.expectEqualStrings("", q.items());
    // Typing goes where the cursor is.
    try ed.feed("ac<Left>b");
    try testing.expectEqualStrings("abc", q.items());
    // j / k still move through the results; Esc closes.
    try ed.feed("<Esc>j<Esc>");
    try testing.expect(ed.picker == null);
}

test "pickers as menus: buffers' actions, the S-Tab menu, toggles, row keys" {
    var ed = try testEditor("main");
    defer ed.deinit();
    // Buffers: n makes one, x closes it, the list stays open and shows it.
    try ed.feed("<Space>bn");
    try testing.expectEqual(null, ed.picker);
    try testing.expectEqual(2, ed.buffers.items.len);
    try ed.feed("<Space>b");
    settlePicker(&ed);
    try ed.feed("<C-x>"); // Ctrl-x closes the selected one (as while typing)
    settlePicker(&ed);
    try testing.expectEqual(1, ed.buffers.items.len);
    try testing.expect(ed.picker != null);
    try testing.expectEqual(1, ed.picker.?.rowCount());
    // Tab: the action menu for the row; "new" from it.
    try ed.feed("<S-Tab>");
    try testing.expectEqual(.open_in, ed.picker.?.kind);
    settlePicker(&ed);
    try ed.feed("inew<CR>");
    try testing.expectEqual(2, ed.buffers.items.len);
    try ed.feed("<Esc>");
    // In the Tab menu the keys beside the rows run them too.
    try ed.feed("<Space>b");
    settlePicker(&ed);
    try ed.feed("<S-Tab>");
    settlePicker(&ed);
    try ed.feed("n"); // a letter in its normal mode
    try testing.expectEqual(null, ed.picker);
    try testing.expectEqual(3, ed.buffers.items.len);
    try ed.feed("<Space>b");
    settlePicker(&ed);
    try ed.feed("<S-Tab>");
    settlePicker(&ed);
    try ed.feed("<C-x>"); // a Ctrl key: closes the row, the list comes back
    settlePicker(&ed);
    try testing.expectEqual(2, ed.buffers.items.len);
    try testing.expectEqual(.buffers, ed.picker.?.kind);
    try ed.feed("<Esc><Esc>");
    // Toggles: Enter flips one and the list stays, with the new state.
    const wrap = ed.options.wrap;
    try ed.feed("<Space>tline wrap");
    settlePicker(&ed);
    try ed.feed("<CR>");
    try testing.expectEqual(!wrap, ed.options.wrap);
    try testing.expect(ed.picker != null);
    settlePicker(&ed);
    try testing.expectEqualStrings(if (wrap) "off" else "on", ed.picker.?.itemAt(0).?.detail);
    try ed.feed("<Esc><Esc>");
    try testing.expectEqual(null, ed.picker);
    // A menu: a row's key runs it (W: trim trailing whitespace).
    try ed.text().insert(ed.gpa, 0, "x   ");
    try ed.feed("<Space>l");
    settlePicker(&ed);
    try ed.feed("W");
    try testing.expectEqual(null, ed.picker);
    try testing.expect(std.mem.indexOf(u8, ed.text().slice(0, ed.text().len()), "x   ") == null);
}

test "jumplist: C-o / C-i, one entry per line, the picker" {
    var ed = try testEditor("a\nb\nc\nd\ne");
    defer ed.deinit();
    try ed.feed("jG"); // from line 2 to the end
    try ed.feed("gg"); // from the end to the top
    try ed.feed("/d<CR>"); // a search is a jump too
    try testing.expectEqual(3, ed.cursorLine());
    try ed.feed("<C-o>");
    try testing.expectEqual(0, ed.cursorLine());
    try ed.feed("<C-o>");
    try testing.expectEqual(4, ed.cursorLine());
    try ed.feed("<C-o>");
    try testing.expectEqual(1, ed.cursorLine());
    try ed.feed("<C-o>"); // nothing older
    try testing.expectEqual(1, ed.cursorLine());
    try ed.feed("<C-i><C-i><Tab>");
    try testing.expectEqual(3, ed.cursorLine()); // back where we started
    // Edits above keep entries on their text.
    try ed.feed("ggOnew<Esc>");
    try ed.feed("<C-o>");
    try testing.expectEqual(4, ed.cursorLine()); // "d" moved down a line
    // The picker lists newest first and goes where you pick.
    try ed.feed("<Space>fj");
    ed.picker.?.sync();
    try testing.expectEqual(.jumps, ed.picker.?.kind);
    try ed.feed("<CR>");
    try testing.expect(ed.picker == null);
}

test "pickers: Esc moves from typing to normal mode, j/k move, q closes" {
    var ed = try testEditor("alpha\nbeta\ngamma");
    defer ed.deinit();
    try ed.feed("<cmd:search_buffer>");
    try testing.expectEqual(.picker, ed.mode); // buffer lines start typing
    try ed.feed("a<Esc>");
    try testing.expectEqual(.picker_normal, ed.mode);
    settlePicker(&ed);
    try ed.feed("jjk"); // moving, not typing
    try testing.expectEqualStrings("a", ed.picker.?.query.items());
    try testing.expectEqual(1, ed.picker.?.selected);
    try ed.feed("Gi"); // back to typing
    try testing.expectEqual(.picker, ed.mode);
    try ed.feed("<Esc><Esc>");
    try testing.expectEqual(null, ed.picker);
    try testing.expectEqual(.normal, ed.mode);
}

test "picker normal mode: j reaches the create row" {
    var ed = try testEditor("");
    defer ed.deinit();
    try ed.feed("<Space><Space>render<Esc>");
    settlePicker(&ed);
    const rows = ed.picker.?.rowCount();
    try ed.feed("j");
    try testing.expectEqual(@min(1, rows - 1), ed.picker.?.selected);
    try ed.feed("<Esc>");
}

test "notifications: toasts expire, progress updates in place, history keeps both" {
    var ed = try testEditor("");
    defer ed.deinit();
    notifications.notify(&ed, .info, "pushed", .{});
    notifications.progress(&ed, 7, true, "zls: indexing {d}%", .{10});
    notifications.progress(&ed, 7, true, "zls: indexing {d}%", .{80});
    try testing.expectEqual(2, ed.toasts.items.len);
    try testing.expectEqualStrings("zls: indexing 80%", ed.toasts.items[1].text());
    try testing.expect(notifications.wantsFrames(&ed));
    // Long after: the plain toast is gone, the busy one stays until done.
    ed.now = notifications.timeAfter(&ed, 60_000);
    notifications.pruneToasts(&ed);
    try testing.expectEqual(1, ed.toasts.items.len);
    notifications.progress(&ed, 7, false, "zls: done", .{});
    ed.now = notifications.timeAfter(&ed, 60_000);
    notifications.pruneToasts(&ed);
    try testing.expectEqual(0, ed.toasts.items.len);
    ed.setMessage(.err, "oops", .{});
    try ed.feed("<Space>fn");
    settlePicker(&ed);
    try testing.expectEqualStrings("oops", ed.picker.?.itemAt(0).?.text);
    try testing.expectEqualStrings("pushed", ed.picker.?.itemAt(1).?.text);
    try ed.feed("q");
}

test "themes: moving previews, Esc goes back, Enter keeps" {
    var ed = try testEditor("");
    defer ed.deinit();
    ed.theme.names = &.{ "one", "two", "three" };
    try ed.feed("<cmd:pick_theme>");
    settlePicker(&ed);
    try ed.feed("j");
    settlePicker(&ed);
    try testing.expectEqual(1, ed.theme.index);
    try ed.feed("<Esc>");
    try testing.expectEqual(0, ed.theme.index);
    try ed.feed("<cmd:pick_theme>");
    settlePicker(&ed);
    try ed.feed("jj<CR>");
    try testing.expectEqual(2, ed.theme.index);
}

test "colour wheel: SPC l c edits the colour at the cursor; Enter writes, Esc leaves it, one undo" {
    var ed = try testEditor("a = #ff0000; b = 0x0000FF;");
    defer ed.deinit();
    try ed.feed("<cmd:pick_color>");
    try testing.expect(ed.color_picker != null);
    try testing.expectEqual(4, ed.view.cursor); // on the literal
    try ed.feed("60l<CR>"); // red, 120 degrees round: green
    try expectText(&ed, "a = #00ff00; b = 0x0000FF;");
    try testing.expectEqual(null, ed.color_picker);
    try ed.feed("u");
    try expectText(&ed, "a = #ff0000; b = 0x0000FF;");
    // From past the first literal: the next one, written back in its form.
    try ed.feed("$<cmd:pick_color>");
    try ed.feed("50j<Esc>"); // changed, then cancelled
    try expectText(&ed, "a = #ff0000; b = 0x0000FF;");
    try ed.feed("fb<cmd:pick_color>25Jy<CR>");
    try expectText(&ed, "a = #ff0000; b = 0x000080;");
    try testing.expectEqualStrings("0x000080", ed.registers.get(null).?.text);
    // Keys don't leak to the editor while it is open.
    try ed.feed("<cmd:pick_color>dd");
    try expectText(&ed, "a = #ff0000; b = 0x000080;");
    try ed.feed("q");
    try ed.feed("ggOno colours here<Esc><cmd:pick_color>");
    try testing.expectEqual(null, ed.color_picker);
}

test "pickers: registers paste, undo history travels the tree, help finds keys" {
    var ed = try testEditor("alpha beta");
    defer ed.deinit();
    try ed.feed("\"ayiww\"byiwb"); // (back to the word's start: a yank ends at its end)
    try ed.feed("<Space>fy");
    settlePicker(&ed);
    const p = ed.picker.?;
    var found: ?usize = null;
    for (0..p.rowCount()) |row| if (std.mem.eql(u8, p.itemAt(row).?.detail, "\"a")) {
        found = row;
    };
    for (0..found.?) |_| try ed.feed("j");
    try ed.feed("<CR>");
    try expectText(&ed, "alpha balphaeta");

    // Undo history: two more states, then back to an earlier one and forward
    // to a branch that plain redo could no longer reach.
    try ed.feed("u");
    try expectText(&ed, "alpha beta");
    try ed.feed("x"); // "alpha eta": a second branch from the same state
    try ed.feed("<Space>fu");
    settlePicker(&ed);
    try testing.expectEqual(3, ed.picker.?.rowCount()); // opened, the paste, the x
    try ed.feed("j<CR>"); // the paste's state
    try expectText(&ed, "alpha balphaeta");
    try ed.feed("<Space>fuG<CR>"); // the file as opened
    try expectText(&ed, "alpha beta");

    try ed.feed("<cmd:help_keys>comment / un");
    settlePicker(&ed);
    const h = ed.picker.?;
    try testing.expect(h.rowCount() > 0);
    try testing.expect(std.mem.indexOf(u8, h.itemAt(0).?.text, "Comment / uncomment") != null);
    try ed.feed("<Esc><Esc>");
}

test "pickers: the list of pickers opens one; code actions and project symbols list the server's answers" {
    var ed = try testEditor("");
    defer ed.deinit();
    // SPC f: the menu; / filters it by name, Enter opens the row.
    try ed.feed("<Space>f/undo");
    settlePicker(&ed);
    try testing.expectEqualStrings("Undo history", ed.picker.?.itemAt(0).?.text);
    try ed.feed("<CR>");
    try testing.expectEqual(.undo, ed.picker.?.kind);
    try ed.feed("<Esc><Esc>");
    // SPC f r: recent files, a picker of its own.
    try ed.feed("<Space>fr");
    try testing.expectEqual(.recent, ed.picker.?.kind);
    try ed.feed("<Esc><Esc>");
    // C-t: the same picker in its next scope, the query kept.
    try ed.feed("<Space><Space>main");
    try testing.expectEqual(.browse, ed.picker.?.kind);
    try ed.feed("<C-t>");
    try testing.expectEqual(.buffers, ed.picker.?.kind);
    try testing.expectEqualStrings("main", ed.picker.?.query.items());
    try testing.expectEqual(Mode.picker, ed.mode);
    try ed.feed("<C-t>");
    try testing.expectEqual(.recent, ed.picker.?.kind);
    try ed.feed("<Esc><Esc>");
    // Search: project, then this file.
    try ed.feed("<Space>/x<C-t>");
    try testing.expectEqual(.lines, ed.picker.?.kind);
    try ed.feed("<Esc><Esc>");

    // Code actions: two servers asked. The first has none: no picker, and
    // no "none" yet either (the other may have some).
    ed.code_actions_waiting = 2;
    try lsp_actions.codeActionsArrived(&ed);
    try testing.expectEqual(null, ed.picker);
    try testing.expectEqual(1, ed.code_actions_waiting);
    // The second's: fixes before refactorings, the preferred fix first.
    const gpa = testing.allocator;
    try lsp_actions.addCodeAction(&ed, null, "Extract to function", "refactor.extract", false, try gpa.dupe(u8, "{}"));
    try lsp_actions.addCodeAction(&ed, null, "Remove unused variable", "quickfix", false, try gpa.dupe(u8, "{}"));
    try lsp_actions.addCodeAction(&ed, null, "Add import from \"react-native\"", "quickfix", true, try gpa.dupe(u8, "{}"));
    try lsp_actions.addCodeAction(&ed, null, "Disable no-unused-vars for this line", "quickfix", false, try gpa.dupe(u8, "{}"));
    try lsp_actions.codeActionsArrived(&ed);
    settlePicker(&ed);
    try testing.expectEqual(4, ed.picker.?.rowCount());
    try testing.expectEqualStrings("Add import from \"react-native\"", ed.picker.?.itemAt(0).?.text);
    try testing.expectEqualStrings("preferred fix", ed.picker.?.itemAt(0).?.detail);
    try testing.expectEqualStrings("Remove unused variable", ed.picker.?.itemAt(1).?.text);
    try testing.expectEqualStrings("Disable no-unused-vars for this line", ed.picker.?.itemAt(2).?.text);
    try testing.expectEqualStrings("Extract to function", ed.picker.?.itemAt(3).?.text);
    try ed.feed("q");

    try ed.openPicker(.workspace_symbols, "");
    try lsp_actions.addWorkspaceSymbol(&ed, "handleKey", "fn", "src/Editor.zig", 10, 4);
    try lsp_actions.workspaceSymbolsArrived(&ed); // the server answered: the list fills in
    settlePicker(&ed);
    try testing.expectEqualStrings("handleKey", ed.picker.?.itemAt(0).?.text);
    try testing.expectEqualStrings("fn  src/Editor.zig:11", ed.picker.?.itemAt(0).?.detail);
    try ed.feed("<Esc><CR>");
    try testing.expect(std.mem.endsWith(u8, ed.buffer.path.?, "src/Editor.zig"));
    try testing.expectEqual(10, ed.cursorLine());
}

test "project symbols are named as the file's own list names them: system.init finds System.init" {
    const gpa = testing.allocator;
    var ed = try testEditor("");
    defer ed.deinit();
    // The server is asked for the name only; the picker matches the rest.
    try testing.expectEqualStrings("init", lsp_actions.workspaceQuery("system.init"));
    try testing.expectEqualStrings("init", lsp_actions.workspaceQuery("init"));

    try ed.openPicker(.workspace_symbols, "");
    // zls answers bare names: the file's tree is asked for, once.
    try testing.expect(try lsp_actions.wantWorkspaceFile(&ed, "ecs.zig"));
    try testing.expect(!try lsp_actions.wantWorkspaceFile(&ed, "ecs.zig"));
    try lsp_actions.addWorkspaceSymbol(&ed, "init", "fn", "ecs.zig", 41, 11);
    try lsp_actions.addWorkspaceSymbol(&ed, "init", "fn", "ecs.zig", 145, 11);
    try lsp_actions.workspaceSymbolsArrived(&ed);
    settlePicker(&ed);
    try testing.expectEqualStrings("init", ed.picker.?.itemAt(0).?.text);
    // Its tree arrives: the rows take its names.
    const Symbol = @import("../syntax/objects.zig").Symbol;
    const tree = try gpa.alloc(Symbol, 2);
    tree[0] = .{ .name = try gpa.dupe(u8, "System.init"), .kind = "fn", .line = 41, .col = 11 };
    tree[1] = .{ .name = try gpa.dupe(u8, "World.init"), .kind = "fn", .line = 145, .col = 11 };
    try lsp_actions.workspaceFileArrived(&ed, "ecs.zig", tree);
    settlePicker(&ed);
    try testing.expectEqual(2, ed.picker.?.rowCount());
    try ed.feed("system.init");
    settlePicker(&ed);
    try testing.expectEqual(1, ed.picker.?.rowCount());
    try testing.expectEqualStrings("System.init", ed.picker.?.itemAt(0).?.text);
    // A newer answer for the same file is named from what is known.
    lsp_actions.clearWorkspaceSymbols(&ed);
    try lsp_actions.addWorkspaceSymbol(&ed, "init", "fn", "ecs.zig", 145, 11);
    try testing.expectEqualStrings("World.init", ed.workspace_symbols.items[0].name);
    try ed.feed("<Esc><Esc>");
}

test "pickers that jump to a line centre it" {
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(testing.allocator);
    for (0..200) |i| try lines.print(testing.allocator, "line {d}\n", .{i});
    var ed = try testEditor(lines.items);
    defer ed.deinit();
    ed.setViewSize(20, 40);
    try ed.feed("<cmd:search_buffer>line 150<CR>");
    try testing.expectEqual(150, ed.cursorLine());
    try testing.expectEqual(140, ed.view.top); // ten rows above it
    try ed.feed("ggmaG<cmd:pick_mark><CR>"); // a mark near the top: as centred as the start allows
    try testing.expectEqual(0, ed.cursorLine());
    try testing.expectEqual(0, ed.view.top);
}

test "pickers: Tab goes through the scopes, as Ctrl-t does" {
    var ed = try testEditor("x");
    defer ed.deinit();
    try ed.feed("<Space><Space>");
    const first = ed.picker.?.kind;
    try ed.feed("<Tab>");
    const second = ed.picker.?.kind;
    try testing.expect(second != first);
    try ed.feed("<C-t>");
    try testing.expect(ed.picker.?.kind != second);
}

test "buffers: X closes them all, but those with unsaved changes" {
    var ed = try testEditor("");
    defer ed.deinit();
    try ed.openFile("src/editing/pairs.zig");
    try ed.openFile("src/editing/format.zig");
    try ed.feed("<cmd:new_buffer>iunsaved<Esc>");
    try testing.expectEqual(3, ed.buffers.items.len);
    try ed.feed("<Space>b");
    settlePicker(&ed);
    try ed.feed("X");
    settlePicker(&ed);
    try testing.expectEqual(1, ed.buffers.items.len); // the unsaved one stays
    try testing.expect(ed.buffers.items[0].modified);
    try testing.expect(ed.picker != null);
    // With nothing unsaved, an empty buffer is what is left.
    ed.buffers.items[0].modified = false;
    try ed.feed("X");
    settlePicker(&ed);
    try testing.expectEqual(1, ed.buffers.items.len);
    try testing.expectEqual(0, ed.buffers.items[0].text.len());
    try testing.expectEqual(null, ed.buffers.items[0].path);
}

test "buffers: x again closes one with unsaved changes; another row or key asks afresh" {
    var ed = try testEditor("");
    defer ed.deinit();
    try ed.openFile("src/editing/pairs.zig");
    try ed.feed("<cmd:new_buffer>iunsaved<Esc><cmd:last_buffer>");
    try testing.expectEqual(2, ed.buffers.items.len);
    try ed.feed("<Space>b");
    settlePicker(&ed);
    try ed.feed("jx"); // the other buffer, the unsaved one (the list opens on yours): asks
    try testing.expectEqual(2, ed.buffers.items.len);
    try testing.expect(std.mem.indexOf(u8, ed.message.text(), "x again") != null);
    settlePicker(&ed);
    // Away and back: what it said is gone, so it asks again.
    try ed.feed("j");
    try testing.expectEqual(0, ed.message.len);
    try ed.feed("kx");
    try testing.expectEqual(2, ed.buffers.items.len);
    // So does leaving the list.
    try ed.feed("q");
    try testing.expectEqual(0, ed.message.len);
    try ed.feed("<Space>b");
    settlePicker(&ed);
    try ed.feed("jx");
    try testing.expectEqual(2, ed.buffers.items.len);
    settlePicker(&ed);
    try ed.feed("x"); // again: closed, the list stays
    settlePicker(&ed);
    try testing.expectEqual(1, ed.buffers.items.len);
    try testing.expectEqualStrings("src/editing/pairs.zig", ed.buffers.items[0].path.?);
    try testing.expectEqual(.buffers, ed.picker.?.kind);
}

test "buffers: dd closes like x; C-x while typing; the S-Tab menu's close asks on its row" {
    var ed = try testEditor("");
    defer ed.deinit();
    try ed.openFile("src/editing/pairs.zig");
    try ed.openFile("src/editing/format.zig");
    try ed.feed("<Space>b");
    settlePicker(&ed);
    try ed.feed("jdd"); // the other one; nothing unsaved: closed at once
    settlePicker(&ed);
    try testing.expectEqual(1, ed.buffers.items.len);
    try ed.feed("q<cmd:new_buffer>iunsaved<Esc>");
    try ed.feed("<Space>b");
    settlePicker(&ed);
    try ed.feed("dd"); // the one we're in: the first row, where the list opens
    try testing.expectEqual(2, ed.buffers.items.len);
    try ed.feed("dd");
    settlePicker(&ed);
    try testing.expectEqual(1, ed.buffers.items.len);

    try ed.feed("q<cmd:new_buffer>iunsaved<Esc><Space>b");
    settlePicker(&ed);
    try ed.feed("i<C-x>");
    try testing.expect(std.mem.indexOf(u8, ed.message.text(), "C-x again") != null);
    try ed.feed("<C-x>");
    settlePicker(&ed);
    try testing.expectEqual(1, ed.buffers.items.len);

    try ed.feed("<Esc>q<cmd:new_buffer>iunsaved<Esc><Space>b");
    settlePicker(&ed);
    try ed.feed("<S-Tab>x");
    settlePicker(&ed);
    try testing.expectEqual(2, ed.buffers.items.len);
    try testing.expectEqual(.buffers, ed.picker.?.kind);
    try ed.feed("x"); // the list is back, on the row it asked about
    settlePicker(&ed);
    try testing.expectEqual(1, ed.buffers.items.len);
    try testing.expectEqualStrings("src/editing/format.zig", ed.buffers.items[0].path.?);
}

test "buffers: o and X again close the unsaved ones too" {
    var ed = try testEditor("");
    defer ed.deinit();
    try ed.openFile("src/editing/pairs.zig");
    try ed.feed("<cmd:new_buffer>iunsaved<Esc>");
    try ed.openFile("src/editing/format.zig");
    try ed.openFile("src/editing/emmet.zig");
    // Rows: emmet (where we are), format, unsaved, pairs.
    try ed.feed("<Space>b");
    settlePicker(&ed);
    try ed.feed("Go"); // all but pairs
    settlePicker(&ed);
    try testing.expectEqual(2, ed.buffers.items.len); // and the unsaved one
    try testing.expect(std.mem.indexOf(u8, ed.message.text(), "o again") != null);
    try ed.feed("o"); // still on pairs, though rows above it went
    settlePicker(&ed);
    try testing.expectEqual(1, ed.buffers.items.len);
    try testing.expectEqualStrings("src/editing/pairs.zig", ed.buffers.items[0].path.?);

    try ed.feed("q<cmd:new_buffer><cmd:last_buffer><Space>b");
    settlePicker(&ed);
    try ed.feed("o"); // an empty one goes as well
    settlePicker(&ed);
    try testing.expectEqual(1, ed.buffers.items.len);

    try ed.feed("q<cmd:new_buffer>iunsaved<Esc><Space>bX");
    settlePicker(&ed);
    try testing.expectEqual(1, ed.buffers.items.len);
    try testing.expect(ed.buffers.items[0].modified);
    try ed.feed("X");
    settlePicker(&ed);
    try testing.expectEqual(1, ed.buffers.items.len);
    try testing.expect(!ed.buffers.items[0].modified);
    try testing.expectEqual(0, ed.buffers.items[0].text.len());
}

test "SPC q x closes this buffer without saving; the file on disk is left alone" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const a = try std.fmt.allocPrint(gpa, "{s}/a.txt", .{dir_buf[0..try tmp.dir.realPath(io, &dir_buf)]});
    defer gpa.free(a);
    var ed = try testEditor("other");
    defer ed.deinit();
    ed.options.autosave = false;
    try ed.openFile(a);
    try ed.feed("x<cmd:kill_buffer>"); // refuses, and says how
    try testing.expectEqual(2, ed.buffers.items.len);
    try testing.expect(std.mem.indexOf(u8, ed.message.text(), "SPC q x") != null);
    try ed.feed("<Space>qx");
    try testing.expectEqual(1, ed.buffers.items.len);
    try testing.expect(!ed.should_quit);
    const left = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(64));
    defer gpa.free(left);
    try testing.expectEqualStrings("one\n", left);
    // The last one: an empty buffer is what is left.
    try ed.feed("x<Space>qx");
    try testing.expectEqual(1, ed.buffers.items.len);
    try expectText(&ed, "");
    try testing.expect(!ed.buffer.modified);
}

test "SPC x is the project's errors and warnings" {
    var ed = try testEditor("code");
    defer ed.deinit();
    try ed.feed("<Space>x");
    try testing.expectEqual(.diagnostics, ed.picker.?.kind);
    try ed.feed("<Esc>");
    if (ed.picker != null) try ed.feed("<Esc>");
    try testing.expectEqual(null, ed.picker);
}

test "the errors list has what zile's own Zig check found, not only the server's" {
    var ed = try testEditor("");
    defer ed.deinit();
    try ed.openFile("src/editing/pairs.zig");
    const Diagnostic = @import("../lsp/Lsp.zig").Diagnostic;
    const diags = try ed.gpa.alloc(Diagnostic, 2);
    diags[0] = .{ .line = 2, .col = 4, .end_line = 2, .end_col = 5, .severity = .err, .message = try ed.gpa.dupe(u8, "expected type 'u8'") };
    diags[1] = .{ .line = 9, .col = 0, .end_line = 9, .end_col = 3, .severity = .err, .message = try ed.gpa.dupe(u8, "unused local constant") };
    try ed.check_results.append(ed.gpa, .{ .buffer = ed.buffer, .diags = diags, .libc = false });
    try ed.feed("<Space>x");
    settlePicker(&ed);
    try testing.expectEqual(2, ed.picker.?.rowCount());
    try testing.expectEqualStrings("src/editing/pairs.zig:10:1", ed.picker.?.itemAt(1).?.detail);
    try ed.feed("<Esc>");
}

test "the errors list opens on the error of the cursor's line" {
    var ed = try testEditor("");
    defer ed.deinit();
    try ed.openFile("src/editing/pairs.zig");
    const Diagnostic = @import("../lsp/Lsp.zig").Diagnostic;
    const diags = try ed.gpa.alloc(Diagnostic, 2);
    diags[0] = .{ .line = 2, .col = 4, .end_line = 2, .end_col = 5, .severity = .err, .message = try ed.gpa.dupe(u8, "expected type 'u8'") };
    diags[1] = .{ .line = 9, .col = 0, .end_line = 9, .end_col = 3, .severity = .err, .message = try ed.gpa.dupe(u8, "unused local constant") };
    try ed.check_results.append(ed.gpa, .{ .buffer = ed.buffer, .diags = diags, .libc = false });
    try ed.feed("10G<Space>x");
    settlePicker(&ed);
    try testing.expectEqual(1, ed.picker.?.selected);
    try ed.feed("<Esc>");
    // A line without one: the first row, as before.
    try ed.feed("5G<Space>x");
    settlePicker(&ed);
    try testing.expectEqual(0, ed.picker.?.selected);
    try ed.feed("<Esc>");
}

test "moving through the errors list takes the window to each error; Esc goes back, Enter stays" {
    var ed = try testEditor("");
    defer ed.deinit();
    try ed.openFile("src/editing/pairs.zig");
    const Diagnostic = @import("../lsp/Lsp.zig").Diagnostic;
    const diags = try ed.gpa.alloc(Diagnostic, 2);
    diags[0] = .{ .line = 2, .col = 4, .end_line = 2, .end_col = 5, .severity = .err, .message = try ed.gpa.dupe(u8, "expected type 'u8'") };
    diags[1] = .{ .line = 9, .col = 0, .end_line = 9, .end_col = 3, .severity = .err, .message = try ed.gpa.dupe(u8, "unused local constant") };
    try ed.check_results.append(ed.gpa, .{ .buffer = ed.buffer, .diags = diags, .libc = false });
    try ed.feed("5G<Space>x");
    settlePicker(&ed);
    // Opening it moves nothing.
    try testing.expectEqual(4, ed.cursorLine());
    try ed.feed("j");
    settlePicker(&ed);
    try testing.expectEqual(9, ed.cursorLine());
    try testing.expectEqual(.diagnostics, ed.picker.?.kind);
    try ed.feed("k");
    settlePicker(&ed);
    try testing.expectEqual(2, ed.cursorLine());
    try ed.feed("<Esc>");
    if (ed.picker != null) try ed.feed("<Esc>");
    try testing.expectEqual(4, ed.cursorLine());
    try ed.feed("<Space>x");
    settlePicker(&ed);
    try ed.feed("j");
    settlePicker(&ed);
    try ed.feed("<CR>");
    try testing.expectEqual(null, ed.picker);
    try testing.expectEqual(9, ed.cursorLine());
}

test "SPC x n goes to the next error from the cursor, SPC x N to the one before" {
    var ed = try testEditor("");
    defer ed.deinit();
    try ed.openFile("src/editing/pairs.zig");
    const Diagnostic = @import("../lsp/Lsp.zig").Diagnostic;
    const diags = try ed.gpa.alloc(Diagnostic, 2);
    diags[0] = .{ .line = 2, .col = 4, .end_line = 2, .end_col = 5, .severity = .err, .message = try ed.gpa.dupe(u8, "expected type 'u8'") };
    diags[1] = .{ .line = 9, .col = 0, .end_line = 9, .end_col = 3, .severity = .err, .message = try ed.gpa.dupe(u8, "unused local constant") };
    try ed.check_results.append(ed.gpa, .{ .buffer = ed.buffer, .diags = diags, .libc = false });
    try ed.feed("5G<Space>xn");
    try testing.expectEqual(null, ed.picker);
    try testing.expectEqual(.normal, ed.mode);
    try testing.expectEqual(9, ed.cursorLine());
    try ed.feed("<Space>xN");
    try testing.expectEqual(null, ed.picker);
    try testing.expectEqual(2, ed.cursorLine());
}

test "the errors list puts errors above warnings, whichever came first" {
    var ed = try testEditor("");
    defer ed.deinit();
    try ed.openFile("src/editing/pairs.zig");
    const Diagnostic = @import("../lsp/Lsp.zig").Diagnostic;
    const diags = try ed.gpa.alloc(Diagnostic, 3);
    diags[0] = .{ .line = 2, .col = 0, .end_line = 2, .end_col = 1, .severity = .warning, .message = try ed.gpa.dupe(u8, "a warning") };
    diags[1] = .{ .line = 9, .col = 0, .end_line = 9, .end_col = 3, .severity = .hint, .message = try ed.gpa.dupe(u8, "a hint") };
    diags[2] = .{ .line = 14, .col = 0, .end_line = 14, .end_col = 3, .severity = .err, .message = try ed.gpa.dupe(u8, "an error") };
    try ed.check_results.append(ed.gpa, .{ .buffer = ed.buffer, .diags = diags, .libc = false });
    try ed.feed("<Space>x");
    settlePicker(&ed);
    const p = ed.picker.?;
    try testing.expectEqualStrings("an error", p.itemAt(0).?.text);
    try testing.expectEqualStrings("a warning", p.itemAt(1).?.text);
    try testing.expectEqualStrings("a hint", p.itemAt(2).?.text);
    try testing.expectEqual(1, p.itemAt(0).?.id);
    try ed.feed("<Esc>");
}

test "y in the errors list copies the row with its whole message, Y every row" {
    var ed = try testEditor("");
    defer ed.deinit();
    try ed.openFile("src/editing/pairs.zig");
    const Diagnostic = @import("../lsp/Lsp.zig").Diagnostic;
    const diags = try ed.gpa.alloc(Diagnostic, 2);
    diags[0] = .{ .line = 2, .col = 4, .end_line = 2, .end_col = 5, .severity = .err, .message = try ed.gpa.dupe(u8, "expected type 'u8'\nnote: found 'u16'") };
    diags[1] = .{ .line = 9, .col = 0, .end_line = 9, .end_col = 3, .severity = .err, .message = try ed.gpa.dupe(u8, "unused local constant") };
    try ed.check_results.append(ed.gpa, .{ .buffer = ed.buffer, .diags = diags, .libc = false });
    try ed.feed("<Space>x");
    settlePicker(&ed);
    try ed.feed("y");
    try testing.expectEqualStrings("src/editing/pairs.zig:3:5: expected type 'u8'\nnote: found 'u16'", ed.registers.get(null).?.text);
    try testing.expectEqual(.diagnostics, ed.picker.?.kind);
    try ed.feed("Y");
    try testing.expectEqualStrings("src/editing/pairs.zig:3:5: expected type 'u8'\nnote: found 'u16'\nsrc/editing/pairs.zig:10:1: unused local constant", ed.registers.get(null).?.text);
    try ed.feed("<Esc>");
}

test "the start screen's title carries the version from build.zig.zon" {
    const sources = @import("../picker/sources.zig");
    const version = @import("../version.zig");
    try testing.expect(std.SemanticVersion.parse(version.number) != error.InvalidVersion);
    try testing.expect(std.mem.startsWith(u8, sources.title(.start), "zile " ++ version.number));
    // A debug build says so: 0.13.0d.
    try testing.expectEqualStrings(version.number ++ if (@import("builtin").mode == .debug) "d" else "", version.text);
    try testing.expect(std.mem.startsWith(u8, sources.title(.start), "zile " ++ version.text));
}

/// One frame drawn into a terminal grid, so clicks land on what shows.
const Frame = struct {
    grid: @import("../tui/Grid.zig") = .{},

    fn draw(f: *Frame, ed: *Editor) !void {
        const render = @import("../ui/render.zig");
        const Grid = @import("../tui/Grid.zig");
        const gfx = @import("../ui/gfx.zig");
        try f.grid.resize(testing.allocator, 100, 40);
        gfx.grid = &f.grid;
        defer gfx.grid = null;
        var font = @import("../ui/Font.zig").cells();
        const theme = @import("../ui/Theme.zig").get(ed.theme.index);
        render.draw(ed, &font, theme, render.prepare(ed, &font, @intFromFloat(100 * Grid.cell_w), @intFromFloat(40 * Grid.cell_h)));
    }

    fn deinit(f: *Frame) void {
        f.grid.deinit(testing.allocator);
    }
};

test "mouse: a picker's row is selected by a click, opened by two; a menu's runs on one; outside closes" {
    const hits = @import("../ui/hits.zig");
    const mouse_ops = @import("../editor/mouse_ops.zig");
    var ed = try testEditor("x");
    defer ed.deinit();
    var frame: Frame = .{};
    defer frame.deinit();
    // The command picker: one click selects row 2, two run it.
    try ed.feed("<Space>fc");
    settlePicker(&ed);
    try frame.draw(&ed);
    const at = hits.find(.{ .picker_row = 2 }).?;
    try testing.expectEqual(.taken, std.meta.activeTag(mouse_ops.press(&ed, at[0], at[1], 1)));
    try testing.expectEqual(2, ed.picker.?.selected);
    // Outside the picker: it goes away.
    try frame.draw(&ed);
    try testing.expect(hits.at(1, 1) == null);
    _ = mouse_ops.press(&ed, 1, 1, 1);
    try testing.expectEqual(null, ed.picker);
    // The leader menu: a row runs on one click (SPC q's row: the quit menu).
    try ed.feed("<Space>");
    settlePicker(&ed);
    try frame.draw(&ed);
    const p = ed.picker.?;
    var quit_row: ?usize = null;
    for (0..p.rowCount()) |i| if (p.itemAt(i)) |it| {
        if (std.mem.indexOf(u8, it.text, "Quit") != null) quit_row = i;
    };
    const q = hits.find(.{ .picker_row = quit_row.? }) orelse return error.RowNotDrawn;
    _ = mouse_ops.press(&ed, q[0], q[1], 1);
    try testing.expectEqual(.leader_close, ed.picker.?.kind);
    // A key of the bar at the bottom: as if typed (Esc closes).
    try frame.draw(&ed);
    const esc = hits.findKeys("<Esc>") orelse return error.KeyNotDrawn;
    _ = mouse_ops.press(&ed, esc[0], esc[1], 1);
    if (ed.picker != null) {
        try frame.draw(&ed);
        const esc2 = hits.findKeys("<Esc>").?;
        _ = mouse_ops.press(&ed, esc2[0], esc2[1], 1);
    }
    try testing.expectEqual(null, ed.picker);
}

test "mouse: a click on a key hint types it; a click on the code puts a half typed combo away" {
    const hits = @import("../ui/hits.zig");
    const mouse_ops = @import("../editor/mouse_ops.zig");
    const key_hints = @import("../editor/key_hints.zig");
    var ed = try testEditor("one two three\n");
    defer ed.deinit();
    var frame: Frame = .{};
    defer frame.deinit();
    try ed.feed("d");
    if (!key_hints.shown(&ed)) return error.SkipZigTest;
    try frame.draw(&ed);
    const w = hits.find(.{ .keys = .one(.char('w')) }) orelse return error.HintNotDrawn;
    _ = mouse_ops.press(&ed, w[0], w[1], 1);
    try expectText(&ed, "two three\n");
}

test "mouse: the wheel goes through the SQL results, a picker's rows, and scrolls its preview" {
    const hits = @import("../ui/hits.zig");
    const picker_ops = @import("../editor/picker_ops.zig");
    var ed = try testEditor("x");
    defer ed.deinit();
    var frame: Frame = .{};
    defer frame.deinit();
    // The SQL results: down three rows a notch, anywhere while they are open.
    const row = [_][]const u8{"v"};
    const rows: [20][]const []const u8 = @splat(&row);
    const columns = [_][]const u8{"name"};
    ed.db.grid = try @import("../sql/ResultGrid.zig").init(ed.gpa, &columns, &rows);
    try frame.draw(&ed);
    const g = hits.findScroll(.grid).?;
    try testing.expect(picker_ops.wheel(&ed, g[0], g[1], 3));
    try testing.expectEqual(3, ed.db.grid.?.row);
    try testing.expect(picker_ops.wheel(&ed, 1, 1, -3)); // (outside it, too)
    try testing.expectEqual(0, ed.db.grid.?.row);
    try testing.expect(picker_ops.wheel(&ed, 1, 1, -3)); // (not above the first)
    try testing.expectEqual(0, ed.db.grid.?.row);
    @import("../editor/sql_ops.zig").closeGrid(&ed);
    // A picker's rows: down one a notch.
    try ed.feed("<Space>fc");
    settlePicker(&ed);
    try frame.draw(&ed);
    const l = hits.find(.{ .picker_row = 0 }).?;
    try testing.expect(picker_ops.wheel(&ed, l[0], l[1], 3));
    try testing.expectEqual(1, ed.picker.?.selected);
    // Its preview, when it shows one: scrolled, the row stays.
    if (hits.findScroll(.picker_preview)) |pv| {
        try testing.expectEqual(.picker_preview, hits.scrollAt(pv[0], pv[1]).?);
        try testing.expect(picker_ops.wheel(&ed, pv[0], pv[1], 3));
        try testing.expectEqual(1, ed.picker.?.selected);
    }
    try ed.feed("<Esc><Esc>");
}

test "; after SPC f f opened another file goes back to the place left" {
    var ed = try testEditor("");
    defer ed.deinit();
    try ed.openFile("src/editing/pairs.zig");
    try ed.feed("10G<Space>ff");
    settlePicker(&ed);
    try ed.feed("build.zig.zon");
    for (0..50) |_| {
        settlePicker(&ed);
        if (ed.picker.?.snap.done and ed.picker.?.isCurrent()) break;
        std.Io.sleep(ed.io, .fromMilliseconds(20), .awake) catch {};
    }
    try ed.feed("<CR>");
    try testing.expect(std.mem.endsWith(u8, ed.buffer.path.?, "build.zig.zon"));
    try ed.feed(";");
    try testing.expect(std.mem.endsWith(u8, ed.buffer.path.?, "pairs.zig"));
    try testing.expectEqual(9, ed.cursorLine());
    // And again: back to the file it opened.
    try ed.feed(";");
    try testing.expect(std.mem.endsWith(u8, ed.buffer.path.?, "build.zig.zon"));
}

test "n / N go on through what was stepped through last: errors after SPC x n, the search again after /" {
    var ed = try testEditor("");
    defer ed.deinit();
    try ed.openFile("src/editing/pairs.zig");
    const Diagnostic = @import("../lsp/Lsp.zig").Diagnostic;
    const diags = try ed.gpa.alloc(Diagnostic, 3);
    diags[0] = .{ .line = 2, .col = 0, .end_line = 2, .end_col = 5, .severity = .err, .message = try ed.gpa.dupe(u8, "one") };
    diags[1] = .{ .line = 9, .col = 0, .end_line = 9, .end_col = 3, .severity = .err, .message = try ed.gpa.dupe(u8, "two") };
    diags[2] = .{ .line = 14, .col = 0, .end_line = 14, .end_col = 3, .severity = .err, .message = try ed.gpa.dupe(u8, "three") };
    try ed.check_results.append(ed.gpa, .{ .buffer = ed.buffer, .diags = diags, .libc = false });
    try ed.feed("gg<Space>xn");
    try testing.expectEqual(2, ed.cursorLine());
    try ed.feed("n");
    try testing.expectEqual(9, ed.cursorLine());
    try ed.feed("n");
    try testing.expectEqual(14, ed.cursorLine());
    try ed.feed("N");
    try testing.expectEqual(9, ed.cursorLine());
    // Enter on a row of the errors list: the same.
    try ed.feed("gg<Space>x");
    settlePicker(&ed);
    try ed.feed("<CR>n");
    try testing.expectEqual(9, ed.cursorLine());
    // A search takes n back.
    try ed.feed("gg/const<CR>");
    const first = ed.view.cursor;
    try ed.feed("n");
    try testing.expect(ed.view.cursor > first);
    try testing.expect(std.mem.startsWith(u8, ed.text().slice(ed.view.cursor, ed.view.cursor + 5), "const"));
    // And every pair names commands that exist.
    const commands = @import("../commands.zig");
    for (Editor.stepping.pairs) |p| {
        try testing.expect(commands.find(p.next) != null);
        try testing.expect(commands.find(p.prev) != null);
        for (p.starts) |s| try testing.expect(commands.find(s) != null);
    }
}

test "SPC w n goes round the windows, n on and N back" {
    var ed = try testEditor("a\nb");
    defer ed.deinit();
    try ed.feed("<cmd:split_right><cmd:split_right>");
    const start = ed.window;
    try ed.feed("<Space>wn");
    try testing.expectEqual(null, ed.picker);
    const second = ed.window;
    try testing.expect(second != start);
    try ed.feed("n");
    try testing.expect(ed.window != second and ed.window != start);
    try ed.feed("N");
    try testing.expectEqual(second, ed.window);
    try ed.feed("N");
    try testing.expectEqual(start, ed.window);
}

test "Enter on a row of a search of the file: n goes to the row after it, N back" {
    var ed = try testEditor("");
    defer ed.deinit();
    try ed.openFile("src/editing/pairs.zig");
    try ed.feed("<cmd:search_buffer>import");
    for (0..50) |_| {
        settlePicker(&ed);
        if (ed.picker.?.snap.done and ed.picker.?.isCurrent()) break;
        std.Io.sleep(ed.io, .fromMilliseconds(20), .awake) catch {};
    }
    try testing.expect(ed.picker.?.rowCount() >= 3);
    try ed.feed("<CR>");
    try testing.expectEqual(.rows, ed.step.kind);
    const a = ed.cursorLine();
    try ed.feed("n");
    const b = ed.cursorLine();
    try testing.expect(a != b);
    try ed.feed("n");
    const c = ed.cursorLine();
    try testing.expect(c != a and c != b);
    try ed.feed("N");
    try testing.expectEqual(b, ed.cursorLine());
}
