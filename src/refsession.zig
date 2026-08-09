//! A long-lived git protocol v2 `upload-pack` session over child-process
//! pipes. Protocol v2 serves any number of commands per connection, so one
//! session can answer many ls-refs queries at one network round trip each --
//! the whole point of the daemon that owns these.

const std = @import("std");

const flush_pkt = "0000";
const delim_pkt = "0001";

pub const Pkt = union(enum) {
    flush,
    delim,
    response_end,
    data: []const u8,
};

/// Reads one pkt-line. Null on clean EOF at a packet boundary. The data
/// slice points into the reader's buffer and is invalidated by the next read.
fn readPkt(r: *std.Io.Reader) !?Pkt {
    const hdr = r.take(4) catch |err| switch (err) {
        error.EndOfStream => return null,
        else => return err,
    };
    const n = std.fmt.parseInt(u16, hdr, 16) catch return error.MalformedPkt;
    return switch (n) {
        0 => .flush,
        1 => .delim,
        2 => .response_end,
        3 => error.MalformedPkt,
        else => .{ .data = try r.take(n - 4) },
    };
}

fn writePkt(w: *std.Io.Writer, payload: []const u8) !void {
    try w.print("{x:0>4}", .{payload.len + 4});
    try w.writeAll(payload);
}

pub const Session = struct {
    child: std.process.Child,
    reader: std.Io.File.Reader,
    writer: std.Io.File.Writer,
    read_buffer: [70 * 1024]u8,
    write_buffer: [1024]u8,

    /// Spawns `argv` (ssh to a remote, or `git upload-pack <dir>` locally;
    /// the caller includes `env GIT_PROTOCOL=version=2`) and consumes the
    /// capability advertisement. Fails unless the server speaks protocol v2.
    pub fn open(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !*Session {
        var child = try std.process.spawn(io, .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        errdefer child.kill(io);

        const self = try allocator.create(Session);
        errdefer allocator.destroy(self);
        self.child = child;
        self.reader = .init(child.stdout.?, io, &self.read_buffer);
        self.writer = .init(child.stdin.?, io, &self.write_buffer);

        var saw_v2 = false;
        while (try readPkt(&self.reader.interface)) |pkt| switch (pkt) {
            .flush => break,
            .data => |line| {
                if (std.mem.startsWith(u8, line, "version 2")) saw_v2 = true;
            },
            else => {},
        };
        if (!saw_v2) return error.ProtocolVersionMismatch;
        return self;
    }

    pub fn close(self: *Session, allocator: std.mem.Allocator, io: std.Io) void {
        self.child.kill(io);
        allocator.destroy(self);
    }

    /// One ls-refs command on the open session. Returns the tip of `ref`
    /// (full name, e.g. "refs/heads/main") or null when the ref does not
    /// exist. Any error means the session is broken and must be reopened.
    pub fn lsRef(self: *Session, ref: []const u8) !?[40]u8 {
        const w = &self.writer.interface;
        try writePkt(w, "command=ls-refs\n");
        try writePkt(w, "object-format=sha1\n");
        try w.writeAll(delim_pkt);
        var line_buffer: [512]u8 = undefined;
        const prefix_line = std.fmt.bufPrint(&line_buffer, "ref-prefix {s}\n", .{ref}) catch
            return error.RefTooLong;
        try writePkt(w, prefix_line);
        try w.writeAll(flush_pkt);
        try w.flush();

        var found: ?[40]u8 = null;
        while (try readPkt(&self.reader.interface)) |pkt| switch (pkt) {
            .flush => return found,
            .data => |line| {
                // "<40-hex-sha> <refname>[ optional attributes]\n"
                const trimmed = std.mem.trimEnd(u8, line, "\n");
                if (trimmed.len < 41 or trimmed[40] != ' ') return error.MalformedRefLine;
                const name = trimmed[41..];
                const name_end = std.mem.indexOfScalar(u8, name, ' ') orelse name.len;
                if (std.mem.eql(u8, name[0..name_end], ref)) {
                    found = trimmed[0..40].*;
                }
            },
            else => {},
        };
        return error.SessionClosed;
    }
};

const TestRepo = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    path: []const u8,
    head: []const u8,

    fn git(allocator: std.mem.Allocator, cwd: []const u8, args: []const []const u8) ![]const u8 {
        const argv = try allocator.alloc([]const u8, args.len + 1);
        argv[0] = "git";
        @memcpy(argv[1..], args);
        const result = try std.process.run(allocator, std.testing.io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
        });
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        return std.mem.trimEnd(u8, result.stdout, "\n");
    }

    fn init() !TestRepo {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer arena.deinit();
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const allocator = arena.allocator();
        const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
        _ = try git(allocator, path, &.{ "init", "-b", "main" });
        _ = try git(allocator, path, &.{ "config", "user.email", "test@example.com" });
        _ = try git(allocator, path, &.{ "config", "user.name", "Test" });
        _ = try git(allocator, path, &.{ "config", "commit.gpgsign", "false" });
        _ = try git(allocator, path, &.{ "commit", "--allow-empty", "-m", "initial" });
        const head = try git(allocator, path, &.{ "rev-parse", "main" });
        return .{ .arena = arena, .tmp = tmp, .path = path, .head = head };
    }

    fn deinit(self: *TestRepo) void {
        self.tmp.cleanup();
        self.arena.deinit();
    }
};

test "session answers repeated ls-refs over one local upload-pack" {
    var repo = try TestRepo.init();
    defer repo.deinit();
    const allocator = repo.arena.allocator();

    const session = try Session.open(allocator, std.testing.io, &.{
        "env", "GIT_PROTOCOL=version=2", "git", "upload-pack", repo.path,
    });
    defer session.close(allocator, std.testing.io);

    // Multiple commands on the same session is the property the daemon
    // depends on; exercise it, including a miss between two hits.
    const first = (try session.lsRef("refs/heads/main")).?;
    try std.testing.expectEqualStrings(repo.head, &first);
    try std.testing.expectEqual(@as(?[40]u8, null), try session.lsRef("refs/heads/nope"));
    const second = (try session.lsRef("refs/heads/main")).?;
    try std.testing.expectEqualStrings(repo.head, &second);
}

test "session open fails cleanly on a non-git command" {
    var repo = try TestRepo.init();
    defer repo.deinit();
    const allocator = repo.arena.allocator();
    try std.testing.expectError(
        error.ProtocolVersionMismatch,
        Session.open(allocator, std.testing.io, &.{"true"}),
    );
}
