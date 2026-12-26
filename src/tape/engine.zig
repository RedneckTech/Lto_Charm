const std = @import("std");
const Index = @import("../index.zig").Index;
const Staging = @import("../staging.zig").Staging;
const test_support = @import("../test_support.zig");
const backend_mod = @import("backend.zig");
const TapeBackend = backend_mod.TapeBackend;
const emulator = @import("emulator.zig");
const format = @import("format.zig");
const types = @import("types.zig");

pub const TapePolicy = struct {
    chunk_target_bytes: u64 = 64 * 1024 * 1024,
    seal_idle_ns: i64 = 15 * 60 * 1_000_000_000,
    staging_high_watermark_bytes: u64 = std.math.maxInt(u64),
    staging_low_watermark_bytes: u64 = 0,
    reclaim_dead_percent: u8 = 25,
};

pub const TapeEngine = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    backend: TapeBackend,
    policy: TapePolicy,

    pub fn init(io: std.Io, gpa: std.mem.Allocator, backend: TapeBackend, policy: TapePolicy) TapeEngine {
        return .{ .io = io, .gpa = gpa, .backend = backend, .policy = policy };
    }

    pub fn scanInventory(self: *TapeEngine, idx: *Index, now_ns: i64) !void {
        var inv = try self.backend.inventory(self.gpa);
        defer inv.deinit(self.gpa);

        try idx.db.begin();
        errdefer idx.db.rollback();

        for (inv.slots) |slot_status| {
            if (!slot_status.present) continue;
            const barcode = slot_status.barcode orelse continue;

            if (try findTapeForInventory(idx, barcode)) |existing| {
                if (existing.state == .missing) {
                    const restored: types.TapeState = existing.state_before_missing orelse .unformatted;
                    var update = try idx.db.prepare(
                        \\UPDATE tapes
                        \\SET slot = ?2, state = ?3, state_before_missing = NULL, updated_ns = ?4
                        \\WHERE id = ?1
                    );
                    defer update.finalize();
                    try update.bindInt64(1, @intCast(existing.id));
                    try update.bindInt64(2, @intCast(slot_status.slot));
                    try update.bindInt64(3, @intCast(@backingInt(restored)));
                    try update.bindInt64(4, now_ns);
                    if (try update.step()) return error.Sqlite;
                } else {
                    var update = try idx.db.prepare(
                        "UPDATE tapes SET slot = ?2, updated_ns = ?3 WHERE id = ?1",
                    );
                    defer update.finalize();
                    try update.bindInt64(1, @intCast(existing.id));
                    try update.bindInt64(2, @intCast(slot_status.slot));
                    try update.bindInt64(3, now_ns);
                    if (try update.step()) return error.Sqlite;
                }
            } else {
                var insert = try idx.db.prepare(
                    \\INSERT INTO tapes (
                    \\    barcode, tape_uuid, state, capacity_bytes, slot, next_seq,
                    \\    state_before_missing, created_ns, updated_ns
                    \\) VALUES (?1, NULL, 1, 0, ?2, 1, NULL, ?3, ?3)
                );
                defer insert.finalize();
                try insert.bindText(1, barcode);
                try insert.bindInt64(2, @intCast(slot_status.slot));
                try insert.bindInt64(3, now_ns);
                if (try insert.step()) return error.Sqlite;
            }
        }

        var to_mark: std.ArrayList(TapeMark) = .empty;
        defer to_mark.deinit(self.gpa);
        {
            var select = try idx.db.prepare(
                "SELECT id, barcode, state FROM tapes WHERE state IN (2, 3, 4, 5, 6, 7)",
            );
            defer select.finalize();
            while (try select.step()) {
                const barcode = select.columnText(1);
                if (barcodeInInventory(&inv, barcode)) continue;
                const state = try stateFromInt(select.columnInt64(2));
                if (state == .missing) continue;
                try to_mark.append(self.gpa, .{
                    .id = @intCast(select.columnInt64(0)),
                    .state = state,
                });
            }
        }
        for (to_mark.items) |mark| {
            var update = try idx.db.prepare(
                \\UPDATE tapes
                \\SET state_before_missing = ?2, state = 7, slot = NULL, updated_ns = ?3
                \\WHERE id = ?1
            );
            defer update.finalize();
            try update.bindInt64(1, @intCast(mark.id));
            try update.bindInt64(2, @intCast(@backingInt(mark.state)));
            try update.bindInt64(3, now_ns);
            if (try update.step()) return error.Sqlite;
        }

        try idx.db.commit();
    }

    pub fn initializeTape(self: *TapeEngine, idx: *Index, barcode: []const u8, now_ns: i64) !void {
        const maybe_id = try self.tapeIdByBarcode(idx, barcode);
        const tape_id = maybe_id orelse return error.TapeNotFound;

        {
            var select = try idx.db.prepare("SELECT state, slot FROM tapes WHERE id = ?1");
            defer select.finalize();
            try select.bindInt64(1, @intCast(tape_id));
            if (!try select.step()) return error.TapeNotFound;
            const state = try stateFromInt(select.columnInt64(0));
            if (state == .missing or select.columnIsNull(1)) return error.TapeMissing;
        }

        try self.initializeTapeById(idx, tape_id, now_ns);
    }

    pub fn initializeTapeById(self: *TapeEngine, idx: *Index, tape_id: u64, now_ns: i64) !void {
        const Row = struct { barcode: []u8, state: types.TapeState, slot: ?u32 };
        const row: Row = blk: {
            var select = try idx.db.prepare("SELECT barcode, state, slot FROM tapes WHERE id = ?1");
            defer select.finalize();
            try select.bindInt64(1, @intCast(tape_id));
            if (!try select.step()) return error.TapeNotFound;
            const barcode = try self.gpa.dupe(u8, select.columnText(0));
            errdefer self.gpa.free(barcode);
            const state = try stateFromInt(select.columnInt64(1));
            const slot: ?u32 = if (select.columnIsNull(2)) null else @intCast(select.columnInt64(2));
            break :blk .{ .barcode = barcode, .state = state, .slot = slot };
        };
        defer self.gpa.free(row.barcode);

        if (row.state == .missing) return error.TapeMissing;
        const slot = row.slot orelse return error.TapeMissing;

        try self.ensureLoaded(slot);
        try self.backend.erase();

        var tape_uuid: [16]u8 = undefined;
        self.io.random(&tape_uuid);

        const capacity = try self.backend.capacityBytes();
        const encoded = try format.encodeHeader(self.gpa, .{
            .tape_uuid = tape_uuid,
            .barcode = row.barcode,
            .capacity_bytes = capacity,
            .created_ns = now_ns,
        });
        defer self.gpa.free(encoded);
        _ = try self.backend.writeRecord(encoded);

        try idx.db.begin();
        errdefer idx.db.rollback();

        {
            var delete_extents = try idx.db.prepare(
                "DELETE FROM extents WHERE chunk_id IN (SELECT id FROM chunks WHERE tape_id = ?1)",
            );
            defer delete_extents.finalize();
            try delete_extents.bindInt64(1, @intCast(tape_id));
            if (try delete_extents.step()) return error.Sqlite;
        }
        {
            var delete_chunks = try idx.db.prepare("DELETE FROM chunks WHERE tape_id = ?1");
            defer delete_chunks.finalize();
            try delete_chunks.bindInt64(1, @intCast(tape_id));
            if (try delete_chunks.step()) return error.Sqlite;
        }
        {
            var update = try idx.db.prepare(
                \\UPDATE tapes
                \\SET tape_uuid = ?2, state = 2, capacity_bytes = ?3, slot = ?4,
                \\    next_seq = 1, state_before_missing = NULL,
                \\    created_ns = ?5, updated_ns = ?5
                \\WHERE id = ?1
            );
            defer update.finalize();
            try update.bindInt64(1, @intCast(tape_id));
            try update.bindBlob(2, &tape_uuid);
            try update.bindInt64(3, @intCast(capacity));
            try update.bindInt64(4, @intCast(slot));
            try update.bindInt64(5, now_ns);
            if (try update.step()) return error.Sqlite;
            if (idx.db.changes() != 1) return error.TapeNotFound;
        }

        try idx.db.commit();
    }

    pub fn tapeIdByBarcode(self: *TapeEngine, idx: *Index, barcode: []const u8) !?u64 {
        _ = self;
        var select = try idx.db.prepare("SELECT id FROM tapes WHERE barcode = ?1");
        defer select.finalize();
        try select.bindText(1, barcode);
        if (!try select.step()) return null;
        return @intCast(select.columnInt64(0));
    }

    pub fn listTapes(self: *TapeEngine, idx: *Index, allocator: std.mem.Allocator) ![]types.TapeInfo {
        _ = self;
        var list: std.ArrayList(types.TapeInfo) = .empty;
        errdefer {
            for (list.items) |info| allocator.free(info.barcode);
            list.deinit(allocator);
        }

        var select = try idx.db.prepare(
            \\SELECT t.id, t.barcode, t.tape_uuid, t.state, t.capacity_bytes,
            \\  COALESCE((SELECT SUM(c.payload_len) FROM chunks c WHERE c.tape_id = t.id), 0),
            \\  COALESCE((SELECT SUM(e.length)
            \\            FROM extents e
            \\            JOIN versions v ON v.id = e.version_id
            \\            JOIN chunks c ON c.id = e.chunk_id
            \\            WHERE c.tape_id = t.id AND v.state != 3), 0),
            \\  t.slot, t.next_seq, t.state_before_missing, t.created_ns, t.updated_ns
            \\FROM tapes t
            \\ORDER BY t.id
        );
        defer select.finalize();

        while (try select.step()) {
            const barcode = try allocator.dupe(u8, select.columnText(1));
            errdefer allocator.free(barcode);

            const tape_uuid: ?[16]u8 = blk: {
                if (select.columnIsNull(2)) break :blk null;
                const blob = select.columnBlob(2);
                if (blob.len != 16) break :blk null;
                var uuid: [16]u8 = undefined;
                @memcpy(&uuid, blob);
                break :blk uuid;
            };
            const state = try stateFromInt(select.columnInt64(3));
            const capacity: u64 = @intCast(select.columnInt64(4));
            const used: u64 = @intCast(select.columnInt64(5));
            const live: u64 = @intCast(select.columnInt64(6));
            const slot: ?u32 = if (select.columnIsNull(7)) null else @intCast(select.columnInt64(7));
            const next_seq: u64 = @intCast(select.columnInt64(8));
            const before_missing: ?types.TapeState = if (select.columnIsNull(9))
                null
            else
                try stateFromInt(select.columnInt64(9));

            try list.append(allocator, .{
                .id = @intCast(select.columnInt64(0)),
                .barcode = barcode,
                .tape_uuid = tape_uuid,
                .state = state,
                .capacity_bytes = capacity,
                .used_bytes = used,
                .live_bytes = live,
                .dead_bytes = used - live,
                .slot = slot,
                .next_seq = next_seq,
                .state_before_missing = before_missing,
                .created_ns = select.columnInt64(10),
                .updated_ns = select.columnInt64(11),
            });
        }

        return try list.toOwnedSlice(allocator);
    }

    fn ensureLoaded(self: *TapeEngine, slot: u32) !void {
        var inv = try self.backend.inventory(self.gpa);
        defer inv.deinit(self.gpa);
        if (inv.loaded_slot) |loaded| {
            if (loaded == slot) return;
            try self.backend.unload();
        }
        try self.backend.load(slot);
    }

    fn unloadIfLoaded(self: *TapeEngine) !void {
        var inv = try self.backend.inventory(self.gpa);
        defer inv.deinit(self.gpa);
        if (inv.loaded_slot != null) try self.backend.unload();
    }
};

const TapeMark = struct { id: u64, state: types.TapeState };

const FoundTape = struct {
    id: u64,
    state: types.TapeState,
    state_before_missing: ?types.TapeState,
};

fn stateFromInt(value: i64) !types.TapeState {
    if (value < 1 or value > 9) return error.InvalidTapeState;
    return @fromBackingInt(@as(u8, @intCast(value)));
}

fn findTapeForInventory(idx: *Index, barcode: []const u8) !?FoundTape {
    var select = try idx.db.prepare(
        "SELECT id, state, state_before_missing FROM tapes WHERE barcode = ?1",
    );
    defer select.finalize();
    try select.bindText(1, barcode);
    if (!try select.step()) return null;
    const state = try stateFromInt(select.columnInt64(1));
    const before_missing: ?types.TapeState = if (select.columnIsNull(2))
        null
    else
        try stateFromInt(select.columnInt64(2));
    return .{
        .id = @intCast(select.columnInt64(0)),
        .state = state,
        .state_before_missing = before_missing,
    };
}

fn barcodeInInventory(inv: *const backend_mod.Inventory, barcode: []const u8) bool {
    for (inv.slots) |slot| {
        if (!slot.present) continue;
        const slot_barcode = slot.barcode orelse continue;
        if (std.mem.eql(u8, slot_barcode, barcode)) return true;
    }
    return false;
}

const TestPaths = struct {
    alloc: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    db_path: [:0]u8,
    library_root: [:0]u8,
    staging_root: [:0]u8,

    fn init(alloc: std.mem.Allocator) !TestPaths {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const db_path = try test_support.tmpPath(alloc, &tmp, "index.db");
        errdefer alloc.free(db_path);
        const library_root = try test_support.tmpPath(alloc, &tmp, "library");
        errdefer alloc.free(library_root);
        const staging_root = try test_support.tmpPath(alloc, &tmp, "staging");
        errdefer alloc.free(staging_root);
        return .{
            .alloc = alloc,
            .tmp = tmp,
            .db_path = db_path,
            .library_root = library_root,
            .staging_root = staging_root,
        };
    }

    fn deinit(self: *TestPaths) void {
        self.alloc.free(self.staging_root);
        self.alloc.free(self.library_root);
        self.alloc.free(self.db_path);
        self.tmp.cleanup();
    }
};

const TestSession = struct {
    alloc: std.mem.Allocator,
    idx: Index,
    staging: Staging,
    emu: *emulator.Emulator,
    engine: TapeEngine,

    fn init(paths: *const TestPaths, slots: []const ?[]const u8, now_ns: i64) !TestSession {
        var idx = try Index.open(paths.alloc, .{ .path = paths.db_path, .now_ns = now_ns });
        errdefer idx.close();

        var staging = try Staging.init(std.testing.io, paths.staging_root);
        errdefer staging.deinit();

        const emu = try paths.alloc.create(emulator.Emulator);
        errdefer paths.alloc.destroy(emu);
        emu.* = try emulator.Emulator.init(std.testing.io, paths.alloc, paths.library_root, .{ .slots = slots });
        errdefer emu.deinit();

        return .{
            .alloc = paths.alloc,
            .idx = idx,
            .staging = staging,
            .emu = emu,
            .engine = TapeEngine.init(std.testing.io, paths.alloc, emu.backend(), .{}),
        };
    }

    fn deinit(self: *TestSession) void {
        self.emu.deinit();
        self.alloc.destroy(self.emu);
        self.staging.deinit();
        self.idx.close();
    }
};

test "engine: scanInventory records unformatted barcodes and ignores unlabelled slots" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{ null, "", "BA001", "BA002" };
    var session = try TestSession.init(&paths, &slots, 1_000);
    defer session.deinit();

    try session.engine.scanInventory(&session.idx, 1_000);

    const infos = try session.engine.listTapes(&session.idx, alloc);
    defer types.freeTapeInfos(alloc, infos);

    try std.testing.expectEqual(@as(usize, 2), infos.len);

    try std.testing.expectEqual(@as(u64, 1), infos[0].id);
    try std.testing.expectEqualStrings("BA001", infos[0].barcode);
    try std.testing.expectEqual(types.TapeState.unformatted, infos[0].state);
    try std.testing.expectEqual(@as(?u32, 3), infos[0].slot);
    try std.testing.expectEqual(@as(u64, 0), infos[0].capacity_bytes);
    try std.testing.expect(infos[0].tape_uuid == null);
    try std.testing.expectEqual(@as(u64, 0), infos[0].used_bytes);
    try std.testing.expectEqual(@as(u64, 0), infos[0].live_bytes);
    try std.testing.expectEqual(@as(u64, 0), infos[0].dead_bytes);
    try std.testing.expectEqual(@as(u64, 1), infos[0].next_seq);
    try std.testing.expect(infos[0].state_before_missing == null);
    try std.testing.expectEqual(@as(i64, 1_000), infos[0].created_ns);
    try std.testing.expectEqual(@as(i64, 1_000), infos[0].updated_ns);

    try std.testing.expectEqual(@as(u64, 2), infos[1].id);
    try std.testing.expectEqualStrings("BA002", infos[1].barcode);
    try std.testing.expectEqual(types.TapeState.unformatted, infos[1].state);
    try std.testing.expectEqual(@as(?u32, 4), infos[1].slot);
    try std.testing.expectEqual(@as(u64, 0), infos[1].capacity_bytes);
    try std.testing.expect(infos[1].tape_uuid == null);
    try std.testing.expectEqual(@as(u64, 0), infos[1].used_bytes);
    try std.testing.expectEqual(@as(u64, 0), infos[1].live_bytes);
    try std.testing.expectEqual(@as(u64, 0), infos[1].dead_bytes);
    try std.testing.expectEqual(@as(u64, 1), infos[1].next_seq);
    try std.testing.expect(infos[1].state_before_missing == null);
    try std.testing.expectEqual(@as(i64, 1_000), infos[1].created_ns);
    try std.testing.expectEqual(@as(i64, 1_000), infos[1].updated_ns);

    try std.testing.expectEqual(@as(?u64, 1), try session.engine.tapeIdByBarcode(&session.idx, "BA001"));
    try std.testing.expectEqual(@as(?u64, 2), try session.engine.tapeIdByBarcode(&session.idx, "BA002"));
    try std.testing.expectEqual(@as(?u64, null), try session.engine.tapeIdByBarcode(&session.idx, "NOPE"));
}

test "engine: initializeTape writes header and makes tape blank; explicit reinit erases" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{ null, "", "BA001" };
    var session = try TestSession.init(&paths, &slots, 1_000);
    defer session.deinit();

    try session.engine.scanInventory(&session.idx, 1_000);
    try session.engine.initializeTape(&session.idx, "BA001", 2_000);

    const infos = try session.engine.listTapes(&session.idx, alloc);
    defer types.freeTapeInfos(alloc, infos);
    try std.testing.expectEqual(@as(usize, 1), infos.len);
    try std.testing.expectEqual(types.TapeState.blank, infos[0].state);
    try std.testing.expectEqual(@as(?u32, 3), infos[0].slot);
    try std.testing.expectEqual(session.emu.tape_capacity_bytes, infos[0].capacity_bytes);
    const first_uuid = infos[0].tape_uuid orelse return error.TestExpectedUuid;
    try std.testing.expectEqual(@as(u64, 1), infos[0].next_seq);
    try std.testing.expect(infos[0].state_before_missing == null);
    try std.testing.expectEqual(@as(i64, 2_000), infos[0].created_ns);
    try std.testing.expectEqual(@as(i64, 2_000), infos[0].updated_ns);
    try std.testing.expectEqual(@as(?u32, 3), session.emu.loaded_slot);

    {
        const rec = try session.emu.backend().readRecordAt(alloc, 0);
        defer alloc.free(rec);
        const decoded = try format.decodeHeader(rec);
        try std.testing.expectEqualStrings("BA001", decoded.barcode);
        try std.testing.expectEqual(first_uuid, decoded.tape_uuid);
        try std.testing.expectEqual(session.emu.tape_capacity_bytes, decoded.capacity_bytes);
        try std.testing.expectEqual(@as(i64, 2_000), decoded.created_ns);
    }

    // Append a non-header record so re-init has data to erase.
    const junk_offset = try session.emu.backend().writeRecord("junk");
    try std.testing.expect(junk_offset > 0);

    try session.engine.initializeTape(&session.idx, "BA001", 3_000);

    const after = try session.engine.listTapes(&session.idx, alloc);
    defer types.freeTapeInfos(alloc, after);
    try std.testing.expectEqual(@as(usize, 1), after.len);
    try std.testing.expectEqual(types.TapeState.blank, after[0].state);
    try std.testing.expectEqual(@as(?u32, 3), after[0].slot);
    try std.testing.expectEqual(session.emu.tape_capacity_bytes, after[0].capacity_bytes);
    const second_uuid = after[0].tape_uuid orelse return error.TestExpectedUuid;
    try std.testing.expect(!std.mem.eql(u8, &first_uuid, &second_uuid));
    try std.testing.expectEqual(@as(u64, 1), after[0].next_seq);
    try std.testing.expect(after[0].state_before_missing == null);
    try std.testing.expectEqual(@as(i64, 3_000), after[0].created_ns);
    try std.testing.expectEqual(@as(i64, 3_000), after[0].updated_ns);

    {
        const rec = try session.emu.backend().readRecordAt(alloc, 0);
        defer alloc.free(rec);
        const decoded = try format.decodeHeader(rec);
        try std.testing.expectEqualStrings("BA001", decoded.barcode);
        try std.testing.expectEqual(second_uuid, decoded.tape_uuid);
        try std.testing.expectEqual(session.emu.tape_capacity_bytes, decoded.capacity_bytes);
        try std.testing.expectEqual(@as(i64, 3_000), decoded.created_ns);
    }
    // The pre-reinit junk record is gone after erase.
    try std.testing.expectError(
        error.RecordNotFound,
        session.emu.backend().readRecordAt(alloc, junk_offset),
    );

    try std.testing.expectError(
        error.TapeNotFound,
        session.engine.initializeTape(&session.idx, "NOPE", 4_000),
    );
}

test "engine: missing tape state is remembered and restored" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    var header_uuid: [16]u8 = undefined;

    {
        const slots = [_]?[]const u8{"BA001"};
        var session = try TestSession.init(&paths, &slots, 1_000);
        defer session.deinit();

        try session.engine.scanInventory(&session.idx, 1_000);
        try session.engine.initializeTape(&session.idx, "BA001", 2_000);

        const infos = try session.engine.listTapes(&session.idx, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 1), infos.len);
        try std.testing.expectEqual(types.TapeState.blank, infos[0].state);
        header_uuid = infos[0].tape_uuid orelse return error.TestExpectedUuid;
    }

    {
        const slots = [_]?[]const u8{null};
        var session = try TestSession.init(&paths, &slots, 3_000);
        defer session.deinit();

        try session.engine.scanInventory(&session.idx, 3_000);

        const infos = try session.engine.listTapes(&session.idx, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 1), infos.len);
        try std.testing.expectEqual(types.TapeState.missing, infos[0].state);
        try std.testing.expectEqual(@as(?types.TapeState, .blank), infos[0].state_before_missing);
        try std.testing.expect(infos[0].slot == null);
        try std.testing.expectEqual(header_uuid, infos[0].tape_uuid orelse return error.TestExpectedUuid);
        try std.testing.expectEqual(@as(i64, 3_000), infos[0].updated_ns);

        // A missing tape cannot be initialised while it has no slot.
        try std.testing.expectError(
            error.TapeMissing,
            session.engine.initializeTape(&session.idx, "BA001", 3_100),
        );
    }

    {
        const slots = [_]?[]const u8{"BA001"};
        var session = try TestSession.init(&paths, &slots, 4_000);
        defer session.deinit();

        try session.engine.scanInventory(&session.idx, 4_000);

        const infos = try session.engine.listTapes(&session.idx, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 1), infos.len);
        try std.testing.expectEqual(types.TapeState.blank, infos[0].state);
        try std.testing.expect(infos[0].state_before_missing == null);
        try std.testing.expectEqual(@as(?u32, 1), infos[0].slot);
        try std.testing.expectEqual(@as(i64, 4_000), infos[0].updated_ns);

        // The header written before the reopen is still on the slot's data file.
        try session.emu.backend().load(1);
        const rec = try session.emu.backend().readRecordAt(alloc, 0);
        defer alloc.free(rec);
        const decoded = try format.decodeHeader(rec);
        try std.testing.expectEqualStrings("BA001", decoded.barcode);
        try std.testing.expectEqual(header_uuid, decoded.tape_uuid);
        try std.testing.expectEqual(@as(i64, 2_000), decoded.created_ns);
    }
}

test "engine: listTapes derives usage, validates uuid blob length, maps states" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"BA001"};
    var session = try TestSession.init(&paths, &slots, 1_000);
    defer session.deinit();

    try session.engine.scanInventory(&session.idx, 1_000);
    try session.engine.initializeTape(&session.idx, "BA001", 2_000);

    try session.idx.db.exec(
        \\UPDATE tapes SET state = 3 WHERE id = 1;
        \\INSERT INTO chunks (id, tape_id, seq, tape_offset, payload_len, checksum, created_ns)
        \\VALUES (1, 1, 1, 0, 100, X'00', 2000), (2, 1, 2, 100, 50, X'00', 2000);
        \\INSERT INTO versions (id, inode_id, state, size, created_ns)
        \\VALUES (10, NULL, 2, 60, 2000), (11, NULL, 3, 30, 2000), (12, NULL, 1, 20, 2000);
        \\INSERT INTO extents (version_id, logical_offset, length, chunk_id, chunk_offset)
        \\VALUES (10, 0, 40, 1, 0), (11, 0, 30, 2, 0), (12, 0, 20, 1, 40);
    );

    {
        const infos = try session.engine.listTapes(&session.idx, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 1), infos.len);
        try std.testing.expect(infos[0].tape_uuid != null);
        try std.testing.expectEqual(@as(u64, 150), infos[0].used_bytes);
        try std.testing.expectEqual(@as(u64, 60), infos[0].live_bytes);
        try std.testing.expectEqual(@as(u64, 90), infos[0].dead_bytes);
    }

    try session.idx.db.exec(
        "UPDATE tapes SET tape_uuid = X'0102', state = 7, state_before_missing = 3 WHERE id = 1",
    );

    {
        const infos = try session.engine.listTapes(&session.idx, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 1), infos.len);
        try std.testing.expect(infos[0].tape_uuid == null);
        try std.testing.expectEqual(types.TapeState.missing, infos[0].state);
        try std.testing.expectEqual(@as(?types.TapeState, .active), infos[0].state_before_missing);
    }
}

test "engine: reinitializing a tape clears old chunks and extents" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"T1"};
    var session = try TestSession.init(&paths, &slots, 1_000);
    defer session.deinit();

    try session.engine.scanInventory(&session.idx, 1_000);
    try session.engine.initializeTape(&session.idx, "T1", 2_000);

    const before = try session.engine.listTapes(&session.idx, alloc);
    defer types.freeTapeInfos(alloc, before);
    const old_uuid = before[0].tape_uuid orelse return error.TestExpectedUuid;

    try session.idx.db.exec(
        \\UPDATE tapes SET state = 3 WHERE id = 1;
        \\INSERT INTO versions (id, inode_id, state, size, created_ns, staged_copy)
        \\VALUES (20, NULL, 3, 1, 2000, 0);
        \\INSERT INTO chunks (id, tape_id, seq, tape_offset, payload_len, checksum, created_ns)
        \\VALUES (1, 1, 1, 0, 64, X'00', 2000);
        \\INSERT INTO extents (version_id, logical_offset, length, chunk_id, chunk_offset)
        \\VALUES (20, 0, 64, 1, 0);
    );

    try session.engine.initializeTape(&session.idx, "T1", 3_000);

    var chunk_count = try session.idx.db.prepare("SELECT COUNT(*) FROM chunks WHERE tape_id = 1");
    defer chunk_count.finalize();
    try std.testing.expectEqual(true, try chunk_count.step());
    try std.testing.expectEqual(@as(i64, 0), chunk_count.columnInt64(0));

    var extent_count = try session.idx.db.prepare(
        "SELECT COUNT(*) FROM extents WHERE chunk_id IN (SELECT id FROM chunks WHERE tape_id = 1)",
    );
    defer extent_count.finalize();
    try std.testing.expectEqual(true, try extent_count.step());
    try std.testing.expectEqual(@as(i64, 0), extent_count.columnInt64(0));

    var total_extents = try session.idx.db.prepare("SELECT COUNT(*) FROM extents");
    defer total_extents.finalize();
    try std.testing.expectEqual(true, try total_extents.step());
    try std.testing.expectEqual(@as(i64, 0), total_extents.columnInt64(0));

    const after = try session.engine.listTapes(&session.idx, alloc);
    defer types.freeTapeInfos(alloc, after);
    try std.testing.expectEqual(@as(usize, 1), after.len);
    try std.testing.expectEqual(types.TapeState.blank, after[0].state);
    try std.testing.expectEqual(@as(?u32, 1), after[0].slot);
    const new_uuid = after[0].tape_uuid orelse return error.TestExpectedUuid;
    try std.testing.expect(!std.mem.eql(u8, &old_uuid, &new_uuid));
    try std.testing.expectEqual(@as(u64, 0), after[0].used_bytes);
    try std.testing.expectEqual(@as(u64, 0), after[0].live_bytes);
    try std.testing.expectEqual(@as(u64, 0), after[0].dead_bytes);
    try std.testing.expectEqual(@as(u64, 1), after[0].next_seq);
    try std.testing.expectEqual(@as(i64, 3_000), after[0].created_ns);
    try std.testing.expectEqual(@as(i64, 3_000), after[0].updated_ns);
}
