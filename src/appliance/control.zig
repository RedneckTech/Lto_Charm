const std = @import("std");
const api_mod = @import("api.zig");
const test_support = @import("../test_support.zig");
const Fs = @import("../fuse/fs.zig").Fs;

const SockAddrUn = extern struct {
    family: u16,
    path: [108]u8,
};

const control_io_deadline_ns: i64 = 500 * 1_000_000;

fn monoNowNs(io: std.Io) i64 {
    return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
}

fn remainingMs(deadline_ns: i64, io: std.Io) ?i32 {
    const remaining = deadline_ns - monoNowNs(io);
    if (remaining <= 0) return null;
    const ms = @divTrunc(remaining + 999_999, 1_000_000);
    return @intCast(@min(ms, @as(i64, std.math.maxInt(i32))));
}

pub const ControlServer = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    socket_path: []u8,
    fd: std.os.linux.fd_t,

    pub fn init(io: std.Io, gpa: std.mem.Allocator, socket_path: []const u8) !ControlServer {
        if (socket_path.len == 0 or socket_path.len > 107) return error.NameTooLong;

        const src = std.os.linux.socket(
            std.os.linux.AF.UNIX,
            std.os.linux.SOCK.STREAM | std.os.linux.SOCK.CLOEXEC,
            0,
        );
        if (std.os.linux.errno(src) != .SUCCESS) return error.SocketFailed;
        const fd: std.os.linux.fd_t = @intCast(src);
        errdefer _ = std.os.linux.close(fd);

        const path_copy = try gpa.dupe(u8, socket_path);
        errdefer gpa.free(path_copy);

        var addr = SockAddrUn{
            .family = std.os.linux.AF.UNIX,
            .path = @splat(0),
        };
        @memcpy(addr.path[0..socket_path.len], socket_path);

        const brc = std.os.linux.bind(fd, @ptrCast(&addr), @intCast(2 + socket_path.len + 1));
        switch (std.os.linux.errno(brc)) {
            .SUCCESS => {},
            .ADDRINUSE => return error.AddressInUse,
            else => return error.BindFailed,
        }

        const lrc = std.os.linux.listen(fd, 16);
        if (std.os.linux.errno(lrc) != .SUCCESS) return error.ListenFailed;

        return .{
            .io = io,
            .gpa = gpa,
            .socket_path = path_copy,
            .fd = fd,
        };
    }

    pub fn deinit(self: *ControlServer) void {
        _ = std.os.linux.close(self.fd);
        std.Io.Dir.deleteFileAbsolute(self.io, self.socket_path) catch {};
        self.gpa.free(self.socket_path);
    }

    pub fn serveOnce(self: *ControlServer, api: *api_mod.Api, timeout_ms: i32, now_ns: i64) !bool {
        var pfd = [1]std.os.linux.pollfd{.{
            .fd = self.fd,
            .events = std.os.linux.POLL.IN,
            .revents = 0,
        }};
        const prc = std.os.linux.poll(&pfd, 1, timeout_ms);
        switch (std.os.linux.errno(prc)) {
            .INTR => return false,
            .SUCCESS => {},
            else => return error.PollFailed,
        }
        if ((pfd[0].revents & (std.os.linux.POLL.IN | std.os.linux.POLL.HUP | std.os.linux.POLL.ERR)) == 0) {
            return false;
        }

        const arc = std.os.linux.accept4(self.fd, null, null, std.os.linux.SOCK.CLOEXEC);
        switch (std.os.linux.errno(arc)) {
            .SUCCESS => {},
            .INTR, .AGAIN => return false,
            else => return error.AcceptFailed,
        }
        const conn_fd: std.os.linux.fd_t = @intCast(arc);
        defer _ = std.os.linux.close(conn_fd);

        const deadline = monoNowNs(self.io) + control_io_deadline_ns;
        var buf: [4096]u8 = undefined;
        var used: usize = 0;
        var complete = false;
        while (used < buf.len) {
            const ms = remainingMs(deadline, self.io) orelse break;
            var rpfd = [1]std.os.linux.pollfd{.{
                .fd = conn_fd,
                .events = std.os.linux.POLL.IN,
                .revents = 0,
            }};
            const rprc = std.os.linux.poll(&rpfd, 1, ms);
            switch (std.os.linux.errno(rprc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => break,
            }
            if (rprc == 0) break;
            if ((rpfd[0].revents & (std.os.linux.POLL.IN | std.os.linux.POLL.HUP | std.os.linux.POLL.ERR)) == 0) {
                continue;
            }
            const rrc = std.os.linux.read(conn_fd, buf[used..].ptr, buf.len - used);
            switch (std.os.linux.errno(rrc)) {
                .INTR => continue,
                .SUCCESS => {
                    if (rrc == 0) break;
                    used += rrc;
                    if (std.mem.indexOfScalar(u8, buf[0..used], '\n') != null) {
                        complete = true;
                        break;
                    }
                },
                .AGAIN => continue,
                else => break,
            }
        }

        const reply_deadline = monoNowNs(self.io) + control_io_deadline_ns;
        if (!complete) {
            const msg = if (used == buf.len) "error: request too long\n" else "error: incomplete request\n";
            _ = writeAllBounded(self.io, conn_fd, msg, reply_deadline);
            return true;
        }

        const line = if (std.mem.indexOfScalar(u8, buf[0..used], '\n')) |newline|
            buf[0..newline]
        else
            buf[0..used];

        if (line.len > 1024) {
            _ = writeAllBounded(self.io, conn_fd, "error: request too long\n", reply_deadline);
            return true;
        }

        const reply = api.handleLine(self.gpa, line, now_ns) catch {
            _ = writeAllBounded(self.io, conn_fd, "error: out of memory\n", reply_deadline);
            return true;
        };
        defer self.gpa.free(reply);

        _ = writeAllBounded(self.io, conn_fd, reply, reply_deadline);
        _ = writeAllBounded(self.io, conn_fd, "\n", reply_deadline);
        return true;
    }
};

fn writeAllBounded(io: std.Io, fd: std.os.linux.fd_t, data: []const u8, deadline_ns: i64) bool {
    var offset: usize = 0;
    while (offset < data.len) {
        const ms = remainingMs(deadline_ns, io) orelse return false;
        var pfd = [1]std.os.linux.pollfd{.{
            .fd = fd,
            .events = std.os.linux.POLL.OUT,
            .revents = 0,
        }};
        const prc = std.os.linux.poll(&pfd, 1, ms);
        switch (std.os.linux.errno(prc)) {
            .INTR => continue,
            .SUCCESS => {},
            else => return false,
        }
        if (prc == 0 or (pfd[0].revents & std.os.linux.POLL.OUT) == 0) return false;
        const rc = std.os.linux.sendto(
            fd,
            data.ptr + offset,
            data.len - offset,
            std.os.linux.MSG.DONTWAIT,
            null,
            0,
        );
        switch (std.os.linux.errno(rc)) {
            .INTR, .AGAIN => continue,
            .SUCCESS => {
                if (rc == 0) return false;
                offset += rc;
            },
            else => return false,
        }
    }
    return true;
}

fn writeAll(fd: std.os.linux.fd_t, data: []const u8) bool {
    var offset: usize = 0;
    while (offset < data.len) {
        const rc = std.os.linux.write(fd, data.ptr + offset, data.len - offset);
        switch (std.os.linux.errno(rc)) {
            .INTR => continue,
            .SUCCESS => {
                if (rc == 0) return false;
                offset += rc;
            },
            else => return false,
        }
    }
    return true;
}

fn connectUnix(path: []const u8) !std.os.linux.fd_t {
    const rc = std.os.linux.socket(
        std.os.linux.AF.UNIX,
        std.os.linux.SOCK.STREAM | std.os.linux.SOCK.CLOEXEC,
        0,
    );
    if (std.os.linux.errno(rc) != .SUCCESS) return error.SocketFailed;
    const fd: std.os.linux.fd_t = @intCast(rc);
    errdefer _ = std.os.linux.close(fd);

    var addr = SockAddrUn{ .family = std.os.linux.AF.UNIX, .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    const crc = std.os.linux.connect(
        fd,
        @ptrCast(&addr),
        @intCast(2 + path.len + 1),
    );
    if (std.os.linux.errno(crc) != .SUCCESS) return error.ConnectFailed;
    return fd;
}

fn sendRequest(path: []const u8, msg: []const u8, out: []u8) ![]u8 {
    const fd = try connectUnix(path);
    defer _ = std.os.linux.close(fd);

    var off: usize = 0;
    while (off < msg.len) {
        const rc = std.os.linux.write(fd, msg.ptr + off, msg.len - off);
        switch (std.os.linux.errno(rc)) {
            .INTR => continue,
            .SUCCESS => {
                if (rc == 0) return error.WriteFailed;
                off += rc;
            },
            else => return error.WriteFailed,
        }
    }

    var len: usize = 0;
    while (len < out.len) {
        const rc = std.os.linux.read(fd, out.ptr + len, out.len - len);
        switch (std.os.linux.errno(rc)) {
            .INTR => continue,
            .SUCCESS => {
                if (rc == 0) break;
                len += rc;
            },
            else => return error.ReadFailed,
        }
    }
    return out[0..len];
}

fn serveLoop(server: *ControlServer, api: *api_mod.Api, stop: *std.atomic.Value(bool)) void {
    while (!stop.load(.acquire)) {
        _ = server.serveOnce(api, 50, 1000) catch {};
    }
}

test "appliance control: serves JSON and text requests and cleans up socket" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const path = try std.fmt.allocPrint(
        alloc,
        "/tmp/lto-charm-test-{d}-control.sock",
        .{std.os.linux.getpid()},
    );
    defer alloc.free(path);
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const slots = [_]?[]const u8{"T1"};
    var env = try test_support.TapeEnv.init(1_000, &slots, 8 * 1024 * 1024, .{});
    defer env.deinit();

    var fs = Fs.init(alloc, &env.core);
    defer fs.deinit();

    var state = api_mod.RuntimeState{ .started_ns = 1000 };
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

    var server = try ControlServer.init(io, alloc, path);
    var server_live = true;
    defer if (server_live) server.deinit();

    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveLoop, .{ &server, &api, &stop });
    var thread_live = true;
    defer if (thread_live) {
        stop.store(true, .release);
        thread.join();
    };

    var buf: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(
        "{\"ok\":true}\n",
        try sendRequest(path, "ping json\n", &buf),
    );
    const status = try sendRequest(path, "status text\n", &buf);
    try std.testing.expect(std.mem.startsWith(u8, status, "daemon: ok paused=false"));
    try std.testing.expectEqualStrings(
        "error: unknown command\n",
        try sendRequest(path, "bogus\n", &buf),
    );

    {
        var big: [1100]u8 = undefined;
        @memset(&big, 'x');
        big[big.len - 1] = '\n';
        try std.testing.expectEqualStrings(
            "error: request too long\n",
            try sendRequest(path, &big, &buf),
        );
    }

    stop.store(true, .release);
    thread.join();
    thread_live = false;

    server.deinit();
    server_live = false;
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openFileAbsolute(io, path, .{}),
    );

    var again = try ControlServer.init(io, alloc, path);
    again.deinit();
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openFileAbsolute(io, path, .{}),
    );
}

fn testReadToEof(fd: std.os.linux.fd_t, out: []u8) ![]u8 {
    var used: usize = 0;
    while (used < out.len) {
        const rc = std.os.linux.read(fd, out.ptr + used, out.len - used);
        switch (std.os.linux.errno(rc)) {
            .INTR => continue,
            .SUCCESS => {
                if (rc == 0) break;
                used += rc;
            },
            else => return error.ReadFailed,
        }
    }
    return out[0..used];
}

test "appliance control: idle and slow clients are bounded and do not execute partial commands" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const path = try std.fmt.allocPrint(alloc, "/tmp/lto-charm-test-{d}-control-io.sock", .{std.os.linux.getpid()});
    defer alloc.free(path);
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const slots = [_]?[]const u8{"T1"};
    var env = try test_support.TapeEnv.init(1_000, &slots, 8 * 1024 * 1024, .{});
    defer env.deinit();
    var fs = Fs.init(alloc, &env.core);
    defer fs.deinit();
    var state = api_mod.RuntimeState{ .started_ns = 1000 };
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
    var server = try ControlServer.init(io, alloc, path);
    defer server.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveLoop, .{ &server, &api, &stop });
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };

    var buf: [8192]u8 = undefined;

    // Idle client: accepted but sends nothing. A subsequent status request must
    // still complete after the bounded deadline.
    const idle_fd = try connectUnix(path);
    defer _ = std.os.linux.close(idle_fd);
    try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(100), .awake);
    const status = try sendRequest(path, "status text\n", &buf);
    try std.testing.expect(std.mem.startsWith(u8, status, "daemon: ok paused=false"));
    var idle_reply: [256]u8 = undefined;
    const idle_text = try testReadToEof(idle_fd, &idle_reply);
    try std.testing.expectEqualStrings("error: incomplete request\n", idle_text);

    // Slow but within the total deadline still completes normally.
    const slow_fd = try connectUnix(path);
    defer _ = std.os.linux.close(slow_fd);
    const part1 = "sta";
    const part2 = "tus text\n";
    var off: usize = 0;
    while (off < part1.len) {
        const rc = std.os.linux.write(slow_fd, part1.ptr + off, part1.len - off);
        if (std.os.linux.errno(rc) != .SUCCESS) return error.WriteFailed;
        off += rc;
    }
    try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(100), .awake);
    off = 0;
    while (off < part2.len) {
        const rc = std.os.linux.write(slow_fd, part2.ptr + off, part2.len - off);
        if (std.os.linux.errno(rc) != .SUCCESS) return error.WriteFailed;
        off += rc;
    }
    const slow_text = try testReadToEof(slow_fd, &idle_reply);
    try std.testing.expect(std.mem.startsWith(u8, slow_text, "daemon: ok paused=false"));

    // Partial destructive command terminated by EOF is rejected unexecuted.
    const partial_fd = try connectUnix(path);
    defer _ = std.os.linux.close(partial_fd);
    const partial = "tape-init T1";
    off = 0;
    while (off < partial.len) {
        const rc = std.os.linux.write(partial_fd, partial.ptr + off, partial.len - off);
        if (std.os.linux.errno(rc) != .SUCCESS) return error.WriteFailed;
        off += rc;
    }
    _ = std.os.linux.shutdown(partial_fd, std.os.linux.SHUT.WR);
    var partial_reply: [256]u8 = undefined;
    const partial_text = try testReadToEof(partial_fd, &partial_reply);
    try std.testing.expectEqualStrings("error: incomplete request\n", partial_text);
    fs.lockCore();
    const infos = try env.core.listTapes(alloc);
    fs.unlockCore();
    defer env.core.freeTapeInfos(alloc, infos);
    try std.testing.expectEqual(@as(usize, 1), infos.len);
    try std.testing.expectEqual(@as(u8, 1), @backingInt(infos[0].state));

    // Clean subsequent request still succeeds.
    const after = try sendRequest(path, "ping json\n", &buf);
    try std.testing.expectEqualStrings("{\"ok\":true}\n", after);

    stop.store(true, .release);
    thread.join();
    joined = true;
}

test "appliance control: bounded writes time out for non-reading clients" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var fds: [2]std.os.linux.fd_t = undefined;
    if (std.os.linux.errno(std.os.linux.socketpair(
        std.os.linux.AF.UNIX,
        std.os.linux.SOCK.STREAM | std.os.linux.SOCK.CLOEXEC,
        0,
        &fds,
    )) != .SUCCESS) return error.SocketPairFailed;
    defer _ = std.os.linux.close(fds[0]);
    defer _ = std.os.linux.close(fds[1]);

    const payload = try alloc.alloc(u8, 1024 * 1024);
    defer alloc.free(payload);
    @memset(payload, 'x');
    const start = monoNowNs(io);
    const ok = writeAllBounded(io, fds[0], payload, start + 100 * 1_000_000);
    const elapsed_ns = monoNowNs(io) - start;
    try std.testing.expect(!ok);
    try std.testing.expect(elapsed_ns < 2_000_000_000);
}
