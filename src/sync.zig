const std = @import("std");
const daemon = @import("daemon.zig");
const github = @import("github.zig");
const output = @import("output.zig");
const stack = @import("stack.zig");
const tripwire = @import("tripwire.zig");

pub fn run(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ) !void {
    return sync(allocator, io, environ, null);
}

pub fn runContinue(allocator: std.mem.Allocator, io: std.Io) !void {
    return continueSync(allocator, io, null);
}

pub fn runAbort(allocator: std.mem.Allocator, io: std.Io) !void {
    return abortSync(allocator, io, null);
}

const journal_file_name = "d-sync-journal";
const max_journal_bytes = 1024 * 1024;

const Journal = struct {
    version: u32,
    origBranch: []const u8,
    stackIndex: usize,
    // false when the branch being restacked is not part of any recorded
    // stack (implicit single-branch sync); no state file updates then.
    tracked: bool = true,
    conflictBranch: []const u8,
    tailTop: []const u8,
};

fn gitChecked(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8, args: []const []const u8) !stack.GitResult {
    const result = try stack.runGit(allocator, io, cwd, args);
    if (result.exit_code != 0) {
        const cmd = std.mem.join(allocator, " ", args) catch args[0];
        std.debug.print("git {s} failed ({d}): {s}", .{ cmd, result.exit_code, result.stderr });
        return error.GitCommandFailed;
    }
    return result;
}

pub const PromptMode = enum { ask, yes, no };

fn confirmDelete(io: std.Io, prompt: PromptMode, branch: []const u8, trunk: []const u8) bool {
    switch (prompt) {
        .yes => return true,
        .no => return false,
        .ask => {},
    }
    output.print(io, "{s} appears merged into {s}; delete local branch? [y/N] ", .{ branch, trunk }) catch return false;
    var buffer: [64]u8 = undefined;
    var file_reader: std.Io.File.Reader = .init(.stdin(), io, &buffer);
    const line = file_reader.interface.takeDelimiter('\n') catch return false;
    const answer = std.mem.trim(u8, line orelse return false, " \t\r\n");
    return std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes");
}

// A branch counts as merged when gh-stack metadata says so, when its tip is
// reachable from the trunk (merge/rebase merges), or when every one of its
// own commits has an equivalent patch upstream (squash merges, via cherry).
fn branchMerged(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8, entry: stack.StackBranch, trunk_tip: []const u8) !bool {
    if (entry.pullRequest) |pr| {
        if (pr.merged orelse false) return true;
    }
    const ref = try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{entry.branch});
    const exists = try stack.runGit(allocator, io, cwd, &.{ "rev-parse", "--verify", "--quiet", ref });
    if (exists.exit_code != 0) return false;
    const ancestor = try stack.runGit(allocator, io, cwd, &.{ "merge-base", "--is-ancestor", entry.branch, trunk_tip });
    if (ancestor.exit_code == 0) return true;
    const cherry = try stack.runGit(allocator, io, cwd, &.{ "cherry", trunk_tip, entry.branch, entry.base });
    if (cherry.exit_code != 0) return false;
    var lines = std.mem.tokenizeScalar(u8, cherry.stdout, '\n');
    var any = false;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] != '-') return false;
        any = true;
    }
    return any;
}

// A stack recorded with a feature branch as its trunk (older `d create`
// behavior) breaks sync once that branch merges and vanishes from the
// remote. Rewrite it: the repo's default branch becomes the trunk and the
// old "trunk" is adopted as the bottom branch of the stack.
fn normalizeStack(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8, target: *stack.Stack) !void {
    const default = (try stack.defaultBranch(allocator, io, cwd)) orelse return;
    if (std.mem.eql(u8, default, target.trunk.branch)) return;
    const default_ref = try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{default});
    const default_tip = try stack.runGit(allocator, io, cwd, &.{ "rev-parse", "--verify", "--quiet", default_ref });
    if (default_tip.exit_code != 0) return;

    const old_trunk = target.trunk.branch;
    const old_ref = try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{old_trunk});
    const old_exists = try stack.runGit(allocator, io, cwd, &.{ "rev-parse", "--verify", "--quiet", old_ref });
    if (old_exists.exit_code == 0) {
        const cut = try stack.runGit(allocator, io, cwd, &.{ "merge-base", old_trunk, default });
        if (cut.exit_code != 0) return;
        const branches = try allocator.alloc(stack.StackBranch, target.branches.len + 1);
        branches[0] = .{ .branch = old_trunk, .base = std.mem.trimEnd(u8, cut.stdout, "\n") };
        @memcpy(branches[1..], target.branches);
        target.branches = branches;
        try output.print(io, "adopted {s} as the bottom of the stack on {s}\n", .{ old_trunk, default });
    } else {
        try output.print(io, "stack trunk corrected to {s} ({s} no longer exists)\n", .{ default, old_trunk });
    }
    target.trunk = .{
        .branch = default,
        .head = std.mem.trimEnd(u8, default_tip.stdout, "\n"),
    };
}

fn gitOut(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8, args: []const []const u8) ![]const u8 {
    const result = try gitChecked(allocator, io, cwd, args);
    return std.mem.trimEnd(u8, result.stdout, "\n");
}

fn resolveGitDir(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8) ![]const u8 {
    const result = try stack.runGit(allocator, io, cwd, &.{ "rev-parse", "--absolute-git-dir" });
    if (result.exit_code != 0) {
        std.debug.print("error: not a git repository\n", .{});
        return error.NotAGitRepository;
    }
    return std.mem.trimEnd(u8, result.stdout, "\n");
}

fn journalPath(allocator: std.mem.Allocator, git_dir: []const u8) ![]const u8 {
    return std.Io.Dir.path.join(allocator, &.{ git_dir, journal_file_name });
}

fn failJournalVersion() error{UnsupportedJournalVersion} {
    std.debug.print("error: .git/{s} was written by an older version; finish or abort the rebase manually (git rebase --continue / --abort), delete .git/{s}, then rerun d sync\n", .{ journal_file_name, journal_file_name });
    return error.UnsupportedJournalVersion;
}

fn readJournal(allocator: std.mem.Allocator, io: std.Io, git_dir: []const u8) !?Journal {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, try journalPath(allocator, git_dir), allocator, .limited(max_journal_bytes)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const VersionProbe = struct { version: u32 };
    const probe = std.json.parseFromSliceLeaky(VersionProbe, allocator, bytes, .{ .ignore_unknown_fields = true }) catch return failJournalVersion();
    if (probe.version != 2) return failJournalVersion();
    return try std.json.parseFromSliceLeaky(Journal, allocator, bytes, .{});
}

fn writeJournal(allocator: std.mem.Allocator, io: std.Io, git_dir: []const u8, journal: Journal) !void {
    var buffer: std.Io.Writer.Allocating = .init(allocator);
    defer buffer.deinit();
    try std.json.Stringify.value(journal, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }, &buffer.writer);
    try buffer.writer.writeByte('\n');
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try journalPath(allocator, git_dir), .data = buffer.written() });
}

fn deleteJournal(allocator: std.mem.Allocator, io: std.Io, git_dir: []const u8) !void {
    std.Io.Dir.cwd().deleteFile(io, try journalPath(allocator, git_dir)) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn journalExists(allocator: std.mem.Allocator, io: std.Io, git_dir: []const u8) !bool {
    std.Io.Dir.cwd().access(io, try journalPath(allocator, git_dir), .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn rebaseInProgress(allocator: std.mem.Allocator, io: std.Io, git_dir: []const u8) !bool {
    for ([_][]const u8{ "rebase-merge", "rebase-apply" }) |dir_name| {
        const path = try std.Io.Dir.path.join(allocator, &.{ git_dir, dir_name });
        std.Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        return true;
    }
    return false;
}

fn printConflictHint(branch: []const u8) void {
    std.debug.print("conflict restacking {s}: fix conflicts, stage them with git add, then run d continue; or run d abort\n", .{branch});
}

pub fn sync(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, cwd: ?[]const u8) !void {
    return syncMode(allocator, io, environ, cwd, .ask);
}

pub fn syncMode(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, cwd: ?[]const u8, prompt: PromptMode) !void {
    const git_dir = try resolveGitDir(allocator, io, cwd);

    if (try journalExists(allocator, io, git_dir) or try rebaseInProgress(allocator, io, git_dir)) {
        std.debug.print("error: a sync is in progress; resolve conflicts and run `d continue`, or run `d abort`\n", .{});
        return error.SyncInProgress;
    }

    const orig_branch = try gitOut(allocator, io, cwd, &.{ "branch", "--show-current" });
    if (orig_branch.len == 0) {
        std.debug.print("error: detached HEAD; check out a branch first\n", .{});
        return error.DetachedHead;
    }

    const status = try gitOut(allocator, io, cwd, &.{ "status", "--porcelain" });
    if (std.mem.trim(u8, status, " \t\r\n").len != 0) {
        std.debug.print("error: uncommitted changes\n", .{});
        return error.UncommittedChanges;
    }

    // Fail fast before rebasing anything that a concurrent writer would
    // prevent recording; stale locks are reclaimed by checkLock.
    try stack.checkLock(allocator, io, git_dir);

    const state = try stack.readState(allocator, io, git_dir);

    // Sync only the stack the current branch belongs to; a repo's state
    // file accumulates stacks over time and older ones are not our concern.
    var member_stack: ?usize = null;
    for (state.stacks, 0..) |st, i| {
        for (st.branches) |b| {
            if (std.mem.eql(u8, b.branch, orig_branch)) member_stack = i;
        }
    }
    if (member_stack) |i| {
        const effective = syncStack(allocator, io, environ, cwd, git_dir, state, i, orig_branch, prompt) catch |err| switch (err) {
            error.StateOutOfSync, error.ConflictBelowMerged, error.BranchChangedDuringSync, error.UnexpectedReplayOutput => {
                try switchBackIfNeeded(allocator, io, cwd, orig_branch);
                try stack.writeState(allocator, io, git_dir, state);
                return err;
            },
            else => return err,
        };
        try stack.writeState(allocator, io, git_dir, state);
        try switchBackIfNeeded(allocator, io, cwd, effective);
        return;
    }

    // Current branch is not in any recorded stack: update the trunk and, if
    // we are on a non-trunk branch, rebase it onto the updated trunk as an
    // implicit single-branch stack. On the trunk itself this is the whole
    // job — a trunk can carry any number of stacks, so restacking one needs
    // a branch inside it checked out. The state file is not touched.
    const trunk = try detectTrunk(allocator, io, cwd, state);
    const update = try updateTrunk(allocator, io, environ, cwd, trunk);
    if (std.mem.eql(u8, orig_branch, trunk)) return;

    const cut = try gitOut(allocator, io, cwd, &.{ "merge-base", orig_branch, update.tip });
    if (std.mem.eql(u8, cut, update.tip)) {
        try output.print(io, "{s} up to date\n", .{orig_branch});
        return;
    }
    const rebase = try stack.runGit(allocator, io, cwd, &.{ "rebase", "--onto", update.tip, cut, orig_branch });
    if (rebase.exit_code != 0) {
        try writeJournal(allocator, io, git_dir, .{
            .version = 2,
            .origBranch = orig_branch,
            .stackIndex = 0,
            .tracked = false,
            .conflictBranch = orig_branch,
            .tailTop = orig_branch,
        });
        printConflictHint(orig_branch);
        return error.RestackConflict;
    }
    try output.print(io, "restacked {s} onto {s}\n", .{ orig_branch, trunk });
}

fn switchBackIfNeeded(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8, orig_branch: []const u8) !void {
    const current = try gitOut(allocator, io, cwd, &.{ "branch", "--show-current" });
    if (std.mem.eql(u8, current, orig_branch)) return;
    // The original branch may have been pruned as merged during this sync.
    const ref = try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{orig_branch});
    const exists = try stack.runGit(allocator, io, cwd, &.{ "rev-parse", "--verify", "--quiet", ref });
    if (exists.exit_code != 0) return;
    _ = try gitChecked(allocator, io, cwd, &.{ "switch", orig_branch });
}

fn detectTrunk(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8, state: stack.State) ![]const u8 {
    const head_ref = try stack.runGit(allocator, io, cwd, &.{ "symbolic-ref", "refs/remotes/origin/HEAD" });
    if (head_ref.exit_code == 0) {
        const ref = std.mem.trimEnd(u8, head_ref.stdout, "\n");
        return ref[std.mem.lastIndexOfScalar(u8, ref, '/').? + 1 ..];
    }
    if (state.stacks.len > 0) return state.stacks[0].trunk.branch;
    for ([_][]const u8{ "main", "master" }) |name| {
        const exists = try stack.runGit(allocator, io, cwd, &.{ "rev-parse", "--verify", "--quiet", name });
        if (exists.exit_code == 0) return name;
    }
    std.debug.print("error: could not determine the trunk branch\n", .{});
    return error.NoTrunk;
}

const TrunkUpdate = struct {
    tip: []const u8,
    moved: bool,
};

// SSH connection setup dominates fetch time on high-latency links (~8 round
// trips); a multiplexed master shared across d invocations skips it entirely.
// Scoped via `git -c` so no user ssh or git config is ever modified. Returns
// null (plain fetch) for non-SSH remotes or when the user has their own ssh
// command configured.
pub fn sshFetchConfig(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, cwd: ?[]const u8, origin_url: []const u8) !?[]const u8 {
    if (std.mem.startsWith(u8, origin_url, "http")) return null;
    if (!std.mem.startsWith(u8, origin_url, "ssh://") and std.mem.indexOfScalar(u8, origin_url, '@') == null) return null;
    if (environ.containsConstant("GIT_SSH_COMMAND") or environ.containsConstant("GIT_SSH")) return null;
    const existing = try stack.runGit(allocator, io, cwd, &.{ "config", "core.sshCommand" });
    if (existing.exit_code == 0) return null;

    const home = environ.getAlloc(allocator, "HOME") catch return null;
    const d_dir = try std.Io.Dir.path.join(allocator, &.{ home, ".d" });
    const socket_dir = try std.Io.Dir.path.join(allocator, &.{ home, ".d", "sockets" });
    // Sockets are private; fall back to a plain fetch on any setup failure
    // rather than breaking sync.
    _ = std.Io.Dir.cwd().createDirPathStatus(io, d_dir, .fromMode(0o755)) catch return null;
    _ = std.Io.Dir.cwd().createDirPathStatus(io, socket_dir, .fromMode(0o700)) catch return null;

    // SendEnv makes any master created through this config forward
    // GIT_PROTOCOL for later sessions; a master that lacks it silently
    // downgrades every muxed git session to protocol v0.
    return try std.fmt.allocPrint(allocator, "core.sshCommand=ssh " ++
        "-oSendEnv=GIT_PROTOCOL " ++
        "-oControlMaster=auto -oControlPath={s}/%C -oControlPersist=8h " ++
        "-oServerAliveInterval=15 -oServerAliveCountMax=2 " ++
        "-oConnectTimeout=5 -oBatchMode=yes", .{socket_dir});
}

fn updateTrunk(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, cwd: ?[]const u8, trunk: []const u8) !TrunkUpdate {
    const local_tip = try gitOut(allocator, io, cwd, &.{ "rev-parse", trunk });
    var remote_tip = local_tip;
    const origin = try stack.runGit(allocator, io, cwd, &.{ "remote", "get-url", "origin" });
    if (origin.exit_code == 0) {
        const origin_url = std.mem.trimEnd(u8, origin.stdout, "\n");
        // The daemon's warm upload-pack session answers "did the trunk
        // move" in ~1 network round trip; an unchanged trunk then needs no
        // fetch at all. Moved or failed (daemon cold, non-github remote)
        // -> real fetch (the objects are needed anyway, and FETCH_HEAD
        // stays authoritative).
        const daemon_sha: ?[]const u8 = blk: {
            const repo = github.parseRemote(origin_url) orelse break :blk null;
            const owner_repo = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ repo.owner, repo.name });
            break :blk daemon.queryBranchSha(allocator, io, environ, owner_repo, trunk);
        };
        if (daemon_sha == null or !std.mem.eql(u8, daemon_sha.?, local_tip)) {
            if (try sshFetchConfig(allocator, io, environ, cwd, origin_url)) |ssh_config| {
                _ = try gitChecked(allocator, io, cwd, &.{ "-c", ssh_config, "fetch", "origin", trunk });
            } else {
                _ = try gitChecked(allocator, io, cwd, &.{ "fetch", "origin", trunk });
            }
            remote_tip = try gitOut(allocator, io, cwd, &.{ "rev-parse", "FETCH_HEAD" });
        }
    }

    if (std.mem.eql(u8, remote_tip, local_tip)) {
        try output.print(io, "trunk {s} up to date\n", .{trunk});
        return .{ .tip = local_tip, .moved = false };
    }
    const ancestor = try stack.runGit(allocator, io, cwd, &.{ "merge-base", "--is-ancestor", local_tip, remote_tip });
    if (ancestor.exit_code != 0) {
        std.debug.print("error: trunk {s} has diverged from origin; resolve manually\n", .{trunk});
        return error.TrunkDiverged;
    }
    const current = try gitOut(allocator, io, cwd, &.{ "branch", "--show-current" });
    if (std.mem.eql(u8, current, trunk)) {
        _ = try gitChecked(allocator, io, cwd, &.{ "merge", "--ff-only", remote_tip });
    } else {
        const ref = try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{trunk});
        _ = try gitChecked(allocator, io, cwd, &.{ "update-ref", ref, remote_tip });
    }
    const short = try gitOut(allocator, io, cwd, &.{ "rev-parse", "--short", remote_tip });
    try output.print(io, "trunk {s} fast-forwarded to {s}\n", .{ trunk, short });
    return .{ .tip = remote_tip, .moved = true };
}

const ReplayUpdate = struct {
    new_tip: []const u8,
    old_tip: []const u8,
};

fn failReplayOutput(raw: []const u8, branch: []const u8) error{UnexpectedReplayOutput} {
    std.debug.print("{s}\n", .{raw});
    std.debug.print("error: unexpected git replay output for {s}\n", .{branch});
    return error.UnexpectedReplayOutput;
}

fn parseReplayOutput(raw: []const u8, branch: []const u8) !ReplayUpdate {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.indexOfScalar(u8, trimmed, '\n') != null) return failReplayOutput(raw, branch);
    var tokens = std.mem.tokenizeScalar(u8, trimmed, ' ');
    const op = tokens.next() orelse return failReplayOutput(raw, branch);
    const ref = tokens.next() orelse return failReplayOutput(raw, branch);
    const new_tip = tokens.next() orelse return failReplayOutput(raw, branch);
    const old_tip = tokens.next() orelse return failReplayOutput(raw, branch);
    if (tokens.next() != null) return failReplayOutput(raw, branch);
    if (!std.mem.eql(u8, op, "update")) return failReplayOutput(raw, branch);
    const prefix = "refs/heads/";
    if (!std.mem.startsWith(u8, ref, prefix) or !std.mem.eql(u8, ref[prefix.len..], branch)) {
        return failReplayOutput(raw, branch);
    }
    return .{ .new_tip = new_tip, .old_tip = old_tip };
}

fn applyReplayedRef(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8, orig_branch: []const u8, branch: []const u8, update: ReplayUpdate) !void {
    if (std.mem.eql(u8, branch, orig_branch)) {
        // update-ref on the checked-out branch would desync the worktree
        // from HEAD; reset --keep moves branch, index, and worktree together.
        _ = try gitChecked(allocator, io, cwd, &.{ "reset", "--keep", update.new_tip });
        return;
    }
    const ref = try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{branch});
    const result = try stack.runGit(allocator, io, cwd, &.{ "update-ref", ref, update.new_tip, update.old_tip });
    if (result.exit_code != 0) {
        const short = try gitOut(allocator, io, cwd, &.{ "rev-parse", "--short", update.old_tip });
        std.debug.print("error: {s} changed while syncing (expected {s}); rerun d sync\n", .{ branch, short });
        return error.BranchChangedDuringSync;
    }
}

const SweepFailureContext = enum { sync_after_tail_rebase, continue_after_rebase };

// Recomputes bases from the current refs after git moved them wholesale
// (rebase --update-refs); replays record bases incrementally and never need
// this. Branches above tail_top were not moved by the rebase and must keep
// their recorded bases so the next sync can replay them from the old tips.
fn sweepStackState(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8, target: *stack.Stack, tail_top: []const u8, print_restacked_from: ?usize, failure: SweepFailureContext) !void {
    var parent_tip = try gitOut(allocator, io, cwd, &.{ "rev-parse", target.trunk.branch });
    for (target.branches, 0..) |*entry, i| {
        const merged = if (entry.pullRequest) |pr| (pr.merged orelse false) else false;
        if (!merged) {
            const sane = try stack.runGit(allocator, io, cwd, &.{ "merge-base", "--is-ancestor", parent_tip, entry.branch });
            if (sane.exit_code != 0) {
                const short = try gitOut(allocator, io, cwd, &.{ "rev-parse", "--short", parent_tip });
                switch (failure) {
                    .continue_after_rebase => std.debug.print("error: {s} is not based on {s}; the rebase may have been aborted. Delete .git/{s} and rerun d sync\n", .{ entry.branch, short, journal_file_name }),
                    .sync_after_tail_rebase => std.debug.print("error: {s} is not based on {s}; stack state is inconsistent — run d sync again\n", .{ entry.branch, short }),
                }
                return error.SyncStateInvalid;
            }
            entry.base = parent_tip;
            parent_tip = try gitOut(allocator, io, cwd, &.{ "rev-parse", entry.branch });
            if (print_restacked_from) |from| {
                if (i >= from) try output.print(io, "restacked {s}\n", .{entry.branch});
            }
        }
        if (std.mem.eql(u8, entry.branch, tail_top)) break;
    }
}

fn syncStack(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, cwd: ?[]const u8, git_dir: []const u8, state: stack.State, stack_index: usize, orig_branch: []const u8, prompt: PromptMode) ![]const u8 {
    const target = &state.stacks[stack_index];
    try normalizeStack(allocator, io, cwd, target);
    const trunk = target.trunk.branch;

    const update = try updateTrunk(allocator, io, environ, cwd, trunk);
    const trunk_tip = update.tip;
    target.trunk.head = trunk_tip;

    // Prune pass: offer to delete branches that have merged into the trunk;
    // survivors keep their positions and declined ones are skipped later.
    var effective_orig = orig_branch;
    var kept: std.ArrayList(stack.StackBranch) = .empty;
    var declined: std.ArrayList([]const u8) = .empty;
    for (target.branches) |entry| {
        if (try branchMerged(allocator, io, cwd, entry, trunk_tip)) {
            if (confirmDelete(io, prompt, entry.branch, trunk)) {
                if (std.mem.eql(u8, effective_orig, entry.branch)) {
                    _ = try gitChecked(allocator, io, cwd, &.{ "switch", trunk });
                    effective_orig = trunk;
                }
                _ = try gitChecked(allocator, io, cwd, &.{ "branch", "-D", entry.branch });
                try output.print(io, "deleted {s} (merged into {s})\n", .{ entry.branch, trunk });
                continue;
            }
            try declined.append(allocator, entry.branch);
        }
        try kept.append(allocator, entry);
    }
    target.branches = kept.items;

    var new_parent_tip = trunk_tip;
    for (target.branches, 0..) |*entry, i| {
        var skip_merged = false;
        if (entry.pullRequest) |pr| {
            if (pr.merged orelse false) skip_merged = true;
        }
        for (declined.items) |name| {
            if (std.mem.eql(u8, name, entry.branch)) skip_merged = true;
        }
        if (skip_merged) {
            // Merged branches are skipped, matching gh-stack; children
            // rebase past them straight onto the updated parent.
            try output.print(io, "{s} merged, skipping\n", .{entry.branch});
            continue;
        }
        if (std.mem.eql(u8, entry.base, new_parent_tip)) {
            try output.print(io, "{s} up to date\n", .{entry.branch});
            new_parent_tip = try gitOut(allocator, io, cwd, &.{ "rev-parse", entry.branch });
            continue;
        }
        const sane = try stack.runGit(allocator, io, cwd, &.{ "merge-base", "--is-ancestor", entry.base, entry.branch });
        if (sane.exit_code != 0) {
            std.debug.print("error: stack state out of sync for {s}\n", .{entry.branch});
            return error.StateOutOfSync;
        }
        const range = try std.fmt.allocPrint(allocator, "{s}..{s}", .{ entry.base, entry.branch });
        const replay = try stack.runGit(allocator, io, cwd, &.{ "replay", "--ref-action=print", "--onto", new_parent_tip, range });
        if (replay.exit_code != 0) {
            switch (try restackTailWithRebase(allocator, io, cwd, git_dir, state, stack_index, effective_orig, i, new_parent_tip)) {
                .stack_complete => return effective_orig,
                .conflict_branch_restacked => {
                    entry.base = new_parent_tip;
                    new_parent_tip = try gitOut(allocator, io, cwd, &.{ "rev-parse", entry.branch });
                    try output.print(io, "restacked {s}\n", .{entry.branch});
                    continue;
                },
            }
        }
        const parsed = try parseReplayOutput(replay.stdout, entry.branch);
        try applyReplayedRef(allocator, io, cwd, effective_orig, entry.branch, parsed);
        entry.base = new_parent_tip;
        new_parent_tip = parsed.new_tip;
        try output.print(io, "restacked {s}\n", .{entry.branch});
    }
    return effective_orig;
}

const TailRestackOutcome = enum { stack_complete, conflict_branch_restacked };

fn restackTailWithRebase(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8, git_dir: []const u8, state: stack.State, stack_index: usize, orig_branch: []const u8, conflict_index: usize, new_parent_tip: []const u8) !TailRestackOutcome {
    const target = &state.stacks[stack_index];
    const entry = &target.branches[conflict_index];

    // A rebase spanning the tail cannot skip a merged branch above the
    // conflict, so starting one would strand the user mid-rebase.
    for (target.branches[conflict_index + 1 ..]) |above| {
        if (above.pullRequest) |pr| {
            if (pr.merged orelse false) {
                std.debug.print("error: conflict restacking {s}, but merged branch {s} sits above it in the stack; a single rebase cannot skip past it. Fix: delete the merged branch (git branch -D {s}) and rerun d sync, or resolve {s} manually.\n", .{ entry.branch, above.branch, above.branch, entry.branch });
                return error.ConflictBelowMerged;
            }
        }
    }

    // A tail rebase moves K..top as one range, which is only sound when each
    // branch above K sits exactly on its parent's current tip. An amended
    // parent breaks that: the range would miss the new commits and
    // --update-refs would strand K on the old trunk. Rebase K alone then and
    // let the caller replay the branches above from their recorded bases.
    var tail_is_linear = true;
    for (target.branches[conflict_index + 1 ..], conflict_index + 1..) |above, j| {
        const parent_tip = try gitOut(allocator, io, cwd, &.{ "rev-parse", target.branches[j - 1].branch });
        if (!std.mem.eql(u8, above.base, parent_tip)) {
            tail_is_linear = false;
            break;
        }
    }

    const tail_top = if (tail_is_linear) target.branches[target.branches.len - 1].branch else entry.branch;
    const rebase = if (tail_is_linear)
        try stack.runGit(allocator, io, cwd, &.{ "rebase", "--onto", new_parent_tip, entry.base, tail_top, "--update-refs" })
    else
        try stack.runGit(allocator, io, cwd, &.{ "rebase", "--onto", new_parent_tip, entry.base, tail_top });
    if (rebase.exit_code == 0) {
        // Possible when rebase's patch-id dedupe drops an already-upstream
        // commit that made replay fail.
        if (!tail_is_linear) return .conflict_branch_restacked;
        try sweepStackState(allocator, io, cwd, target, tail_top, conflict_index, .sync_after_tail_rebase);
        return .stack_complete;
    }
    if (try rebaseInProgress(allocator, io, git_dir)) {
        try writeJournal(allocator, io, git_dir, .{
            .version = 2,
            .origBranch = orig_branch,
            .stackIndex = stack_index,
            .conflictBranch = entry.branch,
            .tailTop = tail_top,
        });
        try stack.writeState(allocator, io, git_dir, state);
        printConflictHint(entry.branch);
        return error.RestackConflict;
    }
    std.debug.print("git rebase failed ({d}): {s}", .{ rebase.exit_code, rebase.stderr });
    return error.GitCommandFailed;
}

pub fn continueSync(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8) !void {
    const git_dir = try resolveGitDir(allocator, io, cwd);

    const journal = (try readJournal(allocator, io, git_dir)) orelse {
        std.debug.print("error: no sync in progress\n", .{});
        return error.NoSyncInProgress;
    };

    if (try rebaseInProgress(allocator, io, git_dir)) {
        const result = try stack.runGit(allocator, io, cwd, &.{ "-c", "core.editor=true", "rebase", "--continue" });
        if (result.exit_code != 0) {
            if (try rebaseInProgress(allocator, io, git_dir)) {
                printConflictHint(journal.conflictBranch);
                return error.RestackConflict;
            }
            std.debug.print("git rebase --continue failed ({d}): {s}", .{ result.exit_code, result.stderr });
            return error.GitCommandFailed;
        }
    }

    if (!journal.tracked) {
        // A user-run `git rebase --abort` leaves the branch on its old tip;
        // reporting it restacked then would be a lie.
        const state = try stack.readState(allocator, io, git_dir);
        const trunk = try detectTrunk(allocator, io, cwd, state);
        const trunk_tip = try gitOut(allocator, io, cwd, &.{ "rev-parse", trunk });
        const sane = try stack.runGit(allocator, io, cwd, &.{ "merge-base", "--is-ancestor", trunk_tip, journal.conflictBranch });
        if (sane.exit_code != 0) {
            std.debug.print("error: {s} is not based on the expected commit; rerun `d sync` after deleting .git/{s}\n", .{ journal.conflictBranch, journal_file_name });
            return error.SyncStateInvalid;
        }
        _ = try gitChecked(allocator, io, cwd, &.{ "switch", journal.origBranch });
        try deleteJournal(allocator, io, git_dir);
        try output.print(io, "restacked {s}\n", .{journal.conflictBranch});
        try output.print(io, "sync complete\n", .{});
        return;
    }

    const state = try stack.readState(allocator, io, git_dir);
    if (journal.stackIndex >= state.stacks.len) {
        std.debug.print("error: stack state out of sync for {s}\n", .{journal.conflictBranch});
        return error.StateOutOfSync;
    }
    const target = &state.stacks[journal.stackIndex];
    try sweepStackState(allocator, io, cwd, target, journal.tailTop, null, .continue_after_rebase);
    try stack.writeState(allocator, io, git_dir, state);
    _ = try gitChecked(allocator, io, cwd, &.{ "switch", journal.origBranch });
    try deleteJournal(allocator, io, git_dir);
    try output.print(io, "sync complete\n", .{});
    if (target.branches.len != 0 and !std.mem.eql(u8, journal.tailTop, target.branches[target.branches.len - 1].branch)) {
        try output.print(io, "note: branches above {s} were not restacked; run d sync again to finish\n", .{journal.tailTop});
    }
}

pub fn abortSync(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8) !void {
    const git_dir = try resolveGitDir(allocator, io, cwd);

    const journal = (try readJournal(allocator, io, git_dir)) orelse {
        std.debug.print("error: no sync in progress\n", .{});
        return error.NoSyncInProgress;
    };

    if (!try rebaseInProgress(allocator, io, git_dir)) {
        std.debug.print("error: no rebase in progress\n", .{});
        return error.NoRebaseInProgress;
    }

    _ = try gitChecked(allocator, io, cwd, &.{ "rebase", "--abort" });
    try switchBackIfNeeded(allocator, io, cwd, journal.origBranch);
    try deleteJournal(allocator, io, git_dir);
    try output.print(io, "sync aborted\n", .{});
}

fn configureIdentity(allocator: std.mem.Allocator, repo: []const u8) !void {
    _ = try gitChecked(allocator, std.testing.io, repo, &.{ "config", "user.email", "test@example.com" });
    _ = try gitChecked(allocator, std.testing.io, repo, &.{ "config", "user.name", "Test" });
    _ = try gitChecked(allocator, std.testing.io, repo, &.{ "config", "commit.gpgsign", "false" });
}

fn writeFileIn(allocator: std.mem.Allocator, repo: []const u8, name: []const u8, data: []const u8) !void {
    const path = try std.Io.Dir.path.join(allocator, &.{ repo, name });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

fn commitAll(allocator: std.mem.Allocator, repo: []const u8, message: []const u8) !void {
    _ = try gitChecked(allocator, std.testing.io, repo, &.{ "add", "--all" });
    _ = try gitChecked(allocator, std.testing.io, repo, &.{ "commit", "-m", message });
}

fn revParse(allocator: std.mem.Allocator, repo: []const u8, ref: []const u8) ![]const u8 {
    return gitOut(allocator, std.testing.io, repo, &.{ "rev-parse", ref });
}

fn currentBranch(allocator: std.mem.Allocator, repo: []const u8) ![]const u8 {
    return gitOut(allocator, std.testing.io, repo, &.{ "branch", "--show-current" });
}

fn countCommits(allocator: std.mem.Allocator, repo: []const u8, range: []const u8) ![]const u8 {
    return gitOut(allocator, std.testing.io, repo, &.{ "rev-list", "--count", range });
}

fn expectBlobExists(allocator: std.mem.Allocator, repo: []const u8, spec: []const u8) !void {
    const result = try stack.runGit(allocator, std.testing.io, repo, &.{ "cat-file", "-e", spec });
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

const TestRepos = struct {
    remote: []const u8,
    work: []const u8,
};

fn setupRemoteAndWork(allocator: std.mem.Allocator, root: []const u8) !TestRepos {
    const remote = try std.Io.Dir.path.join(allocator, &.{ root, "remote.git" });
    const work = try std.Io.Dir.path.join(allocator, &.{ root, "work" });
    _ = try gitChecked(allocator, std.testing.io, root, &.{ "init", "--bare", "-b", "main", remote });
    _ = try gitChecked(allocator, std.testing.io, root, &.{ "clone", remote, work });
    try configureIdentity(allocator, work);
    try writeFileIn(allocator, work, "file.txt", "line1\nline2\n");
    try commitAll(allocator, work, "initial");
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "branch", "-M", "main" });
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "push", "-u", "origin", "main" });
    return .{ .remote = remote, .work = work };
}

fn cloneOther(allocator: std.mem.Allocator, root: []const u8, remote: []const u8) ![]const u8 {
    const other = try std.Io.Dir.path.join(allocator, &.{ root, "other" });
    _ = try gitChecked(allocator, std.testing.io, root, &.{ "clone", "-b", "main", remote, other });
    try configureIdentity(allocator, other);
    return other;
}

fn advanceRemoteMain(allocator: std.mem.Allocator, root: []const u8, remote: []const u8, file: []const u8, data: []const u8) ![]const u8 {
    const other = try cloneOther(allocator, root, remote);
    try writeFileIn(allocator, other, file, data);
    try commitAll(allocator, other, "remote change");
    _ = try gitChecked(allocator, std.testing.io, other, &.{ "push", "origin", "main" });
    return revParse(allocator, other, "main");
}

fn createStackBranch(allocator: std.mem.Allocator, repo: []const u8, name: []const u8, file: []const u8, data: []const u8) !void {
    _ = try gitChecked(allocator, std.testing.io, repo, &.{ "switch", "-c", name });
    try writeFileIn(allocator, repo, file, data);
    try commitAll(allocator, repo, name);
}

fn writeTestState(allocator: std.mem.Allocator, work: []const u8, trunk_head: []const u8, branches: []const stack.StackBranch) !void {
    const git_dir = try std.Io.Dir.path.join(allocator, &.{ work, ".git" });
    const stacks = try allocator.alloc(stack.Stack, 1);
    stacks[0] = .{
        .trunk = .{ .branch = "main", .head = trunk_head },
        .branches = try allocator.dupe(stack.StackBranch, branches),
    };
    try stack.writeState(allocator, std.testing.io, git_dir, .{ .schemaVersion = 1, .repository = "", .stacks = stacks });
}

fn readTestState(allocator: std.mem.Allocator, work: []const u8) !stack.State {
    const git_dir = try std.Io.Dir.path.join(allocator, &.{ work, ".git" });
    return stack.readState(allocator, std.testing.io, git_dir);
}

fn lockPath(allocator: std.mem.Allocator, work: []const u8) ![]const u8 {
    return std.Io.Dir.path.join(allocator, &.{ work, ".git", "gh-stack.lock" });
}

fn expectNoLock(allocator: std.mem.Allocator, work: []const u8) !void {
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, try lockPath(allocator, work), .{}));
}

const test_ctx_tw = tripwire.module(enum {
    after_arena,
    after_tmp,
    real_path,
}, anyerror);

const TestContext = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root: []const u8,

    fn init() !TestContext {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer arena.deinit();

        try test_ctx_tw.check(.after_arena);

        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        try test_ctx_tw.check(.after_tmp);

        try test_ctx_tw.check(.real_path);
        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena.allocator());
        return .{ .arena = arena, .tmp = tmp, .root = root };
    }

    fn deinit(self: *TestContext) void {
        self.tmp.cleanup();
        self.arena.deinit();
    }
};

test "TestContext.init errdefer: after_arena" {
    test_ctx_tw.errorAlways(.after_arena, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, TestContext.init());
    try test_ctx_tw.end(.reset);
}

test "TestContext.init errdefer: after_tmp" {
    test_ctx_tw.errorAlways(.after_tmp, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, TestContext.init());
    try test_ctx_tw.end(.reset);
}

test "TestContext.init errdefer: real_path" {
    test_ctx_tw.errorAlways(.real_path, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, TestContext.init());
    try test_ctx_tw.end(.reset);
}

test "sync: remote trunk advanced restacks two branches" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const old_main = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "b1", "b1.txt", "one\n");
    const b1_tip = try revParse(allocator, work, "b1");
    try createStackBranch(allocator, work, "b2", "b2.txt", "two\n");

    const remote_tip = try advanceRemoteMain(allocator, ctx.root, repos.remote, "remote.txt", "remote\n");
    try writeTestState(allocator, work, old_main, &.{
        .{ .branch = "b1", .base = old_main },
        .{ .branch = "b2", .base = b1_tip },
    });

    try sync(allocator, std.testing.io, std.testing.environ, work);

    try std.testing.expectEqualStrings(remote_tip, try revParse(allocator, work, "main"));
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "main..b1"));
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "b1..b2"));
    try expectBlobExists(allocator, work, "b1:b1.txt");
    try expectBlobExists(allocator, work, "b1:remote.txt");
    try expectBlobExists(allocator, work, "b2:b2.txt");
    try expectBlobExists(allocator, work, "b2:b1.txt");

    const state = try readTestState(allocator, work);
    try std.testing.expectEqualStrings(remote_tip, state.stacks[0].trunk.head);
    try std.testing.expectEqualStrings(remote_tip, state.stacks[0].branches[0].base);
    const new_b1_tip = try revParse(allocator, work, "b1");
    try std.testing.expectEqualStrings(new_b1_tip, state.stacks[0].branches[1].base);
    try std.testing.expectEqualStrings("b2", try currentBranch(allocator, work));
    try expectNoLock(allocator, work);
}

test "sync: everything up to date is an idempotent no-op" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const main_tip = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "b1", "b1.txt", "one\n");
    const b1_tip = try revParse(allocator, work, "b1");
    try createStackBranch(allocator, work, "b2", "b2.txt", "two\n");
    const b2_tip = try revParse(allocator, work, "b2");
    try writeTestState(allocator, work, main_tip, &.{
        .{ .branch = "b1", .base = main_tip },
        .{ .branch = "b2", .base = b1_tip },
    });

    try sync(allocator, std.testing.io, std.testing.environ, work);
    try std.testing.expectEqualStrings(main_tip, try revParse(allocator, work, "main"));
    try std.testing.expectEqualStrings(b1_tip, try revParse(allocator, work, "b1"));
    try std.testing.expectEqualStrings(b2_tip, try revParse(allocator, work, "b2"));
    try std.testing.expectEqualStrings("b2", try currentBranch(allocator, work));

    try sync(allocator, std.testing.io, std.testing.environ, work);
    try std.testing.expectEqualStrings(main_tip, try revParse(allocator, work, "main"));
    try std.testing.expectEqualStrings(b1_tip, try revParse(allocator, work, "b1"));
    try std.testing.expectEqualStrings(b2_tip, try revParse(allocator, work, "b2"));
    try std.testing.expectEqualStrings("b2", try currentBranch(allocator, work));
}

test "sync: diverged trunk errors and changes nothing" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const old_main = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "b1", "b1.txt", "one\n");
    const b1_tip = try revParse(allocator, work, "b1");
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "switch", "main" });
    try writeFileIn(allocator, work, "local.txt", "local\n");
    try commitAll(allocator, work, "local only");
    const local_main = try revParse(allocator, work, "main");

    _ = try advanceRemoteMain(allocator, ctx.root, repos.remote, "other.txt", "other\n");
    try writeTestState(allocator, work, old_main, &.{
        .{ .branch = "b1", .base = old_main },
    });

    try std.testing.expectError(error.TrunkDiverged, sync(allocator, std.testing.io, std.testing.environ, work));
    try std.testing.expectEqualStrings(local_main, try revParse(allocator, work, "main"));
    try std.testing.expectEqualStrings(b1_tip, try revParse(allocator, work, "b1"));
    try std.testing.expectEqualStrings("main", try currentBranch(allocator, work));

    const state = try readTestState(allocator, work);
    try std.testing.expectEqualStrings(old_main, state.stacks[0].trunk.head);
    try std.testing.expectEqualStrings(old_main, state.stacks[0].branches[0].base);
}

fn gitDirOf(allocator: std.mem.Allocator, work: []const u8) ![]const u8 {
    return std.Io.Dir.path.join(allocator, &.{ work, ".git" });
}

fn setupConflictingStack(allocator: std.mem.Allocator, ctx: *TestContext) !TestRepos {
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const old_main = try revParse(allocator, repos.work, "main");
    try createStackBranch(allocator, repos.work, "b1", "file.txt", "conflict-local\nline2\n");
    _ = try advanceRemoteMain(allocator, ctx.root, repos.remote, "file.txt", "conflict-remote\nline2\n");
    try writeTestState(allocator, repos.work, old_main, &.{
        .{ .branch = "b1", .base = old_main },
    });
    return repos;
}

test "sync: restack conflict stops mid-rebase and continue resumes" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const old_main = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "b1", "file.txt", "conflict-local\nline2\n");
    const b1_tip = try revParse(allocator, work, "b1");
    try createStackBranch(allocator, work, "b2", "b2.txt", "two\n");

    const remote_tip = try advanceRemoteMain(allocator, ctx.root, repos.remote, "file.txt", "conflict-remote\nline2\n");
    try writeTestState(allocator, work, old_main, &.{
        .{ .branch = "b1", .base = old_main },
        .{ .branch = "b2", .base = b1_tip },
    });

    try std.testing.expectError(error.RestackConflict, sync(allocator, std.testing.io, std.testing.environ, work));

    const git_dir = try gitDirOf(allocator, work);
    try std.testing.expect(try rebaseInProgress(allocator, std.testing.io, git_dir));
    const journal = (try readJournal(allocator, std.testing.io, git_dir)).?;
    try std.testing.expectEqual(@as(u32, 2), journal.version);
    try std.testing.expect(journal.tracked);
    try std.testing.expectEqualStrings("b2", journal.origBranch);
    try std.testing.expectEqualStrings("b1", journal.conflictBranch);
    try std.testing.expectEqualStrings("b2", journal.tailTop);
    try std.testing.expectEqualStrings(remote_tip, try revParse(allocator, work, "main"));

    // One continue finishes the whole tail: --update-refs carried b2.
    try writeFileIn(allocator, work, "file.txt", "resolved\nline2\n");
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "add", "file.txt" });
    try continueSync(allocator, std.testing.io, work);

    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "main..b1"));
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "b1..b2"));
    try expectBlobExists(allocator, work, "b2:b2.txt");

    const state = try readTestState(allocator, work);
    try std.testing.expectEqualStrings(remote_tip, state.stacks[0].trunk.head);
    try std.testing.expectEqualStrings(remote_tip, state.stacks[0].branches[0].base);
    const new_b1_tip = try revParse(allocator, work, "b1");
    try std.testing.expectEqualStrings(new_b1_tip, state.stacks[0].branches[1].base);
    try std.testing.expectEqualStrings("b2", try currentBranch(allocator, work));
    try std.testing.expect((try readJournal(allocator, std.testing.io, git_dir)) == null);
    const status = try gitOut(allocator, std.testing.io, work, &.{ "status", "--porcelain" });
    try std.testing.expectEqualStrings("", std.mem.trim(u8, status, " \t\r\n"));

    const b2_tip = try revParse(allocator, work, "b2");
    try sync(allocator, std.testing.io, std.testing.environ, work);
    try std.testing.expectEqualStrings(remote_tip, try revParse(allocator, work, "main"));
    try std.testing.expectEqualStrings(new_b1_tip, try revParse(allocator, work, "b1"));
    try std.testing.expectEqualStrings(b2_tip, try revParse(allocator, work, "b2"));
    try std.testing.expectEqualStrings("b2", try currentBranch(allocator, work));
}

test "sync: double conflict resumes twice via continue" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const old_main = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "b1", "file.txt", "b1\nline2\n");
    const b1_tip = try revParse(allocator, work, "b1");
    try createStackBranch(allocator, work, "b2", "file.txt", "b2\nline2\n");

    const remote_tip = try advanceRemoteMain(allocator, ctx.root, repos.remote, "file.txt", "remote\nline2\n");
    try writeTestState(allocator, work, old_main, &.{
        .{ .branch = "b1", .base = old_main },
        .{ .branch = "b2", .base = b1_tip },
    });

    try std.testing.expectError(error.RestackConflict, sync(allocator, std.testing.io, std.testing.environ, work));
    const git_dir = try gitDirOf(allocator, work);
    try std.testing.expectEqualStrings("b1", (try readJournal(allocator, std.testing.io, git_dir)).?.conflictBranch);

    // Both conflicts live inside the same tail rebase; the journal is not
    // rewritten between them.
    try writeFileIn(allocator, work, "file.txt", "resolved-b1\nline2\n");
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "add", "file.txt" });
    try std.testing.expectError(error.RestackConflict, continueSync(allocator, std.testing.io, work));

    try std.testing.expect(try rebaseInProgress(allocator, std.testing.io, git_dir));
    const journal = (try readJournal(allocator, std.testing.io, git_dir)).?;
    try std.testing.expectEqualStrings("b1", journal.conflictBranch);
    try std.testing.expectEqualStrings("b2", journal.tailTop);

    try writeFileIn(allocator, work, "file.txt", "resolved-b2\nline2\n");
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "add", "file.txt" });
    try continueSync(allocator, std.testing.io, work);

    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "main..b1"));
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "b1..b2"));
    const state = try readTestState(allocator, work);
    try std.testing.expectEqualStrings(remote_tip, state.stacks[0].trunk.head);
    try std.testing.expectEqualStrings(remote_tip, state.stacks[0].branches[0].base);
    try std.testing.expectEqualStrings(try revParse(allocator, work, "b1"), state.stacks[0].branches[1].base);
    try std.testing.expectEqualStrings("b2", try currentBranch(allocator, work));
    try std.testing.expect((try readJournal(allocator, std.testing.io, git_dir)) == null);
    const status = try gitOut(allocator, std.testing.io, work, &.{ "status", "--porcelain" });
    try std.testing.expectEqualStrings("", std.mem.trim(u8, status, " \t\r\n"));
}

test "continue: errors when no sync is in progress" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    try std.testing.expectError(error.NoSyncInProgress, continueSync(allocator, std.testing.io, repos.work));
}

test "abort: aborts rebase, restores branch, and removes journal" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupConflictingStack(allocator, &ctx);
    const work = repos.work;
    const old_b1 = try revParse(allocator, work, "b1");

    try std.testing.expectError(error.RestackConflict, sync(allocator, std.testing.io, std.testing.environ, work));
    const git_dir = try gitDirOf(allocator, work);
    try std.testing.expect(try rebaseInProgress(allocator, std.testing.io, git_dir));

    try abortSync(allocator, std.testing.io, work);

    try std.testing.expect(!try rebaseInProgress(allocator, std.testing.io, git_dir));
    try std.testing.expect((try readJournal(allocator, std.testing.io, git_dir)) == null);
    try std.testing.expectEqualStrings("b1", try currentBranch(allocator, work));
    try std.testing.expectEqualStrings(old_b1, try revParse(allocator, work, "b1"));
    const status = try gitOut(allocator, std.testing.io, work, &.{ "status", "--porcelain" });
    try std.testing.expectEqualStrings("", std.mem.trim(u8, status, " \t\r\n"));
}

test "abort: errors when no sync is in progress" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    try std.testing.expectError(error.NoSyncInProgress, abortSync(allocator, std.testing.io, repos.work));
}

test "sync: refuses to run while a sync is in progress" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupConflictingStack(allocator, &ctx);

    try std.testing.expectError(error.RestackConflict, sync(allocator, std.testing.io, std.testing.environ, repos.work));
    try std.testing.expectError(error.SyncInProgress, sync(allocator, std.testing.io, std.testing.environ, repos.work));
}

test "continue: after rebase --abort errors and keeps journal" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupConflictingStack(allocator, &ctx);
    const work = repos.work;

    try std.testing.expectError(error.RestackConflict, sync(allocator, std.testing.io, std.testing.environ, work));
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "rebase", "--abort" });

    try std.testing.expectError(error.SyncStateInvalid, continueSync(allocator, std.testing.io, work));
    const git_dir = try gitDirOf(allocator, work);
    try std.testing.expect((try readJournal(allocator, std.testing.io, git_dir)) != null);
}

test "sync: dirty worktree errors before moving anything" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const old_main = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "b1", "b1.txt", "one\n");
    _ = try advanceRemoteMain(allocator, ctx.root, repos.remote, "remote.txt", "remote\n");
    try writeTestState(allocator, work, old_main, &.{
        .{ .branch = "b1", .base = old_main },
    });

    try writeFileIn(allocator, work, "file.txt", "dirty\n");
    try std.testing.expectError(error.UncommittedChanges, sync(allocator, std.testing.io, std.testing.environ, work));
    try std.testing.expectEqualStrings(old_main, try revParse(allocator, work, "main"));
}

test "sync: no state file on trunk updates trunk only" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const remote_tip = try advanceRemoteMain(allocator, ctx.root, repos.remote, "remote.txt", "remote\n");

    try sync(allocator, std.testing.io, std.testing.environ, repos.work);
    try std.testing.expectEqualStrings("main", try currentBranch(allocator, repos.work));
    try std.testing.expectEqualStrings(remote_tip, try revParse(allocator, repos.work, "main"));
}

test "sync: untracked branch rebases onto updated trunk" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    try createStackBranch(allocator, work, "feature", "feature.txt", "one\n");
    const remote_tip = try advanceRemoteMain(allocator, ctx.root, repos.remote, "remote.txt", "remote\n");

    try sync(allocator, std.testing.io, std.testing.environ, work);

    try std.testing.expectEqualStrings(remote_tip, try revParse(allocator, work, "main"));
    try std.testing.expectEqualStrings("feature", try currentBranch(allocator, work));
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "main..feature"));
    try expectBlobExists(allocator, work, "feature:remote.txt");
    try expectBlobExists(allocator, work, "feature:feature.txt");

    // No state file is created for implicit syncs.
    const state = try readTestState(allocator, work);
    try std.testing.expectEqual(@as(usize, 0), state.stacks.len);

    // Second run: everything up to date, shas unchanged.
    const feature_tip = try revParse(allocator, work, "feature");
    try sync(allocator, std.testing.io, std.testing.environ, work);
    try std.testing.expectEqualStrings(feature_tip, try revParse(allocator, work, "feature"));
}

test "sync: untracked branch conflict stops and continue resumes" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    try createStackBranch(allocator, work, "feature", "file.txt", "local\nline2\n");
    _ = try advanceRemoteMain(allocator, ctx.root, repos.remote, "file.txt", "remote\nline2\n");

    try std.testing.expectError(error.RestackConflict, sync(allocator, std.testing.io, std.testing.environ, work));
    const git_dir = try gitDirOf(allocator, work);
    const journal = (try readJournal(allocator, std.testing.io, git_dir)).?;
    try std.testing.expect(!journal.tracked);
    try std.testing.expectEqualStrings("feature", journal.conflictBranch);
    try std.testing.expectEqualStrings("feature", journal.tailTop);

    try writeFileIn(allocator, work, "file.txt", "resolved\nline2\n");
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "add", "file.txt" });
    try continueSync(allocator, std.testing.io, work);

    try std.testing.expect((try readJournal(allocator, std.testing.io, git_dir)) == null);
    try std.testing.expectEqualStrings("feature", try currentBranch(allocator, work));
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "main..feature"));
    const status = try gitOut(allocator, std.testing.io, work, &.{ "status", "--porcelain" });
    try std.testing.expectEqualStrings("", std.mem.trim(u8, status, " \t\r\n"));
}

test "sync: only the stack containing the current branch is restacked" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const old_main = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "s1", "s1.txt", "one\n");
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "switch", "main" });
    try createStackBranch(allocator, work, "t1", "t1.txt", "two\n");
    const s1_tip = try revParse(allocator, work, "s1");

    const remote_tip = try advanceRemoteMain(allocator, ctx.root, repos.remote, "remote.txt", "remote\n");

    const git_dir = try gitDirOf(allocator, work);
    const stacks = try allocator.alloc(stack.Stack, 2);
    var s1_branches = try allocator.alloc(stack.StackBranch, 1);
    s1_branches[0] = .{ .branch = "s1", .base = old_main };
    var t1_branches = try allocator.alloc(stack.StackBranch, 1);
    t1_branches[0] = .{ .branch = "t1", .base = old_main };
    stacks[0] = .{ .trunk = .{ .branch = "main", .head = old_main }, .branches = s1_branches };
    stacks[1] = .{ .trunk = .{ .branch = "main", .head = old_main }, .branches = t1_branches };
    try stack.writeState(allocator, std.testing.io, git_dir, .{ .schemaVersion = 1, .repository = "", .stacks = stacks });

    // Checked out on t1: only stack 2 must be touched.
    try sync(allocator, std.testing.io, std.testing.environ, work);

    try std.testing.expectEqualStrings(remote_tip, try revParse(allocator, work, "main"));
    try std.testing.expectEqualStrings(s1_tip, try revParse(allocator, work, "s1"));
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "main..t1"));
    try expectBlobExists(allocator, work, "t1:remote.txt");

    const state = try readTestState(allocator, work);
    try std.testing.expectEqualStrings(old_main, state.stacks[0].trunk.head);
    try std.testing.expectEqualStrings(old_main, state.stacks[0].branches[0].base);
    try std.testing.expectEqualStrings(remote_tip, state.stacks[1].trunk.head);
    try std.testing.expectEqualStrings(remote_tip, state.stacks[1].branches[0].base);
}

test "sync: on the trunk only the trunk is fast-forwarded" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const old_main = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "s1", "s1.txt", "one\n");
    const s1_tip = try revParse(allocator, work, "s1");
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "switch", "main" });
    try createStackBranch(allocator, work, "t1", "t1.txt", "two\n");
    const t1_tip = try revParse(allocator, work, "t1");
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "switch", "main" });

    const remote_tip = try advanceRemoteMain(allocator, ctx.root, repos.remote, "remote.txt", "remote\n");

    // Two stacks share main as their trunk: neither is restacked, and the
    // count of them must not change the outcome.
    const git_dir = try gitDirOf(allocator, work);
    const stacks = try allocator.alloc(stack.Stack, 2);
    var s1_branches = try allocator.alloc(stack.StackBranch, 1);
    s1_branches[0] = .{ .branch = "s1", .base = old_main };
    var t1_branches = try allocator.alloc(stack.StackBranch, 1);
    t1_branches[0] = .{ .branch = "t1", .base = old_main };
    stacks[0] = .{ .trunk = .{ .branch = "main", .head = old_main }, .branches = s1_branches };
    stacks[1] = .{ .trunk = .{ .branch = "main", .head = old_main }, .branches = t1_branches };
    try stack.writeState(allocator, std.testing.io, git_dir, .{ .schemaVersion = 1, .repository = "", .stacks = stacks });

    try sync(allocator, std.testing.io, std.testing.environ, work);

    try std.testing.expectEqualStrings(remote_tip, try revParse(allocator, work, "main"));
    try std.testing.expectEqualStrings(s1_tip, try revParse(allocator, work, "s1"));
    try std.testing.expectEqualStrings(t1_tip, try revParse(allocator, work, "t1"));
    try std.testing.expectEqualStrings("main", try currentBranch(allocator, work));

    const state = try readTestState(allocator, work);
    try std.testing.expectEqualStrings(old_main, state.stacks[0].branches[0].base);
    try std.testing.expectEqualStrings(old_main, state.stacks[1].branches[0].base);
}

test "sync: merged branch prompts yes and is deleted, child restacks onto trunk" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const old_main = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "b1", "b1.txt", "one\n");
    const b1_tip = try revParse(allocator, work, "b1");
    try createStackBranch(allocator, work, "b2", "b2.txt", "two\n");

    // b1 merges into main on the remote (regular merge: tip becomes ancestor).
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "push", "origin", "b1:main" });
    try writeTestState(allocator, work, old_main, &.{
        .{ .branch = "b1", .base = old_main },
        .{ .branch = "b2", .base = b1_tip },
    });

    try syncMode(allocator, std.testing.io, std.testing.environ, work, .yes);

    const gone = try stack.runGit(allocator, std.testing.io, work, &.{ "rev-parse", "--verify", "--quiet", "refs/heads/b1" });
    try std.testing.expect(gone.exit_code != 0);
    try std.testing.expectEqualStrings(b1_tip, try revParse(allocator, work, "main"));
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "main..b2"));
    try expectBlobExists(allocator, work, "b2:b2.txt");
    try std.testing.expectEqualStrings("b2", try currentBranch(allocator, work));

    const state = try readTestState(allocator, work);
    try std.testing.expectEqual(@as(usize, 1), state.stacks[0].branches.len);
    try std.testing.expectEqualStrings("b2", state.stacks[0].branches[0].branch);
    try std.testing.expectEqualStrings(b1_tip, state.stacks[0].branches[0].base);
}

test "sync: squash-merged branch detected via cherry and deleted" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const old_main = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "b1", "b1.txt", "one\n");

    // Same patch lands on main as a different commit (squash merge).
    const remote_tip = try advanceRemoteMain(allocator, ctx.root, repos.remote, "b1.txt", "one\n");
    try writeTestState(allocator, work, old_main, &.{
        .{ .branch = "b1", .base = old_main },
    });

    try syncMode(allocator, std.testing.io, std.testing.environ, work, .yes);

    const gone = try stack.runGit(allocator, std.testing.io, work, &.{ "rev-parse", "--verify", "--quiet", "refs/heads/b1" });
    try std.testing.expect(gone.exit_code != 0);
    try std.testing.expectEqualStrings(remote_tip, try revParse(allocator, work, "main"));
    try std.testing.expectEqualStrings("main", try currentBranch(allocator, work));

    const state = try readTestState(allocator, work);
    try std.testing.expectEqual(@as(usize, 0), state.stacks[0].branches.len);
}

test "sync: declined merged branch is kept and skipped" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const old_main = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "b1", "b1.txt", "one\n");
    const b1_tip = try revParse(allocator, work, "b1");
    try createStackBranch(allocator, work, "b2", "b2.txt", "two\n");

    _ = try gitChecked(allocator, std.testing.io, work, &.{ "push", "origin", "b1:main" });
    try writeTestState(allocator, work, old_main, &.{
        .{ .branch = "b1", .base = old_main },
        .{ .branch = "b2", .base = b1_tip },
    });

    try syncMode(allocator, std.testing.io, std.testing.environ, work, .no);

    try std.testing.expectEqualStrings(b1_tip, try revParse(allocator, work, "b1"));
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "main..b2"));
    try std.testing.expectEqualStrings("b2", try currentBranch(allocator, work));

    const state = try readTestState(allocator, work);
    try std.testing.expectEqual(@as(usize, 2), state.stacks[0].branches.len);
    try std.testing.expectEqualStrings(old_main, state.stacks[0].branches[0].base);
    try std.testing.expectEqualStrings(b1_tip, state.stacks[0].branches[1].base);
}

test "sync: feature-branch trunk is normalized and merged bottom pruned" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    try createStackBranch(allocator, work, "b1", "b1.txt", "one\n");
    const b1_tip = try revParse(allocator, work, "b1");
    try createStackBranch(allocator, work, "b2", "b2.txt", "two\n");

    // Old create behavior recorded b1 as the trunk of the stack.
    const git_dir = try gitDirOf(allocator, work);
    const stacks = try allocator.alloc(stack.Stack, 1);
    var branches = try allocator.alloc(stack.StackBranch, 1);
    branches[0] = .{ .branch = "b2", .base = b1_tip };
    stacks[0] = .{ .trunk = .{ .branch = "b1", .head = b1_tip }, .branches = branches };
    try stack.writeState(allocator, std.testing.io, git_dir, .{ .schemaVersion = 1, .repository = "", .stacks = stacks });

    // b1 merged into main; its remote ref is gone (never existed here).
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "push", "origin", "b1:main" });
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "remote", "set-head", "origin", "main" });

    try syncMode(allocator, std.testing.io, std.testing.environ, work, .yes);

    const gone = try stack.runGit(allocator, std.testing.io, work, &.{ "rev-parse", "--verify", "--quiet", "refs/heads/b1" });
    try std.testing.expect(gone.exit_code != 0);
    try std.testing.expectEqualStrings(b1_tip, try revParse(allocator, work, "main"));
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "main..b2"));
    try std.testing.expectEqualStrings("b2", try currentBranch(allocator, work));

    const state = try readTestState(allocator, work);
    try std.testing.expectEqualStrings("main", state.stacks[0].trunk.branch);
    try std.testing.expectEqual(@as(usize, 1), state.stacks[0].branches.len);
    try std.testing.expectEqualStrings("b2", state.stacks[0].branches[0].branch);
}

test "sync: pruning the checked-out branch lands on trunk" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const old_main = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "b1", "b1.txt", "one\n");
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "push", "origin", "b1:main" });
    try writeTestState(allocator, work, old_main, &.{
        .{ .branch = "b1", .base = old_main },
    });

    // Checked out on the merged branch itself.
    try syncMode(allocator, std.testing.io, std.testing.environ, work, .yes);

    const gone = try stack.runGit(allocator, std.testing.io, work, &.{ "rev-parse", "--verify", "--quiet", "refs/heads/b1" });
    try std.testing.expect(gone.exit_code != 0);
    try std.testing.expectEqualStrings("main", try currentBranch(allocator, work));
}

test "sync: merged branch is skipped and child recovers onto trunk" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const old_main = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "b1", "b1.txt", "one\n");
    const b1_tip = try revParse(allocator, work, "b1");
    try createStackBranch(allocator, work, "b2", "b2.txt", "two\n");

    // Simulate b1's PR being squash-merged: remote main gains b1's content.
    const remote_tip = try advanceRemoteMain(allocator, ctx.root, repos.remote, "b1.txt", "one\n");
    try writeTestState(allocator, work, old_main, &.{
        .{ .branch = "b1", .base = old_main, .pullRequest = .{ .merged = true } },
        .{ .branch = "b2", .base = b1_tip },
    });

    try syncMode(allocator, std.testing.io, std.testing.environ, work, .no);

    // b1 untouched, b2 replayed past it directly onto the new trunk.
    try std.testing.expectEqualStrings(b1_tip, try revParse(allocator, work, "b1"));
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "main..b2"));
    try expectBlobExists(allocator, work, "b2:b1.txt");
    try expectBlobExists(allocator, work, "b2:b2.txt");

    const state = try readTestState(allocator, work);
    try std.testing.expectEqualStrings(old_main, state.stacks[0].branches[0].base);
    try std.testing.expectEqualStrings(remote_tip, state.stacks[0].branches[1].base);
}

test "sync: run from checked-out stack branch restores it" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const old_main = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "b1", "b1.txt", "one\n");

    const remote_tip = try advanceRemoteMain(allocator, ctx.root, repos.remote, "remote.txt", "remote\n");
    try writeTestState(allocator, work, old_main, &.{
        .{ .branch = "b1", .base = old_main },
    });

    try sync(allocator, std.testing.io, std.testing.environ, work);

    // b1 was moved by reset --keep, so the worktree must match the new tip.
    try std.testing.expectEqualStrings("b1", try currentBranch(allocator, work));
    try std.testing.expectEqualStrings(remote_tip, try revParse(allocator, work, "main"));
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "main..b1"));
    try expectBlobExists(allocator, work, "b1:remote.txt");
    const status = try gitOut(allocator, std.testing.io, work, &.{ "status", "--porcelain" });
    try std.testing.expectEqualStrings("", std.mem.trim(u8, status, " \t\r\n"));

    const state = try readTestState(allocator, work);
    try std.testing.expectEqualStrings(remote_tip, state.stacks[0].branches[0].base);
}

test "sync: pre-existing fresh lock errors before doing any work" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const old_main = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "b1", "b1.txt", "one\n");
    const b1_tip = try revParse(allocator, work, "b1");
    _ = try advanceRemoteMain(allocator, ctx.root, repos.remote, "remote.txt", "remote\n");
    try writeTestState(allocator, work, old_main, &.{
        .{ .branch = "b1", .base = old_main },
    });

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try lockPath(allocator, work), .data = "" });
    try std.testing.expectError(error.StateLocked, sync(allocator, std.testing.io, std.testing.environ, work));
    try std.testing.expectEqualStrings(old_main, try revParse(allocator, work, "main"));
    try std.testing.expectEqualStrings(b1_tip, try revParse(allocator, work, "b1"));

    try std.Io.Dir.cwd().deleteFile(std.testing.io, try lockPath(allocator, work));
    try sync(allocator, std.testing.io, std.testing.environ, work);
    try expectNoLock(allocator, work);
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "main..b1"));
}

test "sync: stale lock is taken over and does not block" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const old_main = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "b1", "b1.txt", "one\n");
    _ = try advanceRemoteMain(allocator, ctx.root, repos.remote, "remote.txt", "remote\n");
    try writeTestState(allocator, work, old_main, &.{
        .{ .branch = "b1", .base = old_main },
    });

    const lock_file = try std.Io.Dir.cwd().createFile(std.testing.io, try lockPath(allocator, work), .{});
    const past = std.Io.Clock.real.now(std.testing.io).subDuration(.fromSeconds(60));
    try lock_file.setTimestamps(std.testing.io, .{
        .access_timestamp = .{ .new = past },
        .modify_timestamp = .{ .new = past },
    });
    lock_file.close(std.testing.io);

    try sync(allocator, std.testing.io, std.testing.environ, work);

    try expectNoLock(allocator, work);
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "main..b1"));
    try expectBlobExists(allocator, work, "b1:remote.txt");
    try std.testing.expectEqualStrings("b1", try currentBranch(allocator, work));
}

test "sync: no origin remote restacks locally" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const work = try std.Io.Dir.path.join(allocator, &.{ ctx.root, "local" });
    _ = try gitChecked(allocator, std.testing.io, ctx.root, &.{ "init", "-b", "main", work });
    try configureIdentity(allocator, work);
    try writeFileIn(allocator, work, "file.txt", "line1\n");
    try commitAll(allocator, work, "initial");

    const old_main = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "b1", "b1.txt", "one\n");
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "switch", "main" });
    try writeFileIn(allocator, work, "main2.txt", "trunk moved\n");
    try commitAll(allocator, work, "trunk moved");
    const new_main = try revParse(allocator, work, "main");
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "switch", "b1" });

    try writeTestState(allocator, work, old_main, &.{
        .{ .branch = "b1", .base = old_main },
    });

    try sync(allocator, std.testing.io, std.testing.environ, work);

    try std.testing.expectEqualStrings(new_main, try revParse(allocator, work, "main"));
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "main..b1"));
    try expectBlobExists(allocator, work, "b1:main2.txt");
    try std.testing.expectEqualStrings("b1", try currentBranch(allocator, work));

    const state = try readTestState(allocator, work);
    try std.testing.expectEqualStrings(new_main, state.stacks[0].trunk.head);
    try std.testing.expectEqualStrings(new_main, state.stacks[0].branches[0].base);
}

test "sync: conflict below merged branch fails loud" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const old_main = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "b1", "file.txt", "conflict-local\nline2\n");
    const b1_tip = try revParse(allocator, work, "b1");
    try createStackBranch(allocator, work, "b2", "b2.txt", "two\n");
    const b2_tip = try revParse(allocator, work, "b2");

    const remote_tip = try advanceRemoteMain(allocator, ctx.root, repos.remote, "file.txt", "conflict-remote\nline2\n");
    try writeTestState(allocator, work, old_main, &.{
        .{ .branch = "b1", .base = old_main },
        .{ .branch = "b2", .base = b1_tip, .pullRequest = .{ .merged = true } },
    });

    try std.testing.expectError(
        error.ConflictBelowMerged,
        syncMode(allocator, std.testing.io, std.testing.environ, work, .no),
    );

    const git_dir = try gitDirOf(allocator, work);
    try std.testing.expect(!try rebaseInProgress(allocator, std.testing.io, git_dir));
    try std.testing.expect((try readJournal(allocator, std.testing.io, git_dir)) == null);
    const status = try gitOut(allocator, std.testing.io, work, &.{ "status", "--porcelain" });
    try std.testing.expectEqualStrings("", std.mem.trim(u8, status, " \t\r\n"));
    try std.testing.expectEqualStrings(b1_tip, try revParse(allocator, work, "b1"));
    try std.testing.expectEqualStrings(b2_tip, try revParse(allocator, work, "b2"));
    try std.testing.expectEqualStrings("b2", try currentBranch(allocator, work));

    const state = try readTestState(allocator, work);
    try std.testing.expectEqualStrings(remote_tip, state.stacks[0].trunk.head);
    try std.testing.expectEqualStrings(old_main, state.stacks[0].branches[0].base);
    try std.testing.expectEqualStrings(b1_tip, state.stacks[0].branches[1].base);
}

test "continue: rejects version 1 journal" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const git_dir = try gitDirOf(allocator, work);
    const v1_journal =
        \\{"version":1,"origBranch":"main","stackIndex":0,"currentBranch":"b1","newParentTip":"abc","remaining":[],"tracked":true}
    ;
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try journalPath(allocator, git_dir), .data = v1_journal });

    try std.testing.expectError(error.UnsupportedJournalVersion, continueSync(allocator, std.testing.io, work));
    try std.testing.expect(try journalExists(allocator, std.testing.io, git_dir));
    try std.testing.expectError(error.SyncInProgress, sync(allocator, std.testing.io, std.testing.environ, work));
}

fn countCheckoutReflogEntries(allocator: std.mem.Allocator, work: []const u8) !usize {
    const out = try gitOut(allocator, std.testing.io, work, &.{ "reflog", "--date=iso" });
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "checkout:") != null) count += 1;
    }
    return count;
}

test "sync: zero checkouts on clean restack" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const old_main = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "b1", "b1.txt", "one\n");
    const b1_tip = try revParse(allocator, work, "b1");
    try createStackBranch(allocator, work, "b2", "b2.txt", "two\n");

    const remote_tip = try advanceRemoteMain(allocator, ctx.root, repos.remote, "remote.txt", "remote\n");
    try writeTestState(allocator, work, old_main, &.{
        .{ .branch = "b1", .base = old_main },
        .{ .branch = "b2", .base = b1_tip },
    });

    const checkouts_before = try countCheckoutReflogEntries(allocator, work);
    try sync(allocator, std.testing.io, std.testing.environ, work);
    const checkouts_after = try countCheckoutReflogEntries(allocator, work);

    try std.testing.expectEqual(checkouts_before, checkouts_after);
    try std.testing.expectEqualStrings("b2", try currentBranch(allocator, work));
    try std.testing.expectEqualStrings(remote_tip, try revParse(allocator, work, "main"));
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "main..b1"));
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "b1..b2"));
}

// Characterizes replay's handling of a commit whose patch already landed on
// trunk (e.g. cherry-picked): replay drops it and points the branch at the
// new base, so the branch ends up empty on top of trunk with no conflict.
test "sync: partially cherry-picked branch is deduped by replay, not pruned" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const old_main = try revParse(allocator, work, "main");
    // Two commits; only the first one's patch lands on trunk. The branch is
    // NOT merged (second commit is unique), so merged-detection must not
    // fire and replay must dedupe just the first commit.
    try createStackBranch(allocator, work, "b1", "b1.txt", "one\n");
    try writeFileIn(allocator, work, "b1extra.txt", "extra\n");
    try commitAll(allocator, work, "b1 extra");
    const remote_tip = try advanceRemoteMain(allocator, ctx.root, repos.remote, "b1.txt", "one\n");
    try writeTestState(allocator, work, old_main, &.{
        .{ .branch = "b1", .base = old_main },
    });

    try syncMode(allocator, std.testing.io, std.testing.environ, work, .yes);

    const git_dir = try gitDirOf(allocator, work);
    try std.testing.expect(!try rebaseInProgress(allocator, std.testing.io, git_dir));
    try std.testing.expect((try readJournal(allocator, std.testing.io, git_dir)) == null);
    try std.testing.expectEqualStrings(remote_tip, try revParse(allocator, work, "main"));
    // b1 survives (not merged) with exactly its unique commit on the new trunk.
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "main..b1"));
    try expectBlobExists(allocator, work, "b1:b1extra.txt");
    try std.testing.expectEqualStrings("b1", try currentBranch(allocator, work));
    const status = try gitOut(allocator, std.testing.io, work, &.{ "status", "--porcelain" });
    try std.testing.expectEqualStrings("", std.mem.trim(u8, status, " \t\r\n"));

    const state = try readTestState(allocator, work);
    try std.testing.expectEqualStrings(remote_tip, state.stacks[0].branches[0].base);
}

test "sync: heals amended mid-stack branch via per-branch replay" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const old_main = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "b1", "b1.txt", "one\n");
    const b1_old_tip = try revParse(allocator, work, "b1");
    try createStackBranch(allocator, work, "b2", "b2.txt", "two\n");
    const b2_tip = try revParse(allocator, work, "b2");
    try createStackBranch(allocator, work, "b3", "b3.txt", "three\n");

    // Extra commit on b1 without restacking b2/b3: the stack is no longer
    // linear, but every recorded base is still an ancestor of its branch.
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "switch", "b1" });
    try writeFileIn(allocator, work, "b1b.txt", "more\n");
    try commitAll(allocator, work, "b1 follow-up");
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "switch", "b3" });

    const remote_tip = try advanceRemoteMain(allocator, ctx.root, repos.remote, "remote.txt", "remote\n");
    try writeTestState(allocator, work, old_main, &.{
        .{ .branch = "b1", .base = old_main },
        .{ .branch = "b2", .base = b1_old_tip },
        .{ .branch = "b3", .base = b2_tip },
    });

    const checkouts_before = try countCheckoutReflogEntries(allocator, work);
    try sync(allocator, std.testing.io, std.testing.environ, work);
    const checkouts_after = try countCheckoutReflogEntries(allocator, work);

    try std.testing.expectEqual(checkouts_before, checkouts_after);
    try std.testing.expectEqualStrings("b3", try currentBranch(allocator, work));
    try std.testing.expectEqualStrings(remote_tip, try revParse(allocator, work, "main"));
    try std.testing.expectEqualStrings("2", try countCommits(allocator, work, "main..b1"));
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "b1..b2"));
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "b2..b3"));
    try expectBlobExists(allocator, work, "b3:b1b.txt");
    try expectBlobExists(allocator, work, "b3:remote.txt");

    const state = try readTestState(allocator, work);
    try std.testing.expectEqualStrings(remote_tip, state.stacks[0].branches[0].base);
    try std.testing.expectEqualStrings(try revParse(allocator, work, "b1"), state.stacks[0].branches[1].base);
    try std.testing.expectEqualStrings(try revParse(allocator, work, "b2"), state.stacks[0].branches[2].base);
}

test "sync: conflict on non-linear stack rebases only the conflicting branch" {
    var ctx = try TestContext.init();
    defer ctx.deinit();
    const allocator = ctx.arena.allocator();
    const repos = try setupRemoteAndWork(allocator, ctx.root);
    const work = repos.work;

    const old_main = try revParse(allocator, work, "main");
    try createStackBranch(allocator, work, "b1", "b1.txt", "one\n");
    const b1_old_tip = try revParse(allocator, work, "b1");
    try createStackBranch(allocator, work, "b2", "b2.txt", "two\n");
    const b2_tip = try revParse(allocator, work, "b2");
    try createStackBranch(allocator, work, "b3", "b3.txt", "three\n");
    const b3_tip = try revParse(allocator, work, "b3");

    _ = try gitChecked(allocator, std.testing.io, work, &.{ "switch", "b1" });
    try writeFileIn(allocator, work, "file.txt", "conflict-local\nline2\n");
    try commitAll(allocator, work, "b1 conflict");
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "switch", "b3" });

    const remote_tip = try advanceRemoteMain(allocator, ctx.root, repos.remote, "file.txt", "conflict-remote\nline2\n");
    try writeTestState(allocator, work, old_main, &.{
        .{ .branch = "b1", .base = old_main },
        .{ .branch = "b2", .base = b1_old_tip },
        .{ .branch = "b3", .base = b2_tip },
    });

    try std.testing.expectError(error.RestackConflict, sync(allocator, std.testing.io, std.testing.environ, work));

    const git_dir = try gitDirOf(allocator, work);
    try std.testing.expect(try rebaseInProgress(allocator, std.testing.io, git_dir));
    const journal = (try readJournal(allocator, std.testing.io, git_dir)).?;
    try std.testing.expectEqualStrings("b1", journal.conflictBranch);
    try std.testing.expectEqualStrings("b1", journal.tailTop);
    try std.testing.expectEqualStrings(b2_tip, try revParse(allocator, work, "b2"));
    try std.testing.expectEqualStrings(b3_tip, try revParse(allocator, work, "b3"));

    try writeFileIn(allocator, work, "file.txt", "resolved\nline2\n");
    _ = try gitChecked(allocator, std.testing.io, work, &.{ "add", "file.txt" });
    try continueSync(allocator, std.testing.io, work);

    try std.testing.expect((try readJournal(allocator, std.testing.io, git_dir)) == null);
    try std.testing.expectEqualStrings("b3", try currentBranch(allocator, work));
    try std.testing.expectEqualStrings("2", try countCommits(allocator, work, "main..b1"));
    try std.testing.expectEqualStrings(b2_tip, try revParse(allocator, work, "b2"));
    try std.testing.expectEqualStrings(b3_tip, try revParse(allocator, work, "b3"));
    var status = try gitOut(allocator, std.testing.io, work, &.{ "status", "--porcelain" });
    try std.testing.expectEqualStrings("", std.mem.trim(u8, status, " \t\r\n"));

    // Only b1's base moved; b2/b3 keep their recorded bases for the next sync.
    var state = try readTestState(allocator, work);
    try std.testing.expectEqualStrings(remote_tip, state.stacks[0].trunk.head);
    try std.testing.expectEqualStrings(remote_tip, state.stacks[0].branches[0].base);
    try std.testing.expectEqualStrings(b1_old_tip, state.stacks[0].branches[1].base);
    try std.testing.expectEqualStrings(b2_tip, state.stacks[0].branches[2].base);

    try sync(allocator, std.testing.io, std.testing.environ, work);

    try std.testing.expectEqualStrings("2", try countCommits(allocator, work, "main..b1"));
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "b1..b2"));
    try std.testing.expectEqualStrings("1", try countCommits(allocator, work, "b2..b3"));
    try expectBlobExists(allocator, work, "b3:b1.txt");
    try expectBlobExists(allocator, work, "b3:b2.txt");
    try expectBlobExists(allocator, work, "b3:b3.txt");
    try std.testing.expectEqualStrings("b3", try currentBranch(allocator, work));
    try std.testing.expect((try readJournal(allocator, std.testing.io, git_dir)) == null);
    status = try gitOut(allocator, std.testing.io, work, &.{ "status", "--porcelain" });
    try std.testing.expectEqualStrings("", std.mem.trim(u8, status, " \t\r\n"));

    state = try readTestState(allocator, work);
    try std.testing.expectEqualStrings(remote_tip, state.stacks[0].branches[0].base);
    try std.testing.expectEqualStrings(try revParse(allocator, work, "b1"), state.stacks[0].branches[1].base);
    try std.testing.expectEqualStrings(try revParse(allocator, work, "b2"), state.stacks[0].branches[2].base);
}
