const std = @import("std");

/// The tree-sitter grammars zile comes with, each built as a plugin beside
/// the program (`grammarPlugins`), not into it. Adding a language: fetch its
/// repo into build.zig.zon and add a row here. The editor knows the name and
/// file extensions from this table; the parser and queries are the plugin's.
const grammars = [_]struct {
    name: []const u8,
    dep: []const u8,
    extensions: []const []const u8,
    scanner: bool,
    /// Where `parser.c` lives in the repo (TypeScript has two grammars).
    src: []const u8 = "src",
    /// Highlight queries, joined in order: TypeScript's only add to
    /// JavaScript's.
    highlights: []const Query = &.{.{}},
    /// Where other languages are inside this one (markdown's inline text
    /// and code fences, a Dockerfile's shell): highlighted by theirs.
    injections: ?Query = null,
}{
    .{ .name = "zig", .dep = "ts_zig", .extensions = &.{ "zig", "zon" }, .scanner = false, .highlights = &.{ .{}, .{ .path = "queries/zig.scm", .own = true } } },
    .{ .name = "c", .dep = "ts_c", .extensions = &.{ "c", "h" }, .scanner = false },
    .{ .name = "json", .dep = "ts_json", .extensions = &.{ "json", "jsonc", "json5", "webmanifest" }, .scanner = false },
    // SQL in its strings is highlighted as SQL.
    .{ .name = "python", .dep = "ts_python", .extensions = &.{"py"}, .scanner = true, .injections = .{ .path = "queries/python-injections.scm", .own = true } },
    .{ .name = "rust", .dep = "ts_rust", .extensions = &.{"rs"}, .scanner = true },
    .{ .name = "toml", .dep = "ts_toml", .extensions = &.{"toml"}, .scanner = true },
    .{ .name = "yaml", .dep = "ts_yaml", .extensions = &.{ "yaml", "yml" }, .scanner = true },
    // Shell: scripts, dotfiles (`.bashrc` -> "bashrc") and names without a
    // dot (`PKGBUILD`); scripts without either are found by their `#!`.
    .{
        .name = "bash",
        .dep = "ts_bash",
        .extensions = &.{ "sh", "bash", "zsh", "bashrc", "bash_profile", "bash_logout", "profile", "zshrc", "zprofile", "zshenv", "zlogin", "xinitrc", "xprofile", "envrc", "PKGBUILD", "install", "env" },
        .scanner = true,
    },
    .{ .name = "go", .dep = "ts_go", .extensions = &.{"go"}, .scanner = false },
    .{ .name = "lua", .dep = "ts_lua", .extensions = &.{ "lua", "rockspec", "luacheckrc" }, .scanner = true },
    .{ .name = "sql", .dep = "ts_sql", .extensions = &.{ "sql", "psql", "pgsql" }, .scanner = true },
    .{ .name = "html", .dep = "ts_html", .extensions = &.{ "html", "htm" }, .scanner = true, .highlights = &.{ .{}, .{ .path = "queries/html.scm", .own = true } } },
    .{ .name = "css", .dep = "ts_css", .extensions = &.{"css"}, .scanner = true },
    // `Dockerfile`, `Containerfile`, `app.dockerfile` (`Dockerfile.dev` is
    // found by its name); the shell after `RUN`, `CMD` and `ENTRYPOINT` is
    // highlighted as bash.
    .{
        .name = "dockerfile",
        .dep = "ts_dockerfile",
        .extensions = &.{ "Dockerfile", "Containerfile", "dockerfile", "containerfile" },
        .scanner = true,
        .highlights = &.{ .{}, .{ .path = "queries/dockerfile.scm", .own = true } },
        .injections = .{ .path = "queries/dockerfile-injections.scm", .own = true },
    },
    // Markdown is two grammars: blocks (headings, lists, code fences), and
    // the text inside them (emphasis, links, code spans), injected.
    .{
        .name = "markdown",
        .dep = "ts_markdown",
        .extensions = &.{ "md", "markdown", "mkd" },
        .scanner = true,
        .src = "tree-sitter-markdown/src",
        .highlights = &.{.{ .path = "tree-sitter-markdown/queries/highlights.scm" }},
        .injections = .{ .path = "tree-sitter-markdown/queries/injections.scm" },
    },
    .{
        .name = "markdown_inline",
        .dep = "ts_markdown",
        .extensions = &.{},
        .scanner = true,
        .src = "tree-sitter-markdown-inline/src",
        .highlights = &.{.{ .path = "tree-sitter-markdown-inline/queries/highlights.scm" }},
    },
    .{
        .name = "javascript",
        .dep = "ts_javascript",
        .extensions = &.{ "js", "mjs", "cjs", "jsx" },
        .scanner = true,
        .highlights = &.{ .{}, .{ .path = "queries/highlights-jsx.scm" }, .{ .path = "queries/jsx.scm", .own = true } },
    },
    .{
        .name = "typescript",
        .dep = "ts_typescript",
        .extensions = &.{ "ts", "mts", "cts" },
        .scanner = true,
        .src = "typescript/src",
        .highlights = &.{ .{ .dep = "ts_javascript" }, .{} },
    },
    .{
        .name = "tsx",
        .dep = "ts_typescript",
        .extensions = &.{"tsx"},
        .scanner = true,
        .src = "tsx/src",
        .highlights = &.{ .{ .dep = "ts_javascript" }, .{ .dep = "ts_javascript", .path = "queries/highlights-jsx.scm" }, .{}, .{ .path = "queries/jsx.scm", .own = true } },
    },
};

/// A query file: in the grammar's own repo unless `dep` says another.
/// A highlight query: a file in a grammar's repo (this grammar's, or `dep`'s),
/// or, with `own`, one of zile's (`queries/` here).
const Query = struct { dep: ?[]const u8 = null, path: []const u8 = "queries/highlights.scm", own: bool = false };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The version, from build.zig.zon (the one place it is written), for
    // the start screen and `zile --version`.
    const info = b.addOptions();
    info.addOption([]const u8, "version", @import("build.zig.zon").version);
    const build_info = info.createModule();

    const exe = zileExe(b, target, optimize, build_info);
    b.installArtifact(exe);
    // Installed in lib/zile/grammars: `../lib/zile/grammars` from the
    // program, which looks for them there.
    const plugins = grammarPlugins(b, target);
    const install_plugins = b.addInstallDirectory(.{ .source_dir = plugins, .install_dir = .lib, .install_subdir = "zile/grammars" });
    b.getInstallStep().dependOn(&install_plugins.step);

    // `zig build release`: an optimized zile in zig-out/release/zile, apart
    // from the debug one `zig build` installs, for everyday use (it starts
    // in a millisecond and opens a big file in a fraction of the time).
    const release = b.addInstallArtifact(zileExe(b, target, .ReleaseFast, build_info), .{
        .dest_dir = .{ .override = .{ .custom = "release" } },
    });
    const release_step = b.step("release", "Build an optimized zile into zig-out/release/zile");
    release_step.dependOn(&release.step);
    release_step.dependOn(&install_plugins.step);

    // The default settings file, beside the program (share/zile/config.zon):
    // what a new user's config.zon is copied from. A file, not in the binary.
    const default_config = b.addInstallFile(b.path("config.zon"), "share/zile/config.zon");
    b.getInstallStep().dependOn(&default_config.step);
    release_step.dependOn(&default_config.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    // `zig build run -- file.zig` forwards everything after `--`.
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the editor");
    run_step.dependOn(&run_cmd.step);

    // Editor core has no raylib dependency, so it is tested headlessly.
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addImport("build_info", build_info);
    // The tests' grammars: the plugins as built, and only those.
    addSyntax(b, test_mod, target, optimize, plugins);
    addTerminal(b, test_mod, target, optimize);
    // For the terminal-mode grid's color type (no window code runs in tests).
    test_mod.addImport("raylib", raylibDep(b, target, optimize).module("raylib"));
    addTtf(b, test_mod, target, optimize);
    // `zig build test -Dtest-filter=debugging`: only the tests whose names match.
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names contain this") orelse &.{};
    const tests = b.addTest(.{ .root_module = test_mod, .filters = filters });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}

/// raylib, built from source (with its bundled GLFW, statically linked)
/// rather than the system shared library: we need direct access to GLFW
/// symbols for ordered key/char input and for waking the event loop from
/// other threads.
fn raylibDep(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Dependency {
    const dep = b.dependency("raylib", .{
        .target = target,
        .optimize = optimize,
        .raudio = false,
        .rmodels = false,
        // Image clipboard is the one raylib feature calling X11 directly;
        // without it nothing needs libX11 at startup (GLFW loads X11 and GL
        // itself when a window opens), so the same binary starts on a
        // server and draws in the terminal instead.
        .config = @as([]const u8, "-DSUPPORT_CLIPBOARD_IMAGE=0"),
    });
    // A portable build (`-Dtarget=x86_64-linux-gnu.2.31` for a release)
    // doesn't search the system: raylib's X11 / GL libraries are found in
    // /usr/lib (they end up unneeded: GLFW loads them when a window opens).
    if (!target.query.isNative()) {
        const m = dep.artifact("raylib").root_module;
        m.addLibraryPath(.{ .cwd_relative = "/usr/lib" });
        // GLFW's X11 headers, and only those (not the system's libc headers,
        // which are newer than the glibc the build targets).
        const x11 = b.addWriteFiles();
        _ = x11.addCopyDirectory(.{ .cwd_relative = "/usr/include/X11" }, "X11", .{});
        m.addIncludePath(x11.getDirectory());
    }
    return dep;
}

/// Glyphs by glyph id, for ligatures (src/ui/ttf.c): our own build of the
/// stb_truetype that comes with raylib.
fn addTtf(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) void {
    mod.addIncludePath(raylibDep(b, target, optimize).path("src/external"));
    mod.addCSourceFile(.{ .file = b.path("src/ui/ttf.c") });
}

/// The editor executable, built with `optimize`.
fn zileExe(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, build_info: *std.Build.Module) *std.Build.Step.Compile {
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    exe_mod.addImport("build_info", build_info);
    exe_mod.addImport("raylib", raylibDep(b, target, optimize).module("raylib"));
    addTtf(b, exe_mod, target, optimize);
    // raylib's X11 / GL libraries, for the final link of a portable build.
    if (!target.query.isNative()) exe_mod.addLibraryPath(.{ .cwd_relative = "/usr/lib" });
    addSyntax(b, exe_mod, target, optimize, null);
    addTerminal(b, exe_mod, target, optimize);
    return b.addExecutable(.{ .name = "zile", .root_module = exe_mod });
}

/// Links libghostty-vt (terminal emulation, C API) and provides it as the
/// `vt` import. The PTY and drawing are ours (src/terminal, src/ui).
fn addTerminal(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) void {
    const dep = b.dependency("ghostty", .{ .target = target, .optimize = optimize });
    const lib = dep.artifact("ghostty-vt-static");
    const api = b.addTranslateC(.{
        .root_source_file = dep.path("include/ghostty/vt.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // The headers are installed with the library, but a separate translate-c
    // step needs the include tree explicitly.
    api.addIncludePath(lib.getEmittedIncludeTree());
    api.defineCMacro("GHOSTTY_STATIC", "1");
    mod.addImport("vt", api.createModule());
    mod.linkLibrary(lib);
}

/// Links tree-sitter into `mod`, and provides the `tree_sitter` (C API) and
/// `grammars` (the languages there are plugins for: names and extensions)
/// imports. The grammars themselves are not in the program (`grammarPlugins`);
/// the tests are told where they were built (`test_plugins`, the
/// `grammar_test_dir` import).
fn addSyntax(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, test_plugins: ?std.Build.LazyPath) void {
    const where = b.addOptions();
    if (test_plugins) |dir| where.addOptionPathDirectory("dir", dir) else where.addOption([]const u8, "dir", "");
    mod.addImport("grammar_test_dir", where.createModule());

    const ts_dep = b.dependency("tree_sitter", .{ .target = target, .optimize = optimize });
    const api = b.addTranslateC(.{
        .root_source_file = ts_dep.path("lib/include/tree_sitter/api.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addImport("tree_sitter", api.createModule());
    mod.linkLibrary(ts_dep.artifact("tree-sitter"));

    var table: std.ArrayList(u8) = .empty;
    table.appendSlice(b.allocator, "// Generated by build.zig.\n" ++
        "pub const Grammar = struct { name: []const u8, extensions: []const []const u8 };\n" ++
        "pub const all = [_]Grammar{\n") catch @panic("OOM");
    for (grammars) |g| {
        table.appendSlice(b.allocator, b.fmt("    .{{ .name = \"{s}\", .extensions = &.{{", .{g.name})) catch @panic("OOM");
        for (g.extensions) |ext| table.appendSlice(b.allocator, b.fmt(" \"{s}\",", .{ext})) catch @panic("OOM");
        table.appendSlice(b.allocator, " } },\n") catch @panic("OOM");
    }
    table.appendSlice(b.allocator, "};\n") catch @panic("OOM");
    const table_file = b.addWriteFiles().add("grammars.zig", table.items);
    mod.addImport("grammars", b.createModule(.{ .root_source_file = table_file }));
}

/// The grammars, each a plugin the program loads when a file needs it: a
/// folder of `<name>/parser.so` and its `queries/` (highlights.scm,
/// injections.scm). Always optimized (generated C, nothing to debug), so the
/// debug build, the release build and the tests share one set.
fn grammarPlugins(b: *std.Build, target: std.Build.ResolvedTarget) std.Build.LazyPath {
    const tree = b.addWriteFiles();
    for (grammars) |g| {
        const dep = b.dependency(g.dep, .{});
        // Each grammar is its own library: they ship different `tree_sitter/parser.h`.
        const lib_mod = b.createModule(.{ .target = target, .optimize = .ReleaseFast, .link_libc = true, .strip = true });
        lib_mod.addIncludePath(dep.path(g.src));
        lib_mod.addCSourceFile(.{ .file = dep.path(b.fmt("{s}/parser.c", .{g.src})), .flags = &.{"-std=c11"} });
        if (g.scanner) lib_mod.addCSourceFile(.{ .file = dep.path(b.fmt("{s}/scanner.c", .{g.src})), .flags = &.{"-std=c11"} });
        const lib = b.addLibrary(.{ .name = b.fmt("tree-sitter-{s}", .{g.name}), .root_module = lib_mod, .linkage = .dynamic });
        _ = tree.addCopyFile(lib.getEmittedBin(), b.fmt("{s}/parser.so", .{g.name}));

        // The highlight queries, joined into one file (`awk 1`: each ends
        // with a newline, so the next starts on a line of its own).
        const join = b.addSystemCommand(&.{ "awk", "1" });
        for (g.highlights) |q| {
            const from = if (q.dep) |d| b.dependency(d, .{}) else dep;
            join.addFileArg(if (q.own) b.path(q.path) else from.path(q.path));
        }
        _ = tree.addCopyFile(join.captureStdOut(.{}), b.fmt("{s}/queries/highlights.scm", .{g.name}));
        if (g.injections) |q| {
            const from = if (q.dep) |d| b.dependency(d, .{}) else dep;
            _ = tree.addCopyFile(if (q.own) b.path(q.path) else from.path(q.path), b.fmt("{s}/queries/injections.scm", .{g.name}));
        }
    }
    return tree.getDirectory();
}
