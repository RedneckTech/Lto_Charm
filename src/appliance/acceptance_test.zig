//! End-to-end appliance acceptance tests exercising the real daemon lifecycle,
//! mounted FUSE filesystem, and CLI over the control socket with the emulated
//! tape backend. Gated behind `LTO_CHARM_FUSE_TESTS=1`; skipped otherwise.

const std = @import("std");
const linux = std.os.linux;

const config = @import("config.zig");
const daemon = @import("daemon.zig");
const cli = @import("cli.zig");
const test_support = @import("../test_support.zig");

const max_path = std.Io.Dir.max_path_bytes + 1;

fn acceptanceTestsEnabled() bool {
    return if (std.process.Environ.getPosix(std.testing.environ, "LTO_CHARM_FUSE_TESTS")) |value|
        std.mem.eql(u8, value, "1")
    else
        false;
}

/// Temp directories, short control socket path, and loaded config for one
/// isolated acceptance environment.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    state_dir: [:0]u8,
    staging_dir: [:0]u8,
    mount_point: [:0]u8,
    emulator_dir: [:0]u8,
    index_path: [:0]u8,
    log_file: [:0]u8,
    socket_path: []u8,
    cfg_path: [:0]u8,
    cfg: config.Config,
    cfg_active: bool = true,

    fn init(
        alloc: std.mem.Allocator,
        io: std.Io,
        tag: []const u8,
        slots_toml: []const u8,
        capacity_bytes: u64,
    ) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        try tmp.dir.createDir(io, "state", .default_dir);
        try tmp.dir.createDir(io, "staging", .default_dir);
        try tmp.dir.createDir(io, "mount", .default_dir);
        try tmp.dir.createDir(io, "emulator", .default_dir);

        const state_dir = try test_support.tmpPath(alloc, &tmp, "state");
        errdefer alloc.free(state_dir);
        const staging_dir = try test_support.tmpPath(alloc, &tmp, "staging");
        errdefer alloc.free(staging_dir);
        const mount_point = try test_support.tmpPath(alloc, &tmp, "mount");
        errdefer alloc.free(mount_point);
        const emulator_dir = try test_support.tmpPath(alloc, &tmp, "emulator");
        errdefer alloc.free(emulator_dir);
        const index_path = try test_support.tmpPath(alloc, &tmp, "index.db");
        errdefer alloc.free(index_path);
        const log_file = try test_support.tmpPath(alloc, &tmp, "ltocharmd.log");
        errdefer alloc.free(log_file);

        const socket_path = try std.fmt.allocPrint(
            alloc,
            "/tmp/lto-charm-accept-{d}-{s}.sock",
            .{ linux.getpid(), tag },
        );
        errdefer alloc.free(socket_path);
        std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

        const cfg_text = try std.fmt.allocPrint(
            alloc,
            \\[paths]
            \\mount_point = "{s}"
            \\state_dir = "{s}"
            \\staging_dir = "{s}"
            \\index_path = "{s}"
            \\control_socket = "{s}"
            \\log_file = "{s}"
            \\
            \\[tape]
            \\backend = "emulator"
            \\emulator_dir = "{s}"
            \\slots = [{s}]
            \\tape_capacity_bytes = {d}
            \\
            \\[policy]
            \\chunk_target_bytes = 65536
            \\seal_idle_seconds = 1
            \\staging_high_watermark_percent = 0
            \\staging_low_watermark_percent = 0
            \\reclaim_dead_percent = 25
            \\
            \\[fuse]
            \\allow_other = false
            \\max_read = 131072
            \\fsname = "lto_charm"
            \\subtype = "lto_charm"
            \\
            \\[daemon]
            \\maintenance_interval_ms = 50
            \\workers = 2
            \\
        ,
            .{
                mount_point,
                state_dir,
                staging_dir,
                index_path,
                socket_path,
                log_file,
                emulator_dir,
                slots_toml,
                capacity_bytes,
            },
        );
        defer alloc.free(cfg_text);
        try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = cfg_text });
        const cfg_path = try test_support.tmpPath(alloc, &tmp, "config.toml");
        errdefer alloc.free(cfg_path);

        var failure = config.Failure{};
        const cfg = try config.Config.load(io, alloc, cfg_path, &failure);

        return .{
            .tmp = tmp,
            .state_dir = state_dir,
            .staging_dir = staging_dir,
            .mount_point = mount_point,
            .emulator_dir = emulator_dir,
            .index_path = index_path,
            .log_file = log_file,
            .socket_path = socket_path,
            .cfg_path = cfg_path,
            .cfg = cfg,
        };
    }

    fn deinit(self: *Fixture, alloc: std.mem.Allocator, io: std.Io) void {
        if (self.cfg_active) {
            self.cfg.deinit();
            self.cfg_active = false;
        }
        std.Io.Dir.deleteFileAbsolute(io, self.socket_path) catch {};
        alloc.free(self.cfg_path);
        alloc.free(self.socket_path);
        alloc.free(self.log_file);
        alloc.free(self.index_path);
        alloc.free(self.emulator_dir);
        alloc.free(self.mount_point);
        alloc.free(self.staging_dir);
        alloc.free(self.state_dir);
        self.tmp.cleanup();
    }
};

/// A daemon thread running with a controllable stop flag. `stopAndJoin`
/// performs a clean shutdown (including FUSE unmount) and reports the
/// daemon's return error, if any.
const Running = struct {
    io: std.Io = undefined,
    gpa: std.mem.Allocator = undefined,
    cfg: *const config.Config = undefined,
    stop: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,
    thread: ?std.Thread = null,
    active: bool = false,

    fn threadMain(self: *Running) void {
        daemon.run(self.io, self.gpa, self.cfg, .{
            .stop = &self.stop,
            .install_signals = false,
        }) catch |err| {
            self.err = err;
        };
        self.done.store(true, .release);
    }

    fn start(
        self: *Running,
        io: std.Io,
        gpa: std.mem.Allocator,
        cfg: *const config.Config,
    ) !void {
        self.* = .{ .io = io, .gpa = gpa, .cfg = cfg };
        std.Io.Dir.deleteFileAbsolute(io, cfg.paths.control_socket) catch {};
        self.thread = try std.Thread.spawn(.{}, threadMain, .{self});
        self.active = true;

        var waited_ms: u64 = 0;
        while (waited_ms < 5000) {
            if (self.done.load(.acquire)) {
                self.thread.?.join();
                self.thread = null;
                self.active = false;
                if (self.err) |err| {
                    if (err == error.MountUnavailable) return error.SkipZigTest;
                    return err;
                }
                return error.DaemonExitedEarly;
            }
            if (cli.sendCommand(io, gpa, cfg.paths.control_socket, "ping json")) |response| {
                defer gpa.free(response);
                if (std.mem.indexOf(u8, response, "\"ok\":true") != null) return;
            } else |_| {}
            try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake);
            waited_ms += 10;
        }
        _ = self.stopAndJoin();
        return error.DaemonStartTimeout;
    }

    fn stopAndJoin(self: *Running) ?anyerror {
        if (!self.active) return self.err;
        self.stop.store(true, .release);
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        self.active = false;
        return self.err;
    }
};

const StatusExpect = struct {
    ok: bool = true,
    paused: ?bool = null,
    loaded: enum { any, null_slot, slot_one } = .any,
    loaded_barcode: ?[]const u8 = null,
    staging_zero: bool = false,
    staging_positive: bool = false,
    t1_used_positive: bool = false,
    dead_positive: bool = false,
    last_error: ?[]const u8 = null,
};

fn numberAfter(haystack: []const u8, needle: []const u8) ?u64 {
    const idx = std.mem.indexOf(u8, haystack, needle) orelse return null;
    var p = idx + needle.len;
    while (p < haystack.len and haystack[p] == ' ') p += 1;
    const start = p;
    while (p < haystack.len and haystack[p] >= '0' and haystack[p] <= '9') p += 1;
    if (p == start) return null;
    return std.fmt.parseInt(u64, haystack[start..p], 10) catch null;
}

fn stagingUsed(out: []const u8) ?u64 {
    return numberAfter(out, "\"staging\":{\"used_bytes\":");
}

fn tapeUsed(out: []const u8, barcode: []const u8) ?u64 {
    var buf: [128]u8 = undefined;
    const marker = std.fmt.bufPrint(&buf, "\"barcode\":\"{s}\"", .{barcode}) catch return null;
    const start = std.mem.indexOf(u8, out, marker) orelse return null;
    return numberAfter(out[start..], "\"used_bytes\":");
}

fn statusCheck(expect: *const StatusExpect, out: []const u8) bool {
    if (expect.ok and std.mem.indexOf(u8, out, "\"ok\":true") == null) return false;
    if (expect.paused) |paused| {
        const marker = if (paused) "\"paused\":true" else "\"paused\":false";
        if (std.mem.indexOf(u8, out, marker) == null) return false;
    }
    switch (expect.loaded) {
        .any => {},
        .null_slot => if (std.mem.indexOf(u8, out, "\"loaded_slot\":null") == null) return false,
        .slot_one => if (std.mem.indexOf(u8, out, "\"loaded_slot\":1") == null) return false,
    }
    if (expect.loaded_barcode) |barcode| {
        var buf: [128]u8 = undefined;
        const marker = std.fmt.bufPrint(&buf, "\"loaded_barcode\":\"{s}\"", .{barcode}) catch return false;
        if (std.mem.indexOf(u8, out, marker) == null) return false;
    }
    if (expect.staging_zero or expect.staging_positive) {
        const used = stagingUsed(out) orelse return false;
        if (expect.staging_zero and used != 0) return false;
        if (expect.staging_positive and used == 0) return false;
    }
    if (expect.t1_used_positive) {
        const used = tapeUsed(out, "T1") orelse return false;
        if (used == 0) return false;
    }
    if (expect.dead_positive) {
        const dead = numberAfter(out, "\"dead_bytes\":") orelse return false;
        if (dead == 0) return false;
    }
    if (expect.last_error) |err_text| {
        var buf: [256]u8 = undefined;
        const marker = std.fmt.bufPrint(&buf, "\"last_error\":\"{s}\"", .{err_text}) catch return false;
        if (std.mem.indexOf(u8, out, marker) == null) return false;
    }
    return true;
}

/// Polls CLI `--json status` until `expect` matches or 5 seconds elapse.
/// Returns an owned copy of the matching status JSON.
fn waitStatus(
    io: std.Io,
    alloc: std.mem.Allocator,
    cfg_path: []const u8,
    expect: StatusExpect,
) ![]u8 {
    var waited_ms: u64 = 0;
    while (true) {
        var res = try cli.run(io, alloc, &.{ "--config", cfg_path, "--json", "status" });
        defer res.deinit(alloc);
        if (res.exit_code == 0 and statusCheck(&expect, res.stdout)) {
            return alloc.dupe(u8, res.stdout);
        }
        if (waited_ms >= 5000) {
            std.debug.print(
                "status wait timeout; last exit={d} stdout={s} stderr={s}\n",
                .{ res.exit_code, res.stdout, res.stderr },
            );
            return error.StatusWaitTimeout;
        }
        try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake);
        waited_ms += 10;
    }
}

fn pathIn(alloc: std.mem.Allocator, mount_point: []const u8, rel: []const u8) ![:0]u8 {
    return std.fs.path.joinZ(alloc, &.{ mount_point, rel });
}

fn openPath(path: [:0]const u8, flags: linux.O, mode: linux.mode_t) !linux.fd_t {
    const rc = linux.open(path.ptr, flags, mode);
    const e = linux.errno(rc);
    if (e != .SUCCESS) {
        std.debug.print("open {s} failed: {s}\n", .{ path, @tagName(e) });
        return error.OpenFailed;
    }
    return @intCast(rc);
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

fn mkdirIn(
    alloc: std.mem.Allocator,
    mount_point: []const u8,
    rel: []const u8,
) !void {
    const path = try pathIn(alloc, mount_point, rel);
    defer alloc.free(path);
    const rc = linux.mkdirat(linux.AT.FDCWD, path.ptr, 0o755);
    const e = linux.errno(rc);
    if (e != .SUCCESS) {
        std.debug.print("mkdir {s} failed: {s}\n", .{ path, @tagName(e) });
        return error.MkdirFailed;
    }
}

fn writeFileIn(
    alloc: std.mem.Allocator,
    mount_point: []const u8,
    rel: []const u8,
    data: []const u8,
) !void {
    const path = try pathIn(alloc, mount_point, rel);
    defer alloc.free(path);
    const fd = try openPath(path, .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .TRUNC = true,
        .CLOEXEC = true,
    }, 0o644);
    defer _ = linux.close(fd);
    try writeAllFd(fd, data);
    const sync_rc = linux.fsync(fd);
    if (linux.errno(sync_rc) != .SUCCESS) return error.FsyncFailed;
}

fn readFileIn(
    alloc: std.mem.Allocator,
    mount_point: []const u8,
    rel: []const u8,
    buf: []u8,
) !usize {
    const path = try pathIn(alloc, mount_point, rel);
    defer alloc.free(path);
    const fd = try openPath(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    defer _ = linux.close(fd);
    var total: usize = 0;
    while (total < buf.len) {
        const rc = linux.read(fd, buf[total..].ptr, buf.len - total);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                total += rc;
            },
            .INTR => continue,
            else => return error.ReadFailed,
        }
    }
    return total;
}

fn editBytesIn(
    alloc: std.mem.Allocator,
    mount_point: []const u8,
    rel: []const u8,
    data: []const u8,
) !void {
    const path = try pathIn(alloc, mount_point, rel);
    defer alloc.free(path);
    const fd = try openPath(path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    defer _ = linux.close(fd);
    try pwriteAll(fd, data, 0);
}

fn unlinkIn(
    alloc: std.mem.Allocator,
    mount_point: []const u8,
    rel: []const u8,
    flags: u32,
) !void {
    const path = try pathIn(alloc, mount_point, rel);
    defer alloc.free(path);
    const rc = linux.unlinkat(linux.AT.FDCWD, path.ptr, flags);
    const e = linux.errno(rc);
    if (e != .SUCCESS) {
        std.debug.print("unlink {s} failed: {s}\n", .{ path, @tagName(e) });
        return error.UnlinkFailed;
    }
}

fn statSizeIn(
    alloc: std.mem.Allocator,
    mount_point: []const u8,
    rel: []const u8,
) !u64 {
    const path = try pathIn(alloc, mount_point, rel);
    defer alloc.free(path);
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, path.ptr, 0, linux.STATX.BASIC_STATS, &st);
    const e = linux.errno(rc);
    if (e != .SUCCESS) {
        std.debug.print("stat {s} failed: {s}\n", .{ path, @tagName(e) });
        return error.StatFailed;
    }
    return st.size;
}

fn fillPattern(buf: []u8) void {
    for (buf, 0..) |*b, i| b.* = @intCast((i % 251) + 1);
}

fn expectExit(res: *const cli.Result, expected: u8) !void {
    if (res.exit_code != expected) {
        std.debug.print(
            "unexpected CLI exit {d} (expected {d}); stdout={s} stderr={s}\n",
            .{ res.exit_code, expected, res.stdout, res.stderr },
        );
    }
    try std.testing.expectEqual(expected, res.exit_code);
}

test "appliance acceptance: daemon lifecycle, sealing, recall, edit, reclaim, restart, pause/resume" {
    if (!acceptanceTestsEnabled()) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var fx = try Fixture.init(alloc, io, "main", "\"T1\", \"T2\"", 2 * 1024 * 1024);
    defer fx.deinit(alloc, io);

    var running = Running{};
    defer _ = running.stopAndJoin();
    try running.start(io, alloc, &fx.cfg);

    // 1. Initial status: ok with no tape loaded.
    {
        const status = try waitStatus(io, alloc, fx.cfg_path, .{
            .ok = true,
            .loaded = .null_slot,
        });
        defer alloc.free(status);
    }

    // 2. Initialize T1 -> blank tape, loaded in slot 1.
    {
        var res = try cli.run(io, alloc, &.{ "--config", fx.cfg_path, "tape", "init", "T1" });
        defer res.deinit(alloc);
        try expectExit(&res, 0);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "initialized T1") != null);
        try std.testing.expectEqual(@as(usize, 0), res.stderr.len);
    }
    {
        var res = try cli.run(io, alloc, &.{ "--config", fx.cfg_path, "--json", "tapes" });
        defer res.deinit(alloc);
        try expectExit(&res, 0);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "\"barcode\":\"T1\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "\"state\":\"blank\"") != null);
    }
    {
        const status = try waitStatus(io, alloc, fx.cfg_path, .{
            .ok = true,
            .loaded = .slot_one,
            .loaded_barcode = "T1",
        });
        defer alloc.free(status);
    }

    // 3. Create docs/a.txt with a 200_000-byte pattern through the mount.
    const original = try alloc.alloc(u8, 200_000);
    defer alloc.free(original);
    fillPattern(original);
    {
        try mkdirIn(alloc, fx.mount_point, "docs");
        try writeFileIn(alloc, fx.mount_point, "docs/a.txt", original);
        try std.testing.expectEqual(@as(u64, 200_000), try statSizeIn(alloc, fx.mount_point, "docs/a.txt"));
    }

    // 4. Maintenance seals it; reading recalls it and release evicts the clean
    // recall copy from staging again.
    {
        const status = try waitStatus(io, alloc, fx.cfg_path, .{
            .staging_zero = true,
            .t1_used_positive = true,
        });
        defer alloc.free(status);
    }
    {
        const readback = try alloc.alloc(u8, original.len);
        defer alloc.free(readback);
        const n = try readFileIn(alloc, fx.mount_point, "docs/a.txt", readback);
        try std.testing.expectEqual(original.len, n);
        try std.testing.expectEqualSlices(u8, original, readback);
    }
    {
        const status = try waitStatus(io, alloc, fx.cfg_path, .{
            .staging_zero = true,
            .t1_used_positive = true,
        });
        defer alloc.free(status);
    }

    // 5. Edit the archived file in place: promote, write, seal; the old version
    // becomes dead and the read returns the edited content.
    {
        const edited_prefix = "ZZZZZZZZZZ";
        try editBytesIn(alloc, fx.mount_point, "docs/a.txt", edited_prefix);
    }
    {
        const status = try waitStatus(io, alloc, fx.cfg_path, .{
            .staging_zero = true,
            .dead_positive = true,
        });
        defer alloc.free(status);
    }
    {
        const expected = try alloc.alloc(u8, original.len);
        defer alloc.free(expected);
        fillPattern(expected);
        @memset(expected[0..10], 'Z');

        const readback = try alloc.alloc(u8, expected.len);
        defer alloc.free(readback);
        const n = try readFileIn(alloc, fx.mount_point, "docs/a.txt", readback);
        try std.testing.expectEqual(expected.len, n);
        try std.testing.expectEqualSlices(u8, expected, readback);

        // Read-close evicts the clean recall copy.
        const status = try waitStatus(io, alloc, fx.cfg_path, .{ .staging_zero = true });
        alloc.free(status);
    }
    {
        var res = try cli.run(io, alloc, &.{ "--config", fx.cfg_path, "--json", "status" });
        defer res.deinit(alloc);
        try expectExit(&res, 0);
        const dead = numberAfter(res.stdout, "\"dead_bytes\":") orelse 0;
        try std.testing.expect(dead > 0);
    }

    // 6. Create a surviving file, seal it, delete the edited tree, and reclaim.
    try writeFileIn(alloc, fx.mount_point, "keep.txt", "keep");
    {
        const status = try waitStatus(io, alloc, fx.cfg_path, .{
            .staging_zero = true,
            .t1_used_positive = true,
        });
        defer alloc.free(status);
    }
    try unlinkIn(alloc, fx.mount_point, "docs/a.txt", 0);
    try unlinkIn(alloc, fx.mount_point, "docs", linux.AT.REMOVEDIR);
    {
        var res = try cli.run(io, alloc, &.{ "--config", fx.cfg_path, "reclaim" });
        defer res.deinit(alloc);
        try expectExit(&res, 0);
        const no_candidates = std.mem.indexOf(u8, res.stdout, "no reclaim candidates") != null;
        const reclaimed = std.mem.indexOf(u8, res.stdout, "reclaimed tapes:") != null;
        try std.testing.expect(no_candidates or reclaimed);
    }
    {
        var readback: [4]u8 = undefined;
        const n = try readFileIn(alloc, fx.mount_point, "keep.txt", &readback);
        try std.testing.expectEqual(@as(usize, 4), n);
        try std.testing.expectEqualStrings("keep", &readback);
    }
    {
        var res = try cli.run(io, alloc, &.{ "--config", fx.cfg_path, "--json", "status" });
        defer res.deinit(alloc);
        try expectExit(&res, 0);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "\"ok\":true") != null);
    }

    // 7. Pause holds staged data across maintenance intervals; resume seals it.
    {
        var res = try cli.run(io, alloc, &.{ "--config", fx.cfg_path, "pause" });
        defer res.deinit(alloc);
        try expectExit(&res, 0);
    }
    {
        const status = try waitStatus(io, alloc, fx.cfg_path, .{ .paused = true });
        defer alloc.free(status);
    }
    const p_data = try alloc.alloc(u8, 1000);
    defer alloc.free(p_data);
    fillPattern(p_data);
    try writeFileIn(alloc, fx.mount_point, "p.txt", p_data);
    try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(300), .awake);
    {
        const status = try waitStatus(io, alloc, fx.cfg_path, .{
            .paused = true,
            .staging_positive = true,
        });
        defer alloc.free(status);
    }
    {
        var res = try cli.run(io, alloc, &.{ "--config", fx.cfg_path, "resume" });
        defer res.deinit(alloc);
        try expectExit(&res, 0);
    }
    {
        const status = try waitStatus(io, alloc, fx.cfg_path, .{
            .paused = false,
            .staging_zero = true,
        });
        defer alloc.free(status);
    }
    {
        const readback = try alloc.alloc(u8, p_data.len);
        defer alloc.free(readback);
        const n = try readFileIn(alloc, fx.mount_point, "p.txt", readback);
        try std.testing.expectEqual(p_data.len, n);
        try std.testing.expectEqualSlices(u8, p_data, readback);
        const status = try waitStatus(io, alloc, fx.cfg_path, .{ .staging_zero = true });
        alloc.free(status);
    }

    // 8. Restart: clean unmount, fresh daemon/core on the same state, archived
    // files remain readable after recall.
    {
        const err = running.stopAndJoin();
        if (err) |daemon_err| {
            std.debug.print("daemon shutdown failed: {s}\n", .{@errorName(daemon_err)});
            return daemon_err;
        }
    }
    try running.start(io, alloc, &fx.cfg);
    {
        const status = try waitStatus(io, alloc, fx.cfg_path, .{ .ok = true });
        defer alloc.free(status);
    }
    {
        var keep_buf: [4]u8 = undefined;
        const n = try readFileIn(alloc, fx.mount_point, "keep.txt", &keep_buf);
        try std.testing.expectEqual(@as(usize, 4), n);
        try std.testing.expectEqualStrings("keep", &keep_buf);
    }
    {
        const readback = try alloc.alloc(u8, p_data.len);
        defer alloc.free(readback);
        const n = try readFileIn(alloc, fx.mount_point, "p.txt", readback);
        try std.testing.expectEqual(p_data.len, n);
        try std.testing.expectEqualSlices(u8, p_data, readback);
    }
    {
        const err = running.stopAndJoin();
        try std.testing.expect(err == null);
    }
}

test "appliance acceptance: fault drill no blank tape preserves staging and reports status" {
    if (!acceptanceTestsEnabled()) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var fx = try Fixture.init(alloc, io, "fault", "\"T9\"", 131072);
    defer fx.deinit(alloc, io);

    var running = Running{};
    defer _ = running.stopAndJoin();
    try running.start(io, alloc, &fx.cfg);

    {
        var res = try cli.run(io, alloc, &.{ "--config", fx.cfg_path, "tape", "init", "T9" });
        defer res.deinit(alloc);
        try expectExit(&res, 0);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "initialized T9") != null);
    }

    const data = try alloc.alloc(u8, 300_000);
    defer alloc.free(data);
    fillPattern(data);
    try writeFileIn(alloc, fx.mount_point, "big.bin", data);

    // Maintenance tries to seal; the first chunk fits but the next needs a
    // second blank tape, so the job fails with NoUsableTape.
    {
        const status = try waitStatus(io, alloc, fx.cfg_path, .{
            .ok = true,
            .staging_positive = true,
            .last_error = "NoUsableTape",
        });
        defer alloc.free(status);
    }

    // Staged bytes remain intact and readable through the mount.
    {
        const readback = try alloc.alloc(u8, data.len);
        defer alloc.free(readback);
        const n = try readFileIn(alloc, fx.mount_point, "big.bin", readback);
        try std.testing.expectEqual(data.len, n);
        try std.testing.expectEqualSlices(u8, data, readback);
        try std.testing.expectEqual(@as(u64, 300_000), try statSizeIn(alloc, fx.mount_point, "big.bin"));
    }

    // Daemon still responds and reports the failed seal alongside staged data.
    {
        var res = try cli.run(io, alloc, &.{ "--config", fx.cfg_path, "--json", "status" });
        defer res.deinit(alloc);
        try expectExit(&res, 0);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "\"ok\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, "\"last_error\":\"NoUsableTape\"") != null);
        const used = stagingUsed(res.stdout) orelse 0;
        try std.testing.expect(used > 0);
    }

    {
        const err = running.stopAndJoin();
        try std.testing.expect(err == null);
    }
}
