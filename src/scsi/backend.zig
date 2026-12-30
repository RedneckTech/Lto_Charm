const std = @import("std");
const Core = @import("../core.zig").Core;
const types = @import("../types.zig");
const namespace = @import("../namespace.zig");
const test_support = @import("../test_support.zig");
const tape_types = @import("../tape/types.zig");
const fake = @import("fake.zig");
const linux_sg = @import("linux_sg.zig");
const Library = @import("library.zig").Library;
const Drive = @import("drive.zig").Drive;
const backend_mod = @import("../tape/backend.zig");
const TapeBackend = backend_mod.TapeBackend;

pub const OpenOptions = struct {
    library_path: []const u8,
    drive_path: []const u8,
    timeout_ms: u32 = 60_000,
    erase_timeout_ms: u32 = 4 * 60 * 60 * 1000,
    max_block_bytes: usize = 1024 * 1024,
    max_record_bytes: usize = 64 * 1024 * 1024 + 4096,
};

pub const ScsiBackend = struct {
    gpa: std.mem.Allocator,
    library: Library,
    drive: Drive,
    library_sg: ?*linux_sg.SgDevice = null,
    drive_sg: ?*linux_sg.SgDevice = null,

    pub fn open(io: std.Io, gpa: std.mem.Allocator, options: OpenOptions) !*ScsiBackend {
        const library_sg = try gpa.create(linux_sg.SgDevice);
        errdefer gpa.destroy(library_sg);
        library_sg.* = try linux_sg.SgDevice.open(io, options.library_path, options.timeout_ms);
        errdefer library_sg.close();

        const drive_sg = try gpa.create(linux_sg.SgDevice);
        errdefer gpa.destroy(drive_sg);
        drive_sg.* = try linux_sg.SgDevice.open(io, options.drive_path, options.timeout_ms);
        errdefer drive_sg.close();

        var library = try Library.init(gpa, library_sg.transport());
        errdefer library.deinit();

        var drive = try Drive.init(gpa, drive_sg.transport(), .{
            .max_block_bytes = options.max_block_bytes,
            .max_record_bytes = options.max_record_bytes,
            .timeout_ms = options.timeout_ms,
            .erase_timeout_ms = options.erase_timeout_ms,
        });
        errdefer drive.deinit();

        const self = try gpa.create(ScsiBackend);
        self.* = .{
            .gpa = gpa,
            .library = library,
            .drive = drive,
            .library_sg = library_sg,
            .drive_sg = drive_sg,
        };
        return self;
    }

    pub fn create(gpa: std.mem.Allocator, library: Library, drive: Drive) !*ScsiBackend {
        const self = try gpa.create(ScsiBackend);
        self.* = .{
            .gpa = gpa,
            .library = library,
            .drive = drive,
            .library_sg = null,
            .drive_sg = null,
        };
        return self;
    }

    pub fn destroy(self: *ScsiBackend) void {
        self.library.deinit();
        self.drive.deinit();
        if (self.library_sg) |device| {
            device.close();
            self.gpa.destroy(device);
        }
        if (self.drive_sg) |device| {
            device.close();
            self.gpa.destroy(device);
        }
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    pub fn importCartridge(self: *ScsiBackend, slot: u32) Library.MoveError!void {
        return self.library.importCartridge(slot);
    }

    pub fn exportCartridge(self: *ScsiBackend, slot: u32) Library.MoveError!void {
        return self.library.exportCartridge(slot);
    }

    pub fn backend(self: *ScsiBackend) TapeBackend {
        return .{ .ctx = self, .vtable = &vtable };
    }

    fn inventoryVtable(ctx: *anyopaque, allocator: std.mem.Allocator) backend_mod.Error!backend_mod.Inventory {
        const self: *ScsiBackend = @ptrCast(@alignCast(ctx));
        return self.library.inventory(allocator);
    }

    fn loadVtable(ctx: *anyopaque, slot: u32) backend_mod.Error!void {
        const self: *ScsiBackend = @ptrCast(@alignCast(ctx));
        try self.library.load(slot);
        self.drive.invalidatePosition();
    }

    fn unloadVtable(ctx: *anyopaque) backend_mod.Error!void {
        const self: *ScsiBackend = @ptrCast(@alignCast(ctx));
        try self.library.unload();
        self.drive.invalidatePosition();
    }

    fn eraseVtable(ctx: *anyopaque) backend_mod.Error!void {
        const self: *ScsiBackend = @ptrCast(@alignCast(ctx));
        return self.drive.erase();
    }

    fn writeRecordVtable(ctx: *anyopaque, bytes: []const u8) backend_mod.Error!u64 {
        const self: *ScsiBackend = @ptrCast(@alignCast(ctx));
        return self.drive.writeRecord(bytes);
    }

    fn readRecordAtVtable(ctx: *anyopaque, allocator: std.mem.Allocator, offset: u64) backend_mod.Error![]u8 {
        const self: *ScsiBackend = @ptrCast(@alignCast(ctx));
        return self.drive.readRecordAt(allocator, offset);
    }

    fn capacityBytesVtable(ctx: *anyopaque) backend_mod.Error!u64 {
        const self: *ScsiBackend = @ptrCast(@alignCast(ctx));
        return self.drive.capacityBytes();
    }

    fn remainingBytesVtable(ctx: *anyopaque) backend_mod.Error!u64 {
        const self: *ScsiBackend = @ptrCast(@alignCast(ctx));
        return self.drive.remainingBytes();
    }

    fn syncVtable(ctx: *anyopaque) backend_mod.Error!void {
        const self: *ScsiBackend = @ptrCast(@alignCast(ctx));
        return self.drive.sync();
    }

    const vtable = TapeBackend.VTable{
        .inventory = inventoryVtable,
        .load = loadVtable,
        .unload = unloadVtable,
        .erase = eraseVtable,
        .writeRecord = writeRecordVtable,
        .readRecordAt = readRecordAtVtable,
        .capacityBytes = capacityBytesVtable,
        .remainingBytes = remainingBytesVtable,
        .sync = syncVtable,
    };
};

test "scsi backend: Core seal, tape swap, and recall round-trip through fake SCSI library" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const index_path = try test_support.tmpPath(alloc, &tmp, "index.db");
    defer alloc.free(index_path);
    const staging_root = try test_support.tmpPath(alloc, &tmp, "staging");
    defer alloc.free(staging_root);

    const fake_lib = try alloc.create(fake.FakeLibrary);
    defer alloc.destroy(fake_lib);
    fake_lib.* = try fake.FakeLibrary.init(alloc, .{
        .model = .tl2000,
        .slots = &.{ "T1", "T2" },
        .capacity_bytes = 8 * 1024 * 1024,
        .initial_loaded_slot = null,
    });
    defer fake_lib.deinit();

    const library = try Library.init(alloc, fake_lib.changerTransport());
    const drive = try Drive.init(alloc, fake_lib.driveTransport(), .{
        .max_block_bytes = 64 * 1024,
        .max_record_bytes = 1024 * 1024,
    });
    const scsi = try ScsiBackend.create(alloc, library, drive);
    defer scsi.destroy();

    var core = try Core.open(std.testing.io, alloc, .{
        .index_path = index_path,
        .staging_root = staging_root,
        .now_ns = 1000,
        .tape_backend = scsi.backend(),
        .tape_policy = .{
            .chunk_target_bytes = 64 * 1024,
            .seal_idle_ns = 100,
        },
    });
    defer core.close();

    try core.initializeTape("T1", 1001);
    {
        const infos = try core.listTapes(alloc);
        defer core.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 2), infos.len);
        try std.testing.expectEqualStrings("T1", infos[0].barcode);
        try std.testing.expectEqual(tape_types.TapeState.blank, infos[0].state);
        try std.testing.expectEqual(@as(u64, 8 * 1024 * 1024), infos[0].capacity_bytes);
        try std.testing.expectEqualStrings("T2", infos[1].barcode);
        try std.testing.expectEqual(tape_types.TapeState.unformatted, infos[1].state);
    }
    try std.testing.expectEqual(@as(?u32, 1), fake_lib.loaded_slot);

    const file = try core.createFile(types.ROOT_ID, "a", 0o644, 1000, 1000, 1100);
    const pattern = try alloc.alloc(u8, 200_000);
    defer alloc.free(pattern);
    for (pattern, 0..) |*byte, i| byte.* = @intCast(i % 251 + 1);

    try std.testing.expectEqual(@as(usize, 200_000), try core.writeFile(file.id, 0, pattern, 1100));
    _ = try core.requestJob(.seal_pressure, null, 2000);
    try std.testing.expectEqual(@as(usize, 1), try core.runPendingJobs(2000, 10));
    try std.testing.expectEqual(@as(u64, 0), try core.stagingUsageBytes());
    try std.testing.expectEqual(
        types.VersionState.archived,
        (try namespace.getVersionInfo(&core.index, file.current_version_id.?)).state,
    );
    {
        const infos = try core.listTapes(alloc);
        defer core.freeTapeInfos(alloc, infos);
        try std.testing.expect(infos[0].used_bytes > 0);
    }

    try core.initializeTape("T2", 3000);
    {
        const infos = try core.listTapes(alloc);
        defer core.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 2), infos.len);
        try std.testing.expectEqualStrings("T2", infos[1].barcode);
        try std.testing.expectEqual(tape_types.TapeState.blank, infos[1].state);
    }
    try std.testing.expectEqual(@as(?u32, 2), fake_lib.loaded_slot);

    const out = try alloc.alloc(u8, 200_000);
    defer alloc.free(out);
    try std.testing.expectEqual(@as(usize, 200_000), try core.readFile(file.id, 0, out, 4000));
    try std.testing.expectEqualSlices(u8, pattern, out);
}

test "scsi backend: mail-slot import and export delegate through ScsiBackend" {
    const alloc = std.testing.allocator;

    const fake_lib = try alloc.create(fake.FakeLibrary);
    defer alloc.destroy(fake_lib);
    fake_lib.* = try fake.FakeLibrary.init(alloc, .{
        .model = .tl2000,
        .slots = &.{ "T1", null },
        .mail_slot = "M1",
    });
    defer fake_lib.deinit();

    const library = try Library.init(alloc, fake_lib.changerTransport());
    const drive = try Drive.init(alloc, fake_lib.driveTransport(), .{
        .max_block_bytes = 64 * 1024,
        .max_record_bytes = 1024 * 1024,
    });
    const scsi = try ScsiBackend.create(alloc, library, drive);
    defer scsi.destroy();

    try scsi.importCartridge(2);
    try std.testing.expect(fake_lib.slots[1].present);
    try std.testing.expectEqualStrings("M1", fake_lib.slots[1].barcode.?);
    try std.testing.expect(!fake_lib.io_present);
    try std.testing.expect(fake_lib.io_cartridge == null);

    try scsi.exportCartridge(2);
    try std.testing.expect(!fake_lib.slots[1].present);
    try std.testing.expect(fake_lib.slots[1].barcode == null);
    try std.testing.expect(fake_lib.io_present);
    try std.testing.expectEqualStrings("M1", fake_lib.io_cartridge.?);

    try std.testing.expectError(error.InvalidSlot, scsi.importCartridge(0));
    try std.testing.expectError(error.SlotEmpty, scsi.exportCartridge(2));
}

test "scsi backend: open fails cleanly for missing device paths" {
    try std.testing.expectError(
        error.FileNotFound,
        ScsiBackend.open(std.testing.io, std.testing.allocator, .{
            .library_path = "/nonexistent/lto-charm-sg0",
            .drive_path = "/nonexistent/lto-charm-sg1",
        }),
    );
}
