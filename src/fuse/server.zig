const std = @import("std");
const linux = std.os.linux;
const abi = @import("abi.zig");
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
        for (threads[0..spawned]) |thread| thread.join();
        need_join = false;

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

    var reply = pool.fs.handleRaw(pool.gpa, request) catch |err| {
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
            error.ConnectionClosed => return,
            else => {
                pool.recordFailure(err);
                return;
            },
        };
    }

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
