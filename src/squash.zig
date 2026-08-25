const std = @import("std");
const output = @import("output.zig");
const stack = @import("stack.zig");

pub fn run(allocator: std.mem.Allocator, io: std.Io) !void {
    try squash(allocator, io, null);
}

fn runGitChecked(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8, args: []const []const u8) !stack.GitResult {
    const result = try stack.runGit(allocator, io, cwd, args);
    if (result.exit_code != 0) {
        std.debug.print("error: git {s} failed ({d}): {s}\n", .{ args[0], result.exit_code, result.stderr });
        return error.GitCommandFailed;
    }
    return result;
}

fn revParse(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8, ref: []const u8) ![]const u8 {
    const result = try runGitChecked(allocator, io, cwd, &.{ "rev-parse", ref });
    return std.mem.trimEnd(u8, result.stdout, "\n");
}

/// Parses `git replay` output ("update refs/heads/<name> <new> <old>"
/// per rewritten ref) and returns the new tip for `branch`, if present.
fn findReplayedTip(replay_stdout: []const u8, branch: []const u8) ?[]const u8 {
    var lines = std.mem.tokenizeScalar(u8, replay_stdout, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const action = fields.next() orelse continue;
        if (!std.mem.eql(u8, action, "update")) continue;
        const ref = fields.next() orelse continue;
        const prefix = "refs/heads/";
        if (!std.mem.startsWith(u8, ref, prefix) or !std.mem.eql(u8, ref[prefix.len..], branch)) continue;
        return fields.next();
    }
    return null;
}

pub fn squash(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8) !void {
    const git_dir_result = try stack.runGit(allocator, io, cwd, &.{ "rev-parse", "--absolute-git-dir" });
    if (git_dir_result.exit_code != 0) {
        std.debug.print("error: not a git repository\n", .{});
        return error.NotAGitRepository;
    }
    const git_dir = std.mem.trimEnd(u8, git_dir_result.stdout, "\n");

    const branch_result = try runGitChecked(allocator, io, cwd, &.{ "branch", "--show-current" });
    const current_branch = std.mem.trimEnd(u8, branch_result.stdout, "\n");
    if (current_branch.len == 0) {
        std.debug.print("error: detached HEAD; check out a branch first\n", .{});
        return error.DetachedHead;
    }

    // Squash never touches the worktree or index (it is pure ref/object
    // rewriting below), so untracked files are harmless; only tracked
    // changes (staged or unstaged) would make the result confusing.
    // Skipping untracked enumeration also avoids the slowest part of
    // `status` on large repos.
    const status_result = try runGitChecked(allocator, io, cwd, &.{ "status", "--porcelain", "-uno" });
    if (std.mem.trim(u8, status_result.stdout, " \t\r\n").len != 0) {
        std.debug.print("error: uncommitted changes\n", .{});
        return error.UncommittedChanges;
    }

    const state = try stack.readState(allocator, io, git_dir);

    var target_stack: ?*stack.Stack = null;
    var branch_index: usize = 0;
    outer: for (state.stacks) |*existing| {
        for (existing.branches, 0..) |member, i| {
            if (std.mem.eql(u8, member.branch, current_branch)) {
                target_stack = existing;
                branch_index = i;
                break :outer;
            }
        }
    }

    const SquashCtx = struct {
        parent: []const u8,
        children: []const stack.StackBranch,
        check_restacked: bool,
        trunk: ?[]const u8,
    };

    const squash_ctx: SquashCtx = if (target_stack) |target| .{
        .parent = if (branch_index == 0) target.trunk.branch else target.branches[branch_index - 1].branch,
        .children = target.branches[branch_index + 1 ..],
        .check_restacked = true,
        .trunk = target.trunk.branch,
    } else blk: {
        if (try stack.defaultBranch(allocator, io, cwd)) |trunk| {
            if (std.mem.eql(u8, current_branch, trunk)) {
                std.debug.print("error: not on a stack branch\n", .{});
                return error.NotOnStackBranch;
            }
            break :blk .{
                .parent = trunk,
                .children = &.{},
                .check_restacked = false,
                .trunk = trunk,
            };
        }
        const upstream = try stack.runGit(allocator, io, cwd, &.{ "rev-parse", "--abbrev-ref", "@{upstream}" });
        if (upstream.exit_code != 0) {
            std.debug.print("error: not on a stack branch\n", .{});
            return error.NotOnStackBranch;
        }
        break :blk .{
            .parent = std.mem.trimEnd(u8, upstream.stdout, "\n"),
            .children = &.{},
            .check_restacked = false,
            .trunk = null,
        };
    };
    const parent = squash_ctx.parent;
    const children = squash_ctx.children;
    const check_restacked = squash_ctx.check_restacked;

    const tips_result = try runGitChecked(allocator, io, cwd, &.{ "rev-parse", "HEAD", parent });
    var tips_lines = std.mem.tokenizeScalar(u8, tips_result.stdout, '\n');
    const old_tip = tips_lines.next() orelse return error.GitCommandFailed;
    const parent_tip = tips_lines.next() orelse return error.GitCommandFailed;

    // The branch's own commits: reachable from HEAD but not from the parent
    // or the remote trunk. Cutting at merge-base(HEAD, parent) instead is
    // unsafe: a stale local trunk is still an ancestor of a branch that was
    // rebased onto a newer origin/<trunk>, so a range cut there would sweep
    // every upstream commit in between into the squash.
    var list_argv: std.ArrayList([]const u8) = .empty;
    const not_parent_tip = try std.fmt.allocPrint(allocator, "^{s}", .{parent_tip});
    try list_argv.appendSlice(allocator, &.{ "rev-list", "--reverse", "HEAD", not_parent_tip });
    if (squash_ctx.trunk) |trunk| {
        const remote_trunk = try std.fmt.allocPrint(allocator, "refs/remotes/origin/{s}", .{trunk});
        const remote_trunk_exists = try stack.runGit(allocator, io, cwd, &.{ "rev-parse", "--verify", "--quiet", remote_trunk });
        if (remote_trunk_exists.exit_code == 0) {
            try list_argv.append(allocator, try std.fmt.allocPrint(allocator, "^{s}", .{remote_trunk}));
        }
    }
    const list_result = try runGitChecked(allocator, io, cwd, list_argv.items);
    var list_lines = std.mem.tokenizeScalar(u8, list_result.stdout, '\n');
    const oldest_sha = list_lines.next() orelse {
        std.debug.print("error: no commits to squash\n", .{});
        return error.NoCommitsToSquash;
    };
    var commit_count: usize = 1;
    while (list_lines.next()) |_| commit_count += 1;

    // The squashed commit belongs where the branch actually forks off its
    // upstream: the parent of its oldest own commit.
    const base_arg = try std.fmt.allocPrint(allocator, "{s}^", .{oldest_sha});
    const base = try revParse(allocator, io, cwd, base_arg);
    if (check_restacked and !std.mem.eql(u8, base, parent_tip)) {
        std.debug.print("error: branch is not restacked on its parent; run sync first\n", .{});
        return error.NotRestacked;
    }
    if (commit_count == 1) {
        try output.write(io, "already a single commit\n");
        return;
    }

    const message_result = try runGitChecked(allocator, io, cwd, &.{ "log", "-1", "--format=%B", oldest_sha });
    const message = message_result.stdout;

    // Build the squashed commit directly: same tree as the old tip,
    // parented on the base. No worktree/index mutation (`reset` + `commit`
    // both pay worktree-sized costs and re-run commit hooks).
    const tree_arg = try std.fmt.allocPrint(allocator, "{s}^{{tree}}", .{old_tip});
    const commit_tree_result = try runGitChecked(allocator, io, cwd, &.{ "commit-tree", tree_arg, "-p", base, "-m", message });
    const new_tip = std.mem.trimEnd(u8, commit_tree_result.stdout, "\n");

    // The squashed commit's tree is identical to the old tip's, so
    // replaying children onto it can never conflict. `git replay` rewrites
    // the whole child chain in memory (no checkouts); --ref-action=print
    // makes it report `update <ref> <new> <old>` lines instead of updating
    // refs itself, keeping all mutations at the end of this function.
    const child_new_tips = try allocator.alloc([]const u8, children.len);
    if (children.len > 0) {
        const not_old_tip = try std.fmt.allocPrint(allocator, "^{s}", .{old_tip});
        var replay_argv: std.ArrayList([]const u8) = .empty;
        try replay_argv.appendSlice(allocator, &.{ "replay", "--ref-action=print", "--onto", new_tip, not_old_tip });
        for (children) |child| try replay_argv.append(allocator, child.branch);
        const replay_result = try stack.runGit(allocator, io, cwd, replay_argv.items);
        if (replay_result.exit_code != 0) {
            std.debug.print("error: failed to restack children: {s}\n", .{replay_result.stderr});
            return error.RestackFailed;
        }
        for (children, 0..) |child, i| {
            child_new_tips[i] = findReplayedTip(replay_result.stdout, child.branch) orelse {
                std.debug.print("error: replay did not rewrite '{s}'\n", .{child.branch});
                return error.RestackFailed;
            };
        }
    }

    // All mutations happen here, at the end, as compare-and-swap ref
    // updates. HEAD still points at the current branch and the new tip has
    // the same tree, so the worktree and index stay valid; no `switch`
    // back is needed.
    const current_ref = try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{current_branch});
    _ = try runGitChecked(allocator, io, cwd, &.{ "update-ref", current_ref, new_tip, old_tip });
    for (children, 0..) |child, i| {
        const child_ref = try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{child.branch});
        _ = try runGitChecked(allocator, io, cwd, &.{ "update-ref", child_ref, child_new_tips[i] });
    }

    if (target_stack) |target| {
        const stack_children = target.branches[branch_index + 1 ..];
        for (stack_children, 0..) |*child, i| {
            child.base = if (i == 0) new_tip else child_new_tips[i - 1];
        }
        try stack.writeState(allocator, io, git_dir, state);
    }

    const short_result = try runGitChecked(allocator, io, cwd, &.{ "rev-parse", "--short", new_tip });
    const short_sha = std.mem.trimEnd(u8, short_result.stdout, "\n");
    try output.print(io, "squashed {d} commits into {s} on {s}\n", .{ commit_count, short_sha, current_branch });
    for (children) |child| {
        try output.print(io, "restacked {s}\n", .{child.branch});
    }
}

fn setupTestRepo(allocator: std.mem.Allocator, repo: []const u8) !void {
    const io = std.testing.io;
    _ = try runGitChecked(allocator, io, repo, &.{ "init", "-q", "-b", "main" });
    _ = try runGitChecked(allocator, io, repo, &.{ "config", "user.email", "test@example.com" });
    _ = try runGitChecked(allocator, io, repo, &.{ "config", "user.name", "Test" });
    _ = try runGitChecked(allocator, io, repo, &.{ "config", "commit.gpgsign", "false" });
    _ = try runGitChecked(allocator, io, repo, &.{ "branch", "-M", "main" });
    try commitFile(allocator, repo, "README.md", "init\n", "initial");
}

fn commitFile(allocator: std.mem.Allocator, repo: []const u8, name: []const u8, data: []const u8, message: []const u8) !void {
    const io = std.testing.io;
    const path = try std.Io.Dir.path.join(allocator, &.{ repo, name });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
    _ = try runGitChecked(allocator, io, repo, &.{ "add", "--all" });
    _ = try runGitChecked(allocator, io, repo, &.{ "commit", "-m", message });
}

fn setupRemoteRepo(allocator: std.mem.Allocator, root: []const u8) ![]const u8 {
    const io = std.testing.io;
    const remote = try std.Io.Dir.path.join(allocator, &.{ root, "remote.git" });
    const repo = try std.Io.Dir.path.join(allocator, &.{ root, "work" });
    _ = try runGitChecked(allocator, io, root, &.{ "init", "--bare", "-b", "main", remote });
    _ = try runGitChecked(allocator, io, root, &.{ "clone", remote, repo });
    _ = try runGitChecked(allocator, io, repo, &.{ "config", "user.email", "test@example.com" });
    _ = try runGitChecked(allocator, io, repo, &.{ "config", "user.name", "Test" });
    _ = try runGitChecked(allocator, io, repo, &.{ "config", "commit.gpgsign", "false" });
    try commitFile(allocator, repo, "README.md", "init\n", "initial");
    _ = try runGitChecked(allocator, io, repo, &.{ "push", "-u", "origin", "main" });
    _ = try runGitChecked(allocator, io, repo, &.{ "remote", "set-head", "origin", "main" });
    return repo;
}

/// Pushes new commits to origin/main from a detached HEAD and fetches, so
/// origin/main moves while the local main ref stays behind.
fn advanceOriginMainAndFetch(allocator: std.mem.Allocator, repo: []const u8) !void {
    const io = std.testing.io;
    const prev = try currentBranch(allocator, repo);
    _ = try runGitChecked(allocator, io, repo, &.{ "switch", "--detach", "main" });
    try commitFile(allocator, repo, "upstream1.txt", "one\n", "upstream one");
    try commitFile(allocator, repo, "upstream2.txt", "two\n", "upstream two");
    _ = try runGitChecked(allocator, io, repo, &.{ "push", "origin", "HEAD:main" });
    _ = try runGitChecked(allocator, io, repo, &.{ "switch", prev });
    _ = try runGitChecked(allocator, io, repo, &.{ "fetch", "origin" });
}

fn currentBranch(allocator: std.mem.Allocator, repo: []const u8) ![]const u8 {
    const result = try runGitChecked(allocator, std.testing.io, repo, &.{ "branch", "--show-current" });
    return std.mem.trimEnd(u8, result.stdout, "\n");
}

fn commitCountBetween(allocator: std.mem.Allocator, repo: []const u8, from: []const u8, to: []const u8) !usize {
    const range = try std.fmt.allocPrint(allocator, "{s}..{s}", .{ from, to });
    const result = try runGitChecked(allocator, std.testing.io, repo, &.{ "rev-list", "--count", range });
    return std.fmt.parseInt(usize, std.mem.trimEnd(u8, result.stdout, "\n"), 10);
}

fn fullMessage(allocator: std.mem.Allocator, repo: []const u8, ref: []const u8) ![]const u8 {
    const result = try runGitChecked(allocator, std.testing.io, repo, &.{ "log", "-1", "--format=%B", ref });
    return std.mem.trim(u8, result.stdout, "\n");
}

fn writeTestState(allocator: std.mem.Allocator, repo: []const u8, trunk_head: []const u8, branches: []const stack.StackBranch) !void {
    const git_dir = try std.Io.Dir.path.join(allocator, &.{ repo, ".git" });
    const stacks = try allocator.alloc(stack.Stack, 1);
    stacks[0] = .{
        .trunk = .{ .branch = "main", .head = trunk_head },
        .branches = try allocator.dupe(stack.StackBranch, branches),
    };
    try stack.writeState(allocator, std.testing.io, git_dir, .{ .schemaVersion = 1, .repository = "", .stacks = stacks });
}

fn readStateBytes(allocator: std.mem.Allocator, repo: []const u8) ![]const u8 {
    const path = try std.Io.Dir.path.join(allocator, &.{ repo, ".git", "gh-stack" });
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(1024 * 1024));
}

fn testState(allocator: std.mem.Allocator, repo: []const u8) !stack.State {
    const git_dir = try std.Io.Dir.path.join(allocator, &.{ repo, ".git" });
    return stack.readState(allocator, std.testing.io, git_dir);
}

test "squash: three commits collapse into one keeping message and content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    try setupTestRepo(allocator, repo);
    const trunk_sha = try revParse(allocator, std.testing.io, repo, "main");

    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "switch", "-c", "b1" });
    const first_message = "first change\n\nwith a body line";
    try commitFile(allocator, repo, "f1.txt", "one\n", first_message);
    try commitFile(allocator, repo, "f2.txt", "two\n", "second change");
    try commitFile(allocator, repo, "f3.txt", "three\n", "third change");
    try writeTestState(allocator, repo, trunk_sha, &.{
        .{ .branch = "b1", .base = trunk_sha },
    });

    const diff_before = try runGitChecked(allocator, std.testing.io, repo, &.{ "diff", "main", "b1" });

    try squash(allocator, std.testing.io, repo);

    try std.testing.expectEqual(@as(usize, 1), try commitCountBetween(allocator, repo, "main", "b1"));
    try std.testing.expectEqualStrings(first_message, try fullMessage(allocator, repo, "b1"));
    const diff_after = try runGitChecked(allocator, std.testing.io, repo, &.{ "diff", "main", "b1" });
    try std.testing.expectEqualStrings(diff_before.stdout, diff_after.stdout);

    const state = try testState(allocator, repo);
    try std.testing.expectEqual(@as(usize, 1), state.stacks[0].branches.len);
    try std.testing.expectEqualStrings(trunk_sha, state.stacks[0].branches[0].base);
    try std.testing.expectEqualStrings("b1", try currentBranch(allocator, repo));
}

test "squash: middle branch of three-branch stack restacks children" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    try setupTestRepo(allocator, repo);
    const trunk_sha = try revParse(allocator, std.testing.io, repo, "main");

    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "switch", "-c", "b1" });
    try commitFile(allocator, repo, "f1.txt", "one\n", "b1 change");
    const b1_tip = try revParse(allocator, std.testing.io, repo, "b1");

    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "switch", "-c", "b2" });
    try commitFile(allocator, repo, "f2a.txt", "two a\n", "b2 first");
    try commitFile(allocator, repo, "f2b.txt", "two b\n", "b2 second");
    const b2_old_tip = try revParse(allocator, std.testing.io, repo, "b2");

    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "switch", "-c", "b3" });
    try commitFile(allocator, repo, "f3.txt", "three\n", "b3 change");

    try writeTestState(allocator, repo, trunk_sha, &.{
        .{ .branch = "b1", .base = trunk_sha },
        .{ .branch = "b2", .base = b1_tip },
        .{ .branch = "b3", .base = b2_old_tip },
    });

    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "switch", "b2" });
    try squash(allocator, std.testing.io, repo);

    try std.testing.expectEqualStrings(b1_tip, try revParse(allocator, std.testing.io, repo, "b1"));
    try std.testing.expectEqual(@as(usize, 1), try commitCountBetween(allocator, repo, "b1", "b2"));
    const b2_new_tip = try revParse(allocator, std.testing.io, repo, "b2");

    try std.testing.expectEqual(@as(usize, 1), try commitCountBetween(allocator, repo, "b2", "b3"));
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "show", "b3:f3.txt" });
    const b3_merge_base = try runGitChecked(allocator, std.testing.io, repo, &.{ "merge-base", "b2", "b3" });
    try std.testing.expectEqualStrings(b2_new_tip, std.mem.trimEnd(u8, b3_merge_base.stdout, "\n"));

    const state = try testState(allocator, repo);
    try std.testing.expectEqualStrings(b1_tip, state.stacks[0].branches[1].base);
    try std.testing.expectEqualStrings(b2_new_tip, state.stacks[0].branches[2].base);
    try std.testing.expectEqualStrings("b2", try currentBranch(allocator, repo));
}

test "squash: single-commit branch is a no-op" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    try setupTestRepo(allocator, repo);
    const trunk_sha = try revParse(allocator, std.testing.io, repo, "main");

    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "switch", "-c", "b1" });
    try commitFile(allocator, repo, "f1.txt", "one\n", "only change");
    try writeTestState(allocator, repo, trunk_sha, &.{
        .{ .branch = "b1", .base = trunk_sha },
    });

    const tip_before = try revParse(allocator, std.testing.io, repo, "b1");
    const state_before = try readStateBytes(allocator, repo);

    try squash(allocator, std.testing.io, repo);

    try std.testing.expectEqualStrings(tip_before, try revParse(allocator, std.testing.io, repo, "b1"));
    try std.testing.expectEqualStrings(state_before, try readStateBytes(allocator, repo));
}

test "squash: dirty worktree errors and leaves branches untouched" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    try setupTestRepo(allocator, repo);
    const trunk_sha = try revParse(allocator, std.testing.io, repo, "main");

    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "switch", "-c", "b1" });
    try commitFile(allocator, repo, "f1.txt", "one\n", "first change");
    try commitFile(allocator, repo, "f2.txt", "two\n", "second change");
    try writeTestState(allocator, repo, trunk_sha, &.{
        .{ .branch = "b1", .base = trunk_sha },
    });
    const tip_before = try revParse(allocator, std.testing.io, repo, "b1");

    const readme = try std.Io.Dir.path.join(allocator, &.{ repo, "README.md" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = readme, .data = "dirty\n" });

    try std.testing.expectError(error.UncommittedChanges, squash(allocator, std.testing.io, repo));

    try std.testing.expectEqualStrings(tip_before, try revParse(allocator, std.testing.io, repo, "b1"));
    try std.testing.expectEqualStrings(trunk_sha, try revParse(allocator, std.testing.io, repo, "main"));
}

test "squash: non-stack feature branch squashes against default branch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    const repo = try setupRemoteRepo(allocator, root);

    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "switch", "-c", "feature" });
    const first_message = "feature first\n\nwith body";
    try commitFile(allocator, repo, "f1.txt", "one\n", first_message);
    try commitFile(allocator, repo, "f2.txt", "two\n", "feature second");
    const trunk_sha = try revParse(allocator, std.testing.io, repo, "main");
    const diff_before = try runGitChecked(allocator, std.testing.io, repo, &.{ "diff", "main", "feature" });

    try squash(allocator, std.testing.io, repo);

    try std.testing.expectEqual(@as(usize, 1), try commitCountBetween(allocator, repo, "main", "feature"));
    try std.testing.expectEqualStrings(first_message, try fullMessage(allocator, repo, "feature"));
    const diff_after = try runGitChecked(allocator, std.testing.io, repo, &.{ "diff", "main", "feature" });
    try std.testing.expectEqualStrings(diff_before.stdout, diff_after.stdout);
    try std.testing.expectEqualStrings(trunk_sha, try revParse(allocator, std.testing.io, repo, "main"));
    try std.testing.expectEqualStrings("feature", try currentBranch(allocator, repo));
}

test "squash: branch rebased onto newer origin/main squashes only its own commits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    const repo = try setupRemoteRepo(allocator, root);
    const stale_main = try revParse(allocator, std.testing.io, repo, "main");

    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "switch", "-c", "feature" });
    const first_message = "feature first\n\nwith body";
    try commitFile(allocator, repo, "f1.txt", "one\n", first_message);
    try commitFile(allocator, repo, "f2.txt", "two\n", "feature second");

    // origin/main moves while the local main ref stays behind, then the
    // branch is rebased onto the newer origin/main: the shape that once made
    // squash sweep every upstream commit between the two into the branch.
    try advanceOriginMainAndFetch(allocator, repo);
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "rebase", "origin/main" });
    const diff_before = try runGitChecked(allocator, std.testing.io, repo, &.{ "diff", "origin/main", "feature" });

    try squash(allocator, std.testing.io, repo);

    try std.testing.expectEqual(@as(usize, 1), try commitCountBetween(allocator, repo, "origin/main", "feature"));
    try std.testing.expectEqualStrings(first_message, try fullMessage(allocator, repo, "feature"));
    const diff_after = try runGitChecked(allocator, std.testing.io, repo, &.{ "diff", "origin/main", "feature" });
    try std.testing.expectEqualStrings(diff_before.stdout, diff_after.stdout);
    // The squashed commit sits on origin/main, not on the stale local main.
    const origin_main = try revParse(allocator, std.testing.io, repo, "origin/main");
    try std.testing.expectEqualStrings(origin_main, try revParse(allocator, std.testing.io, repo, "feature^"));
    try std.testing.expectEqualStrings(stale_main, try revParse(allocator, std.testing.io, repo, "main"));
}

test "squash: tracked branch based beyond stale trunk errors instead of squashing upstream" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    const repo = try setupRemoteRepo(allocator, root);
    const stale_main = try revParse(allocator, std.testing.io, repo, "main");

    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "switch", "-c", "b1" });
    try commitFile(allocator, repo, "f1.txt", "one\n", "b1 first");
    try commitFile(allocator, repo, "f2.txt", "two\n", "b1 second");
    try writeTestState(allocator, repo, stale_main, &.{
        .{ .branch = "b1", .base = stale_main },
    });

    try advanceOriginMainAndFetch(allocator, repo);
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "rebase", "origin/main" });
    const tip_before = try revParse(allocator, std.testing.io, repo, "b1");

    try std.testing.expectError(error.NotRestacked, squash(allocator, std.testing.io, repo));

    try std.testing.expectEqualStrings(tip_before, try revParse(allocator, std.testing.io, repo, "b1"));
    try std.testing.expectEqualStrings(stale_main, try revParse(allocator, std.testing.io, repo, "main"));
}

test "squash: on trunk errors with not on a stack branch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    try setupTestRepo(allocator, repo);
    const trunk_sha = try revParse(allocator, std.testing.io, repo, "main");

    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "switch", "-c", "b1" });
    try commitFile(allocator, repo, "f1.txt", "one\n", "first change");
    try writeTestState(allocator, repo, trunk_sha, &.{
        .{ .branch = "b1", .base = trunk_sha },
    });
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "switch", "main" });

    try std.testing.expectError(error.NotOnStackBranch, squash(allocator, std.testing.io, repo));
}

test "squash: bottom branch with trunk parent restacks child" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    try setupTestRepo(allocator, repo);
    const trunk_sha = try revParse(allocator, std.testing.io, repo, "main");

    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "switch", "-c", "b1" });
    try commitFile(allocator, repo, "f1a.txt", "one a\n", "b1 first");
    try commitFile(allocator, repo, "f1b.txt", "one b\n", "b1 second");
    const b1_old_tip = try revParse(allocator, std.testing.io, repo, "b1");

    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "switch", "-c", "b2" });
    try commitFile(allocator, repo, "f2.txt", "two\n", "b2 change");

    try writeTestState(allocator, repo, trunk_sha, &.{
        .{ .branch = "b1", .base = trunk_sha },
        .{ .branch = "b2", .base = b1_old_tip },
    });

    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "switch", "b1" });
    try squash(allocator, std.testing.io, repo);

    try std.testing.expectEqual(@as(usize, 1), try commitCountBetween(allocator, repo, "main", "b1"));
    const b1_new_tip = try revParse(allocator, std.testing.io, repo, "b1");

    try std.testing.expectEqual(@as(usize, 1), try commitCountBetween(allocator, repo, "b1", "b2"));
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "show", "b2:f2.txt" });
    const b2_merge_base = try runGitChecked(allocator, std.testing.io, repo, &.{ "merge-base", "b1", "b2" });
    try std.testing.expectEqualStrings(b1_new_tip, std.mem.trimEnd(u8, b2_merge_base.stdout, "\n"));

    const state = try testState(allocator, repo);
    try std.testing.expectEqualStrings(trunk_sha, state.stacks[0].branches[0].base);
    try std.testing.expectEqualStrings(b1_new_tip, state.stacks[0].branches[1].base);
    try std.testing.expectEqualStrings("b1", try currentBranch(allocator, repo));
}

test "squash: second run is a no-op with unchanged shas and state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    try setupTestRepo(allocator, repo);
    const trunk_sha = try revParse(allocator, std.testing.io, repo, "main");

    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "switch", "-c", "b1" });
    try commitFile(allocator, repo, "f1.txt", "one\n", "first change");
    try commitFile(allocator, repo, "f2.txt", "two\n", "second change");
    try commitFile(allocator, repo, "f3.txt", "three\n", "third change");
    try writeTestState(allocator, repo, trunk_sha, &.{
        .{ .branch = "b1", .base = trunk_sha },
    });

    try squash(allocator, std.testing.io, repo);
    const tip_after_first = try revParse(allocator, std.testing.io, repo, "b1");
    const state_after_first = try readStateBytes(allocator, repo);

    try squash(allocator, std.testing.io, repo);

    try std.testing.expectEqualStrings(tip_after_first, try revParse(allocator, std.testing.io, repo, "b1"));
    try std.testing.expectEqualStrings(state_after_first, try readStateBytes(allocator, repo));
}
