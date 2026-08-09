const std = @import("std");
const builtin = @import("builtin");
const timing = @import("timing.zig");

pub const Repo = struct {
    owner: []const u8,
    name: []const u8,
};

/// Parses a github.com origin URL (scp-like ssh, ssh://, or https) into
/// owner and repo name. Returns null for anything else (other hosts, local
/// paths), which callers treat as "the API shortcut does not apply".
pub fn parseRemote(url: []const u8) ?Repo {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    const rest = for ([_][]const u8{
        "git@github.com:",
        "ssh://git@github.com/",
        "https://github.com/",
        "http://github.com/",
    }) |prefix| {
        if (std.mem.startsWith(u8, trimmed, prefix)) break trimmed[prefix.len..];
    } else return null;
    var path = std.mem.trimEnd(u8, rest, "/");
    if (std.mem.endsWith(u8, path, ".git")) path = path[0 .. path.len - ".git".len];
    const slash = std.mem.indexOfScalar(u8, path, '/') orelse return null;
    const owner = path[0..slash];
    const name = path[slash + 1 ..];
    if (owner.len == 0 or name.len == 0) return null;
    if (std.mem.indexOfScalar(u8, name, '/') != null) return null;
    return .{ .owner = owner, .name = name };
}

/// Finds a GitHub token the way gh resolves one: GH_TOKEN/GITHUB_TOKEN env
/// vars, then gh's hosts.yml (insecure storage mode), then the macOS
/// keychain item gh writes in secure storage mode. Null when unavailable;
/// callers fall back to a plain git fetch.
pub fn findToken(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ) ?[]const u8 {
    for ([_][]const u8{ "GH_TOKEN", "GITHUB_TOKEN" }) |key| {
        const value = environ.getAlloc(allocator, key) catch continue;
        if (value.len != 0) return value;
    }
    if (hostsYamlToken(allocator, io, environ)) |token| return token;
    if (builtin.os.tag == .macos) {
        if (keychainToken(allocator, io)) |token| return token;
    }
    return null;
}

fn ghConfigDir(allocator: std.mem.Allocator, environ: std.process.Environ) ?[]const u8 {
    if (environ.getAlloc(allocator, "GH_CONFIG_DIR") catch null) |dir| {
        if (dir.len != 0) return dir;
    }
    if (environ.getAlloc(allocator, "XDG_CONFIG_HOME") catch null) |xdg| {
        if (xdg.len != 0) return std.Io.Dir.path.join(allocator, &.{ xdg, "gh" }) catch null;
    }
    const home = environ.getAlloc(allocator, "HOME") catch return null;
    return std.Io.Dir.path.join(allocator, &.{ home, ".config", "gh" }) catch null;
}

fn hostsYamlToken(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ) ?[]const u8 {
    const dir = ghConfigDir(allocator, environ) orelse return null;
    const path = std.Io.Dir.path.join(allocator, &.{ dir, "hosts.yml" }) catch return null;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch return null;
    return parseHostsYaml(bytes);
}

/// Minimal scan of gh's hosts.yml, not a YAML parser: gh writes a fixed
/// shape. Finds the first oauth_token at any depth under the github.com
/// host block (matching gh, which also falls back across users).
fn parseHostsYaml(bytes: []const u8) ?[]const u8 {
    var in_github = false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        const is_host_line = line[0] != ' ' and line[0] != '\t';
        if (is_host_line) {
            in_github = std.mem.eql(u8, std.mem.trimEnd(u8, trimmed, ":"), "github.com");
            continue;
        }
        if (!in_github) continue;
        if (std.mem.startsWith(u8, trimmed, "oauth_token:")) {
            const value = std.mem.trim(u8, trimmed["oauth_token:".len..], " \t\"'");
            if (value.len != 0) return value;
        }
    }
    return null;
}

fn keychainToken(allocator: std.mem.Allocator, io: std.Io) ?[]const u8 {
    const result = std.process.run(allocator, io, .{
        .argv = &.{ "security", "find-generic-password", "-s", "gh:github.com", "-w" },
        .stdout_limit = .limited(4 * 1024),
        .stderr_limit = .limited(4 * 1024),
    }) catch return null;
    switch (result.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    const raw = std.mem.trim(u8, result.stdout, " \t\r\n");
    return decodeKeyringSecret(allocator, raw);
}

/// gh stores the token via go-keyring, which base64-wraps values behind a
/// marker prefix; older entries may hold the token verbatim.
fn decodeKeyringSecret(allocator: std.mem.Allocator, raw: []const u8) ?[]const u8 {
    if (raw.len == 0) return null;
    const prefix = "go-keyring-base64:";
    if (!std.mem.startsWith(u8, raw, prefix)) return raw;
    const encoded = raw[prefix.len..];
    const decoder = std.base64.standard.Decoder;
    const len = decoder.calcSizeForSlice(encoded) catch return null;
    const buf = allocator.alloc(u8, len) catch return null;
    decoder.decode(buf, encoded) catch return null;
    return buf;
}

/// Asks the GitHub API for the tip of refs/heads/<branch>. One
/// authenticated HTTPS request costs ~3 round trips versus ~8 for a git
/// fetch over SSH, so on high-latency links this is the cheap way to learn
/// "did the trunk move". Returns null on any failure (no token, network,
/// auth, unknown ref) so the caller can fall back to a regular fetch.
pub fn remoteBranchSha(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    origin_url: []const u8,
    branch: []const u8,
) ?[]const u8 {
    const repo = parseRemote(origin_url) orelse return null;
    const token = findToken(allocator, io, environ) orelse return null;

    const span = timing.start(io);
    defer span.end(io, "https GET api.github.com git/ref");

    const url = std.fmt.allocPrint(allocator, "https://api.github.com/repos/{s}/{s}/git/ref/heads/{s}", .{
        repo.owner, repo.name, branch,
    }) catch return null;
    const auth = std.fmt.allocPrint(allocator, "Bearer {s}", .{token}) catch return null;

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    var body: std.Io.Writer.Allocating = .init(allocator);
    const result = client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &body.writer,
        .headers = .{
            .authorization = .{ .override = auth },
            .user_agent = .{ .override = "d-cli" },
        },
        .extra_headers = &.{
            .{ .name = "accept", .value = "application/vnd.github+json" },
            .{ .name = "x-github-api-version", .value = "2022-11-28" },
        },
    }) catch return null;
    if (result.status != .ok) return null;

    const Ref = struct { object: struct { sha: []const u8 } };
    const parsed = std.json.parseFromSliceLeaky(Ref, allocator, body.written(), .{
        .ignore_unknown_fields = true,
    }) catch return null;
    if (parsed.object.sha.len != 40) return null;
    return parsed.object.sha;
}

test "parseRemote accepts github.com remotes in all three forms" {
    const cases = [_]struct { url: []const u8, owner: []const u8, name: []const u8 }{
        .{ .url = "git@github.com:cameron-p-m/d.git", .owner = "cameron-p-m", .name = "d" },
        .{ .url = "git@github.com:cameron-p-m/d.git\n", .owner = "cameron-p-m", .name = "d" },
        .{ .url = "git@github.com:cameron-p-m/d", .owner = "cameron-p-m", .name = "d" },
        .{ .url = "ssh://git@github.com/owner/repo.git", .owner = "owner", .name = "repo" },
        .{ .url = "https://github.com/owner/repo.git", .owner = "owner", .name = "repo" },
        .{ .url = "https://github.com/owner/repo", .owner = "owner", .name = "repo" },
        .{ .url = "https://github.com/owner/repo.git/", .owner = "owner", .name = "repo" },
        .{ .url = "https://github.com/owner/some.repo.git", .owner = "owner", .name = "some.repo" },
    };
    for (cases) |case| {
        const repo = parseRemote(case.url).?;
        try std.testing.expectEqualStrings(case.owner, repo.owner);
        try std.testing.expectEqualStrings(case.name, repo.name);
    }
}

test "parseRemote rejects non-github and malformed remotes" {
    const cases = [_][]const u8{
        "git@gitlab.com:owner/repo.git",
        "https://gitlab.com/owner/repo.git",
        "https://github.com.evil.com/owner/repo.git",
        "https://github.com/owner",
        "https://github.com/owner/sub/repo.git",
        "git@github.com:",
        "/Users/someone/local/remote.git",
        "",
    };
    for (cases) |url| {
        try std.testing.expectEqual(@as(?Repo, null), parseRemote(url));
    }
}

test "parseHostsYaml finds token under github.com only" {
    const yaml =
        \\github.enterprise.com:
        \\    oauth_token: gho_wrong
        \\github.com:
        \\    git_protocol: ssh
        \\    users:
        \\        cameron-p-m:
        \\            oauth_token: gho_right
        \\    user: cameron-p-m
        \\
    ;
    try std.testing.expectEqualStrings("gho_right", parseHostsYaml(yaml).?);
}

test "parseHostsYaml returns null when github.com has no token" {
    const yaml =
        \\github.com:
        \\    git_protocol: ssh
        \\    user: cameron-p-m
        \\
    ;
    try std.testing.expectEqual(@as(?[]const u8, null), parseHostsYaml(yaml));
}

test "decodeKeyringSecret unwraps go-keyring base64" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const decoded = decodeKeyringSecret(arena.allocator(), "go-keyring-base64:Z2hvX2FiYzEyMw==").?;
    try std.testing.expectEqualStrings("gho_abc123", decoded);
    try std.testing.expectEqualStrings("gho_plain", decodeKeyringSecret(arena.allocator(), "gho_plain").?);
    try std.testing.expectEqual(@as(?[]const u8, null), decodeKeyringSecret(arena.allocator(), ""));
    try std.testing.expectEqual(@as(?[]const u8, null), decodeKeyringSecret(arena.allocator(), "go-keyring-base64:!!!"));
}
