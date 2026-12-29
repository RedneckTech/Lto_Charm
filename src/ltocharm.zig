const std = @import("std");
const cli = @import("appliance/cli.zig");

fn writeStderr(io: std.Io, bytes: []const u8) void {
    std.Io.File.stderr().writeStreamingAll(io, bytes) catch {};
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var arg_list: std.ArrayList([]const u8) = .empty;
    defer arg_list.deinit(gpa);
    var args = init.minimal.args.iterate();
    _ = args.skip();
    while (args.next()) |arg| {
        try arg_list.append(gpa, arg);
    }

    var result = cli.run(io, gpa, arg_list.items) catch |err| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "error: {s}\n", .{@errorName(err)}) catch "error\n";
        writeStderr(io, msg);
        std.process.exit(1);
    };

    const exit_code = result.exit_code;
    if (result.stdout.len > 0) {
        try std.Io.File.stdout().writeStreamingAll(io, result.stdout);
    }
    if (result.stderr.len > 0) {
        try std.Io.File.stderr().writeStreamingAll(io, result.stderr);
    }
    result.deinit(gpa);

    if (exit_code != 0) {
        std.process.exit(exit_code);
    }
}
