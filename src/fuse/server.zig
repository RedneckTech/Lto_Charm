const std = @import("std");
const linux = std.os.linux;
const abi = @import("abi.zig");
const errors = @import("errors.zig");
const Fs = @import("fs.zig").Fs;
const Mount = @import("mount.zig").Mount;
const test_support = @import("../test_support.zig");

pub const Server = struct {
    gpa: std.mem.Allocator,
    fs: *Fs,
    mount: *Mount,
    workers: usize = 4,
    workers_actual: usize = 0,

    pub fn init(gpa: std.mem.Allocator, fs: *Fs, mount: *Mount, workers: usize) !Server {
        const actual = @max(workers, 1);
        return .{
            .gpa = gpa,
            .fs = fs,
            .mount = mount,
            .workers = workers,
            .workers_actual = actual,
        };
    }

    pub fn deinit(self: *Server) void {
        _ = self;
    }

    pub fn serve(self: *Server) !void {
        const worker_count = @max(self.workers, 1);
        self.workers_actual = worker_count;
        const allocator = self.gpa;

        const read_buffer = try allocator.alloc(u8, abi.MAX_REQUEST);
        defer allocator.free(read_buffer);

        var pool: Pool = .{
            .gpa = allocator,
            .io = self.mount.io,
            .fs = self.fs,
            .fd = self.mount.file.handle,
        };
        defer {
            for (pool.queue.items) |request| allocator.free(request);
            pool.queue.deinit(allocator);
        }

        const threads = try allocator.alloc(std.Thread, worker_count);
        defer allocator.free(threads);

        var spawned: usize = 0;
        var need_join = true;
        defer if (need_join) {
            pool.beginShutdown();
            for (threads[0..spawned]) |thread| thread.join();
        };

        for (0..worker_count) |i| {
            threads[i] = try std.Thread.spawn(.{}, workerMain, .{&pool});
            spawned += 1;
        }

        var loop_error: ?anyerror = null;
        while (true) {
            if (pool.stop_flag.load(.acquire)) break;

            var pfd = [1]linux.pollfd{.{
                .fd = pool.fd,
                .events = linux.POLL.IN,
                .revents = 0,
            }};
            const prc = linux.poll(&pfd, 1, 100);
            switch (linux.errno(prc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => {
                    loop_error = error.FuseReadFailed;
                    break;
                },
            }
            if ((pfd[0].revents & linux.POLL.NVAL) != 0) break;
            if ((pfd[0].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR)) == 0) continue;

            const rc = linux.read(pool.fd, read_buffer.ptr, read_buffer.len);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                .NODEV, .BADF, .INVAL => break,
                else => {
                    loop_error = error.FuseReadFailed;
                    break;
                },
            }
            const bytes_read: usize = rc;
            if (bytes_read == 0) break;

            const request = allocator.dupe(u8, read_buffer[0..bytes_read]) catch |err| {
                loop_error = err;
                break;
            };

            pool.lockQueue();
            pool.queue.append(allocator, request) catch |err| {
                pool.unlockQueue();
                allocator.free(request);
                loop_error = err;
                break;
            };
            pool.queue_cond.signal(pool.io);
            pool.unlockQueue();
        }

        pool.beginShutdown();
        self.fs.cancelAllLockWaiters();
        pool.writeReadyLockReplies() catch {};
        for (threads[0..spawned]) |thread| thread.join();
        need_join = false;
        self.fs.cancelAllLockWaiters();
        pool.writeReadyLockReplies() catch {};

        if (loop_error) |err| return err;
        if (pool.failure) |err| return err;
    }
};

const Pool = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    fs: *Fs,
    fd: linux.fd_t,
    queue: std.ArrayList([]u8) = .empty,
    queue_mutex: std.Io.Mutex = .init,
    queue_cond: std.Io.Condition = .init,
    write_mutex: std.Io.Mutex = .init,
    stopping: bool = false,
    stop_flag: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,

    fn lockQueue(self: *Pool) void {
        self.queue_mutex.lockUncancelable(self.io);
    }

    fn unlockQueue(self: *Pool) void {
        self.queue_mutex.unlock(self.io);
    }

    fn beginShutdown(self: *Pool) void {
        self.lockQueue();
        self.stopping = true;
        self.queue_cond.broadcast(self.io);
        self.unlockQueue();
    }

    fn recordFailure(self: *Pool, err: anyerror) void {
        self.lockQueue();
        if (self.failure == null) self.failure = err;
        self.stopping = true;
        self.queue_cond.broadcast(self.io);
        self.unlockQueue();
        self.stop_flag.store(true, .release);
    }

    fn writeReadyLockReplies(self: *Pool) !void {
        const replies = try self.fs.drainResolvedReplies(self.gpa);
        if (replies.len == 0) return;
        defer self.gpa.free(replies);
        self.write_mutex.lockUncancelable(self.io);
        defer self.write_mutex.unlock(self.io);
        for (replies) |r| {
            const hdr = abi.OutHeader{
                .len = @sizeOf(abi.OutHeader),
                .@"error" = r.status,
                .unique = r.unique,
            };
            try writeAll(self.fd, std.mem.asBytes(&hdr));
        }
    }
};

fn workerMain(pool: *Pool) void {
    while (true) {
        pool.lockQueue();
        while (pool.queue.items.len == 0 and !pool.stopping) {
            pool.queue_cond.waitUncancelable(pool.io, &pool.queue_mutex);
        }
        if (pool.queue.items.len == 0 and pool.stopping) {
            pool.unlockQueue();
            return;
        }
        const request = pool.queue.orderedRemove(0);
        pool.unlockQueue();

        handleRequest(pool, request);
    }
}

fn handleRequest(pool: *Pool, request: []u8) void {
    defer pool.gpa.free(request);

    var reply = pool.fs.handleRawDeferred(pool.gpa, request) catch |err| {
        pool.recordFailure(err);
        return;
    };
    defer reply.deinit(pool.gpa);

    const bytes = reply.slice();
    if (bytes.len != 0) {
        pool.write_mutex.lockUncancelable(pool.io);
        defer pool.write_mutex.unlock(pool.io);
        writeAll(pool.fd, bytes) catch |err| switch (err) {
            // The kernel aborts the connection on unmount; replies that race
            // with teardown fail with ENODEV/EBADF/ENOENT and are not fatal.
            error.ConnectionClosed => {
                pool.stop_flag.store(true, .release);
                return;
            },
            else => {
                pool.recordFailure(err);
                return;
            },
        };
    }

    pool.writeReadyLockReplies() catch |err| switch (err) {
        error.ConnectionClosed => pool.stop_flag.store(true, .release),
        else => pool.recordFailure(err),
    };

    if (pool.fs.destroyed.load(.acquire)) {
        pool.stop_flag.store(true, .release);
    }
}

fn writeAll(fd: linux.fd_t, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const rc = linux.write(fd, bytes[offset..].ptr, bytes.len - offset);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.FuseWriteFailed;
                offset += rc;
            },
            .INTR => continue,
            .NODEV, .BADF, .NOENT => return error.ConnectionClosed,
            else => return error.FuseWriteFailed,
        }
    }
}

const ServeResult = struct {
    done: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,

    fn run(self: *ServeResult, server: *Server) void {
        server.serve() catch |err| {
            self.err = err;
        };
        self.done.store(true, .release);
    }
};

fn testWriteFd(fd: linux.fd_t, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        const rc = linux.write(fd, data.ptr + off, data.len - off);
        switch (linux.errno(rc)) {
            .INTR => continue,
            .SUCCESS => {
                if (rc == 0) return error.WriteFailed;
                off += rc;
            },
            else => return error.WriteFailed,
        }
    }
}

fn testReadMessage(fd: linux.fd_t, timeout_ms: i32) !abi.OutHeader {
    var pfd = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    const prc = linux.poll(&pfd, 1, timeout_ms);
    if (linux.errno(prc) != .SUCCESS) return error.ReadTimeout;
    if ((pfd[0].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR)) == 0) return error.ReadTimeout;
    var buf: [4096]u8 = undefined;
    const rc = linux.read(fd, &buf, buf.len);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .INTR => return testReadMessage(fd, timeout_ms),
        else => return error.ReadFailed,
    }
    if (rc < @sizeOf(abi.OutHeader)) return error.BadReply;
    const hdr = std.mem.bytesToValue(abi.OutHeader, buf[0..@sizeOf(abi.OutHeader)]);
    if (hdr.len != rc) return error.BadReply;
    return hdr;
}

fn testSendRequest(fd: linux.fd_t, opcode: u32, unique: u64, nodeid: u64, body: []const u8) !void {
    var buf: [4096]u8 = undefined;
    const total = @sizeOf(abi.InHeader) + body.len;
    if (total > buf.len) return error.RequestTooLarge;
    const hdr = abi.InHeader{
        .len = @intCast(total),
        .opcode = opcode,
        .unique = unique,
        .nodeid = nodeid,
        .uid = 0,
        .gid = 0,
        .pid = 0,
        .total_extlen = 0,
        .padding = 0,
    };
    @memcpy(buf[0..@sizeOf(abi.InHeader)], std.mem.asBytes(&hdr));
    @memcpy(buf[@sizeOf(abi.InHeader)..total], body);
    try testWriteFd(fd, buf[0..total]);
}

fn testReadReply(fd: linux.fd_t, expect_unique: u64) !i32 {
    const hdr = try testReadMessage(fd, 3000);
    if (hdr.unique != expect_unique) return error.UnexpectedReplyUnique;
    return hdr.@"error";
}

fn testWaitPendingWaiters(fs: *Fs, expected: usize) !void {
    var tries: usize = 0;
    while (tries < 400) : (tries += 1) {
        if (fs.pendingLockWaiterCount() == expected) return;
        try std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(5), .awake);
    }
    return error.WaiterTimeout;
}

fn testDeferredLockScenario(workers: usize) !void {
    const alloc = std.testing.allocator;
    var env = try test_support.TestEnv.init(1_000);
    defer env.deinit();
    var fs = Fs.init(alloc, &env.core);
    defer fs.deinit();

    const file = try env.core.createFile(abi.ROOT_ID, "f", 0o644, 1000, 1000, 1_100);
    const fh = try env.core.openHandle(file.id, 0);

    var fds: [2]linux.fd_t = undefined;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0, &fds)) != .SUCCESS) {
        return error.SocketPairFailed;
    }
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);
    var mount = Mount{
        .io = std.testing.io,
        .gpa = alloc,
        .file = .{ .handle = fds[0], .flags = .{ .nonblocking = false } },
        .mount_point = &.{},
        .helper_used = false,
    };
    var server = try Server.init(alloc, &fs, &mount, workers);
    defer server.deinit();
    var result: ServeResult = .{};
    const thread = try std.Thread.spawn(.{}, ServeResult.run, .{ &result, &server });
    var joined = false;
    defer if (!joined) {
        _ = linux.shutdown(fds[1], linux.SHUT.WR);
        thread.join();
        joined = true;
    };

    // INIT then acquire a conflicting write lock owned by 100.
    var init_in = std.mem.zeroes(abi.InitIn);
    init_in.major = abi.KERNEL_MAJOR;
    init_in.minor = abi.PROTOCOL_MINOR;
    try testSendRequest(fds[1], abi.INIT, 1, 0, std.mem.asBytes(&init_in));
    try std.testing.expectEqual(@as(i32, 0), try testReadReply(fds[1], 1));

    const hold = abi.LkIn{
        .fh = fh,
        .owner = 100,
        .lk = .{ .start = 0, .end = 9, .type = @intCast(abi.F_WRLCK), .pid = 100 },
        .lk_flags = 0,
        .padding = 0,
    };
    try testSendRequest(fds[1], abi.SETLK, 2, file.id, std.mem.asBytes(&hold));
    try std.testing.expectEqual(@as(i32, 0), try testReadReply(fds[1], 2));

    // Exactly `workers` blocking waiters with distinct owners.
    for (0..workers) |i| {
        const lk = abi.LkIn{
            .fh = fh,
            .owner = 200 + i,
            .lk = .{ .start = 0, .end = 9, .type = @intCast(abi.F_WRLCK), .pid = @intCast(200 + i) },
            .lk_flags = 0,
            .padding = 0,
        };
        try testSendRequest(fds[1], abi.SETLKW, 10 + i, file.id, std.mem.asBytes(&lk));
    }
    try testWaitPendingWaiters(&fs, workers);

    // Unrelated I/O still completes while every worker-sized waiter is pending.
    try testSendRequest(fds[1], abi.GETATTR, 100, file.id, &.{});
    try std.testing.expectEqual(@as(i32, 0), try testReadReply(fds[1], 100));

    // Unlock owner 100; exactly one waiter acquires the lock.
    const unlock = abi.LkIn{
        .fh = fh,
        .owner = 100,
        .lk = .{ .start = 0, .end = 9, .type = @intCast(abi.F_UNLCK), .pid = 0 },
        .lk_flags = 0,
        .padding = 0,
    };
    try testSendRequest(fds[1], abi.SETLK, 101, file.id, std.mem.asBytes(&unlock));
    try std.testing.expectEqual(@as(i32, 0), try testReadReply(fds[1], 101));

    // Next reply is the one granted waiter (unknown which owner/window).
    var granted_unique: u64 = 0;
    {
        const hdr = try testReadMessage(fds[1], 3000);
        if (hdr.len != @sizeOf(abi.OutHeader) or hdr.@"error" != 0) return error.UnexpectedDeferredReply;
        if (hdr.unique < 10 or hdr.unique >= 10 + workers) return error.UnexpectedDeferredUnique;
        granted_unique = hdr.unique;
    }
    try testWaitPendingWaiters(&fs, workers - 1);

    if (workers > 1) {
        // Interrupt a remaining waiter; it gets exactly one EINTR reply.
        const interrupted_unique: u64 = if (granted_unique == 10) 11 else 10;
        var interrupt_in = abi.InterruptIn{ .unique = interrupted_unique };
        try testSendRequest(fds[1], abi.INTERRUPT, 150, 0, std.mem.asBytes(&interrupt_in));
        try std.testing.expectEqual(-errors.EINTR, try testReadReply(fds[1], interrupted_unique));
        try testWaitPendingWaiters(&fs, workers - 2);
    } else {
        // With one worker, release the granted lock and test INTERRUPT on a
        // fresh waiter so worker count == waiters again.
        const release_in = abi.ReleaseIn{
            .fh = fh,
            .flags = 0,
            .release_flags = 0,
            .lock_owner = 0,
        };
        _ = release_in;
        const granted_owner: u64 = 200 + (granted_unique - 10);
        const unlock_granted = abi.LkIn{
            .fh = fh,
            .owner = granted_owner,
            .lk = .{ .start = 0, .end = 9, .type = @intCast(abi.F_UNLCK), .pid = 0 },
            .lk_flags = 0,
            .padding = 0,
        };
        try testSendRequest(fds[1], abi.SETLK, 102, file.id, std.mem.asBytes(&unlock_granted));
        try std.testing.expectEqual(@as(i32, 0), try testReadReply(fds[1], 102));

        const relock = abi.LkIn{
            .fh = fh,
            .owner = 100,
            .lk = .{ .start = 0, .end = 9, .type = @intCast(abi.F_WRLCK), .pid = 100 },
            .lk_flags = 0,
            .padding = 0,
        };
        try testSendRequest(fds[1], abi.SETLK, 103, file.id, std.mem.asBytes(&relock));
        try std.testing.expectEqual(@as(i32, 0), try testReadReply(fds[1], 103));

        const wait_again = abi.LkIn{
            .fh = fh,
            .owner = 300,
            .lk = .{ .start = 0, .end = 9, .type = @intCast(abi.F_WRLCK), .pid = 300 },
            .lk_flags = 0,
            .padding = 0,
        };
        try testSendRequest(fds[1], abi.SETLKW, 20, file.id, std.mem.asBytes(&wait_again));
        try testWaitPendingWaiters(&fs, 1);
        const interrupt_in = abi.InterruptIn{ .unique = 20 };
        try testSendRequest(fds[1], abi.INTERRUPT, 151, 0, std.mem.asBytes(&interrupt_in));
        try std.testing.expectEqual(-errors.EINTR, try testReadReply(fds[1], 20));
        try testWaitPendingWaiters(&fs, 0);
    }

    // Shutdown cancels all remaining waiters with one EINTR reply each.
    const remaining = fs.pendingLockWaiterCount();
    _ = linux.shutdown(fds[1], linux.SHUT.WR);
    thread.join();
    joined = true;
    var i: usize = 0;
    while (i < remaining) : (i += 1) {
        const hdr = try testReadMessage(fds[1], 3000);
        if (hdr.len != @sizeOf(abi.OutHeader) or hdr.@"error" != -errors.EINTR) return error.UnexpectedShutdownReply;
    }
    try std.testing.expectEqual(@as(usize, 0), fs.pendingLockWaiterCount());
    try std.testing.expect(result.err == null);
}

test "server: deferred SETLKW does not exhaust one or four workers" {
    try testDeferredLockScenario(1);
    try testDeferredLockScenario(4);
}

test "server: worker error and client EOF both exit cleanly" {
    const alloc = std.testing.allocator;
    var env = try test_support.TestEnv.init(1_000);
    defer env.deinit();
    var fs = Fs.init(alloc, &env.core);
    defer fs.deinit();

    // Late worker failure: a short malformed request makes handleRaw fail.
    {
        var fds: [2]linux.fd_t = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0, &fds)) != .SUCCESS) {
            return error.SocketPairFailed;
        }
        defer _ = linux.close(fds[0]);
        defer _ = linux.close(fds[1]);
        var mount = Mount{
            .io = std.testing.io,
            .gpa = alloc,
            .file = .{ .handle = fds[0], .flags = .{ .nonblocking = false } },
            .mount_point = &.{},
            .helper_used = false,
        };
        var server = try Server.init(alloc, &fs, &mount, 1);
        defer server.deinit();
        var result: ServeResult = .{};
        const thread = try std.Thread.spawn(.{}, ServeResult.run, .{ &result, &server });
        try testWriteFd(fds[1], &.{ 1, 2, 3 });
        thread.join();
        try std.testing.expect(result.done.load(.acquire));
        const err = result.err orelse return error.TestExpectedError;
        try std.testing.expect(err == error.BadRequest);
    }

    // Unexpected normal exit: peer EOF ends the reader loop without error.
    {
        var fds: [2]linux.fd_t = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0, &fds)) != .SUCCESS) {
            return error.SocketPairFailed;
        }
        defer _ = linux.close(fds[0]);
        defer _ = linux.close(fds[1]);
        var mount = Mount{
            .io = std.testing.io,
            .gpa = alloc,
            .file = .{ .handle = fds[0], .flags = .{ .nonblocking = false } },
            .mount_point = &.{},
            .helper_used = false,
        };
        var server = try Server.init(alloc, &fs, &mount, 2);
        defer server.deinit();
        var result: ServeResult = .{};
        const thread = try std.Thread.spawn(.{}, ServeResult.run, .{ &result, &server });
        _ = linux.shutdown(fds[1], linux.SHUT.WR);
        thread.join();
        try std.testing.expect(result.done.load(.acquire));
        try std.testing.expect(result.err == null);
    }
}

test "server: mount, stat root, unmount" {
    const tests_enabled = if (std.process.Environ.getPosix(std.testing.environ, "LTO_CHARM_FUSE_TESTS")) |value|
        std.mem.eql(u8, value, "1")
    else
        false;
    if (!tests_enabled) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var env = try test_support.TestEnv.init(1_000_000_000);
    defer env.deinit();

    const euid = linux.geteuid();
    const egid = linux.getegid();
    try env.core.chown(abi.ROOT_ID, @intCast(euid), @intCast(egid), 1_000_000_000);

    const mount_path = try test_support.tmpPath(allocator, &env.tmp, "mountpoint");
    defer allocator.free(mount_path);
    try env.tmp.dir.createDir(io, "mountpoint", .default_dir);

    var mount = Mount.mount(io, allocator, mount_path, .{}) catch |err| switch (err) {
        error.MountUnavailable => return error.SkipZigTest,
        else => return err,
    };
    var unmounted = false;
    defer if (!unmounted) mount.unmount();

    var fs = Fs.init(allocator, &env.core);
    defer fs.deinit();

    var server = try Server.init(allocator, &fs, &mount, 4);
    defer server.deinit();

    var result: ServeResult = .{};
    const serve_thread = try std.Thread.spawn(.{}, ServeResult.run, .{ &result, &server });
    var joined = false;
    defer if (!joined) {
        mount.unmount();
        unmounted = true;
        serve_thread.join();
        joined = true;
    };

    var stx: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, mount_path.ptr, 0, linux.STATX.BASIC_STATS, &stx);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    try std.testing.expectEqual(@as(u16, 0o040000), stx.mode & 0o170000);
    try std.testing.expectEqual(@as(u64, 1), stx.ino);

    mount.unmount();
    unmounted = true;
    serve_thread.join();
    joined = true;

    if (result.err) |err| return err;
    try std.testing.expect(result.done.load(.acquire));
}
