//! Mounted FUSE integration tests exercised through the real kernel FUSE
//! client. Gated behind `LTO_CHARM_FUSE_TESTS=1`; cleanly skipped when FUSE is
//! unavailable on the host.

const std = @import("std");
const linux = std.os.linux;

const types = @import("../types.zig");
const Core = @import("../core.zig").Core;
const Emulator = @import("../tape/emulator.zig").Emulator;
const namespace = @import("../namespace.zig");
const test_support = @import("../test_support.zig");
const Mount = @import("mount.zig").Mount;
const Fs = @import("fs.zig").Fs;
const Server = @import("server.zig").Server;

const ROOT_ID = types.ROOT_ID;
const max_path = std.Io.Dir.max_path_bytes + 1;

// x86_64 Linux `struct flock` layout.
const Flock = extern struct {
    l_type: i16,
    l_whence: i16,
    l_start: i64,
    l_len: i64,
    l_pid: i32,
    _pad: i32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(Flock) == 32);
}

const F_RDLCK: i16 = 0;
const F_WRLCK: i16 = 1;
const F_UNLCK: i16 = 2;
const LOCK_EX: i32 = 2;
const LOCK_NB: i32 = 4;
const LOCK_UN: i32 = 8;
const MS_SYNC: i32 = 4;

fn integrationTestsEnabled() bool {
    return if (std.process.Environ.getPosix(std.testing.environ, "LTO_CHARM_FUSE_TESTS")) |value|
        std.mem.eql(u8, value, "1")
    else
        false;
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

/// A temporary directory with an emulated tape library, `Core`, and a mounted
/// FUSE filesystem served by `Server`. `init` prepares the environment before
/// mounting so tests can seed or seal files through `Core` first, then call
/// `mountAndServe`.
const MountedEnv = struct {
    tmp: std.testing.TmpDir,
    emulator: *Emulator,
    core: Core,
    mnt_path: [:0]u8,

    mount: Mount = undefined,
    fs: Fs = undefined,
    server: Server = undefined,
    serve_result: ServeResult = .{},
    serve_thread: ?std.Thread = null,

    mount_active: bool = false,
    fs_active: bool = false,
    server_active: bool = false,
    serve_started: bool = false,
    core_active: bool = true,
    emulator_active: bool = true,
    mnt_active: bool = true,
    tmp_active: bool = true,

    fn init(now_ns: i64) !MountedEnv {
        const alloc = std.testing.allocator;
        const io = std.testing.io;

        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        const index_path = try test_support.tmpPath(alloc, &tmp, "index.db");
        defer alloc.free(index_path);
        const staging_root = try test_support.tmpPath(alloc, &tmp, "staging");
        defer alloc.free(staging_root);
        const library_root = try test_support.tmpPath(alloc, &tmp, "library");
        defer alloc.free(library_root);
        const mnt_path = try test_support.tmpPath(alloc, &tmp, "mnt");
        errdefer alloc.free(mnt_path);
        try tmp.dir.createDir(io, "mnt", .default_dir);

        const emulator = try alloc.create(Emulator);
        errdefer alloc.destroy(emulator);
        const slots = [_]?[]const u8{"T1"};
        emulator.* = try Emulator.init(io, alloc, library_root, .{
            .slots = &slots,
            .tape_capacity_bytes = 64 * 1024 * 1024,
        });
        errdefer emulator.deinit();

        var core = try Core.open(io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = now_ns,
            .tape_backend = emulator.backend(),
            .tape_policy = .{},
        });
        errdefer core.close();

        const euid: u32 = @intCast(linux.geteuid());
        const egid: u32 = @intCast(linux.getegid());
        try core.chown(ROOT_ID, euid, egid, now_ns);

        return .{
            .tmp = tmp,
            .emulator = emulator,
            .core = core,
            .mnt_path = mnt_path,
        };
    }

    fn mountAndServe(self: *MountedEnv) !void {
        const alloc = std.testing.allocator;
        const io = std.testing.io;

        self.mount = Mount.mount(io, alloc, self.mnt_path, .{}) catch |err| switch (err) {
            error.MountUnavailable => return error.SkipZigTest,
            else => return err,
        };
        self.mount_active = true;
        errdefer {
            self.mount.unmount();
            self.mount_active = false;
        }

        self.fs = Fs.init(alloc, &self.core);
        self.fs_active = true;
        errdefer {
            self.fs.deinit();
            self.fs_active = false;
        }

        self.server = try Server.init(alloc, &self.fs, &self.mount, 4);
        self.server_active = true;
        errdefer {
            self.server.deinit();
            self.server_active = false;
        }

        self.serve_thread = try std.Thread.spawn(
            .{},
            ServeResult.run,
            .{ &self.serve_result, &self.server },
        );
        self.serve_started = true;
    }

    /// Unmounts, joins the serve thread, checks that serve returned cleanly,
    /// and releases all resources. Safe to call after a partial test failure.
    fn deinit(self: *MountedEnv) void {
        if (self.mount_active) {
            self.mount.unmount();
            self.mount_active = false;
        }
        if (self.serve_started) {
            self.serve_thread.?.join();
            self.serve_started = false;
        }
        if (self.server_active) {
            self.server.deinit();
            self.server_active = false;
        }
        if (self.fs_active) {
            self.fs.deinit();
            self.fs_active = false;
        }
        if (self.core_active) {
            self.core.close();
            self.core_active = false;
        }
        if (self.emulator_active) {
            self.emulator.deinit();
            std.testing.allocator.destroy(self.emulator);
            self.emulator_active = false;
        }
        if (self.mnt_active) {
            std.testing.allocator.free(self.mnt_path);
            self.mnt_active = false;
        }
        if (self.tmp_active) {
            self.tmp.cleanup();
            self.tmp_active = false;
        }
    }

    /// Clean shutdown for the success path: verifies the serve thread exited
    /// without error, then runs `deinit`.
    fn finish(self: *MountedEnv) !void {
        if (self.mount_active) {
            self.mount.unmount();
            self.mount_active = false;
        }
        if (self.serve_started) {
            self.serve_thread.?.join();
            self.serve_started = false;
        }
        const serve_err = self.serve_result.err;
        const serve_done = self.serve_result.done.load(.acquire);
        self.deinit();
        if (serve_err) |err| return err;
        try std.testing.expect(serve_done);
    }
};

fn joinPath(buf: *[max_path]u8, base: []const u8, rel: []const u8) [:0]const u8 {
    var len: usize = 0;
    std.debug.assert(base.len + rel.len + 2 < buf.len);
    @memcpy(buf[len .. len + base.len], base);
    len += base.len;
    if (rel.len > 0) {
        if (len == 0 or buf[len - 1] != '/') {
            buf[len] = '/';
            len += 1;
        }
        @memcpy(buf[len .. len + rel.len], rel);
        len += rel.len;
    }
    buf[len] = 0;
    return buf[0..len :0];
}

fn pathIn(buf: *[max_path]u8, env: *const MountedEnv, rel: []const u8) [:0]const u8 {
    return joinPath(buf, env.mnt_path, rel);
}

fn expectOk(rc: usize) !void {
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
}

fn openPath(path: [:0]const u8, flags: linux.O, mode: linux.mode_t) !linux.fd_t {
    const rc = linux.open(path.ptr, flags, mode);
    if (linux.errno(rc) != .SUCCESS) return error.OpenFailed;
    return @intCast(rc);
}

/// Issues `open` expected to fail; closes the fd if it unexpectedly succeeds.
fn openErrno(path: [:0]const u8, flags: linux.O) linux.E {
    const rc = linux.open(path.ptr, flags, 0);
    const e = linux.errno(rc);
    if (e == .SUCCESS) _ = linux.close(@intCast(rc));
    return e;
}

fn closeFd(fd: linux.fd_t) void {
    _ = linux.close(fd);
}

fn writeAllFd(fd: linux.fd_t, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = linux.write(fd, bytes[off..].ptr, bytes.len - off);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.WriteFailed;
                off += rc;
            },
            .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}

fn pwriteAll(fd: linux.fd_t, bytes: []const u8, offset: u64) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = linux.pwrite(
            fd,
            bytes[off..].ptr,
            bytes.len - off,
            @intCast(offset + off),
        );
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.WriteFailed;
                off += rc;
            },
            .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}

fn readExact(fd: linux.fd_t, buf: []u8) !void {
    var done: usize = 0;
    while (done < buf.len) {
        const rc = linux.read(fd, buf[done..].ptr, buf.len - done);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.UnexpectedEof;
                done += rc;
            },
            .INTR => continue,
            else => return error.ReadFailed,
        }
    }
}

fn readExactAt(fd: linux.fd_t, buf: []u8, offset: u64) !void {
    var done: usize = 0;
    while (done < buf.len) {
        const rc = linux.pread(fd, buf[done..].ptr, buf.len - done, @intCast(offset + done));
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.UnexpectedEof;
                done += rc;
            },
            .INTR => continue,
            else => return error.ReadFailed,
        }
    }
}

fn readToEnd(fd: linux.fd_t, buf: []u8) !usize {
    var done: usize = 0;
    while (done < buf.len) {
        const rc = linux.read(fd, buf[done..].ptr, buf.len - done);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                done += rc;
            },
            .INTR => continue,
            else => return error.ReadFailed,
        }
    }
    return done;
}

/// Reads one byte from `fd`, failing instead of blocking forever if the peer
/// exits without writing or the timeout elapses.
fn readByteWithTimeout(fd: linux.fd_t, timeout_ms: i32) !u8 {
    while (true) {
        var pfd = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN }};
        const rc = linux.poll(&pfd, pfd.len, timeout_ms);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.PollFailed,
        }
        if (rc == 0) return error.PipeReadTimeout;

        var byte: [1]u8 = undefined;
        const rrc = linux.read(fd, &byte, 1);
        switch (linux.errno(rrc)) {
            .SUCCESS => {
                if (rrc == 0) return error.UnexpectedEof;
                return byte[0];
            },
            .INTR => continue,
            else => return error.ReadFailed,
        }
    }
}

fn seekFd(fd: linux.fd_t, offset: i64, whence: u32) !u64 {
    const rc = linux.lseek(fd, offset, whence);
    if (linux.errno(rc) != .SUCCESS) return error.SeekFailed;
    return rc;
}

fn statPathErrno(path: [:0]const u8, st: *linux.Statx) linux.E {
    const rc = linux.statx(linux.AT.FDCWD, path.ptr, 0, linux.STATX.BASIC_STATS, st);
    return linux.errno(rc);
}

fn mustStatPath(path: [:0]const u8) !linux.Statx {
    var st: linux.Statx = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, statPathErrno(path, &st));
    return st;
}

fn statFdErrno(fd: linux.fd_t, st: *linux.Statx) linux.E {
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, linux.STATX.BASIC_STATS, st);
    return linux.errno(rc);
}

fn mustStatFd(fd: linux.fd_t) !linux.Statx {
    var st: linux.Statx = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, statFdErrno(fd, &st));
    return st;
}

fn dirContainsAll(path: [:0]const u8, expected: []const []const u8) !void {
    const fd = try openPath(path, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .CLOEXEC = true,
    }, 0);
    defer closeFd(fd);

    const seen = try std.testing.allocator.alloc(bool, expected.len);
    defer std.testing.allocator.free(seen);
    @memset(seen, false);

    var buf: [8192]u8 align(8) = undefined;
    while (true) {
        const rc = linux.getdents64(fd, &buf, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.GetdentsFailed,
        }
        if (rc == 0) break;

        var off: usize = 0;
        while (off < rc) {
            const dirent = @as(*align(1) const linux.dirent64, @ptrCast(&buf[off]));
            if (dirent.reclen == 0) return error.BadDirent;
            const name_start = off + @offsetOf(linux.dirent64, "name");
            const name = std.mem.sliceTo(
                @as([*:0]const u8, @ptrCast(&buf[name_start])),
                0,
            );
            for (expected, 0..) |want, i| {
                if (std.mem.eql(u8, name, want)) seen[i] = true;
            }
            off += dirent.reclen;
        }
    }

    for (seen) |found| try std.testing.expect(found);
}

fn fcntlLock(
    fd: linux.fd_t,
    cmd: i32,
    l_type: i16,
    start: i64,
    len: i64,
) linux.E {
    var fl = Flock{
        .l_type = l_type,
        .l_whence = 0, // SEEK_SET
        .l_start = start,
        .l_len = len,
        .l_pid = 0,
    };
    const rc = linux.fcntl(fd, cmd, @intFromPtr(&fl));
    return linux.errno(rc);
}

fn mapFd(fd: linux.fd_t, len: usize, prot: linux.PROT, flags: linux.MAP) ![*]u8 {
    const rc = linux.mmap(null, len, prot, flags, fd, 0);
    if (linux.errno(rc) != .SUCCESS) return error.MmapFailed;
    return @ptrFromInt(rc);
}

test "fuse integration: POSIX file and directory operations through mounted FUSE" {
    if (!integrationTestsEnabled()) return error.SkipZigTest;

    const euid: u32 = @intCast(linux.geteuid());
    const egid: u32 = @intCast(linux.getegid());

    var env = try MountedEnv.init(1_000_000_000);
    defer env.deinit();
    try env.mountAndServe();

    var db: [max_path]u8 = undefined;
    var fb: [max_path]u8 = undefined;
    var gb: [max_path]u8 = undefined;
    var hb: [max_path]u8 = undefined;
    var sb: [max_path]u8 = undefined;
    const d = pathIn(&db, &env, "d");
    const f = pathIn(&fb, &env, "d/f");
    const g = pathIn(&gb, &env, "d/g");
    const h = pathIn(&hb, &env, "d/h");
    const s = pathIn(&sb, &env, "d/s");

    // mkdir d (0755); mkdir existing -> EEXIST
    try expectOk(linux.mkdirat(linux.AT.FDCWD, d.ptr, 0o755));
    try std.testing.expectEqual(
        linux.E.EXIST,
        linux.errno(linux.mkdirat(linux.AT.FDCWD, d.ptr, 0o755)),
    );

    // create/write d/f "hello"
    {
        const fd = try openPath(f, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .TRUNC = true,
            .CLOEXEC = true,
        }, 0o644);
        defer closeFd(fd);
        try writeAllFd(fd, "hello");
    }

    // stat d/f
    {
        const st = try mustStatPath(f);
        try std.testing.expectEqual(@as(u16, 0o100000), st.mode & 0o170000);
        try std.testing.expectEqual(@as(u64, 5), st.size);
        try std.testing.expectEqual(@as(u32, 1), st.nlink);
        try std.testing.expectEqual(euid, st.uid);
        try std.testing.expectEqual(egid, st.gid);
    }

    // lseek SEEK_END -> 5, SEEK_SET -> 0
    {
        const fd = try openPath(f, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        defer closeFd(fd);
        try std.testing.expectEqual(@as(u64, 5), try seekFd(fd, 0, linux.SEEK.END));
        try std.testing.expectEqual(@as(u64, 0), try seekFd(fd, 0, linux.SEEK.SET));
    }

    // rename d/f -> d/g
    try expectOk(linux.renameat2(
        linux.AT.FDCWD,
        f.ptr,
        linux.AT.FDCWD,
        g.ptr,
        linux.RENAME{},
    ));

    // link d/g -> d/h (nlink 2)
    try expectOk(linux.linkat(linux.AT.FDCWD, g.ptr, linux.AT.FDCWD, h.ptr, 0));
    {
        const st = try mustStatPath(h);
        try std.testing.expectEqual(@as(u32, 2), st.nlink);
    }

    // symlink d/s -> "g"; readlink == "g"
    try expectOk(linux.symlinkat("g", linux.AT.FDCWD, s.ptr));
    {
        var link_buf: [64]u8 = undefined;
        const rc = linux.readlinkat(linux.AT.FDCWD, s.ptr, &link_buf, link_buf.len);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        try std.testing.expectEqual(@as(usize, 1), rc);
        try std.testing.expectEqualStrings("g", link_buf[0..rc]);
    }

    // readdir d contains g, h, s
    try dirContainsAll(d, &.{ "g", "h", "s" });

    // chmod d/g 0444 -> open O_WRONLY returns EACCES
    try expectOk(linux.fchmodat(linux.AT.FDCWD, g.ptr, 0o444));
    try std.testing.expectEqual(
        linux.E.ACCES,
        openErrno(g, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }),
    );
    try expectOk(linux.fchmodat(linux.AT.FDCWD, g.ptr, 0o644));

    // rmdir nonempty -> ENOTEMPTY
    try std.testing.expectEqual(
        linux.E.NOTEMPTY,
        linux.errno(linux.unlinkat(linux.AT.FDCWD, d.ptr, linux.AT.REMOVEDIR)),
    );

    // unlink h, g, s; rmdir d; verify gone (ENOENT)
    try expectOk(linux.unlinkat(linux.AT.FDCWD, h.ptr, 0));
    try expectOk(linux.unlinkat(linux.AT.FDCWD, g.ptr, 0));
    try expectOk(linux.unlinkat(linux.AT.FDCWD, s.ptr, 0));
    try expectOk(linux.unlinkat(linux.AT.FDCWD, d.ptr, linux.AT.REMOVEDIR));
    {
        var st: linux.Statx = undefined;
        try std.testing.expectEqual(linux.E.NOENT, statPathErrno(d, &st));
        try std.testing.expectEqual(linux.E.NOENT, openErrno(g, .{
            .ACCMODE = .RDONLY,
            .CLOEXEC = true,
        }));
    }

    try env.finish();
}

test "fuse integration: open flags, unlink-while-open, sparse files, large I/O" {
    if (!integrationTestsEnabled()) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    var env = try MountedEnv.init(1_000_000_000);
    defer env.deinit();
    try env.mountAndServe();

    var ob: [max_path]u8 = undefined;
    var ub: [max_path]u8 = undefined;
    var lb: [max_path]u8 = undefined;
    var sb: [max_path]u8 = undefined;
    const o = pathIn(&ob, &env, "o");
    const u = pathIn(&ub, &env, "u");
    const large = pathIn(&lb, &env, "large");
    const sparse = pathIn(&sb, &env, "sparse");

    // create O_CREAT|O_RDWR|O_EXCL -> write "abc"; close
    {
        const fd = try openPath(o, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .EXCL = true,
            .CLOEXEC = true,
        }, 0o644);
        defer closeFd(fd);
        try writeAllFd(fd, "abc");
    }

    // O_EXCL again -> EEXIST
    try std.testing.expectEqual(linux.E.EXIST, openErrno(o, .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .EXCL = true,
        .CLOEXEC = true,
    }));

    // open O_RDWR; seek to end and write more
    {
        const fd = try openPath(o, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        defer closeFd(fd);
        try std.testing.expectEqual(@as(u64, 3), try seekFd(fd, 0, linux.SEEK.END));
        try writeAllFd(fd, "def");
        try std.testing.expectEqual(@as(u64, 6), (try mustStatFd(fd)).size);
    }

    // open O_TRUNC -> size 0
    {
        const fd = try openPath(o, .{
            .ACCMODE = .RDWR,
            .TRUNC = true,
            .CLOEXEC = true,
        }, 0);
        defer closeFd(fd);
        try std.testing.expectEqual(@as(u64, 0), (try mustStatFd(fd)).size);
    }

    // O_APPEND after lseek: write "x", lseek 0, write "y" -> "xy"
    {
        const fd = try openPath(o, .{
            .ACCMODE = .RDWR,
            .APPEND = true,
            .CLOEXEC = true,
        }, 0);
        defer closeFd(fd);
        try writeAllFd(fd, "x");
        try std.testing.expectEqual(@as(u64, 0), try seekFd(fd, 0, linux.SEEK.SET));
        try writeAllFd(fd, "y");
    }
    {
        const fd = try openPath(o, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        defer closeFd(fd);
        var buf: [16]u8 = undefined;
        const n = try readToEnd(fd, &buf);
        try std.testing.expectEqual(@as(usize, 2), n);
        try std.testing.expectEqualStrings("xy", buf[0..n]);
    }

    // unlink-while-open
    var old_ino: u64 = 0;
    {
        const fd = try openPath(u, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .EXCL = true,
            .CLOEXEC = true,
        }, 0o644);
        defer closeFd(fd);
        try writeAllFd(fd, "open");
        old_ino = (try mustStatFd(fd)).ino;
        try expectOk(linux.unlinkat(linux.AT.FDCWD, u.ptr, 0));
        {
            var st: linux.Statx = undefined;
            try std.testing.expectEqual(linux.E.NOENT, statPathErrno(u, &st));
        }
        var buf: [8]u8 = undefined;
        try readExactAt(fd, buf[0..4], 0);
        try std.testing.expectEqualStrings("open", buf[0..4]);
        try writeAllFd(fd, "!");
        try readExactAt(fd, buf[0..5], 0);
        try std.testing.expectEqualStrings("open!", buf[0..5]);
    }
    {
        // recreate same path gets a new inode
        const fd = try openPath(u, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .EXCL = true,
            .CLOEXEC = true,
        }, 0o644);
        defer closeFd(fd);
        const st = try mustStatFd(fd);
        try std.testing.expect(st.ino != old_ino);
        try writeAllFd(fd, "new");
    }

    // large 300 KiB write via repeated write/pwrite, fsync, read back
    {
        const total: usize = 300 * 1024;
        const half: usize = total / 2;
        const pattern = try alloc.alloc(u8, total);
        defer alloc.free(pattern);
        for (pattern, 0..) |*b, i| b.* = @intCast((i * 31 + 7) & 0xff);
        const readback = try alloc.alloc(u8, total);
        defer alloc.free(readback);

        const fd = try openPath(large, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .EXCL = true,
            .CLOEXEC = true,
        }, 0o644);
        defer closeFd(fd);

        var off: usize = 0;
        while (off < half) {
            const chunk = @min(@as(usize, 48 * 1024), half - off);
            const rc = linux.write(fd, pattern[off..].ptr, chunk);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return error.WriteFailed;
                    off += rc;
                },
                .INTR => continue,
                else => return error.WriteFailed,
            }
        }
        var poff: usize = half;
        while (poff < total) {
            const chunk = @min(@as(usize, 32 * 1024), total - poff);
            try pwriteAll(fd, pattern[poff .. poff + chunk], @intCast(poff));
            poff += chunk;
        }
        try expectOk(linux.fsync(fd));
        try std.testing.expectEqual(@as(u64, total), (try mustStatFd(fd)).size);
        try std.testing.expectEqual(@as(u64, 0), try seekFd(fd, 0, linux.SEEK.SET));
        try readExact(fd, readback);
        try std.testing.expectEqualSlices(u8, pattern, readback);
    }

    // sparse file: lseek 1 MiB, write "end", fstat size 1 MiB + 3, start zeros
    {
        const fd = try openPath(sparse, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .EXCL = true,
            .CLOEXEC = true,
        }, 0o644);
        defer closeFd(fd);
        try std.testing.expectEqual(
            @as(u64, 1 << 20),
            try seekFd(fd, 1 << 20, linux.SEEK.SET),
        );
        try writeAllFd(fd, "end");
        try std.testing.expectEqual(@as(u64, (1 << 20) + 3), (try mustStatFd(fd)).size);
        var zeros: [16]u8 = undefined;
        try readExactAt(fd, &zeros, 0);
        for (zeros) |b| try std.testing.expectEqual(@as(u8, 0), b);
        var tail: [3]u8 = undefined;
        try readExactAt(fd, &tail, 1 << 20);
        try std.testing.expectEqualStrings("end", &tail);
    }

    try env.finish();
}

test "fuse integration: mmap shared read/write and msync round-trip" {
    if (!integrationTestsEnabled()) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    var env = try MountedEnv.init(1_000_000_000);
    defer env.deinit();
    try env.mountAndServe();

    var mb: [max_path]u8 = undefined;
    const path = pathIn(&mb, &env, "mmap.bin");
    const len: usize = 64 * 1024;

    const pattern = try alloc.alloc(u8, len);
    defer alloc.free(pattern);
    for (pattern, 0..) |*b, i| b.* = @intCast((i * 13 + 5) & 0xff);

    {
        const fd = try openPath(path, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .EXCL = true,
            .CLOEXEC = true,
        }, 0o644);
        defer closeFd(fd);
        try writeAllFd(fd, pattern);
        try std.testing.expectEqual(@as(u64, 0), try seekFd(fd, 0, linux.SEEK.SET));

        const map = try mapFd(
            fd,
            len,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
        );
        var mapped = true;
        defer if (mapped) {
            _ = linux.munmap(map, len);
        };

        try std.testing.expectEqualSlices(u8, pattern, map[0..len]);

        map[0] = 0xAA;
        map[4096] = 0xBB;
        map[len - 1] = 0xCC;
        pattern[0] = 0xAA;
        pattern[4096] = 0xBB;
        pattern[len - 1] = 0xCC;

        try expectOk(linux.msync(map, len, MS_SYNC));
        try expectOk(linux.munmap(map, len));
        mapped = false;
    }

    // Read file via read() verifies modified bytes
    const check = try alloc.alloc(u8, len);
    defer alloc.free(check);
    {
        const rfd = try openPath(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        defer closeFd(rfd);
        try readExact(rfd, check);
        try std.testing.expectEqualSlices(u8, pattern, check);
    }

    // mmap PROT_READ again verifies modified bytes
    {
        const rfd = try openPath(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        defer closeFd(rfd);
        const ro = try mapFd(rfd, len, .{ .READ = true }, .{ .TYPE = .SHARED });
        var ro_mapped = true;
        defer if (ro_mapped) {
            _ = linux.munmap(ro, len);
        };
        try std.testing.expectEqualSlices(u8, pattern, ro[0..len]);
        try expectOk(linux.munmap(ro, len));
        ro_mapped = false;
    }

    try expectOk(linux.unlinkat(linux.AT.FDCWD, path.ptr, 0));
    {
        var st: linux.Statx = undefined;
        try std.testing.expectEqual(linux.E.NOENT, statPathErrno(path, &st));
    }

    try env.finish();
}

test "fuse integration: archived file recall and clean-copy eviction on close" {
    if (!integrationTestsEnabled()) return error.SkipZigTest;

    const io = std.testing.io;
    const euid: u32 = @intCast(linux.geteuid());
    const egid: u32 = @intCast(linux.getegid());
    const now: i64 = 1_000_000_000;

    var env = try MountedEnv.init(now);
    defer env.deinit();

    // Pre-mount: initialize tape, create and seal "arch".
    try env.core.initializeTape("T1", 1_100);
    const created = try env.core.createFile(ROOT_ID, "arch", 0o644, euid, egid, 1_100);
    _ = try env.core.writeFile(created.id, 0, "archive me", 1_100);
    const v1 = created.current_version_id.?;
    _ = try env.core.requestJob(.seal_pressure, null, 2_000);
    try std.testing.expectEqual(@as(usize, 1), try env.core.runPendingJobs(2_000, 16));
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());
    {
        const info = try namespace.getVersionInfo(&env.core.index, v1);
        try std.testing.expectEqual(types.VersionState.archived, info.state);
        try std.testing.expect(!info.staged_copy);
    }

    try env.mountAndServe();

    var ab: [max_path]u8 = undefined;
    const arch = pathIn(&ab, &env, "arch");

    // Open/read mounted path -> "archive me" (FUSE READ triggers recall).
    {
        const fd = try openPath(arch, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        defer closeFd(fd);
        var buf: [64]u8 = undefined;
        const n = try readToEnd(fd, &buf);
        try std.testing.expectEqualStrings("archive me", buf[0..n]);

        env.fs.lockCore();
        defer env.fs.unlockCore();
        try std.testing.expect((try env.core.stagingUsageBytes()) > 0);
        const info = try namespace.getVersionInfo(&env.core.index, v1);
        try std.testing.expectEqual(types.VersionState.archived, info.state);
        try std.testing.expect(info.staged_copy);
    }

    // Kernel sends FLUSH/RELEASE asynchronously after close; poll until the
    // recalled staged copy is evicted.
    var evicted = false;
    var attempts: usize = 0;
    while (attempts < 200) : (attempts += 1) {
        env.fs.lockCore();
        const usage = env.core.stagingUsageBytes() catch |err| {
            env.fs.unlockCore();
            return err;
        };
        const info = namespace.getVersionInfo(&env.core.index, v1) catch |err| {
            env.fs.unlockCore();
            return err;
        };
        env.fs.unlockCore();
        if (usage == 0 and !info.staged_copy and info.state == .archived) {
            evicted = true;
            break;
        }
        try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(evicted);

    // Edit: open O_RDWR, pwrite "ARCHIVE" at offset 0, close.
    {
        const fd = try openPath(arch, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        defer closeFd(fd);
        try pwriteAll(fd, "ARCHIVE", 0);
    }

    // RELEASE is asynchronous in the kernel; wait until the open handle is
    // gone so the seal job can select the edited version.
    var handle_closed = false;
    attempts = 0;
    while (attempts < 200) : (attempts += 1) {
        env.fs.lockCore();
        const open = namespace.hasOpenHandles(&env.core.index, created.id) catch |err| {
            env.fs.unlockCore();
            return err;
        };
        env.fs.unlockCore();
        if (!open) {
            handle_closed = true;
            break;
        }
        try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(handle_closed);

    // Current version is staged; old archived version is still live. Seal ->
    // new archived version, old version dead.
    const wall_now: i64 = @intCast(std.Io.Clock.real.now(io).nanoseconds);
    var v2: u64 = undefined;
    {
        env.fs.lockCore();
        defer env.fs.unlockCore();
        const inode = try env.core.getattr(created.id);
        v2 = inode.current_version_id.?;
        try std.testing.expect(v2 != v1);
        const info2 = try namespace.getVersionInfo(&env.core.index, v2);
        try std.testing.expectEqual(types.VersionState.staged, info2.state);
        try std.testing.expect(info2.staged_copy);
        try std.testing.expectEqual(@as(u64, 10), info2.size);
        const info1 = try namespace.getVersionInfo(&env.core.index, v1);
        try std.testing.expectEqual(types.VersionState.archived, info1.state);
        try std.testing.expect(!info1.staged_copy);

        _ = try env.core.requestJob(.seal_pressure, null, wall_now);
        try std.testing.expectEqual(@as(usize, 1), try env.core.runPendingJobs(wall_now, 16));
        const after2 = try namespace.getVersionInfo(&env.core.index, v2);
        try std.testing.expectEqual(types.VersionState.archived, after2.state);
        try std.testing.expect(!after2.staged_copy);
        const after1 = try namespace.getVersionInfo(&env.core.index, v1);
        try std.testing.expectEqual(types.VersionState.dead, after1.state);
    }

    // Read mounted path returns "ARCHIVE me".
    {
        const fd = try openPath(arch, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        defer closeFd(fd);
        var buf: [64]u8 = undefined;
        const n = try readToEnd(fd, &buf);
        try std.testing.expectEqualStrings("ARCHIVE me", buf[0..n]);
    }

    {
        env.fs.lockCore();
        defer env.fs.unlockCore();
        const after2 = try namespace.getVersionInfo(&env.core.index, v2);
        try std.testing.expectEqual(types.VersionState.archived, after2.state);
        const after1 = try namespace.getVersionInfo(&env.core.index, v1);
        try std.testing.expectEqual(types.VersionState.dead, after1.state);
    }

    try env.finish();
}

fn childLockProcess(lock_path: [*:0]const u8, write_end: linux.fd_t) noreturn {
    // Raw syscalls only: this runs after fork() in a multithreaded process.
    const rc = linux.openat(linux.AT.FDCWD, lock_path, .{ .ACCMODE = .RDWR }, 0);
    if (linux.errno(rc) != .SUCCESS) linux.exit_group(11);
    const child_fd: linux.fd_t = @intCast(rc);

    if (fcntlLock(child_fd, linux.F.SETLK, F_WRLCK, 0, 10) != .AGAIN) {
        linux.exit_group(12);
    }
    const notify_byte = [1]u8{'t'};
    const wrc = linux.write(write_end, &notify_byte, 1);
    if (linux.errno(wrc) != .SUCCESS or wrc != 1) linux.exit_group(13);

    if (fcntlLock(child_fd, linux.F.SETLKW, F_WRLCK, 0, 10) != .SUCCESS) {
        linux.exit_group(14);
    }
    const done_byte = [1]u8{'d'};
    const wrc2 = linux.write(write_end, &done_byte, 1);
    if (linux.errno(wrc2) != .SUCCESS or wrc2 != 1) linux.exit_group(15);
    linux.exit_group(0);
}

test "fuse integration: advisory locks across processes (fcntl blocking and flock)" {
    if (!integrationTestsEnabled()) return error.SkipZigTest;

    var env = try MountedEnv.init(1_000_000_000);
    defer env.deinit();
    try env.mountAndServe();

    try exerciseAdvisoryLocks(&env);
    try env.finish();
}

fn exerciseAdvisoryLocks(env: *MountedEnv) !void {
    var lb: [max_path]u8 = undefined;
    const lock_path = pathIn(&lb, env, "lock");

    // Create lock file via mount.
    {
        const fd = try openPath(lock_path, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .EXCL = true,
            .CLOEXEC = true,
        }, 0o644);
        defer closeFd(fd);
        try writeAllFd(fd, "0123456789");
    }

    const parent_fd = try openPath(lock_path, .{ .ACCMODE = .RDWR }, 0);
    defer closeFd(parent_fd);

    // Parent acquires write lock [0, 9].
    try std.testing.expectEqual(
        linux.E.SUCCESS,
        fcntlLock(parent_fd, linux.F.SETLK, F_WRLCK, 0, 10),
    );

    var pipe_fds: [2]linux.fd_t = undefined;
    try expectOk(linux.pipe2(&pipe_fds, .{}));
    const read_end = pipe_fds[0];
    const write_end = pipe_fds[1];
    defer closeFd(read_end);

    const fork_rc = linux.fork();
    if (linux.errno(fork_rc) != .SUCCESS) {
        closeFd(write_end);
        return error.ForkFailed;
    }
    if (fork_rc == 0) {
        childLockProcess(lock_path.ptr, write_end);
    }
    // Parent drops its copy of the write end so a child exit produces EOF
    // instead of leaving a blocking read stuck forever.
    closeFd(write_end);
    const child_pid: linux.pid_t = @intCast(fork_rc);

    var child_reaped = false;
    var child_status: i32 = 0;
    defer if (!child_reaped) {
        _ = linux.kill(child_pid, .KILL);
        while (true) {
            const wrc = linux.wait4(child_pid, &child_status, 0, null);
            if (linux.errno(wrc) == .INTR) continue;
            break;
        }
    };

    // Child: nonblocking F_SETLK conflicts with EAGAIN, then sends 't' and
    // blocks in F_SETLKW.
    try std.testing.expectEqual(@as(u8, 't'), try readByteWithTimeout(read_end, 5_000));

    // Unlock parent lock; child's F_SETLKW acquires and sends 'd'.
    try std.testing.expectEqual(
        linux.E.SUCCESS,
        fcntlLock(parent_fd, linux.F.SETLK, F_UNLCK, 0, 10),
    );
    try std.testing.expectEqual(@as(u8, 'd'), try readByteWithTimeout(read_end, 5_000));

    while (true) {
        const wrc = linux.wait4(child_pid, &child_status, 0, null);
        switch (linux.errno(wrc)) {
            .SUCCESS => {
                try std.testing.expectEqual(@as(usize, @intCast(child_pid)), wrc);
                break;
            },
            .INTR => continue,
            else => return error.WaitFailed,
        }
    }
    child_reaped = true;
    const status_u: u32 = @bitCast(child_status);
    try std.testing.expect(linux.W.IFEXITED(status_u));
    try std.testing.expectEqual(@as(u8, 0), linux.W.EXITSTATUS(status_u));

    // BSD flock namespace with two separate opens in the parent.
    const fd1 = try openPath(lock_path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    defer closeFd(fd1);
    const fd2 = try openPath(lock_path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    defer closeFd(fd2);

    try expectOk(linux.flock(fd1, LOCK_EX | LOCK_NB));
    try std.testing.expectEqual(
        linux.E.AGAIN,
        linux.errno(linux.flock(fd2, LOCK_EX | LOCK_NB)),
    );
    try expectOk(linux.flock(fd1, LOCK_UN));
    try expectOk(linux.flock(fd2, LOCK_EX | LOCK_NB));
    try expectOk(linux.flock(fd2, LOCK_UN));
}
