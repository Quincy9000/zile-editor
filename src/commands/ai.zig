//! The AI: the conversation with Claude (or DeepSeek), Claude Code's
//! terminal, and the suggestions while typing.

const claude_panel = @import("../editor/claude_panel.zig");
const claude_chat = @import("../editor/claude_chat.zig");
const ai_ghost = @import("../editor/ai_ghost.zig");
const ai_fill = @import("../editor/ai_fill.zig");

const cmds = @import("../commands.zig");
const Command = cmds.Command;
const Context = cmds.Context;
const Handler = cmds.Handler;

const openPicker = @import("pickers.zig").openPicker;

pub const commands = [_]Command{
    .{ .name = "ai_accept", .doc = "Take the AI suggestion", .run = aiAccept(.all), .hidden = true },
    .{ .name = "ai_accept_line", .doc = "Take a line of the AI suggestion", .run = aiAccept(.line), .hidden = true },
    .{ .name = "ai_accept_char", .doc = "Take a character of the AI suggestion", .run = aiAccept(.char), .hidden = true },
    .{ .name = "claude_menu", .doc = "AI (Claude, DeepSeek)", .run = openPicker(.leader_claude) },
    .{ .name = "toggle_ai_complete", .doc = "AI completion", .run = toggleAi },
    .{ .name = "ai_fill", .doc = "AI: fill in at the cursor (again: stop asking)", .run = aiFill, .once = true },
    .{ .name = "ai_backend", .doc = "AI: who fills in (the local model, Anthropic, DeepSeek)", .run = openPicker(.ai_backends), .once = true },
    .{ .name = "claude_chat", .doc = "AI: continue the conversation (shows it, or hides it from inside)", .run = claudeCmd(.chat), .once = true, .needs = "claude" },
    .{ .name = "claude_commands", .doc = "AI: the conversation's slash commands", .run = claudeCmd(.commands), .once = true, .needs = "claude" },
    .{ .name = "claude_model", .doc = "AI: the model that answers", .run = claudeCmd(.model), .once = true, .needs = "claude" },
    .{ .name = "claude_mode", .doc = "AI: how much it may do without asking", .run = claudeCmd(.mode), .once = true, .needs = "claude" },
    .{ .name = "claude_effort", .doc = "AI: how hard it thinks (effort)", .run = claudeCmd(.effort), .once = true, .needs = "claude" },
    .{ .name = "claude_usage", .doc = "AI: how much of your Claude limits is used", .run = claudeCmd(.usage), .once = true, .needs = "claude" },
    .{ .name = "claude_resume", .doc = "AI: switch to another conversation of this project", .run = claudeCmd(.resume_), .once = true, .needs = "claude" },
    .{ .name = "claude_rewrite", .doc = "AI: rewrite the selection in place", .run = claudeCmd(.rewrite), .once = true, .needs = "claude" },
    .{ .name = "claude_stop", .doc = "AI: stop what it is doing", .run = claudeCmd(.stop), .once = true },
    .{ .name = "claude_new", .doc = "AI: a new conversation", .run = claudeCmd(.new), .once = true, .needs = "claude" },
    .{ .name = "chat_backend", .doc = "AI: who answers in the conversation (Claude, DeepSeek)", .run = openPicker(.chat_backends), .once = true, .needs = "claude" },
    .{ .name = "claude_panel", .doc = "Claude Code's own terminal", .run = claudeCmd(.panel), .once = true, .needs = "claude" },
    .{ .name = "claude_send", .doc = "AI: send the selection / file to the conversation", .run = claudeCmd(.send), .once = true, .needs = "claude" },
    .{ .name = "claude_ask", .doc = "AI: say something to the conversation (a box; Enter sends)", .run = claudeCmd(.ask), .once = true, .needs = "claude" },
    .{ .name = "claude_accept", .doc = "AI: accept the proposed change", .run = claudeCmd(.accept), .once = true },
    .{ .name = "claude_reject", .doc = "AI: reject the proposed change", .run = claudeCmd(.reject), .once = true },
};

/// <A-;> / <A-l> / <A-Right>: all of the gray AI suggestion, a line of
/// it, or one character.
fn aiAccept(comptime part: ai_ghost.AiPart) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            // A completion asked for by hand first, else the one that
            // came while typing.
            if (try ai_fill.accept(c.ed, part)) return;
            _ = try ai_ghost.acceptAiSuggestion(c.ed, part);
        }
    }.run;
}

/// `SPC a f`, `<A-f>`: a model writes what belongs at the cursor, shown
/// to take or drop.
fn aiFill(c: Context) !void {
    try ai_fill.press(c.ed);
}

/// <Tab> without a completion popup: the next placeholder, else a tab.
/// `SPC t a`: AI completion on/off (on again also retries a model that
/// couldn't be reached).
fn toggleAi(c: Context) !void {
    const ed = c.ed;
    const on = !ed.options.ai_complete or ed.ai.out_of_reach;
    ed.options.ai_complete = on;
    ed.ai.out_of_reach = false;
    ai_ghost.clearAiSuggestion(ed);
    ed.setMessage(.info, "AI completion {s}", .{if (on) "on" else "off"});
}

fn claudeCmd(comptime action: enum { chat, commands, model, mode, effort, usage, resume_, rewrite, stop, new, panel, send, ask, accept, reject }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            switch (action) {
                .panel => claude_panel.toggleClaude(ed) catch |err| switch (err) {
                    error.NoApiKey => ed.setMessage(.err, "{s} needs its API key in the environment zile starts in (SPC a d: who answers)", .{claude_chat.who(ed)}),
                    else => ed.setMessage(.err, "could not start Claude Code: {s}", .{@errorName(err)}),
                },
                .chat => try claude_chat.toggle(ed),
                .commands => try claude_chat.menu(ed, .commands),
                .model => try claude_chat.menu(ed, .models),
                .mode => try claude_chat.menu(ed, .modes),
                .effort => try claude_chat.menu(ed, .efforts),
                .usage => try claude_chat.menu(ed, .usage),
                .resume_ => try claude_chat.menu(ed, .sessions),
                .rewrite => try @import("../editor/claude_inline.zig").prompt(ed),
                .stop => claude_chat.stop(ed),
                .new => try claude_chat.startOver(ed),
                .send => try claude_panel.claudeMention(ed),
                .ask => try claude_panel.claudeAskPrompt(ed),
                .accept => claude_panel.claudeResolve(ed, true),
                .reject => claude_panel.claudeResolve(ed, false),
            }
        }
    }.run;
}
