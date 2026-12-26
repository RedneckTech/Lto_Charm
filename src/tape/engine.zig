const std = @import("std");
const Index = @import("../index.zig").Index;
const Staging = @import("../staging.zig").Staging;
const Core = @import("../core.zig").Core;
const namespace = @import("../namespace.zig");
const global_types = @import("../types.zig");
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

    pub fn hasIdleStaged(self: *TapeEngine, idx: *Index, now_ns: i64) !bool {
        var candidates = try self.querySealCandidates(idx);
        defer candidates.deinit(self.gpa);
        const cutoff = now_ns -| self.policy.seal_idle_ns;
        for (candidates.items) |cand| {
            if (cand.mtime_ns <= cutoff) return true;
        }
        return false;
    }

    pub fn sealEligible(
        self: *TapeEngine,
        idx: *Index,
        staging: *Staging,
        now_ns: i64,
        mode: types.SealMode,
    ) !usize {
        var candidates = try self.querySealCandidates(idx);
        defer candidates.deinit(self.gpa);

        var selected: std.ArrayList(SealCandidate) = .empty;
        defer selected.deinit(self.gpa);

        switch (mode) {
            .idle => {
                const cutoff = now_ns -| self.policy.seal_idle_ns;
                for (candidates.items) |cand| {
                    if (cand.mtime_ns <= cutoff) try selected.append(self.gpa, cand);
                }
            },
            .pressure => {
                const usage = try staging.usageBytes();
                if (usage <= self.policy.staging_low_watermark_bytes) return 0;
                var estimated = usage;
                for (candidates.items) |cand| {
                    try selected.append(self.gpa, cand);
                    const blob_size = try staging.size(cand.version_id);
                    estimated -|= blob_size;
                    if (estimated <= self.policy.staging_low_watermark_bytes) break;
                }
            },
        }
        if (selected.items.len == 0) return 0;

        try self.sealBatch(idx, staging, selected.items, now_ns);
        return selected.items.len;
    }

    fn querySealCandidates(self: *TapeEngine, idx: *Index) !std.ArrayList(SealCandidate) {
        var list: std.ArrayList(SealCandidate) = .empty;
        errdefer list.deinit(self.gpa);
        var stmt = try idx.db.prepare(
            \\SELECT v.id, i.id, v.size, i.mtime_ns
            \\FROM versions v
            \\JOIN inodes i ON i.current_version_id = v.id
            \\WHERE v.state = 1 AND i.kind = 1 AND i.nlink > 0
            \\ORDER BY i.mtime_ns ASC, i.id ASC
        );
        defer stmt.finalize();
        while (try stmt.step()) {
            try list.append(self.gpa, .{
                .version_id = @intCast(stmt.columnInt64(0)),
                .inode_id = @intCast(stmt.columnInt64(1)),
                .size = @intCast(stmt.columnInt64(2)),
                .mtime_ns = stmt.columnInt64(3),
            });
        }
        return list;
    }

    fn sealBatch(
        self: *TapeEngine,
        idx: *Index,
        staging: *Staging,
        selected: []const SealCandidate,
        now_ns: i64,
    ) !void {
        const clamped_target = @min(self.policy.chunk_target_bytes, @as(u64, std.math.maxInt(u32)));
        const chunk_capacity: usize = @intCast(@max(clamped_target, 1));

        var batch = SealBatch{
            .engine = self,
            .idx = idx,
            .now_ns = now_ns,
            .chunks = .empty,
            .extents = .empty,
            .tapes = .empty,
            .current_tape = null,
            .buf = .empty,
            .chunk_capacity = chunk_capacity,
        };
        defer batch.deinit();

        var block_buf: [SCAN_BLOCK_BYTES]u8 = undefined;
        for (selected) |cand| {
            var pos: u64 = 0;
            while (pos < cand.size) {
                const remaining = cand.size - pos;
                const len: usize = @intCast(@min(@as(u64, SCAN_BLOCK_BYTES), remaining));
                _ = try staging.readAt(cand.version_id, pos, block_buf[0..len]);
                if (!allZero(block_buf[0..len])) {
                    try batch.appendBlock(cand.version_id, pos, block_buf[0..len]);
                }
                pos += len;
            }
        }
        if (batch.buf.items.len > 0) try batch.flushChunk();
        try batch.commit(staging, selected);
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

    pub fn recallVersion(
        self: *TapeEngine,
        idx: *Index,
        staging: *Staging,
        version_id: u64,
        now_ns: i64,
    ) !void {
        _ = now_ns;
        const info = try namespace.getVersionInfo(idx, version_id);
        switch (info.state) {
            .staged => return,
            .dead => return error.InvalidState,
            .archived => {
                if (info.staged_copy) return;
            },
        }

        errdefer staging.remove(version_id) catch {};

        {
            var select = try idx.db.prepare(
                \\SELECT e.logical_offset, e.length, e.chunk_offset,
                \\       c.tape_offset, c.seq, c.payload_len, c.checksum,
                \\       t.state, t.slot, t.barcode
                \\FROM extents e
                \\JOIN chunks c ON c.id = e.chunk_id
                \\JOIN tapes t ON t.id = c.tape_id
                \\WHERE e.version_id = ?1
                \\ORDER BY e.logical_offset ASC, e.id ASC
            );
            defer select.finalize();
            try select.bindInt64(1, @intCast(version_id));

            while (try select.step()) {
                const logical_offset: u64 = @intCast(select.columnInt64(0));
                const length: u64 = @intCast(select.columnInt64(1));
                const chunk_offset: u64 = @intCast(select.columnInt64(2));
                const tape_offset: u64 = @intCast(select.columnInt64(3));
                const chunk_seq: u64 = @intCast(select.columnInt64(4));
                const payload_len: u64 = @intCast(select.columnInt64(5));
                const checksum_blob = select.columnBlob(6);
                var checksum: [format.CHECKSUM_BYTES]u8 = undefined;
                if (checksum_blob.len != checksum.len) return error.ChecksumMismatch;
                @memcpy(&checksum, checksum_blob);
                const tape_state = try stateFromInt(select.columnInt64(7));
                if (tape_state == .missing or select.columnIsNull(8)) return error.TapeMissing;
                const slot: u32 = @intCast(select.columnInt64(8));
                switch (tape_state) {
                    .foreign, .unformatted, .bad, .blank => return error.TapeUnavailable,
                    .active, .full, .needs_reclaim, .reclaiming => {},
                    .missing => unreachable,
                }
                const barcode = select.columnText(9);

                try self.ensureLoadedTape(slot, barcode);

                const record = try self.backend.readRecordAt(self.gpa, tape_offset);
                defer self.gpa.free(record);
                const decoded = try format.decodeChunkRecord(record);
                if (decoded.seq != chunk_seq) return error.ChecksumMismatch;
                if (decoded.payload.len != payload_len) return error.ChecksumMismatch;
                if (!std.mem.eql(u8, &format.payloadHash(decoded.payload), &checksum)) {
                    return error.ChecksumMismatch;
                }
                if (chunk_offset > decoded.payload.len or length > decoded.payload.len - chunk_offset) {
                    return error.InvalidRecord;
                }
                const slice = decoded.payload[@intCast(chunk_offset)..][0..@intCast(length)];
                try staging.writeAt(version_id, logical_offset, slice);
            }
        }

        try idx.db.begin();
        errdefer idx.db.rollback();
        {
            var update = try idx.db.prepare(
                "UPDATE versions SET staged_copy = 1 WHERE id = ?1 AND state = 2",
            );
            defer update.finalize();
            try update.bindInt64(1, @intCast(version_id));
            if (try update.step()) return error.Sqlite;
            if (idx.db.changes() != 1) return error.InvalidState;
        }
        try idx.db.commit();
    }

    pub fn promoteArchivedForEdit(
        self: *TapeEngine,
        idx: *Index,
        staging: *Staging,
        inode_id: u64,
        now_ns: i64,
    ) !u64 {
        const target = try namespace.requireFileTarget(idx, inode_id);
        const old_version_id = target.version_id;
        const info = try namespace.getVersionInfo(idx, old_version_id);
        switch (info.state) {
            .staged => return old_version_id,
            .dead => return error.InvalidState,
            .archived => {
                if (!info.staged_copy) {
                    try self.recallVersion(idx, staging, old_version_id, now_ns);
                }
            },
        }

        try idx.db.begin();
        errdefer idx.db.rollback();

        var new_version_id: u64 = undefined;
        {
            var insert = try idx.db.prepare(
                \\INSERT INTO versions (inode_id, state, size, created_ns, staged_copy)
                \\VALUES (?1, 1, ?2, ?3, 1)
            );
            defer insert.finalize();
            try insert.bindInt64(1, @intCast(inode_id));
            try insert.bindInt64(2, @intCast(info.size));
            try insert.bindInt64(3, now_ns);
            if (try insert.step()) return error.Sqlite;
            const rowid = idx.db.lastInsertRowid();
            if (rowid <= 0) return error.Sqlite;
            new_version_id = @intCast(rowid);
        }
        {
            var update_old = try idx.db.prepare(
                "UPDATE versions SET staged_copy = 0 WHERE id = ?1 AND state = 2",
            );
            defer update_old.finalize();
            try update_old.bindInt64(1, @intCast(old_version_id));
            if (try update_old.step()) return error.Sqlite;
            if (idx.db.changes() != 1) return error.InvalidState;
        }
        {
            var update_inode = try idx.db.prepare(
                "UPDATE inodes SET current_version_id = ?2 WHERE id = ?1",
            );
            defer update_inode.finalize();
            try update_inode.bindInt64(1, @intCast(inode_id));
            try update_inode.bindInt64(2, @intCast(new_version_id));
            if (try update_inode.step()) return error.Sqlite;
            if (idx.db.changes() != 1) return error.NotFound;
        }

        errdefer staging.moveBlob(new_version_id, old_version_id) catch {};
        try staging.moveBlob(old_version_id, new_version_id);
        try idx.db.commit();
        return new_version_id;
    }

    fn ensureLoaded(self: *TapeEngine, slot: u32) !void {
        return self.ensureLoadedTape(slot, null);
    }

    fn ensureLoadedTape(self: *TapeEngine, slot: u32, expected_barcode: ?[]const u8) !void {
        var inv = try self.backend.inventory(self.gpa);
        defer inv.deinit(self.gpa);
        var present = false;
        for (inv.slots) |slot_status| {
            if (slot_status.slot != slot or !slot_status.present) continue;
            if (expected_barcode) |expected| {
                const actual = slot_status.barcode orelse continue;
                if (!std.mem.eql(u8, actual, expected)) continue;
            }
            present = true;
            break;
        }
        if (!present) return error.TapeMissing;
        if (inv.loaded_slot) |loaded| {
            if (loaded == slot) return;
            try self.backend.unload();
        }
        self.backend.load(slot) catch |err| switch (err) {
            error.SlotEmpty, error.InvalidSlot => return error.TapeMissing,
            else => return err,
        };
    }

    fn unloadIfLoaded(self: *TapeEngine) !void {
        var inv = try self.backend.inventory(self.gpa);
        defer inv.deinit(self.gpa);
        if (inv.loaded_slot != null) try self.backend.unload();
    }
};

const SCAN_BLOCK_BYTES: usize = 4096;

const SealCandidate = struct {
    version_id: u64,
    inode_id: u64,
    size: u64,
    mtime_ns: i64,
};

const PendingChunk = struct {
    id: u64 = 0,
    tape_id: u64,
    seq: u64,
    tape_offset: u64,
    payload_len: u64,
    checksum: [32]u8,
};

const PendingExtent = struct {
    chunk_index: usize,
    version_id: u64,
    logical_offset: u64,
    length: u64,
    chunk_offset: u64,
};

const PendingTape = struct {
    id: u64,
    slot: u32,
    next_seq: u64,
    state: types.TapeState,
};

const TapeRow = struct {
    id: u64,
    slot: ?u32,
    next_seq: u64,
};

fn allZero(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (byte != 0) return false;
    }
    return true;
}

fn queryActiveTape(idx: *Index) !?TapeRow {
    var stmt = try idx.db.prepare(
        "SELECT id, slot, next_seq FROM tapes WHERE state = 3 ORDER BY id ASC LIMIT 1",
    );
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return .{
        .id = @intCast(stmt.columnInt64(0)),
        .slot = if (stmt.columnIsNull(1)) null else @intCast(stmt.columnInt64(1)),
        .next_seq = @intCast(stmt.columnInt64(2)),
    };
}

const SealBatch = struct {
    engine: *TapeEngine,
    idx: *Index,
    now_ns: i64,
    chunks: std.ArrayList(PendingChunk),
    extents: std.ArrayList(PendingExtent),
    tapes: std.ArrayList(PendingTape),
    current_tape: ?usize,
    buf: std.ArrayList(u8),
    chunk_capacity: usize,

    fn deinit(self: *SealBatch) void {
        self.chunks.deinit(self.engine.gpa);
        self.extents.deinit(self.engine.gpa);
        self.tapes.deinit(self.engine.gpa);
        self.buf.deinit(self.engine.gpa);
    }

    fn findPendingTape(self: *const SealBatch, tape_id: u64) ?usize {
        for (self.tapes.items, 0..) |tape, i| {
            if (tape.id == tape_id) return i;
        }
        return null;
    }

    fn appendBlock(self: *SealBatch, version_id: u64, block_offset: u64, block: []const u8) !void {
        var off: usize = 0;
        while (off < block.len) {
            if (self.buf.items.len == self.chunk_capacity) try self.flushChunk();
            const space = self.chunk_capacity - self.buf.items.len;
            const piece = @min(space, block.len - off);
            const chunk_offset = self.buf.items.len;
            try self.buf.appendSlice(self.engine.gpa, block[off .. off + piece]);
            try self.extents.append(self.engine.gpa, .{
                .chunk_index = self.chunks.items.len,
                .version_id = version_id,
                .logical_offset = block_offset + @as(u64, @intCast(off)),
                .length = @intCast(piece),
                .chunk_offset = @intCast(chunk_offset),
            });
            off += piece;
        }
    }

    fn flushChunk(self: *SealBatch) !void {
        if (self.buf.items.len == 0) return;
        const payload = self.buf.items;
        const payload_len: u64 = @intCast(payload.len);
        const encoded_len: u64 = @intCast(format.chunkRecordLen(payload.len));
        const checksum = format.payloadHash(payload);

        while (true) {
            const tape_idx = self.current_tape orelse try self.acquireInitialTape();
            const remaining = try self.engine.backend.remainingBytes();
            if (remaining < encoded_len) {
                self.tapes.items[tape_idx].state = .full;
                self.current_tape = try self.acquireNextBlankTape();
                continue;
            }
            const seq = self.tapes.items[tape_idx].next_seq;
            const encoded = try format.encodeChunkRecord(self.engine.gpa, seq, payload);
            defer self.engine.gpa.free(encoded);
            const offset = self.engine.backend.writeRecord(encoded) catch |err| switch (err) {
                error.TapeFull => {
                    self.tapes.items[tape_idx].state = .full;
                    self.current_tape = try self.acquireNextBlankTape();
                    continue;
                },
                else => return err,
            };
            try self.chunks.append(self.engine.gpa, .{
                .id = 0,
                .tape_id = self.tapes.items[tape_idx].id,
                .seq = seq,
                .tape_offset = offset,
                .payload_len = payload_len,
                .checksum = checksum,
            });
            self.tapes.items[tape_idx].next_seq = seq + 1;
            break;
        }
        self.buf.clearRetainingCapacity();
    }

    fn acquireInitialTape(self: *SealBatch) !usize {
        if (try queryActiveTape(self.idx)) |row| {
            const slot = row.slot orelse return error.TapeMissing;
            try self.engine.ensureLoaded(slot);
            const tape_idx = self.tapes.items.len;
            try self.tapes.append(self.engine.gpa, .{
                .id = row.id,
                .slot = slot,
                .next_seq = row.next_seq,
                .state = .active,
            });
            self.current_tape = tape_idx;
            return tape_idx;
        }
        const tape_idx = try self.acquireNextBlankTape();
        self.current_tape = tape_idx;
        return tape_idx;
    }

    fn acquireNextBlankTape(self: *SealBatch) !usize {
        var stmt = try self.idx.db.prepare(
            "SELECT id, slot, next_seq FROM tapes WHERE state = 2 AND slot IS NOT NULL ORDER BY id ASC",
        );
        defer stmt.finalize();
        while (try stmt.step()) {
            const id: u64 = @intCast(stmt.columnInt64(0));
            if (self.findPendingTape(id) != null) continue;
            const slot: u32 = @intCast(stmt.columnInt64(1));
            const next_seq: u64 = @intCast(stmt.columnInt64(2));
            try self.engine.ensureLoaded(slot);
            const tape_idx = self.tapes.items.len;
            try self.tapes.append(self.engine.gpa, .{
                .id = id,
                .slot = slot,
                .next_seq = next_seq,
                .state = .active,
            });
            return tape_idx;
        }
        return error.NoUsableTape;
    }

    fn commit(self: *SealBatch, staging: *Staging, selected: []const SealCandidate) !void {
        const gpa = self.engine.gpa;
        var cleanup: std.ArrayList(u64) = .empty;
        defer cleanup.deinit(gpa);

        try self.idx.db.begin();
        errdefer self.idx.db.rollback();

        for (self.chunks.items) |*chunk| {
            var insert = try self.idx.db.prepare(
                \\INSERT INTO chunks (tape_id, seq, tape_offset, payload_len, checksum, created_ns)
                \\VALUES (?1, ?2, ?3, ?4, ?5, ?6)
            );
            defer insert.finalize();
            try insert.bindInt64(1, @intCast(chunk.tape_id));
            try insert.bindInt64(2, @intCast(chunk.seq));
            try insert.bindInt64(3, @intCast(chunk.tape_offset));
            try insert.bindInt64(4, @intCast(chunk.payload_len));
            try insert.bindBlob(5, chunk.checksum[0..]);
            try insert.bindInt64(6, self.now_ns);
            if (try insert.step()) return error.Sqlite;
            const rowid = self.idx.db.lastInsertRowid();
            if (rowid <= 0) return error.Sqlite;
            chunk.id = @intCast(rowid);
        }

        for (self.extents.items) |ext| {
            const chunk = self.chunks.items[ext.chunk_index];
            var insert = try self.idx.db.prepare(
                \\INSERT INTO extents (version_id, logical_offset, length, chunk_id, chunk_offset)
                \\VALUES (?1, ?2, ?3, ?4, ?5)
            );
            defer insert.finalize();
            try insert.bindInt64(1, @intCast(ext.version_id));
            try insert.bindInt64(2, @intCast(ext.logical_offset));
            try insert.bindInt64(3, @intCast(ext.length));
            try insert.bindInt64(4, @intCast(chunk.id));
            try insert.bindInt64(5, @intCast(ext.chunk_offset));
            if (try insert.step()) return error.Sqlite;
        }

        for (selected) |cand| {
            {
                var update = try self.idx.db.prepare(
                    "UPDATE versions SET state = 2, staged_copy = 0 WHERE id = ?1",
                );
                defer update.finalize();
                try update.bindInt64(1, @intCast(cand.version_id));
                if (try update.step()) return error.Sqlite;
                if (self.idx.db.changes() != 1) return error.Sqlite;
            }
            {
                var select = try self.idx.db.prepare(
                    \\SELECT id FROM versions
                    \\WHERE inode_id = ?1 AND id != ?2 AND state != 3 AND staged_copy = 1
                    \\ORDER BY id ASC
                );
                defer select.finalize();
                try select.bindInt64(1, @intCast(cand.inode_id));
                try select.bindInt64(2, @intCast(cand.version_id));
                while (try select.step()) {
                    try cleanup.append(gpa, @intCast(select.columnInt64(0)));
                }
            }
            {
                var update = try self.idx.db.prepare(
                    \\UPDATE versions SET state = 3, staged_copy = 0
                    \\WHERE inode_id = ?1 AND id != ?2 AND state != 3
                );
                defer update.finalize();
                try update.bindInt64(1, @intCast(cand.inode_id));
                try update.bindInt64(2, @intCast(cand.version_id));
                if (try update.step()) return error.Sqlite;
            }
        }

        for (self.tapes.items) |tape| {
            var update = try self.idx.db.prepare(
                "UPDATE tapes SET next_seq = ?2, state = ?3, updated_ns = ?4 WHERE id = ?1",
            );
            defer update.finalize();
            try update.bindInt64(1, @intCast(tape.id));
            try update.bindInt64(2, @intCast(tape.next_seq));
            try update.bindInt64(3, @intCast(@backingInt(tape.state)));
            try update.bindInt64(4, self.now_ns);
            if (try update.step()) return error.Sqlite;
            if (self.idx.db.changes() != 1) return error.Sqlite;
        }

        try self.idx.db.commit();

        for (selected) |cand| try staging.remove(cand.version_id);
        for (cleanup.items) |version_id| try staging.remove(version_id);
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

const SealTestEnv = struct {
    alloc: std.mem.Allocator,
    core: Core,
    emu: *emulator.Emulator,
    engine: TapeEngine,

    fn init(
        paths: *const TestPaths,
        slots: []const ?[]const u8,
        policy: TapePolicy,
        now_ns: i64,
        capacity: u64,
    ) !SealTestEnv {
        var core = try Core.open(std.testing.io, paths.alloc, .{
            .index_path = paths.db_path,
            .staging_root = paths.staging_root,
            .now_ns = now_ns,
        });
        errdefer core.close();

        const emu = try paths.alloc.create(emulator.Emulator);
        errdefer paths.alloc.destroy(emu);
        emu.* = try emulator.Emulator.init(std.testing.io, paths.alloc, paths.library_root, .{
            .slots = slots,
            .tape_capacity_bytes = capacity,
        });
        errdefer emu.deinit();

        return .{
            .alloc = paths.alloc,
            .core = core,
            .emu = emu,
            .engine = TapeEngine.init(std.testing.io, paths.alloc, emu.backend(), policy),
        };
    }

    fn deinit(self: *SealTestEnv) void {
        self.emu.deinit();
        self.alloc.destroy(self.emu);
        self.core.close();
    }
};

fn sealTestWriteFile(core: *Core, name: []const u8, bytes: []const u8, now_ns: i64) !global_types.Inode {
    const file = try core.createFile(global_types.ROOT_ID, name, 0o644, 1000, 1000, now_ns);
    if (bytes.len > 0) _ = try core.writeFile(file.id, 0, bytes, now_ns);
    return file;
}

fn sealTestCount(idx: *Index, sql: [:0]const u8) !i64 {
    var stmt = try idx.db.prepare(sql);
    defer stmt.finalize();
    if (!try stmt.step()) return error.Sqlite;
    return stmt.columnInt64(0);
}

test "seal pressure: packs small files into one chunk, commits extents, frees staging" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"T1"};
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 64,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);

    const fa = try sealTestWriteFile(&env.core, "a", "abc", 2_000);
    const fb = try sealTestWriteFile(&env.core, "b", "def", 2_000);
    const va = fa.current_version_id.?;
    const vb = fb.current_version_id.?;

    try std.testing.expectEqual(
        @as(usize, 2),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_000, .pressure),
    );
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.usageBytes());
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(va));
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(vb));

    const info_a = try namespace.getVersionInfo(&env.core.index, va);
    try std.testing.expectEqual(global_types.VersionState.archived, info_a.state);
    try std.testing.expect(!info_a.staged_copy);
    const info_b = try namespace.getVersionInfo(&env.core.index, vb);
    try std.testing.expectEqual(global_types.VersionState.archived, info_b.state);
    try std.testing.expect(!info_b.staged_copy);

    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 1), infos.len);
        try std.testing.expectEqual(types.TapeState.active, infos[0].state);
        try std.testing.expectEqual(@as(u64, 2), infos[0].next_seq);
        try std.testing.expectEqual(@as(u64, 6), infos[0].used_bytes);
    }

    const expected_hash = format.payloadHash("abcdef");
    var chunk_offset: u64 = 0;
    {
        var stmt = try env.core.index.db.prepare(
            "SELECT id, tape_id, seq, tape_offset, payload_len, checksum FROM chunks",
        );
        defer stmt.finalize();
        try std.testing.expectEqual(true, try stmt.step());
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(1));
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(2));
        try std.testing.expectEqual(@as(i64, 6), stmt.columnInt64(4));
        try std.testing.expectEqualSlices(u8, &expected_hash, stmt.columnBlob(5));
        chunk_offset = @intCast(stmt.columnInt64(3));
        try std.testing.expectEqual(false, try stmt.step());
    }

    {
        var stmt = try env.core.index.db.prepare(
            "SELECT version_id, logical_offset, length, chunk_offset FROM extents ORDER BY chunk_offset",
        );
        defer stmt.finalize();
        try std.testing.expectEqual(true, try stmt.step());
        try std.testing.expectEqual(@as(i64, @intCast(va)), stmt.columnInt64(0));
        try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(1));
        try std.testing.expectEqual(@as(i64, 3), stmt.columnInt64(2));
        try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(3));
        try std.testing.expectEqual(true, try stmt.step());
        try std.testing.expectEqual(@as(i64, @intCast(vb)), stmt.columnInt64(0));
        try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(1));
        try std.testing.expectEqual(@as(i64, 3), stmt.columnInt64(2));
        try std.testing.expectEqual(@as(i64, 3), stmt.columnInt64(3));
        try std.testing.expectEqual(false, try stmt.step());
    }

    const record = try env.emu.backend().readRecordAt(alloc, chunk_offset);
    defer alloc.free(record);
    const decoded = try format.decodeChunkRecord(record);
    try std.testing.expectEqual(@as(u64, 1), decoded.seq);
    try std.testing.expectEqualStrings("abcdef", decoded.payload);
}

test "seal idle: only files older than seal_idle_ns and all matching" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"T1"};
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 64,
        .seal_idle_ns = 1_000,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);

    const old = try sealTestWriteFile(&env.core, "old", "abc", 1_000);
    const new = try sealTestWriteFile(&env.core, "new", "xyz", 5_500);
    const old_vid = old.current_version_id.?;
    const new_vid = new.current_version_id.?;

    try std.testing.expect(!try env.engine.hasIdleStaged(&env.core.index, 1_300));
    try std.testing.expect(try env.engine.hasIdleStaged(&env.core.index, 6_000));

    try std.testing.expectEqual(
        @as(usize, 0),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 1_300, .idle),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 6_000, .idle),
    );

    try std.testing.expectEqual(
        global_types.VersionState.archived,
        (try namespace.getVersionInfo(&env.core.index, old_vid)).state,
    );
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(old_vid));

    const new_info = try namespace.getVersionInfo(&env.core.index, new_vid);
    try std.testing.expectEqual(global_types.VersionState.staged, new_info.state);
    try std.testing.expect(new_info.staged_copy);
    try std.testing.expectEqual(@as(u64, 3), try env.core.staging.size(new_vid));
    var buf: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), try env.core.staging.readAt(new_vid, 0, buf[0..3]));
    try std.testing.expectEqualStrings("xyz", buf[0..3]);

    try std.testing.expect(!try env.engine.hasIdleStaged(&env.core.index, 6_000));
}

test "seal pressure: stops at low watermark oldest first" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"T1"};
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 64,
        .staging_low_watermark_bytes = 4,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);

    const old = try sealTestWriteFile(&env.core, "old", "abc", 1_000);
    const new = try sealTestWriteFile(&env.core, "new", "def", 2_000);
    const old_vid = old.current_version_id.?;
    const new_vid = new.current_version_id.?;
    try std.testing.expectEqual(@as(u64, 6), try env.core.staging.usageBytes());

    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_000, .pressure),
    );

    const old_info = try namespace.getVersionInfo(&env.core.index, old_vid);
    try std.testing.expectEqual(global_types.VersionState.archived, old_info.state);
    try std.testing.expect(!old_info.staged_copy);
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(old_vid));

    const new_info = try namespace.getVersionInfo(&env.core.index, new_vid);
    try std.testing.expectEqual(global_types.VersionState.staged, new_info.state);
    try std.testing.expect(new_info.staged_copy);
    try std.testing.expectEqual(@as(u64, 3), try env.core.staging.size(new_vid));
    try std.testing.expectEqual(@as(u64, 3), try env.core.staging.usageBytes());
    try std.testing.expect((try env.core.staging.usageBytes()) <= 4);
}

test "seal: skips sparse holes and archives zero-length files with no chunks" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"T1"};
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 64 * 1024,
        .seal_idle_ns = 1_000,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);

    const sparse = try env.core.createFile(global_types.ROOT_ID, "sparse", 0o644, 1000, 1000, 2_000);
    const hole_offset: u64 = 1024 * 1024;
    try std.testing.expectEqual(
        @as(usize, 3),
        try env.core.writeFile(sparse.id, hole_offset, "abc", 2_000),
    );
    const empty = try env.core.createFile(global_types.ROOT_ID, "z", 0o644, 1000, 1000, 2_000);
    const sparse_vid = sparse.current_version_id.?;
    const empty_vid = empty.current_version_id.?;

    try std.testing.expectEqual(@as(u64, hole_offset + 3), (try env.core.getattr(sparse.id)).size);

    try std.testing.expectEqual(
        @as(usize, 2),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 10_000, .idle),
    );

    try std.testing.expectEqual(
        global_types.VersionState.archived,
        (try namespace.getVersionInfo(&env.core.index, sparse_vid)).state,
    );
    try std.testing.expectEqual(
        global_types.VersionState.archived,
        (try namespace.getVersionInfo(&env.core.index, empty_vid)).state,
    );

    try std.testing.expectEqual(@as(i64, 1), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks"));
    {
        var stmt = try env.core.index.db.prepare(
            "SELECT tape_id, seq, payload_len FROM chunks",
        );
        defer stmt.finalize();
        try std.testing.expectEqual(true, try stmt.step());
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(0));
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(1));
        try std.testing.expectEqual(@as(i64, 3), stmt.columnInt64(2));
    }
    {
        var stmt = try env.core.index.db.prepare(
            "SELECT version_id, logical_offset, length, chunk_offset FROM extents",
        );
        defer stmt.finalize();
        try std.testing.expectEqual(true, try stmt.step());
        try std.testing.expectEqual(@as(i64, @intCast(sparse_vid)), stmt.columnInt64(0));
        try std.testing.expectEqual(@as(i64, @intCast(hole_offset)), stmt.columnInt64(1));
        try std.testing.expectEqual(@as(i64, 3), stmt.columnInt64(2));
        try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(3));
        try std.testing.expectEqual(false, try stmt.step());
    }
    {
        var stmt = try env.core.index.db.prepare(
            "SELECT COUNT(*) FROM extents WHERE version_id = ?1",
        );
        defer stmt.finalize();
        try stmt.bindInt64(1, @intCast(empty_vid));
        try std.testing.expectEqual(true, try stmt.step());
        try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(0));
    }

    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 1), infos.len);
        try std.testing.expectEqual(@as(u64, 3), infos[0].used_bytes);
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.usageBytes());
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(sparse_vid));
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(empty_vid));
}

test "seal: splits chunks at chunk_target_bytes and spans multiple tapes" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{ "T1", "T2" };
    // Capacity counts payload bytes: header(80) + chunk(60) fits on T1, but
    // another 60-byte chunk does not; T2 fits the remaining 60 + 58 bytes.
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 4,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 198);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);
    try env.engine.initializeTape(&env.core.index, "T2", 1_500);

    const f = try sealTestWriteFile(&env.core, "big", "abcdefghij", 2_000);
    const vid = f.current_version_id.?;

    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_000, .pressure),
    );

    const payloads = [_][]const u8{ "abcd", "efgh", "ij" };
    var chunk_ids: [3]u64 = undefined;
    {
        var stmt = try env.core.index.db.prepare(
            "SELECT id, tape_id, seq, payload_len, checksum FROM chunks ORDER BY id",
        );
        defer stmt.finalize();
        for (payloads, 0..) |payload, i| {
            try std.testing.expectEqual(true, try stmt.step());
            chunk_ids[i] = @intCast(stmt.columnInt64(0));
            const expected_tape: i64 = if (i == 0) 1 else 2;
            const expected_seq: i64 = if (i == 2) 2 else 1;
            try std.testing.expectEqual(expected_tape, stmt.columnInt64(1));
            try std.testing.expectEqual(expected_seq, stmt.columnInt64(2));
            try std.testing.expectEqual(@as(i64, @intCast(payload.len)), stmt.columnInt64(3));
            const hash = format.payloadHash(payload);
            try std.testing.expectEqualSlices(u8, &hash, stmt.columnBlob(4));
        }
        try std.testing.expectEqual(false, try stmt.step());
    }

    {
        var stmt = try env.core.index.db.prepare(
            "SELECT version_id, logical_offset, length, chunk_id, chunk_offset FROM extents ORDER BY logical_offset",
        );
        defer stmt.finalize();
        const offsets = [_]u64{ 0, 4, 8 };
        const lengths = [_]u64{ 4, 4, 2 };
        for (offsets, 0..) |offset, i| {
            try std.testing.expectEqual(true, try stmt.step());
            try std.testing.expectEqual(@as(i64, @intCast(vid)), stmt.columnInt64(0));
            try std.testing.expectEqual(@as(i64, @intCast(offset)), stmt.columnInt64(1));
            try std.testing.expectEqual(@as(i64, @intCast(lengths[i])), stmt.columnInt64(2));
            try std.testing.expectEqual(@as(i64, @intCast(chunk_ids[i])), stmt.columnInt64(3));
            try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(4));
        }
        try std.testing.expectEqual(false, try stmt.step());
    }

    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 2), infos.len);
        try std.testing.expectEqual(types.TapeState.full, infos[0].state);
        try std.testing.expectEqual(@as(u64, 2), infos[0].next_seq);
        try std.testing.expectEqual(@as(u64, 4), infos[0].used_bytes);
        try std.testing.expectEqual(types.TapeState.active, infos[1].state);
        try std.testing.expectEqual(@as(u64, 3), infos[1].next_seq);
        try std.testing.expectEqual(@as(u64, 6), infos[1].used_bytes);
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.usageBytes());
}

test "seal: no usable tape fails cleanly and a write failure keeps staging untouched" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"T1"};
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 64,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 1_000);
    defer env.deinit();

    const f = try sealTestWriteFile(&env.core, "a", "abc", 2_000);
    const vid = f.current_version_id.?;

    // No tapes at all.
    try std.testing.expectError(
        error.NoUsableTape,
        env.engine.sealEligible(&env.core.index, &env.core.staging, 2_000, .pressure),
    );
    {
        const info = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expectEqual(global_types.VersionState.staged, info.state);
        try std.testing.expect(info.staged_copy);
        try std.testing.expectEqual(@as(u64, 3), try env.core.staging.usageBytes());
        try std.testing.expectEqual(@as(i64, 0), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks"));
        try std.testing.expectEqual(@as(i64, 0), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM extents"));
        try std.testing.expectEqual(@as(i64, 0), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM tapes"));
    }

    try env.engine.scanInventory(&env.core.index, 2_500);
    try env.engine.initializeTape(&env.core.index, "T1", 3_000);

    const before = try env.engine.listTapes(&env.core.index, alloc);
    defer types.freeTapeInfos(alloc, before);
    try std.testing.expectEqual(@as(usize, 1), before.len);
    try std.testing.expectEqual(types.TapeState.blank, before[0].state);
    try std.testing.expectEqual(@as(u64, 1), before[0].next_seq);
    try std.testing.expectEqual(@as(i64, 3_000), before[0].updated_ns);

    env.emu.failNextWrites(1);
    try std.testing.expectError(
        error.WriteFailed,
        env.engine.sealEligible(&env.core.index, &env.core.staging, 3_500, .pressure),
    );

    {
        const info = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expectEqual(global_types.VersionState.staged, info.state);
        try std.testing.expect(info.staged_copy);
        try std.testing.expectEqual(@as(u64, 3), try env.core.staging.usageBytes());
        try std.testing.expectEqual(@as(i64, 0), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks"));
        try std.testing.expectEqual(@as(i64, 0), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM extents"));
    }
    {
        const after_fail = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, after_fail);
        try std.testing.expectEqual(@as(usize, 1), after_fail.len);
        try std.testing.expectEqual(types.TapeState.blank, after_fail[0].state);
        try std.testing.expectEqual(@as(u64, 1), after_fail[0].next_seq);
        try std.testing.expectEqual(@as(i64, 3_000), after_fail[0].updated_ns);
    }

    // A failed write consumed the emulator's injected failure; retry succeeds.
    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 4_000, .pressure),
    );
    const info = try namespace.getVersionInfo(&env.core.index, vid);
    try std.testing.expectEqual(global_types.VersionState.archived, info.state);
    try std.testing.expect(!info.staged_copy);
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.usageBytes());
    try std.testing.expectEqual(@as(i64, 1), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks"));
    try std.testing.expectEqual(@as(i64, 1), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM extents"));

    const after = try env.engine.listTapes(&env.core.index, alloc);
    defer types.freeTapeInfos(alloc, after);
    try std.testing.expectEqual(@as(usize, 1), after.len);
    try std.testing.expectEqual(types.TapeState.active, after[0].state);
    try std.testing.expectEqual(@as(u64, 2), after[0].next_seq);
    try std.testing.expectEqual(@as(i64, 4_000), after[0].updated_ns);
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

test "recall: restores archived bytes, sets staged_copy, and is idempotent" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"T1"};
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 64,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);

    const file = try sealTestWriteFile(&env.core, "hello", "hello", 2_000);
    const vid = file.current_version_id.?;

    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );
    {
        const sealed = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expectEqual(global_types.VersionState.archived, sealed.state);
        try std.testing.expect(!sealed.staged_copy);
        try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(vid));
    }

    try env.engine.recallVersion(&env.core.index, &env.core.staging, vid, 3_000);

    {
        const recalled = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expectEqual(global_types.VersionState.archived, recalled.state);
        try std.testing.expect(recalled.staged_copy);
        try std.testing.expectEqual(@as(u64, 5), try env.core.staging.size(vid));
        var buf: [8]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 5), try env.core.staging.readAt(vid, 0, buf[0..5]));
        try std.testing.expectEqualStrings("hello", buf[0..5]);
    }

    // Idempotent second recall leaves the staged copy and metadata unchanged.
    try env.engine.recallVersion(&env.core.index, &env.core.staging, vid, 4_000);
    const again = try namespace.getVersionInfo(&env.core.index, vid);
    try std.testing.expectEqual(global_types.VersionState.archived, again.state);
    try std.testing.expect(again.staged_copy);
    try std.testing.expectEqual(@as(u64, 5), try env.core.staging.size(vid));
    {
        var buf: [8]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 5), try env.core.staging.readAt(vid, 0, buf[0..5]));
        try std.testing.expectEqualStrings("hello", buf[0..5]);
    }
}

test "recall: corrupt record fails with ChecksumMismatch and leaves no staged copy" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"T1"};
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 64,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);

    const file = try sealTestWriteFile(&env.core, "hello", "hello", 2_000);
    const vid = file.current_version_id.?;
    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );

    var tape_offset: u64 = 0;
    var chunk_offset: u64 = 0;
    {
        var stmt = try env.core.index.db.prepare(
            \\SELECT c.tape_offset, e.chunk_offset
            \\FROM chunks c JOIN extents e ON e.chunk_id = c.id
            \\WHERE e.version_id = ?1
        );
        defer stmt.finalize();
        try stmt.bindInt64(1, @intCast(vid));
        try std.testing.expectEqual(true, try stmt.step());
        tape_offset = @intCast(stmt.columnInt64(0));
        chunk_offset = @intCast(stmt.columnInt64(1));
    }

    // Emulator record: 4-byte length prefix, then 24-byte chunk header, then payload.
    const flip_at = tape_offset + 4 + 24 + chunk_offset;
    {
        var tape_file = try env.emu.dir.openFile(std.testing.io, "slot-1.tape", .{ .mode = .read_write });
        defer tape_file.close(std.testing.io);
        var byte: [1]u8 = undefined;
        const got = try tape_file.readPositionalAll(std.testing.io, &byte, flip_at);
        try std.testing.expectEqual(@as(usize, 1), got);
        byte[0] ^= 0xff;
        try tape_file.writePositionalAll(std.testing.io, &byte, flip_at);
    }

    try std.testing.expectError(
        error.ChecksumMismatch,
        env.engine.recallVersion(&env.core.index, &env.core.staging, vid, 3_000),
    );

    const info = try namespace.getVersionInfo(&env.core.index, vid);
    try std.testing.expectEqual(global_types.VersionState.archived, info.state);
    try std.testing.expect(!info.staged_copy);
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(vid));
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.usageBytes());
}

test "recall: missing tape fails TapeMissing without staging; restored state recalls" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"T1"};
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 64,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);

    const file = try sealTestWriteFile(&env.core, "hello", "hello", 2_000);
    const vid = file.current_version_id.?;
    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );

    try env.core.index.db.exec("UPDATE tapes SET state = 7, slot = NULL WHERE id = 1");
    try std.testing.expectError(
        error.TapeMissing,
        env.engine.recallVersion(&env.core.index, &env.core.staging, vid, 3_000),
    );
    {
        const info = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expect(!info.staged_copy);
        try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(vid));
    }

    try env.core.index.db.exec("UPDATE tapes SET state = 4, slot = 1 WHERE id = 1");
    try env.engine.recallVersion(&env.core.index, &env.core.staging, vid, 4_000);
    {
        const info = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expectEqual(global_types.VersionState.archived, info.state);
        try std.testing.expect(info.staged_copy);
        try std.testing.expectEqual(@as(u64, 5), try env.core.staging.size(vid));
        var buf: [8]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 5), try env.core.staging.readAt(vid, 0, buf[0..5]));
        try std.testing.expectEqualStrings("hello", buf[0..5]);
    }
}

test "recall: spans tapes when extents live on multiple tapes" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{ "T1", "T2" };
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 4,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 198);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);
    try env.engine.initializeTape(&env.core.index, "T2", 1_500);

    const file = try sealTestWriteFile(&env.core, "big", "abcdefghij", 2_000);
    const vid = file.current_version_id.?;
    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.usageBytes());

    try env.engine.recallVersion(&env.core.index, &env.core.staging, vid, 4_000);

    const info = try namespace.getVersionInfo(&env.core.index, vid);
    try std.testing.expectEqual(global_types.VersionState.archived, info.state);
    try std.testing.expect(info.staged_copy);
    try std.testing.expectEqual(@as(u64, 10), try env.core.staging.size(vid));
    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 10), try env.core.staging.readAt(vid, 0, buf[0..10]));
    try std.testing.expectEqualStrings("abcdefghij", buf[0..10]);
}

test "promoteArchivedForEdit: creates new staged version, moves blob, keeps old archived live" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"T1"};
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 64,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);

    const file = try sealTestWriteFile(&env.core, "hello", "hello", 2_000);
    const v1 = file.current_version_id.?;
    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );

    const v2 = try env.engine.promoteArchivedForEdit(&env.core.index, &env.core.staging, file.id, 3_000);
    try std.testing.expect(v2 != v1);
    try std.testing.expectEqual(v2, (try env.core.getattr(file.id)).current_version_id.?);

    {
        const old_info = try namespace.getVersionInfo(&env.core.index, v1);
        try std.testing.expectEqual(global_types.VersionState.archived, old_info.state);
        try std.testing.expect(!old_info.staged_copy);
        try std.testing.expectEqual(@as(u64, 5), old_info.size);
    }
    {
        const new_info = try namespace.getVersionInfo(&env.core.index, v2);
        try std.testing.expectEqual(global_types.VersionState.staged, new_info.state);
        try std.testing.expect(new_info.staged_copy);
        try std.testing.expectEqual(@as(u64, 5), new_info.size);
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(v1));
    try std.testing.expectEqual(@as(u64, 5), try env.core.staging.size(v2));
    {
        var buf: [8]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 5), try env.core.staging.readAt(v2, 0, buf[0..5]));
        try std.testing.expectEqualStrings("hello", buf[0..5]);
    }
    {
        var extent_stmt = try env.core.index.db.prepare(
            "SELECT COUNT(*) FROM extents WHERE version_id = ?1",
        );
        defer extent_stmt.finalize();
        try extent_stmt.bindInt64(1, @intCast(v1));
        try std.testing.expectEqual(true, try extent_stmt.step());
        try std.testing.expectEqual(@as(i64, 1), extent_stmt.columnInt64(0));
    }

    // Promoting an already staged current version is a no-op returning it unchanged.
    try std.testing.expectEqual(
        v2,
        try env.engine.promoteArchivedForEdit(&env.core.index, &env.core.staging, file.id, 4_000),
    );
    try std.testing.expectEqual(@as(u64, 5), try env.core.staging.size(v2));
    try std.testing.expect(!(try namespace.getVersionInfo(&env.core.index, v1)).staged_copy);
}

test "recall: chunk metadata mismatch fails with ChecksumMismatch" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"T1"};
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 64,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);

    const file = try sealTestWriteFile(&env.core, "hello", "hello", 2_000);
    const vid = file.current_version_id.?;
    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );

    // Tamper only the chunks metadata; the tape record itself remains valid.
    try env.core.index.db.exec("UPDATE chunks SET payload_len = payload_len + 1");
    try std.testing.expectError(
        error.ChecksumMismatch,
        env.engine.recallVersion(&env.core.index, &env.core.staging, vid, 3_000),
    );
    {
        const info = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expect(!info.staged_copy);
        try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(vid));
        try std.testing.expectEqual(@as(u64, 0), try env.core.staging.usageBytes());
    }

    try env.core.index.db.exec("UPDATE chunks SET payload_len = payload_len - 1, seq = seq + 1");
    try std.testing.expectError(
        error.ChecksumMismatch,
        env.engine.recallVersion(&env.core.index, &env.core.staging, vid, 4_000),
    );
    {
        const info = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expect(!info.staged_copy);
        try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(vid));
        try std.testing.expectEqual(@as(u64, 0), try env.core.staging.usageBytes());
    }

    // Restoring metadata makes recall succeed cleanly.
    try env.core.index.db.exec("UPDATE chunks SET seq = seq - 1");
    try env.engine.recallVersion(&env.core.index, &env.core.staging, vid, 5_000);
    const info = try namespace.getVersionInfo(&env.core.index, vid);
    try std.testing.expect(info.staged_copy);
    try std.testing.expectEqual(@as(u64, 5), try env.core.staging.size(vid));
    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 5), try env.core.staging.readAt(vid, 0, buf[0..5]));
    try std.testing.expectEqualStrings("hello", buf[0..5]);
}
