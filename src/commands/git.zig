//! Git: commit, push and pull, the hunks, comparing with HEAD, and the
//! commit that changed a line.

const Editor = @import("../Editor.zig");
const blame = @import("../editor/blame.zig");
const project_ops = @import("../editor/project_ops.zig");
const git_ops = @import("../editor/git_ops.zig");

const cmds = @import("../commands.zig");
const Command = cmds.Command;
const Context = cmds.Context;
const Handler = cmds.Handler;

const openPicker = @import("pickers.zig").openPicker;

pub const commands = [_]Command{
    .{ .name = "git_menu", .doc = "Git menu", .run = openPicker(.git_actions), .needs = "git" },
    .{ .name = "git_commit", .doc = "Commit all changes", .run = gitAction(.commit), .needs = "git" },
    .{ .name = "git_push", .doc = "Push", .run = gitAction(.push), .needs = "git" },
    .{ .name = "git_pull", .doc = "Pull", .run = gitAction(.pull), .needs = "git" },
    .{ .name = "git_branches", .doc = "Switch / new branch", .run = openPicker(.git_branches), .needs = "git" },
    .{ .name = "git_changed_files", .doc = "Changed files", .run = openPicker(.git_changes), .needs = "git" },
    .{ .name = "git_changes", .doc = "Git: changes not committed (each one, with its diff)", .run = openPicker(.git_hunks), .needs = "git" },
    .{ .name = "git_history", .doc = "Git: history (commits, and what each changed)", .run = openPicker(.git_log), .needs = "git" },
    .{ .name = "git_compare", .doc = "Side by side with HEAD (again: back to one window)", .run = gitCompare, .once = true, .needs = "git" },
    .{ .name = "git_init", .doc = "Make this a git repository", .run = gitAction(.init), .needs = "git" },
    .{ .name = "git_set_remote", .doc = "Set remote URL", .run = gitAction(.remote), .needs = "git" },
    .{ .name = "git_restore_hunk", .doc = "Restore hunk from HEAD", .run = gitCmd(.restore), .ghost = true, .needs = "git" },
    .{ .name = "git_next_hunk", .doc = "Next change", .run = gitCmd(.next), .ghost = true, .jump = true },
    .{ .name = "git_previous_hunk", .doc = "Previous change", .run = gitCmd(.previous), .ghost = true, .jump = true },
    .{ .name = "git_reload", .doc = "Reload HEAD", .run = gitCmd(.reload), .ghost = true },
    .{ .name = "git_line_commit", .doc = "Commit that changed this line", .run = gitLineCommit, .once = true, .needs = "git" },
};

fn gitCompare(c: Context) !void {
    try Editor.compare.toggleFile(c.ed);
}

fn gitLineCommit(c: Context) !void {
    try blame.showLineCommit(c.ed);
}

fn gitAction(comptime action: enum { commit, push, pull, remote, init }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            switch (action) {
                .commit => git_ops.gitCommitPrompt(c.ed),
                .push => try git_ops.gitPush(c.ed),
                .pull => try git_ops.gitPull(c.ed),
                .remote => try git_ops.gitRemotePrompt(c.ed),
                .init => try git_ops.gitInit(c.ed),
            }
        }
    }.run;
}

fn gitCmd(comptime action: enum { restore, next, previous, reload }) Handler {
    return &struct {
        fn run(c: Context) anyerror!void {
            const ed = c.ed;
            // (A buffer that has its HEAD text needs no looking for the
            // repository again: the tests', run from a copy outside one.)
            if (ed.buffer.git == null and project_ops.gitRoot(ed) == null) return ed.setMessage(.info, "not in a git repository", .{});
            switch (action) {
                .restore => {
                    const h = git_ops.hunkAtCursor(ed) orelse return ed.setMessage(.info, "no change here", .{});
                    try git_ops.restoreHunk(ed, h);
                },
                .next => git_ops.jumpHunk(ed, true),
                .previous => git_ops.jumpHunk(ed, false),
                .reload => {
                    git_ops.reloadGit(ed);
                    ed.setMessage(.info, "reloaded HEAD", .{});
                },
            }
        }
    }.run;
}
