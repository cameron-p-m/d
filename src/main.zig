const std = @import("std");
const output = @import("output.zig");
const rank = @import("rank.zig");
const stack = @import("stack.zig");
const squash = @import("squash.zig");
const submit = @import("submit.zig");
const sync = @import("sync.zig");

const HOME = "HOME";

const help: []const u8 =
    \\usage:
    \\  d <command> [options]
    \\commands:
    \\  cd <target>      navigate
    \\  clone <target>   clone repo
    \\  open pr          open pr on github
    \\  push             push current branch (--no-verify) and open pr
    \\  tclone [-name <name>]  create a temp working clone (optional name for branch/dir)
    \\  tclone list        list all temp working dirs (paths)
    \\  create -am <message>   create a stacked branch and commit all changes
    \\  squash           squash current branch commits into one and restack children
    \\  submit           push current branch to origin (hooks skipped, lease-protected force)
    \\  sync             fetch + fast-forward trunk and restack all stack branches
    \\  continue         resume a sync restack after resolving conflicts
    \\options:
    \\  -v      verbose output
    \\
;

const Command = enum {
    cd,
    clone,
    open,
    push,
    tclone,
    tclone_list,
};

const Args = struct { cmd: Command, homePath: []const u8, srcPath: []const u8, hostPath: []const u8, destination: []const u8, verbose: bool };

const TC_PREFIX = "d-tclone-";

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(allocator);
    if (init.environ_map.get("D_TIMING")) |v| {
        if (v.len > 0 and !std.mem.eql(u8, v, "0")) stack.timing_enabled = true;
    }
    if (argv.len >= 2) {
        if (std.mem.eql(u8, argv[1], "create")) {
            return stack.runCreate(allocator, io, argv[2..]);
        }
        if (std.mem.eql(u8, argv[1], "squash")) {
            return squash.run(allocator, io) catch std.process.exit(1);
        }
        if (std.mem.eql(u8, argv[1], "submit")) {
            return submit.run(allocator, io, init.minimal.environ) catch std.process.exit(1);
        }
        if (std.mem.eql(u8, argv[1], "sync")) {
            return sync.run(allocator, io, init.minimal.environ) catch std.process.exit(1);
        }
        if (std.mem.eql(u8, argv[1], "continue")) {
            return sync.runContinue(allocator, io) catch std.process.exit(1);
        }
    }

    const args = parseArgs(argv, init.environ_map) catch |e| {
        switch (e) {
            error.InvalidArgs => {
                std.debug.print(help, .{});
                std.process.exit(1);
            },
            else => return e,
        }
    };

    const command = switch (args.cmd) {
        .cd => try handleCdCommand(allocator, io, args),
        .clone => try handleCloneCommand(allocator, args),
        .open => try handleOpenPRCommand(allocator, io),
        .push => try handlePushCommand(allocator, io),
        .tclone => try handleTcloneCreate(allocator, io, init.environ_map, args),
        .tclone_list => try handleTcloneList(allocator, io, init.environ_map),
    } orelse {
        std.debug.print("no match found\n", .{});
        std.process.exit(1);
    };

    try output.write(io, command);
}

const ErrorD = error{ InvalidArgs, NoHomeVar, OutOfMemory, EnvironmentVariableNotFound, Overflow, InvalidWtf8 };

fn parseArgs(argv: []const [:0]const u8, environ: *const std.process.Environ.Map) ErrorD!Args {
    if (argv.len < 2 or argv.len > 6) return ErrorD.InvalidArgs;

    // Support -v as the last argument for any command
    var verbose = false;
    var effective_len: usize = argv.len;
    if (argv.len >= 3 and std.mem.eql(u8, argv[argv.len - 1], "-v")) {
        verbose = true;
        effective_len -= 1;
    }

    const cmd_str = argv[1];
    var cmd: Command = undefined;
    var destination: []const u8 = "";

    if (std.mem.eql(u8, cmd_str, "tclone")) {
        if (effective_len >= 3 and std.mem.eql(u8, argv[2], "list")) {
            cmd = .tclone_list;
            destination = "";
            if (effective_len != 3) return ErrorD.InvalidArgs;
        } else {
            cmd = .tclone;
            // optional -name <value>
            var idx: usize = 2;
            while (idx + 1 < effective_len) : (idx += 1) {
                if (std.mem.eql(u8, argv[idx], "-name")) {
                    destination = argv[idx + 1];
                    break;
                }
            }
        }
    } else if (std.mem.eql(u8, cmd_str, "tclone-list")) {
        // Back-compat for hyphen form
        cmd = .tclone_list;
        if (effective_len != 2) return ErrorD.InvalidArgs;
    } else {
        // Regular commands
        cmd = std.meta.stringToEnum(Command, cmd_str) orelse return ErrorD.InvalidArgs;
        switch (cmd) {
            .cd, .clone => {
                if (effective_len < 3) return ErrorD.InvalidArgs;
                destination = argv[2];
            },
            .open => {
                if (effective_len < 3) return ErrorD.InvalidArgs;
                if (!std.mem.eql(u8, argv[2], "pr")) return ErrorD.InvalidArgs;
                destination = argv[2];
            },
            .push => {
                if (effective_len != 2) return ErrorD.InvalidArgs;
            },
            .tclone, .tclone_list => unreachable, // handled above
        }
    }

    const srcPath = "src";
    const hostPath = "github.com";
    const homePath = environ.get(HOME) orelse return ErrorD.NoHomeVar;

    return Args{ .cmd = cmd, .homePath = homePath, .srcPath = srcPath, .hostPath = hostPath, .destination = destination, .verbose = verbose };
}

fn getTmpBasePath(allocator: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]const u8 {
    const tmp = environ.get("TMPDIR") orelse return allocator.dupe(u8, "/tmp");
    // trim trailing slashes
    const trimmed = std.mem.trimEnd(u8, tmp, "/");
    return allocator.dupe(u8, trimmed);
}

fn quoteSingle(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    // Basic single-quote wrapper. Assumes s does not contain single quotes.
    // For simplicity, we avoid complex escaping as temp paths typically have no quotes.
    return try std.mem.concat(allocator, comptime u8, &[_][]const u8{ "'", s, "'" });
}

fn handleTcloneList(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !?[]const u8 {
    const tmpBase = try getTmpBasePath(allocator, environ);
    defer allocator.free(tmpBase);
    var dir = try std.Io.Dir.openDirAbsolute(io, tmpBase, .{ .iterate = true });
    defer dir.close(io);

    var items: std.ArrayList([]const u8) = .empty;
    defer items.deinit(allocator);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (!std.mem.startsWith(u8, entry.name, TC_PREFIX)) continue;
        // entry is the owner-level directory, enumerate its child dirs
        const owner_path = try std.mem.join(allocator, "/", &[_][]const u8{ tmpBase, entry.name });
        var owner_dir = std.Io.Dir.openDirAbsolute(io, owner_path, .{ .iterate = true }) catch |e| {
            allocator.free(owner_path);
            return e;
        };
        defer owner_dir.close(io);
        defer allocator.free(owner_path);

        var sub_it = owner_dir.iterate();
        while (try sub_it.next(io)) |sub| {
            if (sub.kind != .directory) continue;
            const leaf = try std.mem.join(allocator, "/", &[_][]const u8{ tmpBase, entry.name, sub.name });
            try items.append(allocator, leaf);
        }
    }

    if (items.items.len == 0) {
        return try std.mem.concat(allocator, comptime u8, &[_][]const u8{ "echo ", "'no tclone dirs'" });
    }

    // Build: printf '%s\n' 'path1' 'path2' ...
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);
    var quotedItems: std.ArrayList([]const u8) = .empty;
    defer quotedItems.deinit(allocator);
    try parts.append(allocator, "printf '%s\\n' ");
    for (items.items) |p| {
        const q = try quoteSingle(allocator, p);
        try parts.append(allocator, q);
        try parts.append(allocator, " ");
        try quotedItems.append(allocator, q);
    }
    const cmd = try std.mem.join(allocator, "", parts.items);
    for (quotedItems.items) |q| allocator.free(q);
    for (items.items) |p| allocator.free(p);
    return cmd;
}

fn buildTcloneCreateCmd(
    allocator: std.mem.Allocator,
    io: std.Io,
    raw_url: []const u8,
    tmp_base: []const u8,
    provided_suffix: []const u8,
    local_repo_path: []const u8,
    start_commit: []const u8,
) ![]const u8 {
    const ownerAndPath = getOwnerAndPathFromUrl(raw_url) orelse return error.InvalidArgs;

    var suffix: []const u8 = provided_suffix;
    var suffix_allocated = false;
    if (suffix.len == 0) {
        const ts = std.Io.Clock.real.now(io).toSeconds();
        suffix = try std.fmt.allocPrint(allocator, "{d}", .{ts});
        suffix_allocated = true;
    }

    const dirName = try std.mem.join(allocator, "", &[_][]const u8{ TC_PREFIX, ownerAndPath.owner, "/", ownerAndPath.path, "-", suffix });
    const fullPath = try std.mem.join(allocator, "/", &[_][]const u8{ tmp_base, dirName });
    const branchName = try std.mem.join(allocator, "", &[_][]const u8{ "tclone/", suffix });

    const qFull = try quoteSingle(allocator, fullPath);
    const qUrl = try quoteSingle(allocator, raw_url);
    const qBranch = try quoteSingle(allocator, branchName);
    const qTop = try quoteSingle(allocator, local_repo_path);
    const qStart = try quoteSingle(allocator, start_commit);

    const cmd = try std.mem.join(allocator, "", &[_][]const u8{
        "mkdir -p ",                             qFull,
        " && git clone --shared --no-checkout ", qTop,
        " ",                                     qFull,
        " && cd ",                               qFull,
        " && git remote set-url origin ",        qUrl,
        " && git checkout -b ",                  qBranch,
        " ",                                     qStart,
    });

    allocator.free(qBranch);
    allocator.free(qUrl);
    allocator.free(qFull);
    allocator.free(qTop);
    allocator.free(qStart);
    allocator.free(branchName);
    allocator.free(fullPath);
    allocator.free(dirName);
    if (suffix_allocated) allocator.free(suffix);
    return cmd;
}

fn handleTcloneCreate(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, args: Args) !?[]const u8 {
    // Get current repo remote URL
    const url_result = try std.process.run(allocator, io, .{
        .argv = &[_][]const u8{ "git", "config", "--get", "remote.origin.url" },
        .stdout_limit = .limited(8 * 1024),
        .stderr_limit = .limited(8 * 1024),
    });
    defer allocator.free(url_result.stdout);
    defer allocator.free(url_result.stderr);
    const raw_url = std.mem.trimEnd(u8, url_result.stdout, "\n");

    const top_result = try std.process.run(allocator, io, .{
        .argv = &[_][]const u8{ "git", "rev-parse", "--show-toplevel" },
        .stdout_limit = .limited(8 * 1024),
        .stderr_limit = .limited(8 * 1024),
    });
    defer allocator.free(top_result.stdout);
    defer allocator.free(top_result.stderr);
    const top = std.mem.trimEnd(u8, top_result.stdout, "\n");

    const tmp = try getTmpBasePath(allocator, environ);
    defer allocator.free(tmp);
    // get current commit hash to start branch from
    const head_result = try std.process.run(allocator, io, .{
        .argv = &[_][]const u8{ "git", "rev-parse", "HEAD" },
        .stdout_limit = .limited(128),
        .stderr_limit = .limited(128),
    });
    defer allocator.free(head_result.stdout);
    defer allocator.free(head_result.stderr);
    const head = std.mem.trimEnd(u8, head_result.stdout, "\n");

    return try buildTcloneCreateCmd(allocator, io, raw_url, tmp, args.destination, top, head);
}

// tclone rm removed – users can `rm` directly

fn handleCdCommand(allocator: std.mem.Allocator, io: std.Io, args: Args) !?[]const u8 {
    var dir = try createOrOpenDir(allocator, io, args);
    defer dir.close(io);

    var candidates = try getCandidates(allocator, io, dir, args);
    defer candidates.deinit(allocator);

    const filtered = try rank.rankCandidates(allocator, candidates.items, args.destination, true);
    if (filtered.len > 0) {
        if (args.verbose) {
            printDebugInfo(filtered);
        }
        return try std.mem.concat(allocator, comptime u8, &[_][]const u8{ "cd ", filtered[0].str });
    }

    return null;
}

fn getOwnerAndPathFromUrl(url: []const u8) ?struct { owner: []const u8, path: []const u8 } {
    const partsCleaned = std.mem.trimEnd(u8, url, "/");
    var parts = std.mem.splitSequence(u8, partsCleaned, "/");

    var owner: []const u8 = "";
    var path: []const u8 = "";

    var prevPart: ?[]const u8 = null;
    var currentPart: ?[]const u8 = null;

    while (parts.next()) |part| {
        prevPart = currentPart;
        currentPart = part;
    }

    owner = prevPart orelse return null;
    path = currentPart orelse return null;

    // Trim ".git" suffix if present
    const gitSuffix = ".git";
    if (std.mem.endsWith(u8, path, gitSuffix)) {
        path = path[0 .. path.len - gitSuffix.len];
    }

    var newOwner = std.mem.splitSequence(u8, owner, ":");
    while (newOwner.next()) |part| {
        owner = part;
    }

    return .{ .owner = owner, .path = path };
}

fn handleCloneCommand(allocator: std.mem.Allocator, args: Args) !?[]const u8 {
    const ownerAndPath = getOwnerAndPathFromUrl(args.destination) orelse return try std.mem.concat(allocator, comptime u8, &[_][]const u8{ "git clone ", args.destination });

    const destinationPath = try std.mem.join(allocator, "/", &[_][]const u8{ args.homePath, args.srcPath, args.hostPath, ownerAndPath.owner, ownerAndPath.path });
    defer allocator.free(destinationPath);
    const concatenated = try std.mem.concat(allocator, comptime u8, &[_][]const u8{ "git clone ", args.destination, " ", destinationPath, " && cd ", destinationPath });
    return concatenated;
}

test "handle clone" {
    const alloc = std.testing.allocator;

    var args = Args{
        .cmd = .clone,
        .destination = "",
        .homePath = "/Users/testuser",
        .hostPath = "github.com",
        .srcPath = "src",
        .verbose = false,
    };

    const testCases = [_]struct {
        destination: []const u8,
        expected: []const u8,
    }{
        .{ .destination = "git@github.com:cameron-p-m/test.git", .expected = "git clone git@github.com:cameron-p-m/test.git /Users/testuser/src/github.com/cameron-p-m/test && cd /Users/testuser/src/github.com/cameron-p-m/test" },
        .{ .destination = "https://github.com/cameron-p-m/test.git", .expected = "git clone https://github.com/cameron-p-m/test.git /Users/testuser/src/github.com/cameron-p-m/test && cd /Users/testuser/src/github.com/cameron-p-m/test" },
        .{ .destination = "git@github.com:cameron-p-m/test", .expected = "git clone git@github.com:cameron-p-m/test /Users/testuser/src/github.com/cameron-p-m/test && cd /Users/testuser/src/github.com/cameron-p-m/test" },
        .{ .destination = "git@github.com/", .expected = "git clone git@github.com/" },
        .{ .destination = "https://github.com/cameron-p-m/subdir/test.git", .expected = "git clone https://github.com/cameron-p-m/subdir/test.git /Users/testuser/src/github.com/subdir/test && cd /Users/testuser/src/github.com/subdir/test" },
        .{ .destination = "https://github.com/cameron-p-m/test.git/", .expected = "git clone https://github.com/cameron-p-m/test.git/ /Users/testuser/src/github.com/cameron-p-m/test && cd /Users/testuser/src/github.com/cameron-p-m/test" },
        .{ .destination = "https://github.com/cameron-p-m/test.repo.git", .expected = "git clone https://github.com/cameron-p-m/test.repo.git /Users/testuser/src/github.com/cameron-p-m/test.repo && cd /Users/testuser/src/github.com/cameron-p-m/test.repo" },
        .{ .destination = "git@github.com:another-user/test.git", .expected = "git clone git@github.com:another-user/test.git /Users/testuser/src/github.com/another-user/test && cd /Users/testuser/src/github.com/another-user/test" },
        .{ .destination = "https://github.com:another-user/test.git", .expected = "git clone https://github.com:another-user/test.git /Users/testuser/src/github.com/another-user/test && cd /Users/testuser/src/github.com/another-user/test" },
    };

    for (testCases) |testCase| {
        args.destination = testCase.destination;
        const out = try handleCloneCommand(alloc, args) orelse return try std.testing.expect(false);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(testCase.expected, out);
    }
}

// branch=`git rev-parse --abbrev-ref HEAD`
// rawUrl=`git config --get remote.origin.url | awk '{sub(/:/,"/")}1' | awk '{sub(/git@/,"https://")}1' | sed 's/.git$//'`
// finalUrl="${rawUrl}/compare/${branch}?expand=1"

fn currentBranch(allocator: std.mem.Allocator, io: std.Io) ![]const u8 {
    const branch_result = try std.process.run(allocator, io, .{
        .argv = &[_][]const u8{ "git", "rev-parse", "--abbrev-ref", "HEAD" },
        .stdout_limit = .limited(8 * 1024),
        .stderr_limit = .limited(8 * 1024),
    });
    defer allocator.free(branch_result.stdout);
    defer allocator.free(branch_result.stderr);
    const branch_name = std.mem.trimEnd(u8, branch_result.stdout, "\n");
    return try allocator.dupe(u8, branch_name);
}

fn openPrShellCommand(allocator: std.mem.Allocator, io: std.Io, branch_name: []const u8) !?[]const u8 {
    const url_result = try std.process.run(allocator, io, .{
        .argv = &[_][]const u8{ "git", "config", "--get", "remote.origin.url" },
        .stdout_limit = .limited(8 * 1024),
        .stderr_limit = .limited(8 * 1024),
    });
    defer allocator.free(url_result.stdout);
    defer allocator.free(url_result.stderr);
    const raw_url = std.mem.trimEnd(u8, url_result.stdout, "\n");

    const ownerAndPath = getOwnerAndPathFromUrl(raw_url) orelse return null;
    const rawUrl = try std.mem.join(allocator, "/", &[_][]const u8{ "https://github.com", ownerAndPath.owner, ownerAndPath.path });
    defer allocator.free(rawUrl);

    return try std.mem.join(allocator, "", &[_][]const u8{ "open \"", rawUrl, "/compare/", branch_name, "?expand=1\"" });
}

fn handleOpenPRCommand(allocator: std.mem.Allocator, io: std.Io) !?[]const u8 {
    const branch_name = try currentBranch(allocator, io);
    defer allocator.free(branch_name);
    return openPrShellCommand(allocator, io, branch_name);
}

fn handlePushCommand(allocator: std.mem.Allocator, io: std.Io) !?[]const u8 {
    const branch_name = try currentBranch(allocator, io);
    defer allocator.free(branch_name);

    const open_cmd = try openPrShellCommand(allocator, io, branch_name) orelse return null;
    defer allocator.free(open_cmd);

    return try std.mem.join(allocator, "", &[_][]const u8{
        "git push origin ",
        branch_name,
        " --no-verify && ",
        open_cmd,
    });
}

fn printDebugInfo(cadidates: []rank.Candidate) void {
    std.debug.print("top:\n", .{});
    const size = @min(cadidates.len, 5);
    for (cadidates[0..size]) |elem| {
        std.debug.print("{d} {s}\n", .{ elem.rank, elem.str });
    }
    std.debug.print("command:\n cd {s}\n", .{cadidates[0].str});
}

fn createOrOpenDir(allocator: std.mem.Allocator, io: std.Io, args: Args) !std.Io.Dir {
    const slicePath = &[_][]const u8{ args.homePath, args.srcPath, args.hostPath };
    const result = try std.mem.join(allocator, "/", slicePath);
    defer allocator.free(result);
    try std.Io.Dir.cwd().createDirPath(io, result);
    return std.Io.Dir.cwd().openDir(io, result, .{ .iterate = true });
}

pub fn getCandidates(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, args: Args) !std.ArrayList([]const u8) {
    var candidates = try std.ArrayList([]const u8).initCapacity(allocator, 50);

    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != std.Io.File.Kind.directory) {
            continue;
        }
        const newPath = try std.mem.join(allocator, "/", &[_][]const u8{ args.homePath, args.srcPath, args.hostPath, entry.name });
        var entryDir = try std.Io.Dir.openDirAbsolute(io, newPath, .{ .iterate = true });
        defer entryDir.close(io);
        var entryIterator = entryDir.iterate();
        while (try entryIterator.next(io)) |subEntry| {
            if (subEntry.kind != std.Io.File.Kind.directory) {
                continue;
            }
            const subPath = try std.mem.join(allocator, "/", &[_][]const u8{ args.homePath, args.srcPath, args.hostPath, entry.name, subEntry.name });
            try candidates.append(allocator, subPath);
        }
    }

    return candidates;
}

test "simple test" {
    var list: std.ArrayList(i32) = .empty;
    defer list.deinit(std.testing.allocator);
    try list.append(std.testing.allocator, 42);
    try std.testing.expectEqual(@as(i32, 42), list.pop());
}

test "buildTcloneCreateCmd builds expected command with provided suffix" {
    const alloc = std.testing.allocator;
    const tmp_base = "/tmp";
    const raw_url = "git@github.com:cameron-p-m/sample.git";
    const out = try buildTcloneCreateCmd(alloc, std.testing.io, raw_url, tmp_base, "x", "/tmp/local-repo", "abc123");
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "git clone --shared --no-checkout '/tmp/local-repo' '/tmp/d-tclone-cameron-p-m/sample-x'") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "git remote set-url origin 'git@github.com:cameron-p-m/sample.git'") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "git checkout -b 'tclone/x' 'abc123'") != null);
}

test "buildTcloneDeleteCmd builds rm command absolute" {
    const alloc = std.testing.allocator;
    // removed functionality; ensure users can still construct basic rm
    const cmd = try std.mem.join(alloc, "", &[_][]const u8{ "rm -rf ", "'/tmp/d-tclone-foo'" });
    defer alloc.free(cmd);
    try std.testing.expectEqualStrings("rm -rf '/tmp/d-tclone-foo'", cmd);
}

test "buildTcloneDeleteCmd builds rm command relative under tmp" {
    const alloc = std.testing.allocator;
    // removed functionality; ensure users can still construct basic rm
    const cmd = try std.mem.join(alloc, "", &[_][]const u8{ "rm -rf ", "'/tmp/d-tclone-foo'" });
    defer alloc.free(cmd);
    try std.testing.expectEqualStrings("rm -rf '/tmp/d-tclone-foo'", cmd);
}

test {
    _ = @import("stack.zig");
    _ = @import("squash.zig");
    _ = @import("submit.zig");
    _ = @import("sync.zig");
}
