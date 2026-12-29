const std = @import("std");
const config = @import("config.zig");
const shares = @import("shares.zig");
const json_mod = @import("json.zig");
const api_mod = @import("api.zig");
const control_mod = @import("control.zig");
const test_support = @import("../test_support.zig");
const Fs = @import("../fuse/fs.zig").Fs;

pub const default_config_path = "/etc/lto_charm/config.toml";
const max_response_bytes: usize = 1024 * 1024;

const usage_text =
    \\usage: ltocharm [--config PATH] [--json] <command> [args...]
    \\
    \\Commands:
    \\  status
    \\  inventory
    \\  tapes
    \\  tape init <barcode>
    \\  tape erase <barcode>
    \\  import <slot>
    \\  export <slot>
    \\  seal [pressure|idle]
    \\  reclaim [tape-id]
    \\  pause
    \\  resume
    \\  config check
    \\  config get <field>
    \\  config shares <nfs|samba>
    \\  help
    \\
    \\Options:
    \\  --config PATH   Path to configuration file (default /etc/lto_charm/config.toml)
    \\  --json          Emit JSON output
    \\  -h, --help      Show this help and exit
    \\
;

pub const Command = union(enum) {
    help,
    status,
    inventory,
    tapes,
    tape_init: []const u8,
    import_slot: u32,
    export_slot: u32,
    seal: []const u8,
    reclaim: ?u64,
    pause,
    @"resume",
    config_check,
    config_shares: []const u8,
    config_get: []const u8,
};

pub const Parsed = struct {
    command: Command,
    config_path: []const u8,
    json: bool,
};

pub const Result = struct {
    exit_code: u8,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
        self.stdout = &.{};
        self.stderr = &.{};
    }
};

fn parseDecimal(comptime T: type, text: []const u8) ?T {
    if (text.len == 0) return null;
    for (text) |c| {
        if (c < '0' or c > '9') return null;
    }
    return std.fmt.parseInt(T, text, 10) catch null;
}

fn isConfigField(field: []const u8) bool {
    const fields = [_][]const u8{
        "mount_point",
        "state_dir",
        "staging_dir",
        "index_path",
        "control_socket",
        "log_file",
        "emulator_dir",
        "web_bind",
        "web_port",
        "backend",
        "nfs_enabled",
        "samba_enabled",
    };
    for (fields) |known| {
        if (std.mem.eql(u8, field, known)) return true;
    }
    return false;
}

pub fn parseArgs(
    allocator: std.mem.Allocator,
    args: []const []const u8,
) error{ InvalidArguments, UnknownCommand }!Parsed {
    _ = allocator;

    var config_path: []const u8 = default_config_path;
    var json = false;
    var help = false;

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--config")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            config_path = args[i + 1];
            i += 2;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json = true;
            i += 1;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            help = true;
            i += 1;
        } else if (arg.len > 0 and arg[0] == '-') {
            return error.InvalidArguments;
        } else {
            i += 1;
        }
    }

    if (help) {
        return .{ .command = .help, .config_path = config_path, .json = json };
    }

    var pos_buf: [32][]const u8 = undefined;
    var pos_len: usize = 0;
    i = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--config")) {
            i += 2;
        } else if (std.mem.eql(u8, arg, "--json") or
            std.mem.eql(u8, arg, "--help") or
            std.mem.eql(u8, arg, "-h"))
        {
            i += 1;
        } else {
            if (pos_len >= pos_buf.len) return error.InvalidArguments;
            pos_buf[pos_len] = arg;
            pos_len += 1;
            i += 1;
        }
    }

    const pos = pos_buf[0..pos_len];
    if (pos.len == 0) {
        return .{ .command = .help, .config_path = config_path, .json = json };
    }

    const command = try parseCommand(pos);
    return .{ .command = command, .config_path = config_path, .json = json };
}

fn parseCommand(pos: []const []const u8) error{ InvalidArguments, UnknownCommand }!Command {
    const name = pos[0];

    if (std.mem.eql(u8, name, "help")) {
        if (pos.len != 1) return error.InvalidArguments;
        return .help;
    }
    if (std.mem.eql(u8, name, "status")) {
        if (pos.len != 1) return error.InvalidArguments;
        return .status;
    }
    if (std.mem.eql(u8, name, "inventory")) {
        if (pos.len != 1) return error.InvalidArguments;
        return .inventory;
    }
    if (std.mem.eql(u8, name, "tapes")) {
        if (pos.len != 1) return error.InvalidArguments;
        return .tapes;
    }
    if (std.mem.eql(u8, name, "tape")) {
        if (pos.len < 2) return error.InvalidArguments;
        if (std.mem.eql(u8, pos[1], "init") or std.mem.eql(u8, pos[1], "erase")) {
            if (pos.len != 3) return error.InvalidArguments;
            if (pos[2].len == 0) return error.InvalidArguments;
            return .{ .tape_init = pos[2] };
        }
        return error.UnknownCommand;
    }
    if (std.mem.eql(u8, name, "import") or std.mem.eql(u8, name, "export")) {
        if (pos.len != 2) return error.InvalidArguments;
        const slot = parseDecimal(u32, pos[1]) orelse return error.InvalidArguments;
        if (slot == 0) return error.InvalidArguments;
        if (std.mem.eql(u8, name, "import")) return .{ .import_slot = slot };
        return .{ .export_slot = slot };
    }
    if (std.mem.eql(u8, name, "seal")) {
        if (pos.len == 1) return .{ .seal = "pressure" };
        if (pos.len == 2) {
            if (std.mem.eql(u8, pos[1], "pressure") or std.mem.eql(u8, pos[1], "idle")) {
                return .{ .seal = pos[1] };
            }
        }
        return error.InvalidArguments;
    }
    if (std.mem.eql(u8, name, "reclaim")) {
        if (pos.len == 1) return .{ .reclaim = null };
        if (pos.len == 2) {
            const id = parseDecimal(u64, pos[1]) orelse return error.InvalidArguments;
            if (id == 0) return error.InvalidArguments;
            return .{ .reclaim = id };
        }
        return error.InvalidArguments;
    }
    if (std.mem.eql(u8, name, "pause")) {
        if (pos.len != 1) return error.InvalidArguments;
        return .pause;
    }
    if (std.mem.eql(u8, name, "resume")) {
        if (pos.len != 1) return error.InvalidArguments;
        return .@"resume";
    }
    if (std.mem.eql(u8, name, "config")) {
        if (pos.len < 2) return error.InvalidArguments;
        const sub = pos[1];
        if (std.mem.eql(u8, sub, "check")) {
            if (pos.len != 2) return error.InvalidArguments;
            return .config_check;
        }
        if (std.mem.eql(u8, sub, "shares")) {
            if (pos.len != 3) return error.InvalidArguments;
            if (!std.mem.eql(u8, pos[2], "nfs") and !std.mem.eql(u8, pos[2], "samba")) {
                return error.InvalidArguments;
            }
            return .{ .config_shares = pos[2] };
        }
        if (std.mem.eql(u8, sub, "get")) {
            if (pos.len != 3) return error.InvalidArguments;
            if (!isConfigField(pos[2])) return error.InvalidArguments;
            return .{ .config_get = pos[2] };
        }
        return error.UnknownCommand;
    }
    return error.UnknownCommand;
}

fn allocEmpty(allocator: std.mem.Allocator) ![]u8 {
    return allocator.dupe(u8, "");
}

fn stdoutResult(allocator: std.mem.Allocator, exit_code: u8, stdout_owned: []u8) !Result {
    errdefer allocator.free(stdout_owned);
    return .{
        .exit_code = exit_code,
        .stdout = stdout_owned,
        .stderr = try allocEmpty(allocator),
    };
}

fn stderrResult(allocator: std.mem.Allocator, exit_code: u8, stderr_owned: []u8) !Result {
    errdefer allocator.free(stderr_owned);
    return .{
        .exit_code = exit_code,
        .stdout = try allocEmpty(allocator),
        .stderr = stderr_owned,
    };
}

fn configErrorResult(
    allocator: std.mem.Allocator,
    err: anyerror,
    failure: config.Failure,
) !Result {
    const msg = if (failure.line > 0)
        try std.fmt.allocPrint(
            allocator,
            "config error at line {d}: {s}\n",
            .{ failure.line, failure.message },
        )
    else if (failure.message.len > 0)
        try std.fmt.allocPrint(allocator, "config error: {s}\n", .{failure.message})
    else
        try std.fmt.allocPrint(allocator, "config error: {s}\n", .{@errorName(err)});
    return stderrResult(allocator, 1, msg);
}

pub fn run(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8) !Result {
    const parsed = parseArgs(gpa, args) catch |err| {
        const msg = switch (err) {
            error.InvalidArguments => try std.fmt.allocPrint(
                gpa,
                "error: invalid arguments\n{s}",
                .{usage_text},
            ),
            error.UnknownCommand => try std.fmt.allocPrint(
                gpa,
                "error: unknown command\n{s}",
                .{usage_text},
            ),
        };
        return stderrResult(gpa, 2, msg);
    };

    return switch (parsed.command) {
        .help => stdoutResult(gpa, 0, try gpa.dupe(u8, usage_text)),
        .config_check => runConfigCheck(io, gpa, parsed),
        .config_shares => runConfigShares(io, gpa, parsed),
        .config_get => runConfigGet(io, gpa, parsed),
        else => runSocketCommand(io, gpa, parsed),
    };
}

fn loadConfigOrResult(
    io: std.Io,
    gpa: std.mem.Allocator,
    parsed: Parsed,
    cfg_out: *config.Config,
    err_result: *?Result,
) !void {
    var failure = config.Failure{};
    cfg_out.* = config.Config.load(io, gpa, parsed.config_path, &failure) catch |err| {
        err_result.* = try configErrorResult(gpa, err, failure);
        return;
    };
}

fn runConfigCheck(io: std.Io, gpa: std.mem.Allocator, parsed: Parsed) !Result {
    var cfg: config.Config = undefined;
    var err_result: ?Result = null;
    try loadConfigOrResult(io, gpa, parsed, &cfg, &err_result);
    if (err_result) |res| return res;
    defer cfg.deinit();

    config.Config.checkPaths(io, &cfg) catch |err| {
        const msg = try std.fmt.allocPrint(gpa, "config error: {s}\n", .{@errorName(err)});
        return stderrResult(gpa, 1, msg);
    };

    if (!parsed.json) {
        const out = try std.fmt.allocPrint(gpa, "config ok: {s}\n", .{parsed.config_path});
        return stdoutResult(gpa, 0, out);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "{\"ok\":true,\"config\":");
    try json_mod.appendQuoted(&out, gpa, parsed.config_path);
    try out.appendSlice(gpa, "}\n");
    const stdout = try out.toOwnedSlice(gpa);
    return stdoutResult(gpa, 0, stdout);
}

fn runConfigShares(io: std.Io, gpa: std.mem.Allocator, parsed: Parsed) !Result {
    var cfg: config.Config = undefined;
    var err_result: ?Result = null;
    try loadConfigOrResult(io, gpa, parsed, &cfg, &err_result);
    if (err_result) |res| return res;
    defer cfg.deinit();

    const format = parsed.command.config_shares;
    const content = if (std.mem.eql(u8, format, "nfs"))
        try shares.renderNfsExports(gpa, &cfg)
    else
        try shares.renderSambaShare(gpa, &cfg);
    defer gpa.free(content);

    if (!parsed.json) {
        return stdoutResult(gpa, 0, try gpa.dupe(u8, content));
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "{\"ok\":true,\"format\":");
    try json_mod.appendQuoted(&out, gpa, format);
    try out.appendSlice(gpa, ",\"content\":");
    try json_mod.appendQuoted(&out, gpa, content);
    try out.appendSlice(gpa, "}\n");
    const stdout = try out.toOwnedSlice(gpa);
    return stdoutResult(gpa, 0, stdout);
}

fn configFieldValue(gpa: std.mem.Allocator, cfg: *const config.Config, field: []const u8) ![]u8 {
    if (std.mem.eql(u8, field, "mount_point")) return gpa.dupe(u8, cfg.paths.mount_point);
    if (std.mem.eql(u8, field, "state_dir")) return gpa.dupe(u8, cfg.paths.state_dir);
    if (std.mem.eql(u8, field, "staging_dir")) return gpa.dupe(u8, cfg.paths.staging_dir);
    if (std.mem.eql(u8, field, "index_path")) return gpa.dupe(u8, cfg.paths.index_path);
    if (std.mem.eql(u8, field, "control_socket")) return gpa.dupe(u8, cfg.paths.control_socket);
    if (std.mem.eql(u8, field, "log_file")) return gpa.dupe(u8, cfg.paths.log_file);
    if (std.mem.eql(u8, field, "emulator_dir")) return gpa.dupe(u8, cfg.tape.emulator_dir);
    if (std.mem.eql(u8, field, "web_bind")) return gpa.dupe(u8, cfg.web.bind);
    if (std.mem.eql(u8, field, "web_port")) return std.fmt.allocPrint(gpa, "{d}", .{cfg.web.port});
    if (std.mem.eql(u8, field, "backend")) return gpa.dupe(u8, @tagName(cfg.tape.backend));
    if (std.mem.eql(u8, field, "nfs_enabled")) return gpa.dupe(u8, if (cfg.shares.nfs_enabled) "true" else "false");
    if (std.mem.eql(u8, field, "samba_enabled")) return gpa.dupe(u8, if (cfg.shares.samba_enabled) "true" else "false");
    return error.InvalidArguments;
}

fn runConfigGet(io: std.Io, gpa: std.mem.Allocator, parsed: Parsed) !Result {
    var cfg: config.Config = undefined;
    var err_result: ?Result = null;
    try loadConfigOrResult(io, gpa, parsed, &cfg, &err_result);
    if (err_result) |res| return res;
    defer cfg.deinit();

    const field = parsed.command.config_get;
    const value = try configFieldValue(gpa, &cfg, field);
    defer gpa.free(value);

    if (!parsed.json) {
        const out = try std.fmt.allocPrint(gpa, "{s}\n", .{value});
        return stdoutResult(gpa, 0, out);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "{\"ok\":true,\"field\":");
    try json_mod.appendQuoted(&out, gpa, field);
    try out.appendSlice(gpa, ",\"value\":");
    try json_mod.appendQuoted(&out, gpa, value);
    try out.appendSlice(gpa, "}\n");
    const stdout = try out.toOwnedSlice(gpa);
    return stdoutResult(gpa, 0, stdout);
}

fn runSocketCommand(io: std.Io, gpa: std.mem.Allocator, parsed: Parsed) !Result {
    var cfg: config.Config = undefined;
    var err_result: ?Result = null;
    try loadConfigOrResult(io, gpa, parsed, &cfg, &err_result);
    if (err_result) |res| return res;
    defer cfg.deinit();

    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    switch (parsed.command) {
        .status => try line.appendSlice(gpa, "status"),
        .inventory => try line.appendSlice(gpa, "inventory"),
        .tapes => try line.appendSlice(gpa, "tapes"),
        .tape_init => |barcode| {
            try line.appendSlice(gpa, "tape-init ");
            try line.appendSlice(gpa, barcode);
        },
        .import_slot => |slot| try line.print(gpa, "import {d}", .{slot}),
        .export_slot => |slot| try line.print(gpa, "export {d}", .{slot}),
        .seal => |mode| {
            try line.appendSlice(gpa, "seal ");
            try line.appendSlice(gpa, mode);
        },
        .reclaim => |maybe_id| {
            if (maybe_id) |id| {
                try line.print(gpa, "reclaim {d}", .{id});
            } else {
                try line.appendSlice(gpa, "reclaim");
            }
        },
        .pause => try line.appendSlice(gpa, "pause"),
        .@"resume" => try line.appendSlice(gpa, "resume"),
        else => unreachable,
    }
    try line.appendSlice(gpa, if (parsed.json) " json" else " text");

    const response = sendCommand(io, gpa, cfg.paths.control_socket, line.items) catch |err| {
        const msg = if (err == error.ResponseTooLarge)
            try std.fmt.allocPrint(gpa, "error: {s}\n", .{@errorName(err)})
        else
            try std.fmt.allocPrint(gpa, "error: daemon unavailable: {s}\n", .{@errorName(err)});
        return stderrResult(gpa, 1, msg);
    };
    defer gpa.free(response);

    if (!parsed.json) {
        if (std.mem.startsWith(u8, response, "error: ")) {
            const msg = try std.fmt.allocPrint(gpa, "{s}\n", .{response});
            return stderrResult(gpa, 1, msg);
        }
        const out = try std.fmt.allocPrint(gpa, "{s}\n", .{response});
        return stdoutResult(gpa, 0, out);
    }

    const failed = std.mem.indexOf(u8, response, "\"ok\":false") != null;
    const out = try std.fmt.allocPrint(gpa, "{s}\n", .{response});
    return stdoutResult(gpa, if (failed) 1 else 0, out);
}

const SockAddrUn = extern struct {
    family: u16,
    path: [108]u8,
};

fn writeAllFd(fd: std.os.linux.fd_t, data: []const u8) !void {
    var offset: usize = 0;
    while (offset < data.len) {
        const rc = std.os.linux.write(fd, data.ptr + offset, data.len - offset);
        switch (std.os.linux.errno(rc)) {
            .INTR => continue,
            .SUCCESS => {
                if (rc == 0) return error.DaemonUnavailable;
                offset += rc;
            },
            else => return error.DaemonUnavailable,
        }
    }
}

pub fn sendCommand(
    io: std.Io,
    gpa: std.mem.Allocator,
    socket_path: []const u8,
    request_line: []const u8,
) ![]u8 {
    _ = io;
    if (socket_path.len == 0 or socket_path.len > 107) return error.DaemonUnavailable;

    const src = std.os.linux.socket(
        std.os.linux.AF.UNIX,
        std.os.linux.SOCK.STREAM | std.os.linux.SOCK.CLOEXEC,
        0,
    );
    if (std.os.linux.errno(src) != .SUCCESS) return error.DaemonUnavailable;
    const fd: std.os.linux.fd_t = @intCast(src);
    defer _ = std.os.linux.close(fd);

    var addr = SockAddrUn{
        .family = std.os.linux.AF.UNIX,
        .path = @splat(0),
    };
    @memcpy(addr.path[0..socket_path.len], socket_path);

    while (true) {
        const crc = std.os.linux.connect(fd, @ptrCast(&addr), @intCast(2 + socket_path.len + 1));
        switch (std.os.linux.errno(crc)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.DaemonUnavailable,
        }
    }

    writeAllFd(fd, request_line) catch return error.DaemonUnavailable;
    writeAllFd(fd, "\n") catch return error.DaemonUnavailable;

    const buf = try gpa.alloc(u8, max_response_bytes + 1);
    defer gpa.free(buf);

    // The control server closes the connection after writing one response;
    // read until EOF so multi-line text replies are not truncated at the first
    // newline.
    var len: usize = 0;
    while (true) {
        if (len == buf.len) return error.ResponseTooLarge;
        const rrc = std.os.linux.read(fd, buf.ptr + len, buf.len - len);
        switch (std.os.linux.errno(rrc)) {
            .INTR => continue,
            .SUCCESS => {
                if (rrc == 0) break;
                len += rrc;
                if (len > max_response_bytes) return error.ResponseTooLarge;
            },
            else => return error.DaemonUnavailable,
        }
    }

    var end = len;
    while (end > 0 and (buf[end - 1] == '\r' or buf[end - 1] == '\n')) end -= 1;

    return try gpa.dupe(u8, buf[0..end]);
}

fn expectParseError(args: []const []const u8, expected: anyerror) !void {
    if (parseArgs(std.testing.allocator, args)) |_| {
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqual(expected, err);
    }
}

fn expectParsed(
    args: []const []const u8,
    tag: std.meta.Tag(Command),
    config_path: []const u8,
    json_flag: bool,
) !Parsed {
    const parsed = try parseArgs(std.testing.allocator, args);
    try std.testing.expectEqual(tag, std.meta.activeTag(parsed.command));
    try std.testing.expectEqualStrings(config_path, parsed.config_path);
    try std.testing.expectEqual(json_flag, parsed.json);
    return parsed;
}

test "appliance cli: parses commands, options, and usage errors" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const default_cfg = "/etc/lto_charm/config.toml";

    // Options may appear before or after the command and arguments.
    {
        const parsed = try expectParsed(
            &.{ "--config", "/tmp/c.toml", "--json", "status" },
            .status,
            "/tmp/c.toml",
            true,
        );
        switch (parsed.command) {
            .status => {},
            else => return error.TestExpectedError,
        }
    }
    {
        const parsed = try expectParsed(
            &.{ "status", "--config", "/tmp/c.toml", "--json" },
            .status,
            "/tmp/c.toml",
            true,
        );
        switch (parsed.command) {
            .status => {},
            else => return error.TestExpectedError,
        }
    }
    {
        const parsed = try expectParsed(
            &.{ "--json", "inventory", "--config", "/tmp/c.toml" },
            .inventory,
            "/tmp/c.toml",
            true,
        );
        switch (parsed.command) {
            .inventory => {},
            else => return error.TestExpectedError,
        }
    }

    // Basic commands and defaults.
    {
        const parsed = try parseArgs(alloc, &.{"tapes"});
        try std.testing.expectEqual(std.meta.Tag(Command).tapes, std.meta.activeTag(parsed.command));
        try std.testing.expectEqualStrings(default_cfg, parsed.config_path);
        try std.testing.expect(!parsed.json);
    }

    // Tape init/erase.
    {
        const parsed = try expectParsed(
            &.{ "tape", "init", "T1" },
            .tape_init,
            default_cfg,
            false,
        );
        switch (parsed.command) {
            .tape_init => |barcode| try std.testing.expectEqualStrings("T1", barcode),
            else => return error.TestExpectedError,
        }
    }
    {
        const parsed = try expectParsed(
            &.{ "tape", "erase", "T2" },
            .tape_init,
            default_cfg,
            false,
        );
        switch (parsed.command) {
            .tape_init => |barcode| try std.testing.expectEqualStrings("T2", barcode),
            else => return error.TestExpectedError,
        }
    }

    // Import/export slots.
    {
        const parsed = try expectParsed(
            &.{ "import", "2" },
            .import_slot,
            default_cfg,
            false,
        );
        switch (parsed.command) {
            .import_slot => |slot| try std.testing.expectEqual(@as(u32, 2), slot),
            else => return error.TestExpectedError,
        }
    }
    {
        const parsed = try expectParsed(
            &.{ "export", "4294967295" },
            .export_slot,
            default_cfg,
            false,
        );
        switch (parsed.command) {
            .export_slot => |slot| try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), slot),
            else => return error.TestExpectedError,
        }
    }

    // Seal.
    {
        const parsed = try expectParsed(&.{"seal"}, .seal, default_cfg, false);
        switch (parsed.command) {
            .seal => |mode| try std.testing.expectEqualStrings("pressure", mode),
            else => return error.TestExpectedError,
        }
    }
    {
        const parsed = try expectParsed(&.{ "seal", "pressure" }, .seal, default_cfg, false);
        switch (parsed.command) {
            .seal => |mode| try std.testing.expectEqualStrings("pressure", mode),
            else => return error.TestExpectedError,
        }
    }
    {
        const parsed = try expectParsed(&.{ "seal", "idle" }, .seal, default_cfg, false);
        switch (parsed.command) {
            .seal => |mode| try std.testing.expectEqualStrings("idle", mode),
            else => return error.TestExpectedError,
        }
    }

    // Reclaim.
    {
        const parsed = try expectParsed(&.{"reclaim"}, .reclaim, default_cfg, false);
        switch (parsed.command) {
            .reclaim => |id| try std.testing.expect(id == null),
            else => return error.TestExpectedError,
        }
    }
    {
        const parsed = try expectParsed(&.{ "reclaim", "42" }, .reclaim, default_cfg, false);
        switch (parsed.command) {
            .reclaim => |id| try std.testing.expectEqual(@as(?u64, 42), id),
            else => return error.TestExpectedError,
        }
    }

    // Pause/resume.
    {
        const parsed = try expectParsed(&.{"pause"}, .pause, default_cfg, false);
        switch (parsed.command) {
            .pause => {},
            else => return error.TestExpectedError,
        }
    }
    {
        const parsed = try expectParsed(&.{"resume"}, .@"resume", default_cfg, false);
        switch (parsed.command) {
            .@"resume" => {},
            else => return error.TestExpectedError,
        }
    }

    // Config subcommands.
    {
        const parsed = try expectParsed(&.{ "config", "check" }, .config_check, default_cfg, false);
        switch (parsed.command) {
            .config_check => {},
            else => return error.TestExpectedError,
        }
    }
    {
        const fields = [_][]const u8{
            "mount_point",
            "state_dir",
            "staging_dir",
            "index_path",
            "control_socket",
            "log_file",
            "emulator_dir",
            "web_bind",
            "web_port",
            "backend",
            "nfs_enabled",
            "samba_enabled",
        };
        for (fields) |field| {
            const args = [_][]const u8{ "config", "get", field };
            const parsed = try expectParsed(&args, .config_get, default_cfg, false);
            switch (parsed.command) {
                .config_get => |got| try std.testing.expectEqualStrings(field, got),
                else => return error.TestExpectedError,
            }
        }
    }
    {
        const parsed = try expectParsed(
            &.{ "config", "shares", "nfs" },
            .config_shares,
            default_cfg,
            false,
        );
        switch (parsed.command) {
            .config_shares => |format| try std.testing.expectEqualStrings("nfs", format),
            else => return error.TestExpectedError,
        }
    }
    {
        const parsed = try expectParsed(
            &.{ "config", "shares", "samba" },
            .config_shares,
            default_cfg,
            false,
        );
        switch (parsed.command) {
            .config_shares => |format| try std.testing.expectEqualStrings("samba", format),
            else => return error.TestExpectedError,
        }
    }

    // Help variants.
    {
        const parsed = try expectParsed(&.{"help"}, .help, default_cfg, false);
        switch (parsed.command) {
            .help => {},
            else => return error.TestExpectedError,
        }
    }
    {
        const parsed = try parseArgs(alloc, &.{});
        try std.testing.expectEqual(std.meta.Tag(Command).help, std.meta.activeTag(parsed.command));
    }
    {
        const parsed = try parseArgs(alloc, &.{"--help"});
        try std.testing.expectEqual(std.meta.Tag(Command).help, std.meta.activeTag(parsed.command));
    }
    {
        const parsed = try parseArgs(alloc, &.{"-h"});
        try std.testing.expectEqual(std.meta.Tag(Command).help, std.meta.activeTag(parsed.command));
    }
    {
        const parsed = try parseArgs(alloc, &.{ "status", "--help" });
        try std.testing.expectEqual(std.meta.Tag(Command).help, std.meta.activeTag(parsed.command));
    }

    // Usage errors.
    try expectParseError(&.{"bogus"}, error.UnknownCommand);
    try expectParseError(&.{ "tape", "bogus" }, error.UnknownCommand);
    try expectParseError(&.{ "config", "bogus" }, error.UnknownCommand);
    try expectParseError(&.{ "--bogus", "status" }, error.InvalidArguments);
    try expectParseError(&.{"--"}, error.InvalidArguments);
    try expectParseError(&.{"--config"}, error.InvalidArguments);
    try expectParseError(&.{ "status", "--config" }, error.InvalidArguments);
    try expectParseError(&.{ "status", "extra" }, error.InvalidArguments);
    try expectParseError(&.{"tape"}, error.InvalidArguments);
    try expectParseError(&.{ "tape", "init" }, error.InvalidArguments);
    try expectParseError(&.{ "tape", "init", "" }, error.InvalidArguments);
    try expectParseError(&.{ "tape", "init", "T1", "extra" }, error.InvalidArguments);
    try expectParseError(&.{ "tape", "erase" }, error.InvalidArguments);
    try expectParseError(&.{"import"}, error.InvalidArguments);
    try expectParseError(&.{ "import", "0" }, error.InvalidArguments);
    try expectParseError(&.{ "import", "abc" }, error.InvalidArguments);
    try expectParseError(&.{ "import", "-1" }, error.InvalidArguments);
    try expectParseError(&.{ "import", "4294967296" }, error.InvalidArguments);
    try expectParseError(&.{ "import", "1", "extra" }, error.InvalidArguments);
    try expectParseError(&.{ "export", "0" }, error.InvalidArguments);
    try expectParseError(&.{ "export", "abc" }, error.InvalidArguments);
    try expectParseError(&.{ "export", "4294967296" }, error.InvalidArguments);
    try expectParseError(&.{ "seal", "bogus" }, error.InvalidArguments);
    try expectParseError(&.{ "seal", "pressure", "extra" }, error.InvalidArguments);
    try expectParseError(&.{ "reclaim", "0" }, error.InvalidArguments);
    try expectParseError(&.{ "reclaim", "abc" }, error.InvalidArguments);
    try expectParseError(&.{ "reclaim", "1", "2" }, error.InvalidArguments);
    try expectParseError(&.{ "pause", "extra" }, error.InvalidArguments);
    try expectParseError(&.{ "resume", "extra" }, error.InvalidArguments);
    try expectParseError(&.{"config"}, error.InvalidArguments);
    try expectParseError(&.{ "config", "check", "extra" }, error.InvalidArguments);
    try expectParseError(&.{ "config", "shares" }, error.InvalidArguments);
    try expectParseError(&.{ "config", "shares", "other" }, error.InvalidArguments);
    try expectParseError(&.{ "config", "get" }, error.InvalidArguments);
    try expectParseError(&.{ "config", "get", "unknown_field" }, error.InvalidArguments);
    try expectParseError(&.{ "config", "get", "staging_dir", "extra" }, error.InvalidArguments);

    // Parse errors map to exit code 2 and stderr through run.
    {
        var res = try run(io, alloc, &.{ "--bogus", "status" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 2), res.exit_code);
        try std.testing.expect(res.stderr.len > 0);
        try std.testing.expectEqual(@as(usize, 0), res.stdout.len);
    }
    {
        var res = try run(io, alloc, &.{"bogus"});
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 2), res.exit_code);
        try std.testing.expect(res.stderr.len > 0);
    }
    {
        var res = try run(io, alloc, &.{});
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        try std.testing.expect(std.mem.startsWith(u8, res.stdout, "usage: ltocharm [--config PATH] [--json] <command> [args...]"));
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "  tape init <barcode>\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "  config shares <nfs|samba>\n") != null);
        try std.testing.expectEqual(@as(usize, 0), res.stderr.len);
    }
}

test "appliance cli: config check, get, and shares run offline" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(io, "state", .default_dir);
    try tmp.dir.createDir(io, "staging", .default_dir);
    try tmp.dir.createDir(io, "mount", .default_dir);
    try tmp.dir.createDir(io, "emulator", .default_dir);

    const state_dir = try test_support.tmpPath(alloc, &tmp, "state");
    defer alloc.free(state_dir);
    const staging_dir = try test_support.tmpPath(alloc, &tmp, "staging");
    defer alloc.free(staging_dir);
    const mount_point = try test_support.tmpPath(alloc, &tmp, "mount");
    defer alloc.free(mount_point);
    const emulator_dir = try test_support.tmpPath(alloc, &tmp, "emulator");
    defer alloc.free(emulator_dir);

    const cfg_text = try std.fmt.allocPrint(
        alloc,
        \\[paths]
        \\mount_point = "{s}"
        \\state_dir = "{s}"
        \\staging_dir = "{s}"
        \\
        \\[tape]
        \\backend = "emulator"
        \\emulator_dir = "{s}"
        \\slots = ["T1"]
        \\tape_capacity_bytes = 8388608
        \\
        \\[shares]
        \\nfs_enabled = true
        \\samba_enabled = false
        \\
        \\[web]
        \\port = 9090
        \\
    ,
        .{ mount_point, state_dir, staging_dir, emulator_dir },
    );
    defer alloc.free(cfg_text);
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = cfg_text });
    const cfg_path = try test_support.tmpPath(alloc, &tmp, "config.toml");
    defer alloc.free(cfg_path);

    // config check in text mode.
    {
        var res = try run(io, alloc, &.{ "--config", cfg_path, "config", "check" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        const expected = try std.fmt.allocPrint(alloc, "config ok: {s}\n", .{cfg_path});
        defer alloc.free(expected);
        try std.testing.expect(std.mem.startsWith(u8, res.stdout, "config ok:"));
        try std.testing.expectEqualStrings(expected, res.stdout);
        try std.testing.expectEqual(@as(usize, 0), res.stderr.len);
    }

    // config check in JSON mode.
    {
        var res = try run(io, alloc, &.{ "--config", cfg_path, "--json", "config", "check" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        const expected = try std.fmt.allocPrint(alloc, "{{\"ok\":true,\"config\":\"{s}\"}}\n", .{cfg_path});
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, res.stdout);
        try std.testing.expectEqual(@as(usize, 0), res.stderr.len);
    }

    // Invalid config parse reports the line number.
    {
        const bad_text = "[paths]\nmount_point = 5\n";
        try tmp.dir.writeFile(io, .{ .sub_path = "bad.toml", .data = bad_text });
        const bad_path = try test_support.tmpPath(alloc, &tmp, "bad.toml");
        defer alloc.free(bad_path);
        var res = try run(io, alloc, &.{ "--config", bad_path, "config", "check" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 1), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stderr, "config error at line") != null);
        try std.testing.expectEqual(@as(usize, 0), res.stdout.len);
    }

    // Missing config file reports a config error.
    {
        const missing_path = try test_support.tmpPath(alloc, &tmp, "does-not-exist.toml");
        defer alloc.free(missing_path);
        var res = try run(io, alloc, &.{ "--config", missing_path, "config", "check" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 1), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stderr, "config error:") != null);
    }

    // Config path check failure reports config error.
    {
        const missing_staging = try test_support.tmpPath(alloc, &tmp, "missing_staging");
        defer alloc.free(missing_staging);
        const missing_text = try std.fmt.allocPrint(
            alloc,
            \\[paths]
            \\mount_point = "{s}"
            \\state_dir = "{s}"
            \\staging_dir = "{s}"
            \\
        ,
            .{ mount_point, state_dir, missing_staging },
        );
        defer alloc.free(missing_text);
        try tmp.dir.writeFile(io, .{ .sub_path = "missing.toml", .data = missing_text });
        const missing_cfg = try test_support.tmpPath(alloc, &tmp, "missing.toml");
        defer alloc.free(missing_cfg);
        var res = try run(io, alloc, &.{ "--config", missing_cfg, "config", "check" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 1), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stderr, "config error: StagingUnavailable") != null);
        try std.testing.expectEqual(@as(usize, 0), res.stdout.len);
    }

    // config get text and JSON.
    {
        var res = try run(io, alloc, &.{ "--config", cfg_path, "config", "get", "staging_dir" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        const expected = try std.fmt.allocPrint(alloc, "{s}\n", .{staging_dir});
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, res.stdout);
    }
    {
        var res = try run(io, alloc, &.{ "--config", cfg_path, "--json", "config", "get", "mount_point" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        const expected = try std.fmt.allocPrint(alloc, "{{\"ok\":true,\"field\":\"mount_point\",\"value\":\"{s}\"}}\n", .{mount_point});
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, res.stdout);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "\"value\":\"") != null);
    }
    {
        var res = try run(io, alloc, &.{ "--config", cfg_path, "config", "get", "nfs_enabled" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        try std.testing.expectEqualStrings("true\n", res.stdout);
    }
    {
        var res = try run(io, alloc, &.{ "--config", cfg_path, "config", "get", "samba_enabled" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        try std.testing.expectEqualStrings("false\n", res.stdout);
    }
    {
        var res = try run(io, alloc, &.{ "--config", cfg_path, "config", "get", "web_port" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        try std.testing.expectEqualStrings("9090\n", res.stdout);
    }
    {
        var res = try run(io, alloc, &.{ "--config", cfg_path, "config", "get", "backend" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        try std.testing.expectEqualStrings("emulator\n", res.stdout);
    }

    // config shares text and JSON.
    {
        var res = try run(io, alloc, &.{ "--config", cfg_path, "config", "shares", "nfs" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        try std.testing.expect(std.mem.startsWith(u8, res.stdout, "# Generated by lto_charm; do not edit by hand.\n"));
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, mount_point) != null);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "*(") != null);
        try std.testing.expectEqual(@as(usize, 0), res.stderr.len);
    }
    {
        var res = try run(io, alloc, &.{ "--config", cfg_path, "--json", "config", "shares", "samba" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "{\"ok\":true,\"format\":\"samba\",\"content\":\"") == 0);
        // The content's trailing newline must be JSON-escaped, not a raw newline.
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "\\n\"}") != null);
        try std.testing.expect(std.mem.endsWith(u8, res.stdout, "}\n"));
        try std.testing.expectEqual(res.stdout.len - 1, std.mem.indexOfScalar(u8, res.stdout, '\n').?);
        try std.testing.expectEqual(@as(usize, 0), res.stderr.len);
    }
}

fn testServeLoop(
    server: *control_mod.ControlServer,
    api: *api_mod.Api,
    stop: *std.atomic.Value(bool),
) void {
    while (!stop.load(.acquire)) {
        _ = server.serveOnce(api, 50, 1000) catch {};
    }
}

test "appliance cli: socket commands talk to the control server" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const socket_path = try std.fmt.allocPrint(
        alloc,
        "/tmp/lto-charm-cli-{d}.sock",
        .{std.os.linux.getpid()},
    );
    defer alloc.free(socket_path);
    std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    const state_dir = try test_support.tmpPath(alloc, &tmp, "state");
    defer alloc.free(state_dir);
    const staging_dir = try test_support.tmpPath(alloc, &tmp, "staging");
    defer alloc.free(staging_dir);
    const mount_point = try test_support.tmpPath(alloc, &tmp, "mount");
    defer alloc.free(mount_point);
    const emulator_dir = try test_support.tmpPath(alloc, &tmp, "emulator");
    defer alloc.free(emulator_dir);

    const cfg_text = try std.fmt.allocPrint(
        alloc,
        \\[paths]
        \\mount_point = "{s}"
        \\state_dir = "{s}"
        \\staging_dir = "{s}"
        \\control_socket = "{s}"
        \\
        \\[tape]
        \\backend = "emulator"
        \\emulator_dir = "{s}"
        \\slots = ["T1"]
        \\tape_capacity_bytes = 8388608
        \\
    ,
        .{ mount_point, state_dir, staging_dir, socket_path, emulator_dir },
    );
    defer alloc.free(cfg_text);
    try tmp.dir.writeFile(io, .{ .sub_path = "cli.toml", .data = cfg_text });
    const cfg_path = try test_support.tmpPath(alloc, &tmp, "cli.toml");
    defer alloc.free(cfg_path);

    const slots = [_]?[]const u8{"T1"};
    var env = try test_support.TapeEnv.init(1_000, &slots, 8 * 1024 * 1024, .{});
    defer env.deinit();

    var fs = Fs.init(alloc, &env.core);
    defer fs.deinit();

    var state = api_mod.RuntimeState{ .started_ns = 1_000 };
    var api = api_mod.Api{
        .gpa = alloc,
        .io = io,
        .core = &env.core,
        .fs = &fs,
        .backend = env.emulator.backend(),
        .admin = null,
        .state = &state,
        .logger = null,
        .maintenance_interval_ms = 5000,
    };

    var server = try control_mod.ControlServer.init(io, alloc, socket_path);
    var server_live = true;
    defer if (server_live) server.deinit();

    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, testServeLoop, .{ &server, &api, &stop });
    var thread_live = true;
    defer if (thread_live) {
        stop.store(true, .release);
        thread.join();
    };

    // status JSON.
    {
        var res = try run(io, alloc, &.{ "--config", cfg_path, "--json", "status" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "\"ok\":true") != null);
        try std.testing.expectEqual(@as(usize, 0), res.stderr.len);
    }

    // pause JSON.
    {
        var res = try run(io, alloc, &.{ "--config", cfg_path, "--json", "pause" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "\"ok\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "\"paused\":true") != null);
    }

    // status text reflects paused state and returns the full multi-line response.
    {
        var res = try run(io, alloc, &.{ "--config", cfg_path, "status" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "paused=true") != null);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "staging: used_bytes=") != null);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "drive:") != null);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "capacity:") != null);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "slots: 1") != null);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "tapes: 1") != null);
    }

    // tapes text returns the full multi-line response, not just its header.
    {
        var res = try run(io, alloc, &.{ "--config", cfg_path, "tapes" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "tapes: 1") != null);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "barcode=T1") != null);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "state=unformatted") != null);
    }

    // resume text.
    {
        var res = try run(io, alloc, &.{ "--config", cfg_path, "resume" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "resumed") != null);
        try std.testing.expectEqual(@as(usize, 0), res.stderr.len);
    }

    // import text reports unsupported backend on stderr.
    {
        var res = try run(io, alloc, &.{ "--config", cfg_path, "import", "1" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 1), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stderr, "error: operation not supported by this backend") != null);
        try std.testing.expectEqual(@as(usize, 0), res.stdout.len);
    }

    // import JSON reports ok:false on stdout with exit 1.
    {
        var res = try run(io, alloc, &.{ "--config", cfg_path, "--json", "import", "1" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 1), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "\"ok\":false") != null);
        try std.testing.expectEqual(@as(usize, 0), res.stderr.len);
    }

    // sendCommand to a nonexistent socket fails as daemon unavailable.
    {
        const missing = try std.fmt.allocPrint(
            alloc,
            "/tmp/lto-charm-cli-{d}-missing.sock",
            .{std.os.linux.getpid()},
        );
        defer alloc.free(missing);
        std.Io.Dir.deleteFileAbsolute(io, missing) catch {};
        try std.testing.expectError(
            error.DaemonUnavailable,
            sendCommand(io, alloc, missing, "status text"),
        );
    }

    stop.store(true, .release);
    thread.join();
    thread_live = false;
    server.deinit();
    server_live = false;

    // After the server is gone, running a socket command reports daemon unavailable.
    {
        var res = try run(io, alloc, &.{ "--config", cfg_path, "status" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 1), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stderr, "error: daemon unavailable") != null);
        try std.testing.expectEqual(@as(usize, 0), res.stdout.len);
    }
}
