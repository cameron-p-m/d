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
