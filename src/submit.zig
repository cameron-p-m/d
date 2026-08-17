const std = @import("std");
const api = @import("api.zig");
const github = @import("github.zig");
const output = @import("output.zig");
const stack = @import("stack.zig");
const sync = @import("sync.zig");

pub fn run(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ) !void {
    return submit(allocator, io, environ, null);
}

/// Push the current branch to origin with the minimum possible overhead:
/// one push subprocess, all hooks disabled, and (for ssh remotes) the
/// shared ControlMaster socket that sync's fetch already keeps warm.
///
/// HEAD as the refspec pushes the current branch to its same-name remote
/// ref without a separate `branch --show-current` subprocess; git itself
/// rejects a detached HEAD. --force-with-lease makes pushes of restacked
/// branches succeed while still refusing to overwrite remote commits we
/// have not seen (same semantics as `gh stack push`).
///
/// A stale remote-tracking ref makes that lease fail with "stale info" even
/// when the remote holds nothing we need to keep (our own earlier push, a
/// tracking ref we never refreshed). Rather than dump git's cryptic
/// rejection, the failure path refreshes just this branch and retries once
/// under --force-if-includes: git's reflog-based check that we actually hold
/// the remote tip. That retry lands the benign case and still refuses when
/// the remote grew commits this clone has never seen (a teammate's push, or
/// a PR rebased/squashed on GitHub), which is reported as something `d sync`
/// can reconcile instead of an opaque git error.
pub fn submit(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, cwd: ?[]const u8) !void {
    const origin = try stack.runGit(allocator, io, cwd, &.{ "remote", "get-url", "origin" });
    if (origin.exit_code != 0) {
        std.debug.print("error: no origin remote\n", .{});
        return error.NoOriginRemote;
    }
    const origin_url = std.mem.trimEnd(u8, origin.stdout, "\n");
    const ssh_config = try sync.sshFetchConfig(allocator, io, environ, cwd, origin_url);

    const first = try push(allocator, io, cwd, ssh_config, false);
    if (first.exit_code == 0) {
        // Flush git's own output before touching the network: the push is the
        // part the user is waiting on, and the API calls below add round trips
        // they should not have to watch a blank terminal for.
        try flushGit(io, first);
    } else if (!isStaleLease(first.stderr)) {
        try flushGit(io, first);
        return error.GitCommandFailed;
    } else {
        // The lease is stale: the remote moved since we last fetched. Learn
        // where to before deciding whether that is safe to overwrite.
        const branch = try currentBranch(allocator, io, cwd);
        if (branch.len == 0) {
            std.debug.print("{s}", .{first.stderr});
            return error.GitCommandFailed;
        }
        try refreshRemoteBranch(allocator, io, cwd, ssh_config, branch);

        const second = try push(allocator, io, cwd, ssh_config, true);
        if (second.exit_code == 0) {
            try flushGit(io, second);
        } else if (isStaleLease(second.stderr)) {
            try reportRemoteMoved(allocator, io, cwd, branch);
            return error.RemoteBranchMoved;
        } else {
            try flushGit(io, second);
            return error.GitCommandFailed;
        }
    }

    try link(allocator, io, environ, cwd, origin_url);
}

/// One force-with-lease push of HEAD with hooks disabled and (for ssh) the
/// shared control socket. The retry adds --force-if-includes so a refreshed
/// tracking ref cannot silently satisfy the lease over commits we never held.
fn push(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: ?[]const u8,
    ssh_config: ?[]const u8,
    if_includes: bool,
) !stack.GitResult {
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);
    if (ssh_config) |cfg| try args.appendSlice(allocator, &.{ "-c", cfg });
    try args.appendSlice(allocator, &.{ "-c", "core.hooksPath=/dev/null", "push", "--force-with-lease" });
    if (if_includes) try args.append(allocator, "--force-if-includes");
    try args.appendSlice(allocator, &.{ "origin", "HEAD" });
    return stack.runGit(allocator, io, cwd, args.items);
}

/// A stale --force-with-lease rejects with "(stale info)"; a failed
/// --force-if-includes rejects with "(remote ref updated since checkout)".
/// Both mean the remote moved out from under us rather than a plain push
/// failure (auth, network, protected branch), and both are the signal to
/// reconcile rather than to surface git's raw error.
fn isStaleLease(stderr: []const u8) bool {
    return std.mem.indexOf(u8, stderr, "stale info") != null or
        std.mem.indexOf(u8, stderr, "remote ref updated since checkout") != null;
}

fn currentBranch(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8) ![]const u8 {
    const result = try stack.runGit(allocator, io, cwd, &.{ "branch", "--show-current" });
    if (result.exit_code != 0) return "";
    return std.mem.trimEnd(u8, result.stdout, "\n");
}

/// Update just this branch's remote-tracking ref (the configured refspec
/// carries it alongside FETCH_HEAD) so the retry's lease sees the real tip.
fn refreshRemoteBranch(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: ?[]const u8,
    ssh_config: ?[]const u8,
    branch: []const u8,
) !void {
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);
    if (ssh_config) |cfg| try args.appendSlice(allocator, &.{ "-c", cfg });
    try args.appendSlice(allocator, &.{ "fetch", "origin", branch });
    const result = try stack.runGit(allocator, io, cwd, args.items);
    if (result.exit_code != 0) {
        std.debug.print("{s}", .{result.stderr});
        return error.GitCommandFailed;
    }
}

fn reportRemoteMoved(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8, branch: []const u8) !void {
    const ref = try std.fmt.allocPrint(allocator, "refs/remotes/origin/{s}", .{branch});
    const short = try stack.runGit(allocator, io, cwd, &.{ "rev-parse", "--short", ref });
    const tip = if (short.exit_code == 0) std.mem.trimEnd(u8, short.stdout, "\n") else "the remote tip";
    std.debug.print(
        "error: origin/{s} moved to {s} with commits you don't have " ++
            "(a teammate pushed, or the PR was rebased/squashed on GitHub); " ++
            "run `d sync` to restack onto it, then `d submit` again\n",
        .{ branch, tip },
    );
}

fn flushGit(io: std.Io, result: stack.GitResult) !void {
    if (result.stdout.len != 0) try output.write(io, result.stdout);
    if (result.stderr.len != 0) std.debug.print("{s}", .{result.stderr});
}

/// Opening a pull request is not enough for GitHub to render a stack: the PR
/// numbers have to be POSTed to the repository's /stacks endpoint. This walks
/// the local gh-stack chain up to the branch just pushed and makes only the
/// calls that are actually missing.
fn link(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    cwd: ?[]const u8,
    origin_url: []const u8,
) !void {
    const repo = github.parseRemote(origin_url) orelse return;

    const git_dir_result = try stack.runGit(allocator, io, cwd, &.{ "rev-parse", "--absolute-git-dir" });
    if (git_dir_result.exit_code != 0) return;
    const git_dir = std.mem.trimEnd(u8, git_dir_result.stdout, "\n");

    const branch_result = try stack.runGit(allocator, io, cwd, &.{ "branch", "--show-current" });
    if (branch_result.exit_code != 0) return;
    const current = std.mem.trimEnd(u8, branch_result.stdout, "\n");
    if (current.len == 0) return;

    const state = try stack.readState(allocator, io, git_dir);
    const chain = findChain(state, current) orelse return;

    var client = try api.Client.init(allocator, io, environ, repo);
    defer client.deinit();

    // One request maps every branch in the chain to its pull request, which
    // is both cheaper and fewer round trips than asking per branch. The
    // recorded numbers below are not trusted for this: the query is scoped to
    // open pull requests, so a closed one correctly reads as absent.
    const open = try client.openPullRequests();

    var numbers: std.ArrayList(u64) = .empty;
    defer numbers.deinit(allocator);
    var recorded = false;
    for (chain.branches()) |*branch| {
        const number = pullFor(open, branch.branch) orelse continue;
        try numbers.append(allocator, number);
        recorded = record(allocator, repo, branch, number) or recorded;
    }

    if (pullFor(open, current) == null) {
        const title = try pullTitle(allocator, io, cwd, chain.base, current);
        const number = try client.createPullRequest(current, chain.base, title, "");
        try output.print(io, "created pull request #{d} for {s}\n", .{ number, current });
        try numbers.append(allocator, number);
        recorded = record(allocator, repo, chain.current(), number) or recorded;
    }

    // Persisted before the stack calls so a failure there still leaves the
    // pull request numbers on disk for gh-stack to read.
    if (recorded) try stack.writeState(allocator, io, git_dir, state);

    // A lone pull request is not a stack, and GitHub rejects a one-element
    // stack, so there is nothing to register until a second one exists.
    if (numbers.items.len < 2) return;

    const existing = try client.stackForPull(numbers.items[0]);
    if (existing) |remote_stack| {
        var missing: std.ArrayList(u64) = .empty;
        defer missing.deinit(allocator);
        for (numbers.items) |number| {
            if (!remote_stack.contains(number)) try missing.append(allocator, number);
        }
        if (missing.items.len == 0) return;
        try client.addToStack(remote_stack.number, missing.items);
        try output.print(io, "added {d} pull request(s) to stack #{d}\n", .{
            missing.items.len,
            remote_stack.number,
        });
    } else {
        const number = try client.createStack(numbers.items);
        try output.print(io, "created stack #{d} with {d} pull requests\n", .{
            number,
            numbers.items.len,
        });
    }
}

const Chain = struct {
    members: []stack.StackBranch,
    /// The branch the current branch's pull request should target.
    base: []const u8,

    /// Stack members from the bottom up to and including the current branch.
    fn branches(self: Chain) []stack.StackBranch {
        return self.members;
    }

    fn current(self: Chain) *stack.StackBranch {
        return &self.members[self.members.len - 1];
    }
};

/// The current branch's position in the local gh-stack state. Returns null
/// when the branch is not tracked, which is the signal to leave the push as
/// the only thing this command did.
fn findChain(state: stack.State, current: []const u8) ?Chain {
    for (state.stacks) |st| {
        for (st.branches, 0..) |member, i| {
            if (!std.mem.eql(u8, member.branch, current)) continue;
            return .{
                .members = st.branches[0 .. i + 1],
                .base = if (i == 0) st.trunk.branch else st.branches[i - 1].branch,
            };
        }
    }
    return null;
}

/// Stores the pull request on the branch, reporting whether anything changed
/// so an unchanged stack never rewrites (and re-locks) the state file.
fn record(
    allocator: std.mem.Allocator,
    repo: github.Repo,
    branch: *stack.StackBranch,
    number: u64,
) bool {
    if (branch.pullRequest) |existing| {
        if (existing.number == number and existing.url != null) return false;
    }
    const url = std.fmt.allocPrint(allocator, "https://github.com/{s}/{s}/pull/{d}", .{
        repo.owner,
        repo.name,
        number,
    }) catch null;
    // `merged` is deliberately left alone: only open pull requests are
    // queried, so d never has authoritative news about a merge.
    branch.pullRequest = .{
        .number = number,
        .id = if (branch.pullRequest) |existing| existing.id else null,
        .url = url,
        .merged = if (branch.pullRequest) |existing| existing.merged else null,
    };
    return true;
}

fn pullFor(open: []const api.PullRequest, branch: []const u8) ?u64 {
    for (open) |pull| {
        if (std.mem.eql(u8, pull.branch, branch)) return pull.number;
    }
    return null;
}

/// A single-commit branch is described best by its commit subject; anything
/// longer gets the branch name humanised, matching `gh stack submit --auto`.
fn pullTitle(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: ?[]const u8,
    base: []const u8,
    branch: []const u8,
) ![]const u8 {
    const range = try std.fmt.allocPrint(allocator, "{s}..{s}", .{ base, branch });
    const log = try stack.runGit(allocator, io, cwd, &.{ "log", "--format=%s", range });
    if (log.exit_code == 0) {
        const trimmed = std.mem.trimEnd(u8, log.stdout, "\n");
        if (trimmed.len != 0 and std.mem.indexOfScalar(u8, trimmed, '\n') == null) return trimmed;
    }
    return humanize(allocator, branch);
}

fn humanize(allocator: std.mem.Allocator, branch: []const u8) ![]const u8 {
    const name = if (std.mem.lastIndexOfScalar(u8, branch, '/')) |slash|
        branch[slash + 1 ..]
    else
        branch;
    const buffer = try allocator.dupe(u8, name);
    for (buffer) |*byte| {
        if (byte.* == '-' or byte.* == '_') byte.* = ' ';
    }
    return buffer;
}

var chain_branches = [_]stack.StackBranch{
    .{ .branch = "bottom", .base = "aaaa" },
    .{ .branch = "middle", .base = "bbbb" },
    .{ .branch = "top", .base = "cccc" },
};
var chain_stacks = [_]stack.Stack{.{
    .trunk = .{ .branch = "main", .head = "aaaa" },
    .branches = &chain_branches,
}};
const chain_state: stack.State = .{
    .schemaVersion = 1,
    .repository = "",
    .stacks = &chain_stacks,
};

test "findChain bases the bottom branch on the trunk" {
    const chain = findChain(chain_state, "bottom").?;
    try std.testing.expectEqualStrings("main", chain.base);
    try std.testing.expectEqual(@as(usize, 1), chain.branches().len);
}

test "findChain stops at the current branch" {
    const chain = findChain(chain_state, "middle").?;
    try std.testing.expectEqualStrings("bottom", chain.base);
    try std.testing.expectEqual(@as(usize, 2), chain.branches().len);
    try std.testing.expectEqualStrings("bottom", chain.branches()[0].branch);
    try std.testing.expectEqualStrings("middle", chain.branches()[1].branch);
    try std.testing.expectEqualStrings("middle", chain.current().branch);
}

test "record fills in the pull request and reports change" {
    const alloc = std.testing.allocator;
    const repo: github.Repo = .{ .owner = "acme", .name = "web" };
    var branch: stack.StackBranch = .{ .branch = "b1", .base = "aaaa" };

    try std.testing.expect(record(alloc, repo, &branch, 42));
    try std.testing.expectEqual(@as(?u64, 42), branch.pullRequest.?.number);
    try std.testing.expectEqualStrings(
        "https://github.com/acme/web/pull/42",
        branch.pullRequest.?.url.?,
    );
    alloc.free(branch.pullRequest.?.url.?);
}

test "record is a no-op when the number is unchanged" {
    const alloc = std.testing.allocator;
    const repo: github.Repo = .{ .owner = "acme", .name = "web" };
    var branch: stack.StackBranch = .{
        .branch = "b1",
        .base = "aaaa",
        .pullRequest = .{ .number = 42, .url = "https://github.com/acme/web/pull/42" },
    };
    try std.testing.expect(!record(alloc, repo, &branch, 42));
}

test "record preserves gh-stack fields it cannot know" {
    const alloc = std.testing.allocator;
    const repo: github.Repo = .{ .owner = "acme", .name = "web" };
    var branch: stack.StackBranch = .{
        .branch = "b1",
        .base = "aaaa",
        .pullRequest = .{ .number = 41, .id = "PR_kwDO", .merged = true },
    };

    try std.testing.expect(record(alloc, repo, &branch, 42));
    try std.testing.expectEqualStrings("PR_kwDO", branch.pullRequest.?.id.?);
    try std.testing.expect(branch.pullRequest.?.merged.?);
    alloc.free(branch.pullRequest.?.url.?);
}

test "findChain returns null for untracked branches" {
    try std.testing.expectEqual(@as(?Chain, null), findChain(chain_state, "main"));
    try std.testing.expectEqual(@as(?Chain, null), findChain(chain_state, "unknown"));
}

test "pullFor matches on head branch" {
    const open = [_]api.PullRequest{
        .{ .number = 3, .branch = "bottom" },
        .{ .number = 4, .branch = "middle" },
    };
    try std.testing.expectEqual(@as(?u64, 4), pullFor(&open, "middle"));
    try std.testing.expectEqual(@as(?u64, null), pullFor(&open, "top"));
}

test "humanize drops the prefix and separators" {
    const alloc = std.testing.allocator;
    const feature = try humanize(alloc, "feat/add-user_auth");
    defer alloc.free(feature);
    try std.testing.expectEqualStrings("add user auth", feature);

    const bare = try humanize(alloc, "cleanup");
    defer alloc.free(bare);
    try std.testing.expectEqualStrings("cleanup", bare);
}

fn gitChecked(allocator: std.mem.Allocator, repo: []const u8, args: []const []const u8) !stack.GitResult {
    const result = try stack.runGit(allocator, std.testing.io, repo, args);
    if (result.exit_code != 0) {
        std.debug.print("git failed ({d}): {s}", .{ result.exit_code, result.stderr });
        return error.GitCommandFailed;
    }
    return result;
}

fn revParse(allocator: std.mem.Allocator, repo: []const u8, ref: []const u8) ![]const u8 {
    const result = try gitChecked(allocator, repo, &.{ "rev-parse", ref });
    return std.mem.trimEnd(u8, result.stdout, "\n");
}

const TestRepos = struct {
    remote: []const u8,
    work: []const u8,
};

fn setupRemoteAndWork(allocator: std.mem.Allocator, root: []const u8) !TestRepos {
    const remote = try std.Io.Dir.path.join(allocator, &.{ root, "remote.git" });
    const work = try std.Io.Dir.path.join(allocator, &.{ root, "work" });
    _ = try gitChecked(allocator, root, &.{ "init", "--bare", "-b", "main", remote });
    _ = try gitChecked(allocator, root, &.{ "clone", remote, work });
    _ = try gitChecked(allocator, work, &.{ "config", "user.email", "test@example.com" });
    _ = try gitChecked(allocator, work, &.{ "config", "user.name", "Test" });
    _ = try gitChecked(allocator, work, &.{ "config", "commit.gpgsign", "false" });
    const file = try std.Io.Dir.path.join(allocator, &.{ work, "file.txt" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = file, .data = "one\n" });
    _ = try gitChecked(allocator, work, &.{ "add", "--all" });
    _ = try gitChecked(allocator, work, &.{ "commit", "-m", "initial" });
    _ = try gitChecked(allocator, work, &.{ "branch", "-M", "main" });
    _ = try gitChecked(allocator, work, &.{ "push", "-u", "origin", "main" });
    return .{ .remote = remote, .work = work };
}

fn installFailingHook(allocator: std.mem.Allocator, repo: []const u8, hook: []const u8) !void {
    const path = try std.Io.Dir.path.join(allocator, &.{ repo, ".git", "hooks", hook });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = "#!/bin/sh\nexit 1\n" });
    const chmod = try std.process.run(allocator, std.testing.io, .{
        .argv = &.{ "chmod", "+x", path },
    });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, chmod.term);
}

test "submit pushes current branch and skips pre-push hook" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    const repos = try setupRemoteAndWork(allocator, root);
    try installFailingHook(allocator, repos.work, "pre-push");

    _ = try gitChecked(allocator, repos.work, &.{ "-c", "core.hooksPath=/dev/null", "switch", "-c", "feature" });
    const file = try std.Io.Dir.path.join(allocator, &.{ repos.work, "feature.txt" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = file, .data = "two\n" });
    _ = try gitChecked(allocator, repos.work, &.{ "add", "--all" });
    _ = try gitChecked(allocator, repos.work, &.{ "commit", "-m", "feature" });

    try submit(allocator, std.testing.io, std.testing.environ, repos.work);

    const local_tip = try revParse(allocator, repos.work, "feature");
    const remote_tip = try revParse(allocator, repos.remote, "feature");
    try std.testing.expectEqualStrings(local_tip, remote_tip);
}

test "submit force-pushes an amended branch under lease" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    const repos = try setupRemoteAndWork(allocator, root);

    _ = try gitChecked(allocator, repos.work, &.{ "switch", "-c", "feature" });
    const file = try std.Io.Dir.path.join(allocator, &.{ repos.work, "feature.txt" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = file, .data = "two\n" });
    _ = try gitChecked(allocator, repos.work, &.{ "add", "--all" });
    _ = try gitChecked(allocator, repos.work, &.{ "commit", "-m", "feature" });
    try submit(allocator, std.testing.io, std.testing.environ, repos.work);

    _ = try gitChecked(allocator, repos.work, &.{ "commit", "--amend", "-m", "feature amended" });
    try submit(allocator, std.testing.io, std.testing.environ, repos.work);

    const local_tip = try revParse(allocator, repos.work, "feature");
    const remote_tip = try revParse(allocator, repos.remote, "feature");
    try std.testing.expectEqualStrings(local_tip, remote_tip);
}

test "submit refuses to overwrite unseen remote commits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    const repos = try setupRemoteAndWork(allocator, root);

    _ = try gitChecked(allocator, repos.work, &.{ "switch", "-c", "feature" });
    const file = try std.Io.Dir.path.join(allocator, &.{ repos.work, "feature.txt" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = file, .data = "two\n" });
    _ = try gitChecked(allocator, repos.work, &.{ "add", "--all" });
    _ = try gitChecked(allocator, repos.work, &.{ "commit", "-m", "feature" });
    try submit(allocator, std.testing.io, std.testing.environ, repos.work);

    // Another clone advances the remote branch; our tracking ref is stale.
    const other = try std.Io.Dir.path.join(allocator, &.{ root, "other" });
    _ = try gitChecked(allocator, root, &.{ "clone", "-b", "feature", repos.remote, other });
    _ = try gitChecked(allocator, other, &.{ "config", "user.email", "o@e.com" });
    _ = try gitChecked(allocator, other, &.{ "config", "user.name", "O" });
    _ = try gitChecked(allocator, other, &.{ "config", "commit.gpgsign", "false" });
    _ = try gitChecked(allocator, other, &.{ "commit", "--allow-empty", "-m", "remote moved" });
    _ = try gitChecked(allocator, other, &.{ "push", "origin", "feature" });
    const unseen_tip = try revParse(allocator, repos.remote, "feature");

    _ = try gitChecked(allocator, repos.work, &.{ "commit", "--amend", "-m", "local amend" });
    // Even after the retry refreshes the tracking ref, --force-if-includes
    // refuses because the remote tip is not in our branch's reflog.
    try std.testing.expectError(error.RemoteBranchMoved, submit(allocator, std.testing.io, std.testing.environ, repos.work));
    try std.testing.expectEqualStrings(unseen_tip, try revParse(allocator, repos.remote, "feature"));
}

test "submit retries under a stale tracking ref it already contains" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    const repos = try setupRemoteAndWork(allocator, root);

    const base = try revParse(allocator, repos.work, "main");
    _ = try gitChecked(allocator, repos.work, &.{ "switch", "-c", "feature" });
    const file = try std.Io.Dir.path.join(allocator, &.{ repos.work, "feature.txt" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = file, .data = "two\n" });
    _ = try gitChecked(allocator, repos.work, &.{ "add", "--all" });
    _ = try gitChecked(allocator, repos.work, &.{ "commit", "-m", "feature" });
    try submit(allocator, std.testing.io, std.testing.environ, repos.work);
    const tip = try revParse(allocator, repos.work, "feature");

    // Roll the tracking ref back below the remote tip: the first lease reads
    // stale, but the remote holds only the commit we already have, so the
    // refresh-and-retry succeeds instead of erroring.
    _ = try gitChecked(allocator, repos.work, &.{ "update-ref", "refs/remotes/origin/feature", base });
    try submit(allocator, std.testing.io, std.testing.environ, repos.work);

    try std.testing.expectEqualStrings(tip, try revParse(allocator, repos.remote, "feature"));
    try std.testing.expectEqualStrings(tip, try revParse(allocator, repos.work, "refs/remotes/origin/feature"));
}
