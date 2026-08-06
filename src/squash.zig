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
    const target = target_stack orelse {
        std.debug.print("error: not on a stack branch\n", .{});
        return error.NotOnStackBranch;
    };

    const status_result = try runGitChecked(allocator, io, cwd, &.{ "status", "--porcelain" });
    if (std.mem.trim(u8, status_result.stdout, " \t\r\n").len != 0) {
        std.debug.print("error: uncommitted changes\n", .{});
        return error.UncommittedChanges;
    }

    const parent = if (branch_index == 0) target.trunk.branch else target.branches[branch_index - 1].branch;
    const parent_tip = try revParse(allocator, io, cwd, parent);

    const merge_base_result = try runGitChecked(allocator, io, cwd, &.{ "merge-base", "HEAD", parent_tip });
    const base = std.mem.trimEnd(u8, merge_base_result.stdout, "\n");
    if (!std.mem.eql(u8, base, parent_tip)) {
        std.debug.print("error: branch is not restacked on its parent; run sync first\n", .{});
        return error.NotRestacked;
    }

    const range = try std.fmt.allocPrint(allocator, "{s}..HEAD", .{base});
    const count_result = try runGitChecked(allocator, io, cwd, &.{ "rev-list", "--count", range });
    const commit_count = try std.fmt.parseInt(usize, std.mem.trimEnd(u8, count_result.stdout, "\n"), 10);
    if (commit_count == 0) {
        std.debug.print("error: no commits to squash\n", .{});
        return error.NoCommitsToSquash;
    }
    if (commit_count == 1) {
        try output.write(io, "already a single commit\n");
        return;
    }

    const oldest_result = try runGitChecked(allocator, io, cwd, &.{ "rev-list", "--reverse", range });
    var oldest_lines = std.mem.tokenizeScalar(u8, oldest_result.stdout, '\n');
    const oldest_sha = oldest_lines.next() orelse return error.NoCommitsToSquash;
    const message_result = try runGitChecked(allocator, io, cwd, &.{ "log", "-1", "--format=%B", oldest_sha });
    const message = message_result.stdout;

    const old_tip = try revParse(allocator, io, cwd, "HEAD");
    _ = try runGitChecked(allocator, io, cwd, &.{ "reset", "--soft", base });
    _ = try runGitChecked(allocator, io, cwd, &.{ "commit", "-m", message });
    const new_tip = try revParse(allocator, io, cwd, "HEAD");

    const children = target.branches[branch_index + 1 ..];
    const child_new_tips = try allocator.alloc([]const u8, children.len);
    var prev_old = old_tip;
    var prev_new = new_tip;
    for (children, 0..) |child, i| {
        const old_child = try revParse(allocator, io, cwd, child.branch);
        const rebase_result = try stack.runGit(allocator, io, cwd, &.{ "rebase", "--onto", prev_new, prev_old, child.branch });
        if (rebase_result.exit_code != 0) {
            _ = try stack.runGit(allocator, io, cwd, &.{ "rebase", "--abort" });
            std.debug.print("error: failed to restack '{s}': {s}\n", .{ child.branch, rebase_result.stderr });
            return error.RestackFailed;
        }
        child_new_tips[i] = try revParse(allocator, io, cwd, child.branch);
        prev_old = old_child;
        prev_new = child_new_tips[i];
    }

    _ = try runGitChecked(allocator, io, cwd, &.{ "switch", current_branch });

    for (children, 0..) |*child, i| {
        child.base = if (i == 0) new_tip else child_new_tips[i - 1];
    }
    try stack.writeState(allocator, io, git_dir, state);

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
