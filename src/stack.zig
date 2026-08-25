const std = @import("std");
const output = @import("output.zig");
const timing = @import("timing.zig");

// Allocation note: readState/create/writeState are designed for arena
// allocators (matching main.zig); intermediate allocations are not freed.

pub const GitResult = struct {
    stdout: []u8,
    stderr: []u8,
    exit_code: u8,
};

pub fn runGit(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8, args: []const []const u8) !GitResult {
    const argv = try allocator.alloc([]const u8, args.len + 1);
    defer allocator.free(argv);
    argv[0] = "git";
    @memcpy(argv[1..], args);

    const span = timing.start(io);
    const result = try std.process.run(allocator, io, .{
        .argv = argv,
        .cwd = if (cwd) |path| .{ .path = path } else .inherit,
        .stdout_limit = .limited(10 * 1024 * 1024),
        .stderr_limit = .limited(10 * 1024 * 1024),
    });
    span.endArgs(io, allocator, "git", args);
    const exit_code: u8 = switch (result.term) {
        .exited => |code| code,
        else => 255,
    };
    return .{ .stdout = result.stdout, .stderr = result.stderr, .exit_code = exit_code };
}

fn runGitChecked(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8, args: []const []const u8) !GitResult {
    const result = try runGit(allocator, io, cwd, args);
    if (result.exit_code != 0) {
        const cmd = std.mem.join(allocator, " ", args) catch args[0];
        std.debug.print("git {s} failed ({d}): {s}", .{ cmd, result.exit_code, result.stderr });
        return error.GitCommandFailed;
    }
    return result;
}

/// The repository's default branch, from origin/HEAD (set by clone or
/// `git remote set-head`). Returns null when it cannot be determined;
/// callers must not guess in that case.
pub fn defaultBranch(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8) !?[]const u8 {
    const head_ref = try runGit(allocator, io, cwd, &.{ "symbolic-ref", "refs/remotes/origin/HEAD" });
    if (head_ref.exit_code != 0) return null;
    const ref = std.mem.trimEnd(u8, head_ref.stdout, "\n");
    const idx = std.mem.lastIndexOfScalar(u8, ref, '/') orelse return null;
    return ref[idx + 1 ..];
}

pub const Trunk = struct {
    branch: []const u8,
    head: []const u8,
};

pub const PullRequest = struct {
    number: ?u64 = null,
    id: ?[]const u8 = null,
    url: ?[]const u8 = null,
    merged: ?bool = null,
};

pub const StackBranch = struct {
    branch: []const u8,
    base: []const u8,
    head: ?[]const u8 = null,
    pullRequest: ?PullRequest = null,
};

pub const Stack = struct {
    trunk: Trunk,
    branches: []StackBranch,
};

pub const State = struct {
    schemaVersion: u32,
    repository: []const u8,
    stacks: []Stack,
};

const state_file_name = "gh-stack";
const lock_file_name = "gh-stack.lock";
const max_state_bytes = 1024 * 1024;

pub fn parseState(allocator: std.mem.Allocator, bytes: []const u8) !State {
    // Real gh-stack files carry fields we don't model (pullRequest ids,
    // per-branch heads, ...). Ignore them here; writeState preserves them.
    const state = try std.json.parseFromSliceLeaky(State, allocator, bytes, .{ .ignore_unknown_fields = true });
    if (state.schemaVersion != 1) return error.UnsupportedSchemaVersion;
    return state;
}

pub fn readState(allocator: std.mem.Allocator, io: std.Io, git_dir: []const u8) !State {
    const path = try std.Io.Dir.path.join(allocator, &.{ git_dir, state_file_name });
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_state_bytes)) catch |err| switch (err) {
        error.FileNotFound => return .{
            .schemaVersion = 1,
            .repository = "",
            .stacks = try allocator.alloc(Stack, 0),
        },
        else => return err,
    };
    return parseState(allocator, bytes) catch |err| {
        std.debug.print("error: could not parse {s}: {s}\n", .{ path, @errorName(err) });
        return err;
    };
}

// gh-stack (v0.1.0) leaves its lock file behind even after read-only
// commands and documents that "the lock times out after 5 seconds", so
// peers must treat old locks as stale and take them over.
const lock_stale_after_ns = 5 * std.time.ns_per_s;

const LockStatus = enum { missing, fresh, stale };

fn lockStatus(io: std.Io, lock_path: []const u8) !LockStatus {
    const stat = std.Io.Dir.cwd().statFile(io, lock_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return err,
    };
    if (std.Io.Clock.real.now(io).nanoseconds - stat.mtime.nanoseconds > lock_stale_after_ns) return .stale;
    return .fresh;
}

fn failLocked(lock_path: []const u8) error{StateLocked} {
    std.debug.print("error: {s} exists; a gh-stack process may be running concurrently\n", .{lock_path});
    return error.StateLocked;
}

fn acquireLock(io: std.Io, lock_path: []const u8) !void {
    var took_over_stale = false;
    while (true) {
        const lock = std.Io.Dir.cwd().createFile(io, lock_path, .{ .exclusive = true }) catch |err| switch (err) {
            error.PathAlreadyExists => {
                if (!took_over_stale and try lockStatus(io, lock_path) == .stale) {
                    std.Io.Dir.cwd().deleteFile(io, lock_path) catch |del_err| switch (del_err) {
                        error.FileNotFound => {},
                        else => return del_err,
                    };
                    took_over_stale = true;
                    continue;
                }
                return failLocked(lock_path);
            },
            else => return err,
        };
        lock.close(io);
        return;
    }
}

fn releaseLock(io: std.Io, lock_path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(io, lock_path) catch |err| {
        std.debug.print("warning: failed to remove lock file {s}: {s}\n", .{ lock_path, @errorName(err) });
    };
}

/// Fail-fast pre-check of the gh-stack lock, without taking it.
/// Returns error.StateLocked only if a fresh (< 5 seconds old) lock
/// exists. A stale lock is deleted per the gh-stack timeout convention
/// and the check succeeds; a missing lock succeeds.
pub fn checkLock(allocator: std.mem.Allocator, io: std.Io, git_dir: []const u8) !void {
    const lock_path = try std.Io.Dir.path.join(allocator, &.{ git_dir, lock_file_name });
    switch (try lockStatus(io, lock_path)) {
        .missing => {},
        .fresh => return failLocked(lock_path),
        .stale => std.Io.Dir.cwd().deleteFile(io, lock_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        },
    }
}

// The state file is shared with native gh-stack, whose schema is richer
// than our State structs (pullRequest objects, per-branch heads, unknown
// future fields). To avoid destroying those, writeState re-reads the file
// as a dynamic JSON value, applies only the changes we own (trunk heads,
// branch bases, appended branches/stacks), and writes that back.
pub fn writeState(allocator: std.mem.Allocator, io: std.Io, git_dir: []const u8, state: State) !void {
    const lock_path = try std.Io.Dir.path.join(allocator, &.{ git_dir, lock_file_name });
    try acquireLock(io, lock_path);
    defer releaseLock(io, lock_path);

    const path = try std.Io.Dir.path.join(allocator, &.{ git_dir, state_file_name });
    const existing: ?[]const u8 = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_state_bytes)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };

    var buffer: std.Io.Writer.Allocating = .init(allocator);
    defer buffer.deinit();
    var merged = false;
    if (existing) |bytes| {
        if (mergeStateIntoJson(allocator, bytes, state)) |root| {
            try std.json.Stringify.value(root, .{ .whitespace = .indent_2 }, &buffer.writer);
            merged = true;
        } else |merge_err| {
            std.debug.print("warning: rewriting {s} from scratch ({s})\n", .{ path, @errorName(merge_err) });
        }
    }
    if (!merged) {
        try std.json.Stringify.value(state, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }, &buffer.writer);
    }
    try buffer.writer.writeByte('\n');
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = buffer.written() });
}

fn mergeStateIntoJson(allocator: std.mem.Allocator, bytes: []const u8, state: State) !std.json.Value {
    var root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{});
    if (root != .object) return error.InvalidStateFile;
    const stacks_val = root.object.getPtr("stacks") orelse return error.InvalidStateFile;
    if (stacks_val.* != .array) return error.InvalidStateFile;
    for (state.stacks, 0..) |st, i| {
        if (i < stacks_val.array.items.len) {
            try applyStackToJson(allocator, &stacks_val.array.items[i], st);
        } else {
            try stacks_val.array.append(try buildStackJson(allocator, st));
        }
    }
    return root;
}

fn applyStackToJson(allocator: std.mem.Allocator, val: *std.json.Value, st: Stack) !void {
    if (val.* != .object) return error.InvalidStateFile;
    if (val.object.getPtr("trunk")) |trunk_val| {
        if (trunk_val.* != .object) return error.InvalidStateFile;
        try trunk_val.object.put(allocator, "branch", .{ .string = st.trunk.branch });
        try trunk_val.object.put(allocator, "head", .{ .string = st.trunk.head });
    }
    const branches_val = val.object.getPtr("branches") orelse return error.InvalidStateFile;
    if (branches_val.* != .array) return error.InvalidStateFile;

    // Rebuild the array in typed-state order, reusing the existing JSON
    // object for each surviving branch (preserving its unknown fields).
    // Branches absent from the typed state (pruned) are dropped; new ones
    // (created/adopted) get fresh objects at their position.
    var rebuilt = std.json.Array.init(allocator);
    for (st.branches) |b| {
        var reused = false;
        for (branches_val.array.items) |*bv| {
            if (bv.* != .object) continue;
            const name = bv.object.get("branch") orelse continue;
            if (name != .string or !std.mem.eql(u8, name.string, b.branch)) continue;
            try bv.object.put(allocator, "base", .{ .string = b.base });
            if (b.pullRequest) |pr| try applyPullRequestToJson(allocator, &bv.object, pr);
            try rebuilt.append(bv.*);
            reused = true;
            break;
        }
        if (!reused) try rebuilt.append(try buildBranchJson(allocator, b));
    }
    branches_val.* = .{ .array = rebuilt };
}

/// Merges only the pull request fields we actually know into whatever is
/// already on disk, so gh-stack's `id`, `merged` and any future fields
/// survive a write by d.
fn applyPullRequestToJson(
    allocator: std.mem.Allocator,
    branch_obj: *std.json.ObjectMap,
    pr: PullRequest,
) !void {
    var obj: std.json.ObjectMap = switch (branch_obj.get("pullRequest") orelse std.json.Value{ .null = {} }) {
        .object => |existing| existing,
        else => .empty,
    };
    if (pr.number) |number| try obj.put(allocator, "number", .{ .integer = @intCast(number) });
    if (pr.id) |id| try obj.put(allocator, "id", .{ .string = id });
    if (pr.url) |url| try obj.put(allocator, "url", .{ .string = url });
    if (pr.merged) |merged| try obj.put(allocator, "merged", .{ .bool = merged });
    try branch_obj.put(allocator, "pullRequest", .{ .object = obj });
}

fn buildBranchJson(allocator: std.mem.Allocator, b: StackBranch) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(allocator, "branch", .{ .string = b.branch });
    try obj.put(allocator, "base", .{ .string = b.base });
    if (b.pullRequest) |pr| try applyPullRequestToJson(allocator, &obj, pr);
    return .{ .object = obj };
}

fn buildStackJson(allocator: std.mem.Allocator, st: Stack) !std.json.Value {
    var trunk: std.json.ObjectMap = .empty;
    try trunk.put(allocator, "branch", .{ .string = st.trunk.branch });
    try trunk.put(allocator, "head", .{ .string = st.trunk.head });
    var branches = std.json.Array.init(allocator);
    for (st.branches) |b| try branches.append(try buildBranchJson(allocator, b));
    var obj: std.json.ObjectMap = .empty;
    try obj.put(allocator, "trunk", .{ .object = trunk });
    try obj.put(allocator, "branches", .{ .array = branches });
    return .{ .object = obj };
}

pub fn slugify(allocator: std.mem.Allocator, message: []const u8) ![]u8 {
    const buffer = try allocator.alloc(u8, message.len);
    defer allocator.free(buffer);
    var len: usize = 0;
    for (message) |byte| {
        const lower = std.ascii.toLower(byte);
        if ((lower >= 'a' and lower <= 'z') or (lower >= '0' and lower <= '9')) {
            buffer[len] = lower;
            len += 1;
        } else if (len > 0 and buffer[len - 1] != '-') {
            buffer[len] = '-';
            len += 1;
        }
    }
    var slug = std.mem.trim(u8, buffer[0..len], "-");
    if (slug.len > 60) slug = slug[0..60];
    slug = std.mem.trimEnd(u8, slug, "-");
    if (slug.len == 0) return error.EmptySlug;
    return allocator.dupe(u8, slug);
}

pub fn create(allocator: std.mem.Allocator, io: std.Io, cwd: ?[]const u8, message: []const u8) ![]u8 {
    const git_dir_result = try runGit(allocator, io, cwd, &.{ "rev-parse", "--absolute-git-dir" });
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

    var state = try readState(allocator, io, git_dir);

    var target_stack: ?*Stack = null;
    for (state.stacks) |*existing| {
        for (existing.branches, 0..) |member, i| {
            if (std.mem.eql(u8, member.branch, current_branch)) {
                if (i != existing.branches.len - 1) {
                    std.debug.print("error: can only create on top of the stack\n", .{});
                    return error.NotTopOfStack;
                }
                target_stack = existing;
            }
        }
    }

    _ = try runGitChecked(allocator, io, cwd, &.{ "add", "--all" });
    // Everything is staged now, so index-vs-HEAD answers "anything to
    // commit?" without a second full worktree scan (a `status` here costs
    // ~100ms+ on large repos; this is index-only).
    const staged_result = try runGit(allocator, io, cwd, &.{ "diff", "--cached", "--quiet" });
    if (staged_result.exit_code == 0) {
        std.debug.print("error: nothing to commit\n", .{});
        return error.NothingToCommit;
    }
    if (staged_result.exit_code != 1) {
        std.debug.print("git diff --cached failed ({d}): {s}", .{ staged_result.exit_code, staged_result.stderr });
        return error.GitCommandFailed;
    }

    const branch_name = slugify(allocator, message) catch |err| {
        if (err == error.EmptySlug) {
            std.debug.print("error: message produces an empty branch name\n", .{});
        }
        return err;
    };

    const ref = try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{branch_name});
    const verify_result = try runGit(allocator, io, cwd, &.{ "rev-parse", "--verify", "--quiet", ref });
    if (verify_result.exit_code == 0) {
        std.debug.print("error: branch '{s}' already exists\n", .{branch_name});
        return error.BranchExists;
    }

    const head_result = try runGitChecked(allocator, io, cwd, &.{ "rev-parse", "HEAD" });
    const parent_sha = std.mem.trimEnd(u8, head_result.stdout, "\n");

    // core.hooksPath=/dev/null disables all hooks, not just the ones
    // --no-verify covers: hook managers like husky install shims for
    // post-checkout/prepare-commit-msg/post-commit that cost ~200ms each
    // even when they do nothing.
    _ = try runGitChecked(allocator, io, cwd, &.{ "-c", "core.hooksPath=/dev/null", "switch", "-c", branch_name });
    _ = try runGitChecked(allocator, io, cwd, &.{ "-c", "core.hooksPath=/dev/null", "commit", "-m", message });

    const new_branch = StackBranch{ .branch = branch_name, .base = parent_sha };
    if (target_stack) |existing| {
        const branches = try allocator.alloc(StackBranch, existing.branches.len + 1);
        @memcpy(branches[0..existing.branches.len], existing.branches);
        branches[existing.branches.len] = new_branch;
        existing.branches = branches;
    } else {
        // Starting a new stack. If the current branch is itself a feature
        // branch (not the repo's default branch), adopt it as the bottom of
        // the stack rather than recording it as a trunk: feature branches
        // merge and disappear from the remote, and sync must never treat
        // one as the branch to fetch and fast-forward.
        var trunk_branch = current_branch;
        var trunk_head = parent_sha;
        var adopted: ?StackBranch = null;
        if (try defaultBranch(allocator, io, cwd)) |default| {
            if (!std.mem.eql(u8, default, current_branch)) {
                const default_tip = try runGit(allocator, io, cwd, &.{ "rev-parse", "--verify", "--quiet", default });
                if (default_tip.exit_code == 0) {
                    const cut_result = try runGit(allocator, io, cwd, &.{ "merge-base", current_branch, default });
                    if (cut_result.exit_code == 0) {
                        trunk_branch = default;
                        trunk_head = std.mem.trimEnd(u8, default_tip.stdout, "\n");
                        adopted = .{
                            .branch = current_branch,
                            .base = std.mem.trimEnd(u8, cut_result.stdout, "\n"),
                        };
                    }
                }
            }
        }
        const stacks = try allocator.alloc(Stack, state.stacks.len + 1);
        @memcpy(stacks[0..state.stacks.len], state.stacks);
        const branch_count: usize = if (adopted != null) 2 else 1;
        const branches = try allocator.alloc(StackBranch, branch_count);
        if (adopted) |bottom| {
            branches[0] = bottom;
            branches[1] = new_branch;
        } else {
            branches[0] = new_branch;
        }
        stacks[state.stacks.len] = .{
            .trunk = .{ .branch = trunk_branch, .head = trunk_head },
            .branches = branches,
        };
        state.stacks = stacks;
    }
    try writeState(allocator, io, git_dir, state);
    return branch_name;
}

/// The message from git-commit style flags: -m, -am, -m<message>,
/// --message <message> and --message=<message> all work. -a is accepted and
/// ignored because create always stages the whole worktree.
pub fn parseCreateMessage(args: []const [:0]const u8) error{InvalidArgs}![]const u8 {
    var message: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.startsWith(u8, arg, "--message=")) {
            message = arg["--message=".len..];
            continue;
        }
        if (std.mem.eql(u8, arg, "--message")) {
            i += 1;
            if (i == args.len) return error.InvalidArgs;
            message = args[i];
            continue;
        }
        if (arg.len < 2 or arg[0] != '-' or arg[1] == '-') return error.InvalidArgs;
        var j: usize = 1;
        while (j < arg.len) : (j += 1) {
            switch (arg[j]) {
                'a' => {},
                'm' => {
                    if (j + 1 < arg.len) {
                        message = arg[j + 1 ..];
                        break;
                    }
                    i += 1;
                    if (i == args.len) return error.InvalidArgs;
                    message = args[i];
                },
                else => return error.InvalidArgs,
            }
        }
    }
    return message orelse error.InvalidArgs;
}

pub fn runCreate(allocator: std.mem.Allocator, io: std.Io, args: []const [:0]const u8) !void {
    const message = parseCreateMessage(args) catch {
        std.debug.print("usage: d create [-a] -m <message>\n", .{});
        return error.InvalidArgs;
    };
    const branch_name = try create(allocator, io, null, message);
    try output.print(io, "{s}\n", .{branch_name});
}

test "parseCreateMessage accepts git commit message flag forms" {
    const cases = [_][]const [:0]const u8{
        &.{ "-m", "hello world" },
        &.{ "-am", "hello world" },
        &.{ "-a", "-m", "hello world" },
        &.{"-mhello world"},
        &.{"-amhello world"},
        &.{ "--message", "hello world" },
        &.{"--message=hello world"},
    };
    for (cases) |args| {
        try std.testing.expectEqualStrings("hello world", try parseCreateMessage(args));
    }
}

test "parseCreateMessage rejects missing or unknown flags" {
    const cases = [_][]const [:0]const u8{
        &.{},
        &.{"hello world"},
        &.{"-a"},
        &.{"-m"},
        &.{ "-am", "hello", "world" },
        &.{"--message"},
        &.{ "-m", "hello", "-x" },
        &.{ "--amend", "-m", "hello" },
    };
    for (cases) |args| {
        try std.testing.expectError(error.InvalidArgs, parseCreateMessage(args));
    }
}

test "slugify basic" {
    const slug = try slugify(std.testing.allocator, "Add user AUTH!!");
    defer std.testing.allocator.free(slug);
    try std.testing.expectEqualStrings("add-user-auth", slug);
}

test "slugify empty result errors" {
    try std.testing.expectError(error.EmptySlug, slugify(std.testing.allocator, "  ///  "));
}

test "slugify truncates to 60 without trailing dash" {
    const a: [59]u8 = @splat('a');
    const b: [20]u8 = @splat('b');
    const message = a ++ " " ++ b;
    try std.testing.expectEqual(@as(usize, 80), message.len);
    const slug = try slugify(std.testing.allocator, message);
    defer std.testing.allocator.free(slug);
    try std.testing.expect(slug.len <= 60);
    try std.testing.expect(slug[slug.len - 1] != '-');
    try std.testing.expectEqualStrings(&a, slug);
}

test "slugify strips unicode and keeps digits" {
    const slug = try slugify(std.testing.allocator, "héllo 🚀 wörld v2");
    defer std.testing.allocator.free(slug);
    try std.testing.expectEqualStrings("h-llo-w-rld-v2", slug);
}

const example_state_json =
    \\{
    \\  "schemaVersion": 1,
    \\  "repository": "",
    \\  "stacks": [
    \\    {
    \\      "trunk": { "branch": "main", "head": "bd75f8da2b530246870dfcf4fabf6e0bdb545c5b" },
    \\      "branches": [
    \\        { "branch": "s1", "base": "bd75f8da2b530246870dfcf4fabf6e0bdb545c5b" },
    \\        { "branch": "s2", "base": "0123456789abcdef0123456789abcdef01234567" }
    \\      ]
    \\    }
    \\  ]
    \\}
;

fn expectStateEqual(expected: State, actual: State) !void {
    try std.testing.expectEqual(expected.schemaVersion, actual.schemaVersion);
    try std.testing.expectEqualStrings(expected.repository, actual.repository);
    try std.testing.expectEqual(expected.stacks.len, actual.stacks.len);
    for (expected.stacks, actual.stacks) |e, a| {
        try std.testing.expectEqualStrings(e.trunk.branch, a.trunk.branch);
        try std.testing.expectEqualStrings(e.trunk.head, a.trunk.head);
        try std.testing.expectEqual(e.branches.len, a.branches.len);
        for (e.branches, a.branches) |eb, ab| {
            try std.testing.expectEqualStrings(eb.branch, ab.branch);
            try std.testing.expectEqualStrings(eb.base, ab.base);
        }
    }
}

test "gh-stack state json round trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const state = try parseState(allocator, example_state_json);
    try std.testing.expectEqual(@as(usize, 1), state.stacks.len);
    try std.testing.expectEqualStrings("main", state.stacks[0].trunk.branch);
    try std.testing.expectEqualStrings("s2", state.stacks[0].branches[1].branch);

    var buffer: std.Io.Writer.Allocating = .init(allocator);
    defer buffer.deinit();
    try std.json.Stringify.value(state, .{ .whitespace = .indent_2 }, &buffer.writer);
    const reparsed = try parseState(allocator, buffer.written());
    try expectStateEqual(state, reparsed);
}

test "unsupported schema version errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const json = "{\"schemaVersion\":2,\"repository\":\"\",\"stacks\":[]}";
    try std.testing.expectError(error.UnsupportedSchemaVersion, parseState(arena.allocator(), json));
}

test "readState missing file yields no stacks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena.allocator());
    const state = try readState(arena.allocator(), std.testing.io, dir_path);
    try std.testing.expectEqual(@as(usize, 0), state.stacks.len);
}

fn createBackdatedLock(dir: std.Io.Dir) !void {
    const io = std.testing.io;
    const file = try dir.createFile(io, lock_file_name, .{});
    defer file.close(io);
    const past = std.Io.Clock.real.now(io).subDuration(.fromSeconds(10));
    try file.setTimestamps(io, .{
        .access_timestamp = .{ .new = past },
        .modify_timestamp = .{ .new = past },
    });
}

fn emptyState(allocator: std.mem.Allocator) !State {
    return .{ .schemaVersion = 1, .repository = "", .stacks = try allocator.alloc(Stack, 0) };
}

test "writeState fails when fresh lock file exists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = lock_file_name, .data = "" });
    try std.testing.expectError(error.StateLocked, writeState(allocator, std.testing.io, dir_path, try emptyState(allocator)));
    try tmp.dir.access(std.testing.io, lock_file_name, .{});
}

test "writeState takes over a stale lock and cleans up" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    try createBackdatedLock(tmp.dir);

    try writeState(allocator, std.testing.io, dir_path, try emptyState(allocator));

    try tmp.dir.access(std.testing.io, state_file_name, .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, lock_file_name, .{}));
    const state = try readState(allocator, std.testing.io, dir_path);
    try std.testing.expectEqual(@as(usize, 0), state.stacks.len);
}

test "checkLock fails on fresh lock and keeps it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = lock_file_name, .data = "" });
    try std.testing.expectError(error.StateLocked, checkLock(allocator, std.testing.io, dir_path));
    try tmp.dir.access(std.testing.io, lock_file_name, .{});
}

test "checkLock deletes a stale lock and succeeds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);

    try checkLock(allocator, std.testing.io, dir_path);

    try createBackdatedLock(tmp.dir);
    try checkLock(allocator, std.testing.io, dir_path);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, lock_file_name, .{}));
}

fn setupRepo(allocator: std.mem.Allocator, repo: []const u8) !void {
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "init", "-b", "main" });
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "config", "user.email", "test@example.com" });
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "config", "user.name", "Test" });
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "config", "commit.gpgsign", "false" });
    try addFile(allocator, repo, "README.md", "init\n");
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "add", "--all" });
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "commit", "-m", "initial" });
}

fn addFile(allocator: std.mem.Allocator, repo: []const u8, name: []const u8, data: []const u8) !void {
    const path = try std.Io.Dir.path.join(allocator, &.{ repo, name });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

fn revParse(allocator: std.mem.Allocator, repo: []const u8, ref: []const u8) ![]const u8 {
    const result = try runGitChecked(allocator, std.testing.io, repo, &.{ "rev-parse", ref });
    return std.mem.trimEnd(u8, result.stdout, "\n");
}

fn currentBranch(allocator: std.mem.Allocator, repo: []const u8) ![]const u8 {
    const result = try runGitChecked(allocator, std.testing.io, repo, &.{ "branch", "--show-current" });
    return std.mem.trimEnd(u8, result.stdout, "\n");
}

fn repoState(allocator: std.mem.Allocator, repo: []const u8) !State {
    const git_dir = try std.Io.Dir.path.join(allocator, &.{ repo, ".git" });
    return readState(allocator, std.testing.io, git_dir);
}

test "create starts a new stack from trunk" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    try setupRepo(allocator, repo);
    const trunk_sha = try revParse(allocator, repo, "HEAD");

    try addFile(allocator, repo, "feature.txt", "one\n");
    const name = try create(allocator, std.testing.io, repo, "hello world");
    try std.testing.expectEqualStrings("hello-world", name);
    try std.testing.expectEqualStrings("hello-world", try currentBranch(allocator, repo));

    const subject = try runGitChecked(allocator, std.testing.io, repo, &.{ "log", "-1", "--format=%s" });
    try std.testing.expectEqualStrings("hello world", std.mem.trimEnd(u8, subject.stdout, "\n"));

    const state = try repoState(allocator, repo);
    try std.testing.expectEqual(@as(u32, 1), state.schemaVersion);
    try std.testing.expectEqual(@as(usize, 1), state.stacks.len);
    try std.testing.expectEqualStrings("main", state.stacks[0].trunk.branch);
    try std.testing.expectEqualStrings(trunk_sha, state.stacks[0].trunk.head);
    try std.testing.expectEqual(@as(usize, 1), state.stacks[0].branches.len);
    try std.testing.expectEqualStrings("hello-world", state.stacks[0].branches[0].branch);
    try std.testing.expectEqualStrings(trunk_sha, state.stacks[0].branches[0].base);
}

test "create skips all git hooks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    try setupRepo(allocator, repo);

    for ([_][]const u8{ "pre-commit", "post-checkout", "prepare-commit-msg", "commit-msg", "post-commit" }) |hook| {
        const path = try std.Io.Dir.path.join(allocator, &.{ repo, ".git", "hooks", hook });
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = "#!/bin/sh\nexit 1\n" });
        const chmod = try std.process.run(allocator, std.testing.io, .{
            .argv = &.{ "chmod", "+x", path },
        });
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, chmod.term);
    }

    try addFile(allocator, repo, "feature.txt", "one\n");
    const name = try create(allocator, std.testing.io, repo, "hooks skipped");
    try std.testing.expectEqualStrings("hooks-skipped", name);
    try std.testing.expectEqualStrings("hooks-skipped", try currentBranch(allocator, repo));
}

test "create appends to top of stack" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    try setupRepo(allocator, repo);
    const trunk_sha = try revParse(allocator, repo, "HEAD");

    try addFile(allocator, repo, "one.txt", "one\n");
    _ = try create(allocator, std.testing.io, repo, "first change");
    const first_tip = try revParse(allocator, repo, "first-change");

    try addFile(allocator, repo, "two.txt", "two\n");
    const name = try create(allocator, std.testing.io, repo, "second change");
    try std.testing.expectEqualStrings("second-change", name);

    const state = try repoState(allocator, repo);
    try std.testing.expectEqual(@as(usize, 1), state.stacks.len);
    try std.testing.expectEqualStrings("main", state.stacks[0].trunk.branch);
    try std.testing.expectEqualStrings(trunk_sha, state.stacks[0].trunk.head);
    try std.testing.expectEqual(@as(usize, 2), state.stacks[0].branches.len);
    try std.testing.expectEqualStrings("first-change", state.stacks[0].branches[0].branch);
    try std.testing.expectEqualStrings(trunk_sha, state.stacks[0].branches[0].base);
    try std.testing.expectEqualStrings("second-change", state.stacks[0].branches[1].branch);
    try std.testing.expectEqualStrings(first_tip, state.stacks[0].branches[1].base);
}

test "create from mid-stack fails and changes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    try setupRepo(allocator, repo);

    try addFile(allocator, repo, "one.txt", "one\n");
    _ = try create(allocator, std.testing.io, repo, "first change");
    try addFile(allocator, repo, "two.txt", "two\n");
    _ = try create(allocator, std.testing.io, repo, "second change");

    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "switch", "first-change" });
    try addFile(allocator, repo, "three.txt", "three\n");
    try std.testing.expectError(error.NotTopOfStack, create(allocator, std.testing.io, repo, "third change"));

    const state = try repoState(allocator, repo);
    try std.testing.expectEqual(@as(usize, 1), state.stacks.len);
    try std.testing.expectEqual(@as(usize, 2), state.stacks[0].branches.len);
    const verify = try runGit(allocator, std.testing.io, repo, &.{ "rev-parse", "--verify", "--quiet", "refs/heads/third-change" });
    try std.testing.expect(verify.exit_code != 0);
    try std.testing.expectEqualStrings("first-change", try currentBranch(allocator, repo));
}

test "create with nothing to commit fails and changes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    try setupRepo(allocator, repo);

    try std.testing.expectError(error.NothingToCommit, create(allocator, std.testing.io, repo, "no changes"));

    const state = try repoState(allocator, repo);
    try std.testing.expectEqual(@as(usize, 0), state.stacks.len);
    const verify = try runGit(allocator, std.testing.io, repo, &.{ "rev-parse", "--verify", "--quiet", "refs/heads/no-changes" });
    try std.testing.expect(verify.exit_code != 0);
    try std.testing.expectEqualStrings("main", try currentBranch(allocator, repo));
}

test "create fails on branch name collision" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    try setupRepo(allocator, repo);

    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "branch", "hello-world" });
    try addFile(allocator, repo, "one.txt", "one\n");
    try std.testing.expectError(error.BranchExists, create(allocator, std.testing.io, repo, "Hello World!"));

    const state = try repoState(allocator, repo);
    try std.testing.expectEqual(@as(usize, 0), state.stacks.len);
    try std.testing.expectEqualStrings("main", try currentBranch(allocator, repo));
}

// Shaped like a real gh-stack file: pullRequest objects, per-branch heads,
// and fields no version of this tool knows about.
const rich_state_fixture =
    \\{
    \\  "schemaVersion": 1,
    \\  "repository": "github.com:acme/web",
    \\  "futureTopLevel": { "keep": true },
    \\  "stacks": [
    \\    {
    \\      "trunk": { "branch": "main", "head": "aaaa000" },
    \\      "customStackField": 7,
    \\      "branches": [
    \\        {
    \\          "branch": "b1",
    \\          "base": "aaaa000",
    \\          "head": "bbbb111",
    \\          "pullRequest": {
    \\            "number": 9671,
    \\            "id": "PR_kwDOOOAQ",
    \\            "url": "https://github.com/acme/web/pull/9671",
    \\            "merged": true,
    \\            "futurePrField": "keep"
    \\          }
    \\        }
    \\      ]
    \\    }
    \\  ]
    \\}
;

test "readState tolerates and writeState preserves unknown gh-stack fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);

    const state_path = try std.Io.Dir.path.join(allocator, &.{ dir, state_file_name });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = state_path, .data = rich_state_fixture });

    const state = try readState(allocator, std.testing.io, dir);
    try std.testing.expectEqualStrings("aaaa000", state.stacks[0].branches[0].base);
    try std.testing.expect(state.stacks[0].branches[0].pullRequest.?.merged.?);

    // Mutate what we own and write back.
    state.stacks[0].trunk.head = "cccc222";
    state.stacks[0].branches[0].base = "cccc222";
    try writeState(allocator, std.testing.io, dir, state);

    const raw = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, state_path, allocator, .limited(max_state_bytes));
    for ([_][]const u8{
        "futureTopLevel",      "customStackField", "futurePrField",
        "PR_kwDOOOAQ",         "bbbb111",          "cccc222",
        "github.com:acme/web",
    }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, raw, needle) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"base\": \"aaaa000\"") == null);

    const reread = try readState(allocator, std.testing.io, dir);
    try std.testing.expectEqualStrings("cccc222", reread.stacks[0].branches[0].base);
    try std.testing.expectEqualStrings("cccc222", reread.stacks[0].trunk.head);
}

test "writeState records a pull request without losing gh-stack fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);

    const state_path = try std.Io.Dir.path.join(allocator, &.{ dir, state_file_name });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = state_path, .data = rich_state_fixture });

    const state = try readState(allocator, std.testing.io, dir);
    state.stacks[0].branches[0].pullRequest = .{
        .number = 12,
        .url = "https://github.com/acme/web/pull/12",
    };
    try writeState(allocator, std.testing.io, dir, state);

    const reread = try readState(allocator, std.testing.io, dir);
    const pr = reread.stacks[0].branches[0].pullRequest.?;
    try std.testing.expectEqual(@as(?u64, 12), pr.number);
    try std.testing.expectEqualStrings("https://github.com/acme/web/pull/12", pr.url.?);
    // Fields d never sets must survive the merge.
    try std.testing.expectEqualStrings("PR_kwDOOOAQ", pr.id.?);
    try std.testing.expect(pr.merged.?);

    const raw = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, state_path, allocator, .limited(max_state_bytes));
    try std.testing.expect(std.mem.indexOf(u8, raw, "futurePrField") != null);
}

test "writeState records a pull request on a branch that had none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);

    const state_path = try std.Io.Dir.path.join(allocator, &.{ dir, state_file_name });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = state_path, .data = example_state_json });

    const state = try readState(allocator, std.testing.io, dir);
    try std.testing.expectEqual(@as(?PullRequest, null), state.stacks[0].branches[1].pullRequest);
    state.stacks[0].branches[1].pullRequest = .{ .number = 77 };
    try writeState(allocator, std.testing.io, dir, state);

    const reread = try readState(allocator, std.testing.io, dir);
    try std.testing.expectEqual(@as(?u64, 77), reread.stacks[0].branches[1].pullRequest.?.number);
    try std.testing.expectEqual(@as(?PullRequest, null), reread.stacks[0].branches[0].pullRequest);
}

test "writeState prunes, reorders, and renames trunk preserving fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);

    const state_path = try std.Io.Dir.path.join(allocator, &.{ dir, state_file_name });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = state_path, .data = rich_state_fixture });

    // Adopt "adopted0" at the bottom, drop merged "b1", rename the trunk.
    const branches = try allocator.alloc(StackBranch, 1);
    branches[0] = .{ .branch = "adopted0", .base = "dddd333" };
    const stacks = try allocator.alloc(Stack, 1);
    stacks[0] = .{ .trunk = .{ .branch = "main", .head = "eeee444" }, .branches = branches };
    try writeState(allocator, std.testing.io, dir, .{ .schemaVersion = 1, .repository = "", .stacks = stacks });

    const raw = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, state_path, allocator, .limited(max_state_bytes));
    try std.testing.expect(std.mem.indexOf(u8, raw, "adopted0") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"b1\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "PR_kwDOOOAQ") == null); // b1's PR went with it
    try std.testing.expect(std.mem.indexOf(u8, raw, "futureTopLevel") != null); // top-level unknowns survive
    const reread = try readState(allocator, std.testing.io, dir);
    try std.testing.expectEqualStrings("main", reread.stacks[0].trunk.branch);
    try std.testing.expectEqualStrings("eeee444", reread.stacks[0].trunk.head);
    try std.testing.expectEqual(@as(usize, 1), reread.stacks[0].branches.len);
}

test "create adopts an untracked feature branch onto the default branch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);

    const remote = try std.Io.Dir.path.join(allocator, &.{ root, "remote.git" });
    const repo = try std.Io.Dir.path.join(allocator, &.{ root, "work" });
    _ = try runGitChecked(allocator, std.testing.io, root, &.{ "init", "--bare", "-b", "main", remote });
    _ = try runGitChecked(allocator, std.testing.io, root, &.{ "clone", remote, repo });
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "config", "user.email", "t@e.com" });
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "config", "user.name", "T" });
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "config", "commit.gpgsign", "false" });
    const f = try std.Io.Dir.path.join(allocator, &.{ repo, "f.txt" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = f, .data = "base\n" });
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "add", "--all" });
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "commit", "-m", "base" });
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "branch", "-M", "main" });
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "push", "-u", "origin", "main" });
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "remote", "set-head", "origin", "main" });
    const main_tip_result = try runGitChecked(allocator, std.testing.io, repo, &.{ "rev-parse", "main" });
    const main_tip = std.mem.trimEnd(u8, main_tip_result.stdout, "\n");

    // Untracked feature branch with one commit, then create on top of it.
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "switch", "-c", "feat1" });
    const g = try std.Io.Dir.path.join(allocator, &.{ repo, "g.txt" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = g, .data = "one\n" });
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "add", "--all" });
    _ = try runGitChecked(allocator, std.testing.io, repo, &.{ "commit", "-m", "feat one" });
    const feat1_tip_result = try runGitChecked(allocator, std.testing.io, repo, &.{ "rev-parse", "feat1" });
    const feat1_tip = std.mem.trimEnd(u8, feat1_tip_result.stdout, "\n");

    const h = try std.Io.Dir.path.join(allocator, &.{ repo, "h.txt" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = h, .data = "two\n" });
    const name = try create(allocator, std.testing.io, repo, "layer two");
    try std.testing.expectEqualStrings("layer-two", name);

    const git_dir = try std.Io.Dir.path.join(allocator, &.{ repo, ".git" });
    const state = try readState(allocator, std.testing.io, git_dir);
    try std.testing.expectEqualStrings("main", state.stacks[0].trunk.branch);
    try std.testing.expectEqual(@as(usize, 2), state.stacks[0].branches.len);
    try std.testing.expectEqualStrings("feat1", state.stacks[0].branches[0].branch);
    try std.testing.expectEqualStrings(main_tip, state.stacks[0].branches[0].base);
    try std.testing.expectEqualStrings("layer-two", state.stacks[0].branches[1].branch);
    try std.testing.expectEqualStrings(feat1_tip, state.stacks[0].branches[1].base);
}
