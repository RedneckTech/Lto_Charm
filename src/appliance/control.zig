const std = @import("std");
const api_mod = @import("api.zig");
const test_support = @import("../test_support.zig");
const Fs = @import("../fuse/fs.zig").Fs;

const SockAddrUn = extern struct {
    family: u16,
    path: [108]u8,
};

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

        var buf: [4096]u8 = undefined;
        var used: usize = 0;
        while (used < buf.len) {
            const rrc = std.os.linux.read(conn_fd, buf[used..].ptr, buf.len - used);
            switch (std.os.linux.errno(rrc)) {
                .INTR => continue,
                .SUCCESS => {
                    if (rrc == 0) break;
                    used += rrc;
                    if (std.mem.indexOfScalar(u8, buf[0..used], '\n') != null) break;
                },
                else => break,
            }
        }

        const line = if (std.mem.indexOfScalar(u8, buf[0..used], '\n')) |newline|
            buf[0..newline]
        else
            buf[0..used];

        if (line.len > 1024) {
            _ = writeAll(conn_fd, "error: request too long\n");
            return true;
        }

        const reply = api.handleLine(self.gpa, line, now_ns) catch {
            _ = writeAll(conn_fd, "error: out of memory\n");
            return true;
        };
        defer self.gpa.free(reply);

        _ = writeAll(conn_fd, reply);
        _ = writeAll(conn_fd, "\n");
        return true;
    }
};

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
