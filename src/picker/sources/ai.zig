//! The AI menu, the AI backends, and the Claude chat's lists (commands,
//! models, modes, efforts, usage, sessions).

const std = @import("std");
const Editor = @import("../../Editor.zig");
const Items = @import("../Items.zig");
const Item = Items.Item;
const claude_chat = @import("../../editor/claude_chat.zig");
const ai_fill = @import("../../editor/ai_fill.zig");
const Chat = @import("../../ai/Chat.zig");

const sources = @import("../sources.zig");
const Preview = sources.Preview;
const StartMode = sources.StartMode;

const Menu = @import("menus.zig").Menu;

/// `SPC a`.
pub const ClaudeMenu = Menu("AI", &.{
    .{ .key = 'a', .label = "Continue the conversation", .command = "claude_chat" },
    .{ .key = '/', .label = "Slash commands", .command = "claude_commands" },
    .{ .key = 'm', .label = "Model", .command = "claude_model" },
    .{ .key = 'e', .label = "Effort (how hard it thinks)", .command = "claude_effort" },
    .{ .key = 'p', .label = "Permission mode (ask first, accept edits, plan)", .command = "claude_mode" },
    .{ .key = 'u', .label = "Usage (your Claude limits, the context)", .command = "claude_usage" },
    .{ .key = 'w', .label = "Rewrite the selection in place...", .command = "claude_rewrite" },
    .{ .key = 'f', .label = "Fill in at the cursor (AI; Alt-; takes it)", .command = "ai_fill" },
    .{ .key = 'b', .label = "Fill-in backend (Local, Anthropic, DeepSeek)", .command = "ai_backend" },
    .{ .key = 'd', .label = "Who answers (Claude, DeepSeek)", .command = "chat_backend" },
    .{ .key = 'r', .label = "Switch to another conversation...", .command = "claude_resume" },
    .{ .key = 'x', .label = "Stop what it is doing", .command = "claude_stop" },
    .{ .key = 'c', .label = "A new conversation", .command = "claude_new" },
    .{ .key = 't', .label = "Claude Code's own terminal", .command = "claude_panel" },
    .{ .key = 's', .label = "Send the file / selection to the conversation", .command = "claude_send" },
    .{ .key = 'i', .label = "Tell it... (a box: Enter sends, you stay in the code)", .command = "claude_ask" },
});

/// `SPC a b`: who writes a completion asked for by hand. Anthropic is
/// listed without its key too, as not available, so it is plain why.
pub const AiBackends = struct {
    pub const title = "AI completion: who answers";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    const backends = std.enums.values(ai_fill.Backend);

    pub fn fill(ed: *Editor, items: *Items) !void {
        for (backends, 0..) |b, i| {
            var buf: [200]u8 = undefined;
            const r = ai_fill.row(ed, b, &buf);
            try items.append(.{ .text = r.text, .detail = r.detail, .id = @intCast(i) });
        }
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        if (item.id < backends.len) ai_fill.setBackend(ed, backends[item.id]);
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        if (item.id >= backends.len) return;
        try out.text.appendSlice(ed.gpa, switch (backends[item.id]) {
            .local =>
            \\The model on this machine, through Ollama: the one that
            \\suggests while you type ($OLLAMA_HOST, $ZILE_AI_MODEL).
            \\Nothing leaves the machine and nothing is paid for.
            \\
            \\SPC a f (Alt-f while typing) asks for what belongs at the
            \\cursor. Alt-; takes what it wrote, Esc drops it.
            \\
            \\The one you pick here is remembered: it is written to
            \\config.zon as aibackend.
            ,
            .anthropic =>
            \\Claude, through Anthropic's API: the model named by aimodel
            \\in config.zon (claude-haiku-5-5 unless you change it). The
            \\whole file is sent with each question, and each is paid for.
            \\
            \\The one you pick here is remembered: it is written to
            \\config.zon as aibackend.
            \\
            \\Needs ANTHROPIC_API_KEY in the environment zile starts in.
            ,
            .deepseek =>
            \\DeepSeek, through its Anthropic-compatible API: the model
            \\named by deepseekmodel in config.zon (deepseek-flash unless
            \\you change it). The whole file is sent with each question,
            \\and each is paid for.
            \\
            \\The one you pick here is remembered: it is written to
            \\config.zon as aibackend.
            \\
            \\Needs DEEPSEEK_API_KEY (or DEEPSEEK_API) in the environment
            \\zile starts in.
            ,
        });
    }
};

/// `SPC a d`: who answers in the conversation. DeepSeek is listed without
/// its key too, as not available.
pub const ChatBackends = struct {
    pub const title = "Conversation: who answers";
    pub const prefix: ?u8 = null;
    pub const start_mode: StartMode = .normal;

    const backends = std.enums.values(Chat.Backend);

    pub fn fill(ed: *Editor, items: *Items) !void {
        for (backends, 0..) |b, i| {
            const detail = if (!claude_chat.backendAvailable(ed, b)) "no API key" else if (ed.options.chat_backend == b) "current" else "";
            try items.append(.{ .text = b.title(), .detail = detail, .id = @intCast(i) });
        }
    }

    pub fn accept(ed: *Editor, item: Item) !void {
        if (item.id < backends.len) claude_chat.setBackend(ed, backends[item.id]);
    }

    pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
        if (item.id >= backends.len) return;
        try out.text.appendSlice(ed.gpa, switch (backends[item.id]) {
            .claude =>
            \\Claude Code as it is signed in (your subscription, or its
            \\own key): the model picker (SPC a m) chooses among Claude's.
            \\
            \\The one you pick here is remembered: it is written to
            \\config.zon as chatbackend. A change starts a new
            \\conversation.
            ,
            .deepseek =>
            \\The same Claude Code, its tools and permission questions
            \\too, pointed at DeepSeek's Anthropic-compatible API with
            \\your DeepSeek key (Claude's credentials aren't passed on).
            \\deepseek-flash answers; choosing Opus in the model picker
            \\(SPC a m) asks deepseek-v4-pro. Each message is paid for
            \\with DeepSeek.
            \\
            \\The one you pick here is remembered: it is written to
            \\config.zon as chatbackend. A change starts a new
            \\conversation.
            \\
            \\Needs DEEPSEEK_API_KEY (or DEEPSEEK_API) in the environment
            \\zile starts in.
            ,
        });
    }
};

/// `SPC a /`, `m`, `e`, `p`, `u`: what the CLI says it has (its slash
/// commands, its models, the model's effort levels), the permission modes,
/// and how much is used, each a list to pick from (usage: to look at).
pub fn ClaudeList(comptime which: claude_chat.Menu) type {
    return struct {
        pub const title = switch (which) {
            .commands => "AI: slash commands",
            .models => "AI: model",
            .modes => "AI: permission mode",
            .efforts => "AI: effort",
            .usage => "AI: usage",
            .sessions => "AI: switch to a conversation",
        };
        pub const prefix: ?u8 = null;
        pub const start_mode: StartMode = if (which == .commands or which == .sessions) .insert else .normal;

        const Row = struct { text: []const u8, detail: []const u8 = "", current: bool = false };

        /// The rows, in `a`.
        fn rows(ed: *Editor, a: std.mem.Allocator) ![]const Row {
            const c = ed.chat orelse return &.{};
            var list: std.ArrayList(Row) = .empty;
            switch (which) {
                .commands => for (c.commands) |r| try list.append(a, .{ .text = try std.fmt.allocPrint(a, "/{s}", .{r.name}), .detail = r.description }),
                .models => for (c.models) |r| try list.append(a, .{
                    .text = if (r.title.len > 0) r.title else r.name,
                    .detail = r.description,
                    // The one chosen, else the one the CLI says answers.
                    .current = std.mem.eql(u8, c.want_model orelse c.model, r.name),
                }),
                .modes => for (c.modes) |name| try list.append(a, .{ .text = name, .current = c.modeInUse(name) }),
                .efforts => for (c.efforts()) |level| try list.append(a, .{ .text = level, .current = std.mem.eql(u8, c.effort, level) }),
                .sessions => for (c.listed) |sn| {
                    var tb: [32]u8 = undefined;
                    try list.append(a, .{ .text = sn.first, .detail = try a.dupe(u8, claude_chat.ago(ed, sn.modified, &tb)), .current = if (c.session) |id| std.mem.eql(u8, id, sn.id) else false });
                },
                .usage => {
                    const u = c.usage;
                    var tb: [64]u8 = undefined;
                    if (u.five_hour) |pct| try list.append(a, .{
                        .text = try std.fmt.allocPrint(a, "5-hour limit    {d:.0}% used", .{pct}),
                        .detail = try a.dupe(u8, claude_chat.until(ed, u.five_hour_resets, &tb)),
                    });
                    if (u.week) |pct| try list.append(a, .{
                        .text = try std.fmt.allocPrint(a, "Weekly limit    {d:.0}% used", .{pct}),
                        .detail = try a.dupe(u8, claude_chat.until(ed, u.week_resets, &tb)),
                    });
                    if (u.context_max > 0) try list.append(a, .{
                        .text = try std.fmt.allocPrint(a, "Context         {d}% full", .{u.context_tokens * 100 / u.context_max}),
                        .detail = try std.fmt.allocPrint(a, "{d}k of {d}k tokens", .{ u.context_tokens / 1000, u.context_max / 1000 }),
                    });
                    try list.append(a, .{
                        .text = try std.fmt.allocPrint(a, "This conversation  ${d:.2}", .{c.cost}),
                        .detail = if (c.model.len > 0) try std.fmt.allocPrint(a, "{s}{s}{s}", .{ c.model, if (c.effort.len > 0) ", effort " else "", c.effort }) else "",
                    });
                },
            }
            return list.items;
        }

        pub fn fill(ed: *Editor, items: *Items) !void {
            var arena: std.heap.ArenaAllocator = .init(ed.gpa);
            defer arena.deinit();
            for (try rows(ed, arena.allocator()), 0..) |r, i| {
                // The one in use is marked.
                var db: [220]u8 = undefined;
                const short = r.detail[0..@min(r.detail.len, 180)];
                const detail = if (r.current) std.fmt.bufPrint(&db, "● {s}", .{short}) catch short else short;
                try items.append(.{ .text = r.text, .detail = detail, .id = @intCast(i) });
            }
        }

        pub fn accept(ed: *Editor, item: Item) !void {
            try claude_chat.menuPick(ed, which, item.id);
        }

        pub fn preview(ed: *Editor, item: *const Item, out: *Preview) !void {
            var arena: std.heap.ArenaAllocator = .init(ed.gpa);
            defer arena.deinit();
            const all = try rows(ed, arena.allocator());
            if (item.id >= all.len) return;
            try out.text.print(ed.gpa, "{s}\n\n{s}", .{ all[item.id].text, all[item.id].detail });
        }
    };
}
