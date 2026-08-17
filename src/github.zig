const std = @import("std");

pub const Repo = struct {
    owner: []const u8,
    name: []const u8,
};

/// Parses a github.com origin URL (scp-like ssh, ssh://, or https) into
/// owner and repo name. Returns null for anything else (other hosts, local
/// paths), which callers treat as "the daemon shortcut does not apply".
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
