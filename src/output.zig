const std = @import("std");

pub fn write(io: std.Io, bytes: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    var file_writer: std.Io.File.Writer = .init(.stdout(), io, &buffer);
    try file_writer.interface.writeAll(bytes);
    try file_writer.interface.flush();
}

pub fn print(io: std.Io, comptime format: []const u8, args: anytype) !void {
    var buffer: [1024]u8 = undefined;
    var file_writer: std.Io.File.Writer = .init(.stdout(), io, &buffer);
    try file_writer.interface.print(format, args);
    try file_writer.interface.flush();
}
