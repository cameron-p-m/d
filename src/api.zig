const std = @import("std");
const github = @import("github.zig");
const timing = @import("timing.zig");

// Allocation note: like stack.zig, these are written for the arena in
// main.zig; per-request buffers are not individually freed.

const api_root = "https://api.github.com";
const user_agent = "d";
const api_version = "2022-11-28";

/// gh stores its token in the system keyring on macOS, so hosts.yml is not
/// a reliable source; `gh auth token` is. The environment is checked first
/// so CI and one-off runs never pay for the subprocess.
pub fn resolveToken(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ) ![]const u8 {
    for ([_][]const u8{ "GH_TOKEN", "GITHUB_TOKEN" }) |name| {
        const value = environ.getAlloc(allocator, name) catch continue;
        if (normalizeToken(value)) |token| return token;
    }

    const span = timing.start(io);
    const result = std.process.run(allocator, io, .{
        .argv = &.{ "gh", "auth", "token" },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return error.NoGitHubToken;
    span.endArgs(io, allocator, "gh", &.{ "auth", "token" });

    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) return error.NoGitHubToken;
    return normalizeToken(result.stdout) orelse error.NoGitHubToken;
}

/// `gh auth token` emits a trailing newline and an unset variable reads back
/// as an empty string; both must be rejected before they reach a header.
fn normalizeToken(raw: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return if (trimmed.len == 0) null else trimmed;
}

pub const PullRequest = struct {
    number: u64,
    branch: []const u8,
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    http: std.http.Client,
    authorization: []const u8,
    repo: github.Repo,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        environ: std.process.Environ,
        repo: github.Repo,
    ) !Client {
        const token = try resolveToken(allocator, io, environ);
        return .{
            .allocator = allocator,
            .io = io,
            .http = .{ .allocator = allocator, .io = io },
            .authorization = try std.fmt.allocPrint(allocator, "Bearer {s}", .{token}),
            .repo = repo,
        };
    }

    pub fn deinit(self: *Client) void {
        self.http.deinit();
    }

    const Response = struct {
        status: std.http.Status,
        body: []const u8,
    };

    /// Every call reuses the same `std.http.Client`, so the TLS handshake is
    /// paid once per `d submit` no matter how many endpoints we touch.
    fn call(
        self: *Client,
        method: std.http.Method,
        path: []const u8,
        payload: ?[]const u8,
    ) !Response {
        const url = try std.fmt.allocPrint(self.allocator, api_root ++ "{s}", .{path});
        var body: std.Io.Writer.Allocating = .init(self.allocator);

        const span = timing.start(self.io);
        const result = self.http.fetch(.{
            .location = .{ .url = url },
            .method = method,
            .payload = payload,
            .response_writer = &body.writer,
            .headers = .{
                .authorization = .{ .override = self.authorization },
                .user_agent = .{ .override = user_agent },
                .content_type = if (payload == null) .omit else .{ .override = "application/json" },
            },
            .extra_headers = &.{
                .{ .name = "accept", .value = "application/vnd.github+json" },
                .{ .name = "x-github-api-version", .value = api_version },
            },
        }) catch |err| {
            std.debug.print("error: {s} {s} failed: {s}\n", .{ @tagName(method), path, @errorName(err) });
            return error.GitHubRequestFailed;
        };
        span.endArgs(self.io, self.allocator, "api", &.{ @tagName(method), path });

        return .{ .status = result.status, .body = body.written() };
    }

    fn parse(self: *Client, comptime T: type, response: Response) !T {
        return std.json.parseFromSliceLeaky(T, self.allocator, response.body, .{
            .ignore_unknown_fields = true,
        }) catch |err| {
            std.debug.print("error: could not parse GitHub response: {s}\n", .{@errorName(err)});
            return error.GitHubRequestFailed;
        };
    }

    fn fail(path: []const u8, response: Response) error{GitHubRequestFailed} {
        // GitHub puts the useful part in a `message` field; the raw body is
        // the only thing guaranteed to be present, so print it verbatim.
        std.debug.print("error: {s} returned {d}: {s}\n", .{
            path,
            @intFromEnum(response.status),
            std.mem.trim(u8, response.body, " \t\r\n"),
        });
        return error.GitHubRequestFailed;
    }

    /// One request that answers "which of my branches already have PRs".
    /// Cheaper than a per-branch query and enough for a whole stack.
    pub fn openPullRequests(self: *Client) ![]PullRequest {
        const path = try std.fmt.allocPrint(
            self.allocator,
            "/repos/{s}/{s}/pulls?state=open&per_page=100",
            .{ self.repo.owner, self.repo.name },
        );
        const response = try self.call(.GET, path, null);
        if (response.status != .ok) return fail(path, response);

        const Wire = struct {
            number: u64,
            head: struct { ref: []const u8 },
        };
        const wire = try self.parse([]Wire, response);

        const pulls = try self.allocator.alloc(PullRequest, wire.len);
        for (wire, pulls) |src, *dest| {
            dest.* = .{ .number = src.number, .branch = src.head.ref };
        }
        return pulls;
    }

    pub fn createPullRequest(
        self: *Client,
        head: []const u8,
        base: []const u8,
        title: []const u8,
        body: []const u8,
    ) !u64 {
        const path = try std.fmt.allocPrint(
            self.allocator,
            "/repos/{s}/{s}/pulls",
            .{ self.repo.owner, self.repo.name },
        );
        const payload = try std.json.Stringify.valueAlloc(self.allocator, .{
            .title = title,
            .head = head,
            .base = base,
            .body = body,
            .draft = true,
        }, .{});

        const response = try self.call(.POST, path, payload);
        // A base branch that was never pushed is the common failure here, and
        // GitHub reports it as an opaque "Validation Failed".
        if (response.status == .unprocessable_entity and rejectedField(response.body, "base")) {
            std.debug.print(
                "error: base branch '{s}' does not exist on origin yet\n" ++
                    "       d submit only pushes the current branch; submit '{s}' first\n",
                .{ base, base },
            );
            return error.BaseBranchMissing;
        }
        if (response.status != .created) return fail(path, response);
        return (try self.parse(struct { number: u64 }, response)).number;
    }

    /// True when a 422 body blames `field`, e.g. `{"errors":[{"field":"base",
    /// "code":"invalid"}]}`. Parse failures answer false so the caller falls
    /// back to printing the raw response.
    fn rejectedField(body: []const u8, field: []const u8) bool {
        var buffer: [4096]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buffer);
        const Wire = struct {
            errors: []const struct { field: []const u8 = "" } = &.{},
        };
        const parsed = std.json.parseFromSliceLeaky(Wire, fba.allocator(), body, .{
            .ignore_unknown_fields = true,
        }) catch return false;
        for (parsed.errors) |item| {
            if (std.mem.eql(u8, item.field, field)) return true;
        }
        return false;
    }

    pub const Stack = struct {
        number: u64,
        pulls: []const u64,

        pub fn contains(self: Stack, pull: u64) bool {
            return std.mem.indexOfScalar(u64, self.pulls, pull) != null;
        }
    };

    /// The stack a pull request belongs to, or null when it is unstacked.
    pub fn stackForPull(self: *Client, pull: u64) !?Stack {
        const path = try std.fmt.allocPrint(
            self.allocator,
            "/repos/{s}/{s}/stacks?pull_request={d}",
            .{ self.repo.owner, self.repo.name, pull },
        );
        const response = try self.call(.GET, path, null);
        if (response.status != .ok) return fail(path, response);

        const Wire = struct {
            number: u64,
            pull_requests: []struct { number: u64 },
        };
        const wire = try self.parse([]Wire, response);
        if (wire.len == 0) return null;

        const pulls = try self.allocator.alloc(u64, wire[0].pull_requests.len);
        for (wire[0].pull_requests, pulls) |src, *dest| dest.* = src.number;
        return .{ .number = wire[0].number, .pulls = pulls };
    }

    /// GitHub orders the stack from each PR's base chain, so `pulls` does
    /// not need to be sorted bottom-to-top.
    pub fn createStack(self: *Client, pulls: []const u64) !u64 {
        const path = try std.fmt.allocPrint(
            self.allocator,
            "/repos/{s}/{s}/stacks",
            .{ self.repo.owner, self.repo.name },
        );
        const payload = try std.json.Stringify.valueAlloc(
            self.allocator,
            .{ .pull_requests = pulls },
            .{},
        );
        const response = try self.call(.POST, path, payload);
        if (response.status != .created) return fail(path, response);
        return (try self.parse(struct { number: u64 }, response)).number;
    }

    pub fn addToStack(self: *Client, stack_number: u64, pulls: []const u64) !void {
        const path = try std.fmt.allocPrint(
            self.allocator,
            "/repos/{s}/{s}/stacks/{d}/add",
            .{ self.repo.owner, self.repo.name, stack_number },
        );
        const payload = try std.json.Stringify.valueAlloc(
            self.allocator,
            .{ .pull_requests = pulls },
            .{},
        );
        const response = try self.call(.POST, path, payload);
        if (response.status != .ok) return fail(path, response);
    }
};

test "normalizeToken strips whitespace and rejects blanks" {
    try std.testing.expectEqualStrings("ghp_abc", normalizeToken("ghp_abc\n").?);
    try std.testing.expectEqualStrings("ghp_abc", normalizeToken("  ghp_abc  ").?);
    try std.testing.expectEqual(@as(?[]const u8, null), normalizeToken(""));
    try std.testing.expectEqual(@as(?[]const u8, null), normalizeToken(" \n\t"));
}

test "rejectedField spots the field GitHub blamed" {
    const missing_base =
        \\{"message":"Validation Failed","errors":[{"resource":"PullRequest","field":"base","code":"invalid"}],"status":"422"}
    ;
    try std.testing.expect(Client.rejectedField(missing_base, "base"));
    try std.testing.expect(!Client.rejectedField(missing_base, "head"));
}

test "rejectedField is false for bodies without an errors array" {
    try std.testing.expect(!Client.rejectedField("{\"message\":\"Not Found\"}", "base"));
    try std.testing.expect(!Client.rejectedField("not json at all", "base"));
    try std.testing.expect(!Client.rejectedField("", "base"));
}

test "Stack.contains finds members" {
    const s: Client.Stack = .{ .number = 5, .pulls = &.{ 3, 4, 6 } };
    try std.testing.expect(s.contains(4));
    try std.testing.expect(!s.contains(7));
}
