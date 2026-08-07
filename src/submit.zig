const std = @import("std");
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
pub fn submit(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, cwd: ?[]const u8) !void {
    const origin = try stack.runGit(allocator, io, cwd, &.{ "remote", "get-url", "origin" });
    if (origin.exit_code != 0) {
        std.debug.print("error: no origin remote\n", .{});
        return error.NoOriginRemote;
    }
    const origin_url = std.mem.trimEnd(u8, origin.stdout, "\n");

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);
    if (try sync.sshFetchConfig(allocator, io, environ, cwd, origin_url)) |ssh_config| {
        try args.appendSlice(allocator, &.{ "-c", ssh_config });
    }
    try args.appendSlice(allocator, &.{ "-c", "core.hooksPath=/dev/null", "push", "--force-with-lease", "origin", "HEAD" });

    const result = try stack.runGit(allocator, io, cwd, args.items);
    if (result.stdout.len != 0) try output.write(io, result.stdout);
    if (result.stderr.len != 0) std.debug.print("{s}", .{result.stderr});
    if (result.exit_code != 0) return error.GitCommandFailed;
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
    try std.testing.expectError(error.GitCommandFailed, submit(allocator, std.testing.io, std.testing.environ, repos.work));
    try std.testing.expectEqualStrings(unseen_tip, try revParse(allocator, repos.remote, "feature"));
}
