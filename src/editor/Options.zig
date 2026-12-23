//! The editor's settings: config.zon sets them (`config/settings.zig`), the
//! Toggles picker (`SPC t`) flips the booleans.

const ai_fill = @import("ai_fill.zig");
const Chat = @import("../ai/Chat.zig");

tab_width: usize = 4,
/// Insert spaces for <Tab> in insert mode.
expand_tab: bool = true,
/// Columns `gq` breaks text at.
text_width: usize = 80,
/// Lines kept visible above/below the cursor.
scrolloff: usize = 0,
// Toggles (SPC t ...):
/// Show deleted/changed HEAD lines as ghost lines.
ghost_lines: bool = true,
/// Line numbers relative to the cursor line.
relative_numbers: bool = false,
/// Diagnostic messages after the end of lines (wrapped onto rows under
/// them). Off: diagnostics are underlined, and the message pops up with
/// the cursor or the mouse resting on one (as in Neovim and Helix).
diagnostic_text: bool = false,
/// The font's ligatures (`->` `!=` `=>` as one sign) in the window; in a
/// terminal, the terminal's own setting decides.
ligatures: bool = true,
/// Close brackets and quotes as they are typed.
auto_pairs: bool = true,
/// Format a file (language server, else its formatter) when saving it.
format_on_save: bool = true,
/// AI ghost completion while typing (a local model through Ollama).
ai_complete: bool = true,
/// Who writes a completion asked for by hand (`SPC a f`): the local
/// model, Anthropic's when $ANTHROPIC_API_KEY is set, DeepSeek's when
/// $DEEPSEEK_API_KEY (or $DEEPSEEK_API) is.
ai_backend: ai_fill.Backend = .local,
/// The Anthropic model that is asked.
ai_model: []const u8 = "claude-haiku-5-5",
/// The DeepSeek model that is asked.
deepseek_model: []const u8 = "deepseek-flash",
/// Who answers in the conversation (`SPC a a`): Claude, as the CLI is
/// signed in, or DeepSeek through the same CLI.
chat_backend: Chat.Backend = .claude,
/// The conversation's model, effort and permission mode, as picked in
/// it (`m`, `e`, `SPC a p`; the CLI's names); empty: the CLI's own.
chat_model: []const u8 = "",
chat_effort: []const u8 = "",
chat_mode: []const u8 = "",
/// Todo words and colour literals stand out (mini.hipatterns).
highlight_patterns: bool = true,
/// Other occurrences of the word under the cursor (mini.cursorword).
cursor_word: bool = true,
/// A guide line along the cursor's indent scope (mini.indentscope).
indent_scope: bool = true,
/// Trailing whitespace stands out (mini.trailspace).
trailing_space: bool = true,
/// Remove trailing whitespace when saving.
trim_on_save: bool = false,
/// Code lens: the server's notes above definitions (`3 references`).
code_lens: bool = true,
/// The Files picker's search of your home folder skips `.git` folders,
/// `node_modules`, caches and build output (`SPC t`; off: everything
/// `rg --files --hidden` lists).
home_filter: bool = true,
/// The first lines of the scopes the top of the window is inside stay
/// pinned there (treesitter-context; `SPC t k`).
sticky_context: bool = true,
/// Long lines wrap onto more rows, at word boundaries, keeping their
/// indent (`SPC t l`); no sideways scrolling then.
wrap: bool = true,
/// Zen mode: the code in the middle, with empty space on both sides
/// (while one window shows code; splits use the room they have).
zen: bool = false,
/// That space, on each side: percent of the window's width (45 at most).
zen_padding: usize = 20,
/// A modified file is written when you leave insert mode, when you
/// leave the file (another buffer or window), or zile loses focus.
autosave: bool = true,
/// File-type icons in pickers (needs a Nerd Font).
icons: bool = true,
/// Scrolling glides instead of jumping (windows only, not terminals).
smooth_scroll: bool = true,
/// Who last changed the cursor's line, after its end.
git_blame: bool = false,
/// Stopped in the debugger: the values a line uses, after its end.
debug_values: bool = true,
/// Type and parameter labels from the language server, drawn inside the
/// code (inlay hints).
inlay_hints: bool = true,
/// Folders searched (three levels deep) for projects to offer in
/// `SPC p p` besides the ones opened before (`projects` in config.zon).
project_dirs: []const []const u8 = &.{},
