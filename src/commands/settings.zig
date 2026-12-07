//! Toggles (SPC t), the text size and the settings file.

const Editor = @import("../Editor.zig");

const cmds = @import("../commands.zig");
const Command = cmds.Command;
const Context = cmds.Context;
const Handler = cmds.Handler;

const window_ops = @import("../editor/window_ops.zig");
const openPicker = @import("pickers.zig").openPicker;

pub const commands = [_]Command{
    // Toggles (SPC t)
    .{ .name = "toggle_ghost_lines", .doc = "Ghost lines", .run = toggle("ghost_lines", "ghost lines"), .ghost = true },
    .{ .name = "toggle_relative_numbers", .doc = "Relative numbers", .run = toggle("relative_numbers", "relative line numbers"), .ghost = true },
    .{ .name = "toggle_diagnostic_text", .doc = "Diagnostic messages", .run = toggle("diagnostic_text", "diagnostic messages"), .ghost = true },
    .{ .name = "toggle_ligatures", .doc = "Ligatures", .run = toggle("ligatures", "ligatures"), .ghost = true },
    .{ .name = "pick_toggles", .doc = "Toggles (every setting, the colour scheme, text size)", .run = openPicker(.toggles) },
    .{ .name = "toggle_format_on_save", .doc = "Format on save", .run = toggle("format_on_save", "format on save") },
    .{ .name = "zoom_in", .doc = "Bigger text", .run = zoom(.in), .once = true },
    .{ .name = "zoom_out", .doc = "Smaller text", .run = zoom(.out), .once = true },
    .{ .name = "zoom_reset", .doc = "Normal text size", .run = zoom(.reset), .once = true },
    .{ .name = "toggle_auto_pairs", .doc = "Auto pairs", .run = toggle("auto_pairs", "auto pairs") },
    .{ .name = "toggle_highlight_patterns", .doc = "Todo words and colours", .run = toggle("highlight_patterns", "todo and colour highlights") },
    .{ .name = "toggle_cursor_word", .doc = "Word under cursor", .run = toggle("cursor_word", "word under cursor highlight") },
    .{ .name = "toggle_indent_scope", .doc = "Indent scope guide", .run = toggle("indent_scope", "indent scope guide") },
    .{ .name = "toggle_wrap", .doc = "Line wrap", .run = toggle("wrap", "line wrap") },
    .{ .name = "toggle_zen", .doc = "Zen mode (the code in the middle)", .run = toggleZen, .ghost = true },
    .{ .name = "toggle_code_lens", .doc = "Code lens", .run = toggle("code_lens", "code lens") },
    .{ .name = "toggle_home_filter", .doc = "Home search skips .git, node_modules, caches, build output", .run = toggle("home_filter", "home search filter") },
    .{ .name = "toggle_sticky_context", .doc = "Sticky context (the scope headers above the window)", .run = toggle("sticky_context", "sticky context") },
    .{ .name = "toggle_trailing_space", .doc = "Trailing whitespace", .run = toggle("trailing_space", "trailing whitespace highlight") },
    .{ .name = "toggle_trim_on_save", .doc = "Trim whitespace on save", .run = toggle("trim_on_save", "trim trailing whitespace on save") },
    .{ .name = "toggle_icons", .doc = "File icons", .run = toggle("icons", "file icons") },
    .{ .name = "toggle_smooth_scroll", .doc = "Smooth scrolling", .run = toggle("smooth_scroll", "smooth scrolling") },
    .{ .name = "toggle_inlay_hints", .doc = "Type hints (from the server)", .run = toggle("inlay_hints", "inline type hints") },
    .{ .name = "toggle_debug_values", .doc = "Debugger values at line ends", .run = toggle("debug_values", "debugger values in the code") },
    .{ .name = "toggle_git_blame", .doc = "Git blame on the cursor line", .run = toggle("git_blame", "inline git blame") },
    .{ .name = "pick_theme", .doc = "Colour scheme", .run = openPicker(.themes), .once = true },
    .{ .name = "settings", .doc = "Settings: open config.zon (saving it applies it)", .run = openSettings, .once = true },
};

fn openSettings(c: Context) !void {
    try @import("../config/settings.zig").open(c.ed);
}

/// Flips the boolean `Options` field `name` and reports it.
pub fn toggle(comptime name: []const u8, comptime label: []const u8) Handler {
    if (@FieldType(Editor.Options, name) != bool) @compileError("not a boolean option: " ++ name);
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            const on = !@field(ed.options, name);
            @field(ed.options, name) = on;
            if (!ed.options.ghost_lines) ed.ghost = null;
            ed.setMessage(.info, label ++ " {s}", .{if (on) "on" else "off"});
        }
    }.run;
}

fn toggleZen(c: Context) !void {
    const ed = c.ed;
    try toggle("zen", "zen mode")(c);
    if (ed.options.zen and window_ops.textWindowCount(ed) > 1) ed.setMessage(.info, "zen mode on: it shows when one code window is left", .{});
}

fn zoom(comptime how: enum { in, out, reset }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            switch (how) {
                .in => c.ed.zoom_request += @intCast(c.count),
                .out => c.ed.zoom_request -= @intCast(c.count),
                .reset => c.ed.zoom_reset = true,
            }
        }
    }.run;
}
