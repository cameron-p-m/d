//! A tiny resident process that holds warm git upload-pack sessions to
//! GitHub so `d sync` can learn "did the trunk move" in one network round
//! trip instead of paying SSH session setup every run.
//!
//! Non-abrasive by construction: it is this same binary (spawned as
//! `d _daemon` on first use, like ssh's ControlMaster), it holds no
//! credentials (SSH auth rides the user's existing agent and ControlMaster
//! socket), it generates no keepalive traffic (the mux master's
//! ServerAliveInterval pings keep sessions alive), it exits after two hours
//! of no clients, and every failure anywhere degrades silently to the
//! regular fetch path. D_NO_DAEMON=1 disables it entirely.

const std = @import("std");
const builtin = @import("builtin");
const refsession = @import("refsession.zig");
const timing = @import("timing.zig");

const socket_file_name = "d-daemon.sock";
const idle_exit_ms = 2 * 60 * 60 * 1000;
// Generous: the daemon's first answer for a repo includes opening the
// upstream ssh session (several seconds when the daemon's ControlMaster is
// also cold). A healthy daemon always answers; this only bounds the damage
// of a wedged one.
const client_timeout_ms = 10 * 1000;
const server_timeout_ms = 15 * 1000;

fn socketPath(allocator: std.mem.Allocator, environ: std.process.Environ) ?[]const u8 {
    if (environ.getAlloc(allocator, "D_DAEMON_SOCKET") catch null) |override| {
        if (override.len != 0) return override;
    }
    const home = environ.getAlloc(allocator, "HOME") catch return null;
    return std.Io.Dir.path.join(allocator, &.{ home, ".d", "sockets", socket_file_name }) catch null;
}

/// The build the daemon was started from, so a rebuilt `d` can detect and
/// replace a stale daemon. Executable mtime is a good-enough fingerprint.
fn exeVersion(allocator: std.mem.Allocator, io: std.Io) i128 {
    const exe = std.process.executablePathAlloc(io, allocator) catch return 0;
    const stat = std.Io.Dir.cwd().statFile(io, exe, .{}) catch return 0;
    return stat.mtime.nanoseconds;
}

/// Raw connect(2) instead of Io's unix connect: a stale socket file yields
/// ECONNREFUSED, which Io treats as an unexpected errno and stack-traces in
/// debug builds. Here every failure is just null.
fn connectUnix(path: []const u8) ?std.posix.socket_t {
    var addr: std.posix.sockaddr.un = .{ .family = std.posix.AF.UNIX, .path = @splat(0) };
    if (path.len >= addr.path.len) return null;
    @memcpy(addr.path[0..path.len], path);
    const rc = std.posix.system.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    if (std.posix.errno(rc) != .SUCCESS) return null;
    const fd: std.posix.socket_t = @intCast(rc);
    const connect_rc = std.posix.system.connect(fd, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.un));
    if (std.posix.errno(connect_rc) != .SUCCESS) {
        _ = std.posix.system.close(fd);
        return null;
    }
    return fd;
}

/// Readiness wait instead of SO_RCVTIMEO: a timed-out blocking read comes
/// back as an errno the Io layer considers unexpected and stack-traces on.
/// poll is silent and the subsequent read cannot block.
fn waitReadable(handle: std.posix.socket_t, timeout_ms: i32) bool {
    var fds = [_]std.posix.pollfd{.{ .fd = handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const n = std.posix.poll(&fds, timeout_ms) catch return false;
    return n > 0;
}

// Repo and ref names are interpolated into an ssh remote command; only a
// conservative charset is allowed through.
fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 256) return false;
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.', '/' => {},
        else => return false,
    };
    return true;
}

const Request = struct {
    version: i128,
    owner_repo: []const u8,
    ref: []const u8,
};

/// "q1 <exe-version> <owner>/<repo> <ref>"
fn parseRequest(line: []const u8) ?Request {
    var it = std.mem.tokenizeScalar(u8, std.mem.trim(u8, line, " \r\n"), ' ');
    if (!std.mem.eql(u8, it.next() orelse return null, "q1")) return null;
    const version = std.fmt.parseInt(i128, it.next() orelse return null, 10) catch return null;
    const owner_repo = it.next() orelse return null;
    const ref = it.next() orelse return null;
    if (it.next() != null) return null;
    if (!validName(owner_repo) or !validName(ref)) return null;
    if (std.mem.count(u8, owner_repo, "/") != 1) return null;
    if (std.mem.indexOf(u8, owner_repo, "..") != null or std.mem.indexOf(u8, ref, "..") != null) return null;
    return .{ .version = version, .owner_repo = owner_repo, .ref = ref };
}

const Response = union(enum) {
    sha: [40]u8,
    none,
    stale,
    err,
};

fn parseResponse(line: []const u8) ?Response {
    const trimmed = std.mem.trim(u8, line, " \r\n");
    if (std.mem.startsWith(u8, trimmed, "sha ")) {
        const hex = trimmed["sha ".len..];
        if (hex.len != 40) return null;
        for (hex) |c| switch (c) {
            '0'...'9', 'a'...'f' => {},
            else => return null,
        };
        return .{ .sha = hex[0..40].* };
    }
    if (std.mem.eql(u8, trimmed, "none")) return .none;
    if (std.mem.eql(u8, trimmed, "stale")) return .stale;
    if (std.mem.eql(u8, trimmed, "err")) return .err;
    return null;
}

// ---------------------------------------------------------------------------
// Client side (runs inside `d sync`)

/// Asks the daemon for the tip of refs/heads/<branch>. Null on any failure,
/// in which case a dead daemon is respawned in the background so the *next*
/// sync is fast; the current one falls back to the API or fetch path.
pub fn queryBranchSha(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    owner_repo: []const u8,
    branch: []const u8,
) ?[]const u8 {
    if (environ.getAlloc(allocator, "D_NO_DAEMON") catch null) |flag| {
        if (flag.len != 0) return null;
    }
    const path = socketPath(allocator, environ) orelse return null;
    if (!validName(owner_repo) or !validName(branch)) return null;

    const span = timing.start(io);
    defer span.end(io, "daemon ls-ref via unix socket");

    const handle = connectUnix(path) orelse {
        spawnDaemon(allocator, io);
        return null;
    };
    const stream: std.Io.net.Stream = .{ .socket = .{
        .handle = handle,
        .address = .{ .ip4 = .loopback(0) },
    } };
    defer stream.close(io);

    var write_buffer: [512]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    writer.interface.print("q1 {d} {s} refs/heads/{s}\n", .{
        exeVersion(allocator, io), owner_repo, branch,
    }) catch return null;
    writer.interface.flush() catch return null;

    if (!waitReadable(stream.socket.handle, client_timeout_ms)) return null;
    var read_buffer: [256]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const line = (reader.interface.takeDelimiter('\n') catch return null) orelse return null;
    switch (parseResponse(line) orelse return null) {
        .sha => |sha| return allocator.dupe(u8, &sha) catch null,
        .stale => {
            // Old daemon answered from a previous build; it exits after
            // sending this, and the respawn serves the next sync.
            spawnDaemon(allocator, io);
            return null;
        },
        .none, .err => return null,
    }
}

fn spawnDaemon(allocator: std.mem.Allocator, io: std.Io) void {
    const exe = std.process.executablePathAlloc(io, allocator) catch return;
    // Fire and forget: never waited on, own process group so terminal job
    // control signals cannot reach it. Errors mean no daemon, which is fine.
    _ = std.process.spawn(io, .{
        .argv = &.{ exe, "_daemon" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    }) catch return;
}

// ---------------------------------------------------------------------------
// Server side (runs as `d _daemon`)

const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    version: i128,
    sessions: std.StringHashMapUnmanaged(*refsession.Session) = .empty,

    // The daemon runs its own ControlMaster (socket prefix d-daemon-) rather
    // than sharing the one sync's fetches use. An OpenSSH master only
    // forwards env vars permitted by ITS OWN SendEnv config, so a shared
    // master created by some other tool silently blocks GIT_PROTOCOL and
    // downgrades every session to protocol v0. A dedicated path guarantees
    // the master was created by us, with SendEnv=GIT_PROTOCOL.
    fn sshArgv(self: *Server, owner_repo: []const u8) ?[]const []const u8 {
        const home = self.environ.getAlloc(self.allocator, "HOME") catch return null;
        const control_path = std.fmt.allocPrint(self.allocator, "-oControlPath={s}/.d/sockets/d-daemon-%C", .{home}) catch return null;
        const remote_command = std.fmt.allocPrint(self.allocator, "git-upload-pack '{s}.git'", .{owner_repo}) catch return null;
        const argv = self.allocator.dupe([]const u8, &.{
            "env",                     "GIT_PROTOCOL=version=2",
            "ssh",                     "-oSendEnv=GIT_PROTOCOL",
            "-oControlMaster=auto",    control_path,
            "-oControlPersist=8h",     "-oServerAliveInterval=15",
            "-oServerAliveCountMax=2", "-oConnectTimeout=5",
            "-oBatchMode=yes",         "git@github.com",
            remote_command,
        }) catch return null;
        return argv;
    }

    /// Establishing the daemon's ControlMaster costs several seconds; pay it
    /// once at startup so the first real query only pays session setup. The
    /// remote command targets a nonexistent repo and fails immediately, but
    /// the master it rode in on persists (ControlPersist).
    fn prewarmMaster(self: *Server) void {
        const argv = self.sshArgv("d-daemon-prewarm/d-daemon-prewarm") orelse return;
        _ = std.process.run(self.allocator, self.io, .{ .argv = argv }) catch return;
    }

    fn openSession(self: *Server, owner_repo: []const u8) ?*refsession.Session {
        const argv = self.sshArgv(owner_repo) orelse return null;
        return refsession.Session.open(self.allocator, self.io, argv) catch null;
    }

    /// Dead upstream sessions (server idle timeout, laptop sleep, mux master
    /// gone) show up as errors here; reopen once and retry before giving up.
    fn lsRef(self: *Server, owner_repo: []const u8, ref: []const u8) ?[40]u8 {
        const gop = self.sessions.getOrPut(self.allocator, owner_repo) catch return null;
        if (!gop.found_existing) {
            gop.key_ptr.* = self.allocator.dupe(u8, owner_repo) catch {
                self.sessions.removeByPtr(gop.key_ptr);
                return null;
            };
            gop.value_ptr.* = self.openSession(owner_repo) orelse {
                self.sessions.removeByPtr(gop.key_ptr);
                return null;
            };
            return gop.value_ptr.*.lsRef(ref) catch null;
        }
        if (gop.value_ptr.*.lsRef(ref) catch null) |sha| return sha;
        gop.value_ptr.*.close(self.allocator, self.io);
        gop.value_ptr.* = self.openSession(owner_repo) orelse {
            self.sessions.removeByPtr(gop.key_ptr);
            return null;
        };
        return gop.value_ptr.*.lsRef(ref) catch null;
    }

    /// Serves one client connection. Returns false when the daemon should
    /// exit (a newer build asked for us).
    fn handleConnection(self: *Server, stream: std.Io.net.Stream) bool {
        if (!waitReadable(stream.socket.handle, server_timeout_ms)) return true;
        var read_buffer: [1024]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var write_buffer: [128]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);

        const line = (reader.interface.takeDelimiter('\n') catch return true) orelse return true;
        const request = parseRequest(line) orelse {
            writer.interface.writeAll("err\n") catch {};
            writer.interface.flush() catch {};
            return true;
        };
        if (request.version != self.version) {
            writer.interface.writeAll("stale\n") catch {};
            writer.interface.flush() catch {};
            return false;
        }
        if (self.lsRef(request.owner_repo, request.ref)) |sha| {
            writer.interface.print("sha {s}\n", .{&sha}) catch {};
        } else {
            writer.interface.writeAll("err\n") catch {};
        }
        writer.interface.flush() catch {};
        return true;
    }
};

pub fn runServer(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ) !void {
    const path = socketPath(allocator, environ) orelse return error.NoSocketPath;
    if (std.Io.Dir.path.dirname(path)) |dir| {
        _ = std.Io.Dir.cwd().createDirPathStatus(io, dir, .fromMode(0o700)) catch {};
    }

    // A live daemon already owns the socket; a stale file from a dead one
    // refuses connections and is safe to replace.
    if (connectUnix(path)) |probe| {
        _ = std.posix.system.close(probe);
        return;
    }
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
    const address = try std.Io.net.UnixAddress.init(path);

    var listener = try address.listen(io, .{});
    var server: Server = .{
        .allocator = allocator,
        .io = io,
        .environ = environ,
        .version = exeVersion(allocator, io),
    };
    // Clients arriving during the prewarm queue in the listen backlog and
    // are answered as soon as the loop starts.
    server.prewarmMaster();

    while (true) {
        if (!waitReadable(listener.socket.handle, idle_exit_ms)) break;
        const stream = listener.accept(io) catch continue;
        const keep_running = server.handleConnection(stream);
        stream.close(io);
        if (!keep_running) break;
    }
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
}

test "parseRequest accepts well-formed requests and rejects hostile ones" {
    const req = parseRequest("q1 1234 cameron-p-m/d refs/heads/main\n").?;
    try std.testing.expectEqual(@as(i128, 1234), req.version);
    try std.testing.expectEqualStrings("cameron-p-m/d", req.owner_repo);
    try std.testing.expectEqualStrings("refs/heads/main", req.ref);

    const bad = [_][]const u8{
        "",
        "q2 1 a/b refs/heads/main",
        "q1 x a/b refs/heads/main",
        "q1 1 ab refs/heads/main",
        "q1 1 a/b/c refs/heads/main",
        "q1 1 a/b'; rm -rf / refs/heads/main",
        "q1 1 a/b refs/heads/ma in",
        "q1 1 a/../b refs/heads/main",
        "q1 1 a/b refs/heads/main extra",
    };
    for (bad) |line| {
        try std.testing.expectEqual(@as(?Request, null), parseRequest(line));
    }
}

test "parseResponse round-trips all response kinds" {
    const sha_line = "sha d329d205fef4a8b5713d80ddfe2f6ac9e6f4a86e\n";
    const parsed = parseResponse(sha_line).?;
    try std.testing.expectEqualStrings("d329d205fef4a8b5713d80ddfe2f6ac9e6f4a86e", &parsed.sha);
    try std.testing.expectEqual(Response.none, parseResponse("none\n").?);
    try std.testing.expectEqual(Response.stale, parseResponse("stale\n").?);
    try std.testing.expectEqual(Response.err, parseResponse("err\n").?);
    try std.testing.expectEqual(@as(?Response, null), parseResponse("sha short\n"));
    try std.testing.expectEqual(@as(?Response, null), parseResponse("sha D329D205FEF4A8B5713D80DDFE2F6AC9E6F4A86E\n"));
    try std.testing.expectEqual(@as(?Response, null), parseResponse("gibberish\n"));
}
