const std = @import("std");
const config = @import("config.zig");
const api = @import("api.zig");
const control_mod = @import("control.zig");
const log_mod = @import("log.zig");
const test_support = @import("../test_support.zig");
const Core = @import("../core.zig").Core;
const Emulator = @import("../tape/emulator.zig").Emulator;
const TapeBackend = @import("../tape/backend.zig").TapeBackend;
const scsi_backend = @import("../scsi/backend.zig");
const ScsiBackend = scsi_backend.ScsiBackend;
const discover = @import("../scsi/discover.zig");
const fs_mod = @import("../fuse/fs.zig");
const Fs = fs_mod.Fs;
const ROOT_ID = @import("../types.zig").ROOT_ID;
const mount_mod = @import("../fuse/mount.zig");
const Mount = mount_mod.Mount;
const server_mod = @import("../fuse/server.zig");
const Server = server_mod.Server;

pub var stop_requested: std.atomic.Value(bool) = .init(false);

fn handleSignal(_: std.os.linux.SIG) callconv(.c) void {
    stop_requested.store(true, .release);
}

pub fn installSignalHandlers() void {
    const linux = std.os.linux;
    const handler = linux.Sigaction{
        .handler = .{ .handler = handleSignal },
        .mask = std.mem.zeroes(linux.sigset_t),
        .flags = 0,
    };
    _ = linux.sigaction(linux.SIG.TERM, &handler, null);
    _ = linux.sigaction(linux.SIG.INT, &handler, null);

    const ignore = linux.Sigaction{
        .handler = .{ .handler = linux.SIG.IGN },
        .mask = std.mem.zeroes(linux.sigset_t),
        .flags = 0,
    };
    _ = linux.sigaction(linux.SIG.PIPE, &ignore, null);
}

pub const RunOptions = struct {
    stop: ?*std.atomic.Value(bool) = null,
    install_signals: bool = true,
};

fn shouldStop(options: RunOptions) bool {
    if (stop_requested.load(.acquire)) return true;
    if (options.stop) |stop| return stop.load(.acquire);
    return false;
}

fn scsiImport(ctx: *anyopaque, slot: u32) anyerror!void {
    const self: *ScsiBackend = @ptrCast(@alignCast(ctx));
    return self.importCartridge(slot);
}

fn scsiExport(ctx: *anyopaque, slot: u32) anyerror!void {
    const self: *ScsiBackend = @ptrCast(@alignCast(ctx));
    return self.exportCartridge(slot);
}

const scsi_admin_vtable: api.AdminOps.VTable = .{
    .importToSlot = scsiImport,
    .exportFromSlot = scsiExport,
};

const TapeSetup = struct {
    gpa: std.mem.Allocator,
    backend: TapeBackend,
    admin: ?api.AdminOps = null,
    emulator: ?*Emulator = null,
    scsi: ?*ScsiBackend = null,

    pub fn init(io: std.Io, gpa: std.mem.Allocator, cfg: *const config.Config) !TapeSetup {
        switch (cfg.tape.backend) {
            .emulator => {
                const slot_options = try gpa.alloc(?[]const u8, cfg.tape.slots.len);
                defer gpa.free(slot_options);
                for (cfg.tape.slots, 0..) |slot, i| {
                    slot_options[i] = if (std.mem.eql(u8, slot, "-"))
                        null
                    else if (slot.len == 0)
                        ""
                    else
                        slot;
                }

                const emulator = try gpa.create(Emulator);
                errdefer gpa.destroy(emulator);
                emulator.* = try Emulator.init(io, gpa, cfg.tape.emulator_dir, .{
                    .slots = slot_options,
                    .tape_capacity_bytes = cfg.tape.tape_capacity_bytes,
                });
                return .{
                    .gpa = gpa,
                    .backend = emulator.backend(),
                    .admin = null,
                    .emulator = emulator,
                    .scsi = null,
                };
            },
            .scsi => {
                const lib_selector: discover.DeviceSelector = if (cfg.tape.library_path.len > 0)
                    .{ .path = cfg.tape.library_path }
                else
                    .{ .serial = cfg.tape.library_serial };
                const lib_path = try discover.resolve(io, gpa, lib_selector, .{});
                defer gpa.free(lib_path);

                const drive_selector: discover.DeviceSelector = if (cfg.tape.drive_path.len > 0)
                    .{ .path = cfg.tape.drive_path }
                else
                    .{ .serial = cfg.tape.drive_serial };
                const drive_path = try discover.resolve(io, gpa, drive_selector, .{});
                defer gpa.free(drive_path);

                const scsi = try ScsiBackend.open(io, gpa, .{
                    .library_path = lib_path,
                    .drive_path = drive_path,
                    .timeout_ms = cfg.tape.timeout_ms,
                    .erase_timeout_ms = cfg.tape.erase_timeout_ms,
                    .max_block_bytes = cfg.tape.max_block_bytes,
                    .max_record_bytes = cfg.tape.max_record_bytes,
                });
                errdefer scsi.destroy();
                return .{
                    .gpa = gpa,
                    .backend = scsi.backend(),
                    .admin = .{ .ctx = scsi, .vtable = &scsi_admin_vtable },
                    .emulator = null,
                    .scsi = scsi,
                };
            },
        }
    }

    pub fn deinit(self: *TapeSetup) void {
        if (self.emulator) |emulator| {
            emulator.deinit();
            self.gpa.destroy(emulator);
            self.emulator = null;
        }
        if (self.scsi) |scsi| {
            scsi.destroy();
            self.scsi = null;
        }
        self.admin = null;
    }
};

fn nowNs(io: std.Io) i64 {
    return @intCast(std.Io.Clock.real.now(io).nanoseconds);
}

fn ensureDir(io: std.Io, path: []const u8) !void {
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, path, .{});
    dir.close(io);
}

fn prepareDirs(io: std.Io, cfg: *const config.Config) !void {
    try ensureDir(io, cfg.paths.state_dir);
    if (cfg.tape.backend == .emulator) {
        try ensureDir(io, cfg.tape.emulator_dir);
    }
    if (std.fs.path.dirname(cfg.paths.control_socket)) |dir| {
        if (dir.len > 0) try ensureDir(io, dir);
    }
    if (std.fs.path.dirname(cfg.paths.log_file)) |dir| {
        if (dir.len > 0) try ensureDir(io, dir);
    }
    try config.Config.checkPaths(io, cfg);
}

const ServeGuard = struct {
    mount: *Mount,
    server: *Server,
    serve_err: *?anyerror,
    done: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    stopped: bool = false,

    fn runServer(guard: *ServeGuard) void {
        guard.server.serve() catch |err| {
            guard.serve_err.* = err;
        };
        guard.done.store(true, .release);
    }

    fn stop(self: *ServeGuard) void {
        if (self.stopped) return;
        self.stopped = true;
        self.mount.unmount();
        if (self.thread) |thread| thread.join();
        self.server.deinit();
    }
};

fn finishServeOutcome(intentional_stop: bool, serve_err: ?anyerror, server_done: bool) !void {
    if (serve_err) |err| {
        if (!intentional_stop) return err;
        return;
    }
    if (!intentional_stop and server_done) return error.FuseServerExited;
}

pub fn run(io: std.Io, gpa: std.mem.Allocator, cfg: *const config.Config, options: RunOptions) !void {
    // Only reset the process-wide flag when this invocation owns signal
    // handling; callers supplying `options.stop` keep external control.
    if (options.install_signals) {
        stop_requested.store(false, .release);
        installSignalHandlers();
    }

    try prepareDirs(io, cfg);

    const now = nowNs(io);
    var setup = try TapeSetup.init(io, gpa, cfg);
    defer setup.deinit();

    var core = try Core.open(io, gpa, .{
        .index_path = cfg.paths.index_path,
        .staging_root = cfg.paths.staging_dir,
        .now_ns = now,
        .tape_backend = setup.backend,
        .tape_policy = cfg.policyBytes(0),
    });
    defer core.close();

    // The mount enforces kernel permissions with default_permissions, so the
    // root inode must be owned by the daemon user or it cannot create files.
    try core.chown(
        ROOT_ID,
        @intCast(std.os.linux.geteuid()),
        @intCast(std.os.linux.getegid()),
        now,
    );

    const sf = try core.statfs();
    const staging_total = @as(u64, sf.blocks) * @as(u64, sf.bsize);
    core.tape.?.policy = cfg.policyBytes(staging_total);

    var logger = try log_mod.Logger.init(io, gpa, cfg.paths.log_file, 4 * 1024 * 1024);
    defer logger.deinit();
    logger.write("daemon_start", cfg.paths.mount_point, now);

    var fs = Fs.init(gpa, &core);
    defer fs.deinit();

    var mount = try Mount.mount(io, gpa, cfg.paths.mount_point, .{
        .allow_other = cfg.fuse.allow_other,
        .default_permissions = true,
        .max_read = cfg.fuse.max_read,
        .fsname = cfg.fuse.fsname,
        .subtype = if (cfg.fuse.subtype.len > 0) cfg.fuse.subtype else null,
    });
    var server = Server.init(gpa, &fs, &mount, cfg.daemon.workers) catch |err| {
        mount.unmount();
        return err;
    };
    var serve_err: ?anyerror = null;
    var guard = ServeGuard{
        .mount = &mount,
        .server = &server,
        .serve_err = &serve_err,
    };
    defer guard.stop();
    guard.thread = try std.Thread.spawn(.{}, ServeGuard.runServer, .{&guard});
    logger.write("fuse_mount", cfg.paths.mount_point, now);

    var state = api.RuntimeState{ .started_ns = now };
    var api_inst = api.Api{
        .gpa = gpa,
        .io = io,
        .core = &core,
        .fs = &fs,
        .backend = setup.backend,
        .admin = setup.admin,
        .state = &state,
        .logger = &logger,
        .maintenance_interval_ms = cfg.daemon.maintenance_interval_ms,
    };

    var control = try control_mod.ControlServer.init(io, gpa, cfg.paths.control_socket);
    defer control.deinit();
    logger.write("daemon_ready", cfg.paths.control_socket, now);

    var last_maint = now;
    const poll_ms: i32 = 100;
    const maint_interval_ns: i64 = @as(i64, cfg.daemon.maintenance_interval_ms) * 1_000_000;
    while (!shouldStop(options) and !guard.done.load(.acquire)) {
        const now1 = nowNs(io);
        _ = control.serveOnce(&api_inst, poll_ms, now1) catch |err| {
            logger.write("control_error", @errorName(err), now1);
        };
        const now2 = nowNs(io);
        if (guard.done.load(.acquire)) break;
        if (!state.paused.load(.acquire) and now2 - last_maint >= maint_interval_ns) {
            fs.lockCore();
            const result = core.runMaintenance(now2);
            fs.unlockCore();
            if (result) |_| {} else |err| logger.write("maintenance_error", @errorName(err), now2);
            last_maint = now2;
        }
    }

    const intentional_stop = shouldStop(options);
    logger.write("daemon_stop", "", nowNs(io));
    const server_done = guard.done.load(.acquire);
    guard.stop();
    if (serve_err) |err| {
        logger.write("fuse_error", @errorName(err), nowNs(io));
    } else if (!intentional_stop and server_done) {
        logger.write("fuse_error", "UnexpectedServerExit", nowNs(io));
    }
    try finishServeOutcome(intentional_stop, serve_err, server_done);
}

test "appliance daemon: emulator tape setup from config initializes backend and cleans up" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const state_dir = try test_support.tmpPath(alloc, &tmp, "state");
    defer alloc.free(state_dir);
    const emulator_dir = try test_support.tmpPath(alloc, &tmp, "emulator");
    defer alloc.free(emulator_dir);
    const mount_point = try test_support.tmpPath(alloc, &tmp, "mount");
    defer alloc.free(mount_point);
    const staging_dir = try test_support.tmpPath(alloc, &tmp, "staging");
    defer alloc.free(staging_dir);

    const text = try std.fmt.allocPrint(
        alloc,
        \\[paths]
        \\mount_point = "{s}"
        \\state_dir = "{s}"
        \\staging_dir = "{s}"
        \\[tape]
        \\backend = "emulator"
        \\emulator_dir = "{s}"
        \\slots = ["T1", "-", ""]
        \\tape_capacity_bytes = 8388608
        \\
    ,
        .{ mount_point, state_dir, staging_dir, emulator_dir },
    );
    defer alloc.free(text);

    var failure = config.Failure{};
    var cfg = try config.Config.parse(alloc, text, &failure);
    defer cfg.deinit();

    var setup = try TapeSetup.init(io, alloc, &cfg);
    defer setup.deinit();

    var inventory = try setup.backend.inventory(alloc);
    defer inventory.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 3), inventory.slots.len);
    try std.testing.expectEqual(@as(u32, 1), inventory.slots[0].slot);
    try std.testing.expect(inventory.slots[0].present);
    try std.testing.expectEqualStrings("T1", inventory.slots[0].barcode.?);
    try std.testing.expectEqual(@as(u32, 2), inventory.slots[1].slot);
    try std.testing.expect(!inventory.slots[1].present);
    try std.testing.expect(inventory.slots[1].barcode == null);
    try std.testing.expectEqual(@as(u32, 3), inventory.slots[2].slot);
    try std.testing.expect(inventory.slots[2].present);
    try std.testing.expect(inventory.slots[2].barcode == null);
    try std.testing.expect(setup.emulator != null);
    try std.testing.expect(setup.scsi == null);
    try std.testing.expect(setup.admin == null);
}

test "appliance daemon: early startup failure returns without mounting" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_dir = try test_support.tmpPath(alloc, &tmp, "state");
    defer alloc.free(state_dir);
    const staging_dir = try test_support.tmpPath(alloc, &tmp, "staging");
    defer alloc.free(staging_dir);
    const mount_point = try test_support.tmpPath(alloc, &tmp, "missing-mount");
    defer alloc.free(mount_point);
    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/lto-daemon-early-{d}.sock", .{std.os.linux.getpid()});
    defer alloc.free(socket_path);
    std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};
    const log_path = try test_support.tmpPath(alloc, &tmp, "daemon.log");
    defer alloc.free(log_path);
    try tmp.dir.createDir(io, "state", .default_dir);
    try tmp.dir.createDir(io, "staging", .default_dir);

    const text = try std.fmt.allocPrint(
        alloc,
        \\[paths]
        \\mount_point = "{s}"
        \\state_dir = "{s}"
        \\staging_dir = "{s}"
        \\control_socket = "{s}"
        \\log_file = "{s}"
        \\[tape]
        \\backend = "emulator"
        \\slots = ["T1"]
        \\
    ,
        .{ mount_point, state_dir, staging_dir, socket_path, log_path },
    );
    defer alloc.free(text);
    var cfg = try config.Config.parse(alloc, text, null);
    defer cfg.deinit();
    try std.testing.expectError(
        error.MountPointUnavailable,
        run(io, alloc, &cfg, .{ .install_signals = false }),
    );
}

test "appliance daemon: serve outcome distinguishes intentional stop and unexpected exit" {
    try finishServeOutcome(true, null, true);
    try finishServeOutcome(true, error.FuseReadFailed, true);
    try finishServeOutcome(false, null, false);
    try std.testing.expectError(error.FuseServerExited, finishServeOutcome(false, null, true));
    try std.testing.expectError(error.FuseReadFailed, finishServeOutcome(false, error.FuseReadFailed, true));
}
