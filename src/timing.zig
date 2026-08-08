const std = @import("std");
const build_options = @import("build_options");

/// When false, all timing calls are `inline` no-ops and emit no machine code.
pub const enabled = build_options.timing;

fn callingConvention() std.builtin.CallingConvention {
    return if (!enabled) .@"inline" else .auto;
}

pub const Span = struct {
    start: if (enabled) std.Io.Timestamp else void = if (enabled) undefined else {},

    pub fn end(self: Span, io: std.Io, comptime label: []const u8) callconv(callingConvention()) void {
        if (comptime !enabled) return;
        const elapsed_ns = std.Io.Clock.real.now(io).nanoseconds - self.start.nanoseconds;
        std.debug.print("[timing] {d: >8.1}ms  " ++ label ++ "\n", .{
            @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_ms,
        });
    }

    /// Like `end`, but joins `args` with spaces after `prefix` (e.g. `"git"`).
    pub fn endArgs(
        self: Span,
        io: std.Io,
        allocator: std.mem.Allocator,
        comptime prefix: []const u8,
        args: []const []const u8,
    ) callconv(callingConvention()) void {
        if (comptime !enabled) return;
        const elapsed_ns = std.Io.Clock.real.now(io).nanoseconds - self.start.nanoseconds;
        const ms = @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_ms;
        const joined = std.mem.join(allocator, " ", args) catch {
            std.debug.print("[timing] {d: >8.1}ms  " ++ prefix ++ " {s}\n", .{
                ms,
                if (args.len > 0) args[0] else "",
            });
            return;
        };
        defer allocator.free(joined);
        std.debug.print("[timing] {d: >8.1}ms  " ++ prefix ++ " {s}\n", .{ ms, joined });
    }
};

pub fn start(io: std.Io) callconv(callingConvention()) Span {
    if (comptime !enabled) return .{};
    return .{ .start = std.Io.Clock.real.now(io) };
}

/// Wall-clock total for a top-level `d` invocation (argv[0] is the binary name).
pub fn endCommand(self: Span, io: std.Io, allocator: std.mem.Allocator, argv: []const []const u8) callconv(callingConvention()) void {
    if (comptime !enabled) return;
    if (argv.len < 2) {
        self.end(io, "d");
        return;
    }
    if (argv.len >= 3 and std.mem.eql(u8, argv[1], "tclone") and std.mem.eql(u8, argv[2], "list")) {
        self.end(io, "d tclone list");
        return;
    }
    if (argv.len >= 3 and std.mem.eql(u8, argv[1], "open") and std.mem.eql(u8, argv[2], "pr")) {
        self.end(io, "d open pr");
        return;
    }
    self.endArgs(io, allocator, "d", argv[1..@min(argv.len, 2)]);
}

test "endCommand labels" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const span = start(io);
    endCommand(span, io, alloc, &.{ "d", "sync" });
    endCommand(span, io, alloc, &.{ "d", "tclone", "list" });
    endCommand(span, io, alloc, &.{ "d", "open", "pr" });
}
