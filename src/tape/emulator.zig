const std = @import("std");
const backend_mod = @import("backend.zig");
const TapeBackend = backend_mod.TapeBackend;
const test_support = @import("../test_support.zig");

pub const Options = struct {
    slots: []const ?[]const u8 = &.{}, // index 0 = slot 1; null empty, "" present unlabelled, non-empty barcode
    tape_capacity_bytes: u64 = 800 * 1024 * 1024 * 1024,
};

pub const Emulator = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    dir: std.Io.Dir,
    slots: []?[]u8, // owned copies; null empty, empty string unlabelled
    loaded_slot: ?u32,
    tape_capacity_bytes: u64,
    fail_writes_remaining: u32 = 0,
    fail_write_at: ?u64 = null,
    fail_erases_remaining: u32 = 0,
    fail_syncs_remaining: u32 = 0,
    fail_sync_at: ?u64 = null,
    fail_next_load: bool = false,
    fail_next_remaining: bool = false,
    fail_next_capacity: bool = false,
    write_calls: u64 = 0,
    read_calls: u64 = 0,
    erase_calls: u64 = 0,
    sync_calls: u64 = 0,
    load_calls: u64 = 0,
    unload_calls: u64 = 0,

    pub fn init(io: std.Io, gpa: std.mem.Allocator, root_path: []const u8, options: Options) !Emulator {
        const dir = try std.Io.Dir.cwd().createDirPathOpen(io, root_path, .{});
        errdefer dir.close(io);

        const slots = try gpa.alloc(?[]u8, options.slots.len);
        var initialized: usize = 0;
        errdefer {
            for (slots[0..initialized]) |maybe| {
                if (maybe) |barcode| gpa.free(barcode);
            }
            gpa.free(slots);
        }
        for (options.slots, 0..) |option, i| {
            slots[i] = if (option) |barcode| try gpa.dupe(u8, barcode) else null;
            initialized = i + 1;
        }
        return .{
            .io = io,
            .gpa = gpa,
            .dir = dir,
            .slots = slots,
            .loaded_slot = null,
            .tape_capacity_bytes = options.tape_capacity_bytes,
        };
    }

    pub fn deinit(self: *Emulator) void {
        for (self.slots) |maybe| {
            if (maybe) |barcode| self.gpa.free(barcode);
        }
        self.gpa.free(self.slots);
        self.dir.close(self.io);
    }

    /// Keep the Emulator at a stable address while its backend is used.
    pub fn backend(self: *Emulator) TapeBackend {
        return .{ .ctx = self, .vtable = &vtable };
    }

    pub fn failNextWrites(self: *Emulator, count: u32) void {
        self.fail_writes_remaining = count;
    }

    /// Fails the write call with this 1-based ordinal (other writes succeed).
    pub fn failWriteAt(self: *Emulator, call_index: u64) void {
        self.fail_write_at = call_index;
    }

    pub fn failNextErases(self: *Emulator, count: u32) void {
        self.fail_erases_remaining = count;
    }

    pub fn failNextSyncs(self: *Emulator, count: u32) void {
        self.fail_syncs_remaining = count;
    }

    /// Fails the sync call with this 1-based ordinal (other syncs succeed).
    pub fn failSyncAt(self: *Emulator, call_index: u64) void {
        self.fail_sync_at = call_index;
    }

    pub fn failNextLoad(self: *Emulator) void {
        self.fail_next_load = true;
    }

    pub fn failNextRemaining(self: *Emulator) void {
        self.fail_next_remaining = true;
    }

    pub fn failNextCapacity(self: *Emulator) void {
        self.fail_next_capacity = true;
    }

    pub fn resetCounters(self: *Emulator) void {
        self.write_calls = 0;
        self.read_calls = 0;
        self.erase_calls = 0;
        self.sync_calls = 0;
        self.load_calls = 0;
        self.unload_calls = 0;
    }
};

const vtable: TapeBackend.VTable = .{
    .inventory = inventory,
    .load = load,
    .unload = unload,
    .erase = erase,
    .writeRecord = writeRecord,
    .readRecordAt = readRecordAt,
    .capacityBytes = capacityBytes,
    .remainingBytes = remainingBytes,
    .sync = sync,
};

fn emulatorFromCtx(ctx: *anyopaque) *Emulator {
    return @ptrCast(@alignCast(ctx));
}

fn requireLoaded(self: *Emulator) backend_mod.Error!u32 {
    return self.loaded_slot orelse error.DriveEmpty;
}

fn tapeName(slot: u32, buf: *[32]u8) backend_mod.Error![]const u8 {
    return std.fmt.bufPrint(buf, "slot-{d}.tape", .{slot}) catch error.ReadFailed;
}

fn payloadUsed(file: std.Io.File, io: std.Io, file_size: u64) backend_mod.Error!u64 {
    var pos: u64 = 0;
    var used: u64 = 0;
    while (pos < file_size) {
        if (file_size - pos < 4) return error.CorruptRecord;
        var header: [4]u8 = undefined;
        const header_read = file.readPositionalAll(io, &header, pos) catch return error.ReadFailed;
        if (header_read != header.len) return error.CorruptRecord;
        const len: u64 = std.mem.readInt(u32, &header, .little);
        const payload_start = pos + 4;
        if (len > file_size - payload_start) return error.CorruptRecord;
        used = std.math.add(u64, used, len) catch return error.CorruptRecord;
        pos = payload_start + len;
    }
    return used;
}

fn appendRecord(self: *Emulator, file: std.Io.File, offset: u64, bytes: []const u8) backend_mod.Error!void {
    var header: [4]u8 = undefined;
    std.mem.writeInt(u32, &header, @intCast(bytes.len), .little);
    file.writePositionalAll(self.io, &header, offset) catch return error.WriteFailed;
    if (bytes.len > 0) {
        file.writePositionalAll(self.io, bytes, offset + 4) catch return error.WriteFailed;
    }
}

fn exceedsCapacity(capacity: u64, used: u64, add_len: usize) bool {
    if (used > capacity) return true;
    return @as(u64, @intCast(add_len)) > capacity - used;
}

fn inventory(ctx: *anyopaque, allocator: std.mem.Allocator) backend_mod.Error!backend_mod.Inventory {
    const self = emulatorFromCtx(ctx);
    const statuses = allocator.alloc(backend_mod.SlotStatus, self.slots.len) catch return error.ReadFailed;
    var filled: usize = 0;
    errdefer {
        for (statuses[0..filled]) |status| {
            if (status.barcode) |barcode| allocator.free(barcode);
        }
        allocator.free(statuses);
    }
    for (self.slots, 0..) |maybe, i| {
        statuses[i] = .{
            .slot = @intCast(i + 1),
            .present = maybe != null,
            .barcode = null,
        };
        if (maybe) |barcode| {
            if (barcode.len > 0) {
                statuses[i].barcode = allocator.dupe(u8, barcode) catch return error.ReadFailed;
            }
        }
        filled = i + 1;
    }
    return .{ .slots = statuses, .loaded_slot = self.loaded_slot };
}

fn load(ctx: *anyopaque, slot: u32) backend_mod.Error!void {
    const self = emulatorFromCtx(ctx);
    self.load_calls += 1;
    if (self.fail_next_load) {
        self.fail_next_load = false;
        return error.LoadFailed;
    }
    if (slot == 0) return error.InvalidSlot;
    const index: usize = @intCast(slot - 1);
    if (index >= self.slots.len) return error.InvalidSlot;
    if (self.loaded_slot != null) return error.DriveOccupied;
    if (self.slots[index] == null) return error.SlotEmpty;
    self.loaded_slot = slot;
}

fn unload(ctx: *anyopaque) backend_mod.Error!void {
    const self = emulatorFromCtx(ctx);
    self.unload_calls += 1;
    if (self.loaded_slot == null) return error.DriveEmpty;
    self.loaded_slot = null;
}

fn erase(ctx: *anyopaque) backend_mod.Error!void {
    const self = emulatorFromCtx(ctx);
    self.erase_calls += 1;
    if (self.fail_erases_remaining > 0) {
        self.fail_erases_remaining -= 1;
        return error.EraseFailed;
    }
    const slot = try requireLoaded(self);
    var name_buf: [32]u8 = undefined;
    const name = try tapeName(slot, &name_buf);
    var file = self.dir.openFile(self.io, name, .{ .mode = .read_write }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return error.EraseFailed,
    };
    defer file.close(self.io);
    file.setLength(self.io, 0) catch return error.EraseFailed;
}

fn writeRecord(ctx: *anyopaque, bytes: []const u8) backend_mod.Error!u64 {
    const self = emulatorFromCtx(ctx);
    self.write_calls += 1;
    const slot = try requireLoaded(self);
    if (self.fail_writes_remaining > 0) {
        self.fail_writes_remaining -= 1;
        return error.WriteFailed;
    }
    if (self.fail_write_at) |ordinal| {
        if (self.write_calls == ordinal) {
            self.fail_write_at = null;
            return error.WriteFailed;
        }
    }
    if (bytes.len > std.math.maxInt(u32)) return error.WriteFailed;

    var name_buf: [32]u8 = undefined;
    const name = try tapeName(slot, &name_buf);

    const existing = self.dir.openFile(self.io, name, .{ .mode = .read_write }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return error.WriteFailed,
    };
    if (existing) |file| {
        defer file.close(self.io);
        const size = (file.stat(self.io) catch return error.WriteFailed).size;
        const used = try payloadUsed(file, self.io, size);
        if (exceedsCapacity(self.tape_capacity_bytes, used, bytes.len)) return error.TapeFull;
        try appendRecord(self, file, size, bytes);
        return size;
    }

    if (exceedsCapacity(self.tape_capacity_bytes, 0, bytes.len)) return error.TapeFull;
    const file = self.dir.createFile(self.io, name, .{
        .truncate = false,
        .read = true,
    }) catch return error.WriteFailed;
    defer file.close(self.io);
    try appendRecord(self, file, 0, bytes);
    return 0;
}

fn readRecordAt(
    ctx: *anyopaque,
    allocator: std.mem.Allocator,
    offset: u64,
) backend_mod.Error![]u8 {
    const self = emulatorFromCtx(ctx);
    self.read_calls += 1;
    const slot = try requireLoaded(self);
    var name_buf: [32]u8 = undefined;
    const name = try tapeName(slot, &name_buf);
    var file = self.dir.openFile(self.io, name, .{ .mode = .read_only }) catch |err| switch (err) {
        error.FileNotFound => return error.RecordNotFound,
        else => return error.ReadFailed,
    };
    defer file.close(self.io);
    const file_size = (file.stat(self.io) catch return error.ReadFailed).size;
    if (offset >= file_size) return error.RecordNotFound;

    var pos: u64 = 0;
    while (pos < file_size) {
        if (offset < pos) return error.RecordNotFound;
        if (file_size - pos < 4) return error.CorruptRecord;
        var header: [4]u8 = undefined;
        const header_read = file.readPositionalAll(self.io, &header, pos) catch return error.ReadFailed;
        if (header_read != header.len) return error.CorruptRecord;
        const len: u64 = std.mem.readInt(u32, &header, .little);
        const payload_start = pos + 4;
        if (len > file_size - payload_start) return error.CorruptRecord;
        if (offset == pos) {
            const payload_len: usize = @intCast(len);
            const bytes = allocator.alloc(u8, payload_len) catch return error.ReadFailed;
            errdefer allocator.free(bytes);
            if (payload_len > 0) {
                const got = file.readPositionalAll(self.io, bytes, payload_start) catch return error.ReadFailed;
                if (got != payload_len) return error.CorruptRecord;
            }
            return bytes;
        }
        const next = payload_start + len;
        if (offset < next) return error.RecordNotFound;
        pos = next;
    }
    return error.RecordNotFound;
}

fn capacityBytes(ctx: *anyopaque) backend_mod.Error!u64 {
    const self = emulatorFromCtx(ctx);
    if (self.fail_next_capacity) {
        self.fail_next_capacity = false;
        return error.ReadFailed;
    }
    _ = try requireLoaded(self);
    return self.tape_capacity_bytes;
}

fn remainingBytes(ctx: *anyopaque) backend_mod.Error!u64 {
    const self = emulatorFromCtx(ctx);
    if (self.fail_next_remaining) {
        self.fail_next_remaining = false;
        return error.ReadFailed;
    }
    const slot = try requireLoaded(self);
    var name_buf: [32]u8 = undefined;
    const name = try tapeName(slot, &name_buf);
    var file = self.dir.openFile(self.io, name, .{ .mode = .read_only }) catch |err| switch (err) {
        error.FileNotFound => return self.tape_capacity_bytes,
        else => return error.ReadFailed,
    };
    defer file.close(self.io);
    const file_size = (file.stat(self.io) catch return error.ReadFailed).size;
    const used = try payloadUsed(file, self.io, file_size);
    if (used >= self.tape_capacity_bytes) return 0;
    return self.tape_capacity_bytes - used;
}

fn sync(ctx: *anyopaque) backend_mod.Error!void {
    const self = emulatorFromCtx(ctx);
    self.sync_calls += 1;
    if (self.fail_syncs_remaining > 0) {
        self.fail_syncs_remaining -= 1;
        return error.SyncFailed;
    }
    if (self.fail_sync_at) |ordinal| {
        if (self.sync_calls == ordinal) {
            self.fail_sync_at = null;
            return error.SyncFailed;
        }
    }
    const slot = try requireLoaded(self);
    var name_buf: [32]u8 = undefined;
    const name = try tapeName(slot, &name_buf);

    if (self.dir.openFile(self.io, name, .{ .mode = .read_write })) |opened| {
        var file = opened;
        defer file.close(self.io);
        file.sync(self.io) catch return error.SyncFailed;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return error.SyncFailed,
    }

    // Persist a newly created or truncated directory entry as well.
    var dir_file = self.dir.openFile(self.io, ".", .{
        .allow_directory = true,
        .mode = .read_only,
    }) catch return error.SyncFailed;
    defer dir_file.close(self.io);
    dir_file.sync(self.io) catch return error.SyncFailed;
}

test "emulator: inventory reports empty, unlabelled, and labelled slots" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_support.tmpPath(alloc, &tmp, "tape-root");
    defer alloc.free(root);

    const slots = [_]?[]const u8{ null, "", "BA001" };
    var emu = try Emulator.init(std.testing.io, alloc, root, .{ .slots = &slots });
    defer emu.deinit();

    const backend = emu.backend();
    var inv = try backend.inventory(alloc);
    defer inv.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 3), inv.slots.len);
    try std.testing.expectEqual(@as(u32, 1), inv.slots[0].slot);
    try std.testing.expect(!inv.slots[0].present);
    try std.testing.expect(inv.slots[0].barcode == null);
    try std.testing.expectEqual(@as(u32, 2), inv.slots[1].slot);
    try std.testing.expect(inv.slots[1].present);
    try std.testing.expect(inv.slots[1].barcode == null);
    try std.testing.expectEqual(@as(u32, 3), inv.slots[2].slot);
    try std.testing.expect(inv.slots[2].present);
    try std.testing.expectEqualStrings("BA001", inv.slots[2].barcode.?);
    try std.testing.expect(inv.loaded_slot == null);
}

test "emulator: load, unload, and error cases" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_support.tmpPath(alloc, &tmp, "tape-root");
    defer alloc.free(root);

    const slots = [_]?[]const u8{ null, "", "BA001" };
    var emu = try Emulator.init(std.testing.io, alloc, root, .{ .slots = &slots });
    defer emu.deinit();

    const backend = emu.backend();
    try std.testing.expectError(error.InvalidSlot, backend.load(0));
    try std.testing.expectError(error.InvalidSlot, backend.load(99));
    try std.testing.expectError(error.SlotEmpty, backend.load(1));

    try backend.load(2);
    try std.testing.expectEqual(@as(?u32, 2), emu.loaded_slot);
    try std.testing.expectError(error.DriveOccupied, backend.load(2));

    try backend.unload();
    try std.testing.expect(emu.loaded_slot == null);
    try std.testing.expectError(error.DriveEmpty, backend.unload());

    try backend.load(3);
    try std.testing.expectEqual(@as(?u32, 3), emu.loaded_slot);
}

test "emulator: records round-trip, append offsets, and per-slot isolation" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_support.tmpPath(alloc, &tmp, "tape-root");
    defer alloc.free(root);

    const slots = [_]?[]const u8{ "BA001", "BA002" };
    var emu = try Emulator.init(std.testing.io, alloc, root, .{ .slots = &slots });
    defer emu.deinit();

    const backend = emu.backend();
    try backend.load(1);
    const off0 = try backend.writeRecord("hello");
    const off1 = try backend.writeRecord("wor\x00ld");
    try std.testing.expectEqual(@as(u64, 0), off0);
    try std.testing.expect(off1 > 0);

    const got0 = try backend.readRecordAt(alloc, off0);
    defer alloc.free(got0);
    try std.testing.expectEqualStrings("hello", got0);

    const got1 = try backend.readRecordAt(alloc, off1);
    defer alloc.free(got1);
    try std.testing.expectEqualStrings("wor\x00ld", got1);

    try std.testing.expectError(error.RecordNotFound, backend.readRecordAt(alloc, off0 + 1));

    try backend.unload();
    try backend.load(2);
    try std.testing.expectError(error.RecordNotFound, backend.readRecordAt(alloc, 0));
    try backend.erase();
    const off_x = try backend.writeRecord("x");
    try std.testing.expectEqual(@as(u64, 0), off_x);
}

test "emulator: capacity counts payload, TapeFull leaves tape unchanged, erase resets" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_support.tmpPath(alloc, &tmp, "tape-root");
    defer alloc.free(root);

    const slots = [_]?[]const u8{"T1"};
    var emu = try Emulator.init(std.testing.io, alloc, root, .{
        .slots = &slots,
        .tape_capacity_bytes = 8,
    });
    defer emu.deinit();

    const backend = emu.backend();
    try backend.load(1);
    const off0 = try backend.writeRecord("12345");
    try std.testing.expectEqual(@as(u64, 0), off0);
    try std.testing.expectEqual(@as(u64, 3), try backend.remainingBytes());

    try std.testing.expectError(error.TapeFull, backend.writeRecord("6789"));
    try std.testing.expectEqual(@as(u64, 3), try backend.remainingBytes());

    _ = try backend.writeRecord("678");
    try std.testing.expectEqual(@as(u64, 0), try backend.remainingBytes());

    try backend.erase();
    try std.testing.expectEqual(@as(u64, 8), try backend.remainingBytes());
    try std.testing.expectEqual(@as(u64, 8), try backend.capacityBytes());
    try std.testing.expectError(error.RecordNotFound, backend.readRecordAt(alloc, 0));
}

test "emulator: persistence across deinit/reopen" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_support.tmpPath(alloc, &tmp, "tape-root");
    defer alloc.free(root);

    const slots = [_]?[]const u8{"BA001"};
    {
        var emu = try Emulator.init(std.testing.io, alloc, root, .{ .slots = &slots });
        defer emu.deinit();
        const backend = emu.backend();
        try backend.load(1);
        const off = try backend.writeRecord("persist");
        try std.testing.expectEqual(@as(u64, 0), off);
    }
    {
        var emu = try Emulator.init(std.testing.io, alloc, root, .{ .slots = &slots });
        defer emu.deinit();
        const backend = emu.backend();
        try backend.load(1);
        const got = try backend.readRecordAt(alloc, 0);
        defer alloc.free(got);
        try std.testing.expectEqualStrings("persist", got);
    }
}

test "emulator: injected write failures consume without appending" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_support.tmpPath(alloc, &tmp, "tape-root");
    defer alloc.free(root);

    const slots = [_]?[]const u8{"BA001"};
    var emu = try Emulator.init(std.testing.io, alloc, root, .{
        .slots = &slots,
        .tape_capacity_bytes = 100,
    });
    defer emu.deinit();

    const backend = emu.backend();
    try backend.load(1);
    const before = try backend.remainingBytes();
    emu.failNextWrites(1);
    try std.testing.expectError(error.WriteFailed, backend.writeRecord("no"));
    try std.testing.expectEqual(before, try backend.remainingBytes());

    const off = try backend.writeRecord("ok");
    try std.testing.expectEqual(@as(u64, 0), off);
    const got = try backend.readRecordAt(alloc, 0);
    defer alloc.free(got);
    try std.testing.expectEqualStrings("ok", got);
    try std.testing.expectEqual(@as(u64, 98), try backend.remainingBytes());
}

test "emulator: sync persists records and fault hooks report errors" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_support.tmpPath(alloc, &tmp, "tape-root");
    defer alloc.free(root);

    const slots = [_]?[]const u8{"T1"};
    {
        var emu = try Emulator.init(std.testing.io, alloc, root, .{ .slots = &slots });
        const backend = emu.backend();
        try backend.load(1);
        try std.testing.expectEqual(@as(u64, 0), try backend.writeRecord("persist"));
        try backend.sync();
        try std.testing.expectEqual(@as(u64, 1), emu.sync_calls);
        try std.testing.expectEqual(@as(u64, 1), emu.write_calls);

        emu.failNextSyncs(1);
        try std.testing.expectError(error.SyncFailed, backend.sync());
        emu.failNextErases(1);
        try std.testing.expectError(error.EraseFailed, backend.erase());
        emu.failNextRemaining();
        try std.testing.expectError(error.ReadFailed, backend.remainingBytes());

        emu.failWriteAt(3);
        try std.testing.expectEqual(@as(u64, 11), try backend.writeRecord("second"));
        try std.testing.expectError(error.WriteFailed, backend.writeRecord("third"));
        try std.testing.expectEqual(@as(u64, 21), try backend.writeRecord("fourth"));

        emu.failNextWrites(1);
        try std.testing.expectError(error.WriteFailed, backend.writeRecord("fifth"));
        emu.deinit();
    }
    {
        var emu = try Emulator.init(std.testing.io, alloc, root, .{ .slots = &slots });
        defer emu.deinit();
        const backend = emu.backend();
        emu.failNextLoad();
        try std.testing.expectError(error.LoadFailed, backend.load(1));
        try backend.load(1);
        const got = try backend.readRecordAt(alloc, 0);
        defer alloc.free(got);
        try std.testing.expectEqualStrings("persist", got);
        try std.testing.expectEqual(@as(u64, 1), emu.read_calls);
    }
}

test "emulator: drive-empty errors and corrupt framing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_support.tmpPath(alloc, &tmp, "tape-root");
    defer alloc.free(root);

    const slots = [_]?[]const u8{"BA001"};
    var emu = try Emulator.init(std.testing.io, alloc, root, .{
        .slots = &slots,
        .tape_capacity_bytes = 100,
    });
    defer emu.deinit();

    const backend = emu.backend();
    try std.testing.expectError(error.DriveEmpty, backend.unload());
    try std.testing.expectError(error.DriveEmpty, backend.erase());
    try std.testing.expectError(error.DriveEmpty, backend.writeRecord("x"));
    try std.testing.expectError(error.DriveEmpty, backend.readRecordAt(alloc, 0));
    try std.testing.expectError(error.DriveEmpty, backend.capacityBytes());
    try std.testing.expectError(error.DriveEmpty, backend.remainingBytes());

    try backend.load(1);
    try std.testing.expectEqual(@as(u64, 100), try backend.capacityBytes());

    {
        var file = try emu.dir.createFile(std.testing.io, "slot-1.tape", .{
            .truncate = true,
            .read = true,
        });
        defer file.close(std.testing.io);
        // Declares a 10-byte payload but the file only holds 2 payload bytes.
        const raw = [_]u8{ 10, 0, 0, 0, 'a', 'b' };
        try file.writePositionalAll(std.testing.io, &raw, 0);
    }
    try std.testing.expectError(error.CorruptRecord, backend.readRecordAt(alloc, 0));
    try std.testing.expectError(error.CorruptRecord, backend.remainingBytes());
}
