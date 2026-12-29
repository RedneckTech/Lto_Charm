const std = @import("std");
const config = @import("appliance/config.zig");
const daemon = @import("appliance/daemon.zig");

const default_config_path = "/etc/lto_charm/config.toml";
const usage_text =
    \\Usage: ltocharmd [--config PATH] [--help]
    \\
    \\Options:
    \\  --config PATH   Path to configuration file (default /etc/lto_charm/config.toml)
    \\  -h, --help      Show this help and exit
    \\
;

fn writeStdout(io: std.Io, bytes: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io, bytes);
}

fn writeStderr(io: std.Io, bytes: []const u8) !void {
    try std.Io.File.stderr().writeStreamingAll(io, bytes);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    var config_path: []const u8 = default_config_path;
    var args = init.minimal.args.iterate();
    _ = args.skip();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--config")) {
            const value = args.next() orelse {
                try writeStderr(io, "error: --config requires a path argument\n");
                try writeStderr(io, usage_text);
                std.process.exit(2);
            };
            config_path = value;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try writeStdout(io, usage_text);
            return;
        } else {
            const msg = try std.fmt.allocPrint(arena, "error: unknown argument: {s}\n{s}", .{ arg, usage_text });
            try writeStderr(io, msg);
            std.process.exit(2);
        }
    }

    var failure = config.Failure{};
    var cfg = config.Config.load(io, init.gpa, config_path, &failure) catch |err| {
        const msg = if (failure.line > 0)
            try std.fmt.allocPrint(
                arena,
                "config error at line {d}: {s}\n",
                .{ failure.line, failure.message },
            )
        else if (failure.message.len > 0)
            try std.fmt.allocPrint(arena, "config error: {s}\n", .{failure.message})
        else
            try std.fmt.allocPrint(arena, "config error: {s}\n", .{@errorName(err)});
        try writeStderr(io, msg);
        std.process.exit(1);
    };
    defer cfg.deinit();

    daemon.run(io, init.gpa, &cfg, .{ .install_signals = true }) catch |err| {
        const msg = try std.fmt.allocPrint(arena, "error: {s}\n", .{@errorName(err)});
        try writeStderr(io, msg);
        std.process.exit(1);
    };
}
