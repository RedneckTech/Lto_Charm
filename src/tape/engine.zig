const std = @import("std");
const Index = @import("../index.zig").Index;
const staging_mod = @import("../staging.zig");
const Staging = staging_mod.Staging;
const SCRATCH_ID_BASE = staging_mod.SCRATCH_ID_BASE;
const Core = @import("../core.zig").Core;
const namespace = @import("../namespace.zig");
const global_types = @import("../types.zig");
const test_support = @import("../test_support.zig");
const backend_mod = @import("backend.zig");
const TapeBackend = backend_mod.TapeBackend;
const emulator = @import("emulator.zig");
const format = @import("format.zig");
const jobs = @import("jobs.zig");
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

    pub fn executeJob(
        self: *TapeEngine,
        idx: *Index,
        staging: *Staging,
        job: jobs.Job,
        now_ns: i64,
    ) !void {
        switch (job.kind) {
            .recall => {
                const target = job.target_id orelse return error.InvalidState;
                try self.recallVersion(idx, staging, target, now_ns);
            },
            .seal_pressure => _ = try self.sealEligible(idx, staging, now_ns, .pressure),
            .seal_idle => _ = try self.sealEligible(idx, staging, now_ns, .idle),
            .reclaim => {
                const target = job.target_id orelse return error.InvalidState;
                try self.reclaimTape(idx, staging, target, now_ns);
            },
            .inventory => try self.scanInventory(idx, now_ns),
            .tape_init => {
                const target = job.target_id orelse return error.InvalidState;
                try self.initializeTapeById(idx, target, now_ns);
            },
        }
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

    /// Repairs tapes left in `reclaiming` by an interrupted process. A tape
    /// that still has chunks belonged to an uncommitted reclaim and returns to
    /// `needs_reclaim`. A committed reclaim leaves no chunks on the source tape
    /// and only needs its erase/header/sync cleanup finished, which is safe to
    /// retry across restarts. Cleanup failures leave the tape `reclaiming`
    /// (never reusable as blank) for a later retry.
    pub fn recoverReclaiming(self: *TapeEngine, idx: *Index, now_ns: i64) !usize {
        var ids: std.ArrayList(u64) = .empty;
        defer ids.deinit(self.gpa);
        {
            var select = try idx.db.prepare(
                "SELECT id FROM tapes WHERE state = ?1 ORDER BY id ASC",
            );
            defer select.finalize();
            try select.bindInt64(1, @intCast(@backingInt(types.TapeState.reclaiming)));
            while (try select.step()) try ids.append(self.gpa, @intCast(select.columnInt64(0)));
        }

        var changed: usize = 0;
        for (ids.items) |tape_id| {
            if (try self.countChunksOnTape(idx, tape_id) > 0) {
                var update = try idx.db.prepare(
                    "UPDATE tapes SET state = ?2, updated_ns = ?3 WHERE id = ?1 AND state = ?4",
                );
                defer update.finalize();
                try update.bindInt64(1, @intCast(tape_id));
                try update.bindInt64(2, @intCast(@backingInt(types.TapeState.needs_reclaim)));
                try update.bindInt64(3, now_ns);
                try update.bindInt64(4, @intCast(@backingInt(types.TapeState.reclaiming)));
                if (try update.step()) return error.Sqlite;
                if (idx.db.changes() == 1) changed += 1;
            } else {
                self.finishReclaimCleanup(idx, tape_id, now_ns) catch continue;
                changed += 1;
            }
        }
        return changed;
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
        const Row = struct {
            barcode: []u8,
            state: types.TapeState,
            slot: ?u32,
            tape_uuid: ?[16]u8,
        };
        const row: Row = blk: {
            var select = try idx.db.prepare("SELECT barcode, state, slot, tape_uuid FROM tapes WHERE id = ?1");
            defer select.finalize();
            try select.bindInt64(1, @intCast(tape_id));
            if (!try select.step()) return error.TapeNotFound;
            const barcode = try self.gpa.dupe(u8, select.columnText(0));
            errdefer self.gpa.free(barcode);
            const state = try stateFromInt(select.columnInt64(1));
            const slot: ?u32 = if (select.columnIsNull(2)) null else @intCast(select.columnInt64(2));
            const uuid: ?[16]u8 = blk_uuid: {
                if (select.columnIsNull(3)) break :blk_uuid null;
                const blob = select.columnBlob(3);
                if (blob.len != 16) break :blk_uuid null;
                var parsed: [16]u8 = undefined;
                @memcpy(&parsed, blob);
                break :blk_uuid parsed;
            };
            break :blk .{ .barcode = barcode, .state = state, .slot = slot, .tape_uuid = uuid };
        };
        defer self.gpa.free(row.barcode);

        if (row.state == .missing) return error.TapeMissing;
        const slot = row.slot orelse return error.TapeMissing;

        var meta_key_buf: [64]u8 = undefined;
        const meta_key = try initPendingMetaKey(tape_id, &meta_key_buf);
        const pending_uuid = try loadPendingInitUuid(idx, meta_key);

        try self.ensureLoadedTape(slot, row.barcode);
        const record = self.backend.readRecordAt(self.gpa, 0) catch |err| switch (err) {
            error.RecordNotFound => null,
            else => return err,
        };
        if (record) |bytes| {
            defer self.gpa.free(bytes);
            if (row.state == .unformatted or row.tape_uuid == null) {
                // Unknown prewritten media is refused unless it is the valid
                // header of our own interrupted initialization.
                if (pending_uuid) |pending| {
                    const header = format.decodeHeader(bytes) catch return error.TapeIdentityMismatch;
                    if (!std.mem.eql(u8, header.barcode, row.barcode) or
                        !std.mem.eql(u8, &header.tape_uuid, &pending))
                    {
                        return error.TapeIdentityMismatch;
                    }
                } else {
                    return error.TapeUnknownMedia;
                }
            } else {
                const header = format.decodeHeader(bytes) catch return error.TapeIdentityMismatch;
                if (!std.mem.eql(u8, header.barcode, row.barcode)) return error.TapeIdentityMismatch;
                const matches_row = std.mem.eql(u8, &header.tape_uuid, &row.tape_uuid.?);
                const matches_pending = if (pending_uuid) |pending|
                    std.mem.eql(u8, &header.tape_uuid, &pending)
                else
                    false;
                if (!matches_row and !matches_pending) return error.TapeIdentityMismatch;
            }
        } else if ((row.state != .unformatted and row.tape_uuid != null) and pending_uuid == null) {
            return error.TapeIdentityMismatch;
        }
        try self.ensureNoLiveExtentsOnTape(idx, tape_id);
        const capacity = try self.backend.capacityBytes();
        const header_len: u64 = @intCast(format.headerRecordLen(row.barcode.len));
        if (capacity < header_len) return error.TapeTooSmall;
        // Reuse a pending identity across retries so media written by an
        // earlier failed attempt always continues to match the pending key.
        var tape_uuid: [16]u8 = undefined;
        if (pending_uuid) |pending| {
            tape_uuid = pending;
        } else {
            self.io.random(&tape_uuid);
            try setPendingInitUuid(idx, meta_key, tape_uuid);
        }
        const encoded = try format.encodeHeader(self.gpa, .{
            .tape_uuid = tape_uuid,
            .barcode = row.barcode,
            .capacity_bytes = capacity,
            .created_ns = now_ns,
        });
        defer self.gpa.free(encoded);
        // Final pre-erase guard after all validation, capacity, and header
        // encoding checks.
        try self.ensureNoLiveExtentsOnTape(idx, tape_id);
        try self.backend.erase();
        _ = try self.backend.writeRecord(encoded);
        try self.backend.sync();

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
        try deletePendingInitUuidTx(idx, meta_key);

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
            \\  AND NOT EXISTS (SELECT 1 FROM open_handles oh WHERE oh.inode_id = i.id)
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
                const got = try staging.readAt(cand.version_id, pos, block_buf[0..len]);
                if (got != len) return error.StagingDataMissing;
                if (!allZero(block_buf[0..len])) {
                    try batch.appendBlock(cand.version_id, pos, block_buf[0..len]);
                }
                pos += len;
            }
        }
        if (batch.buf.items.len > 0) try batch.flushChunk();
        if (batch.current_tape != null) try self.backend.sync();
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
                if (info.staged_copy) {
                    const max_end = try versionMaxExtentEnd(idx, version_id);
                    const blob_size = try staging.size(version_id);
                    if (max_end == 0 or blob_size >= max_end) return;
                    // Invalid disposable clean copy: drop it and rebuild.
                    try idx.db.begin();
                    errdefer idx.db.rollback();
                    try namespace.setStagedCopy(idx, version_id, false);
                    try idx.db.commit();
                    try staging.remove(version_id);
                }
            },
        }

        errdefer staging.remove(version_id) catch {};
        // Reconstruct in fresh storage; remove any stale partial blob first.
        try staging.remove(version_id);

        {
            var select = try idx.db.prepare(
                \\SELECT e.logical_offset, e.length, e.chunk_offset,
                \\       c.id, c.tape_offset, c.seq, c.payload_len, c.checksum,
                \\       t.state, t.slot, t.barcode
                \\FROM extents e
                \\JOIN chunks c ON c.id = e.chunk_id
                \\JOIN tapes t ON t.id = c.tape_id
                \\WHERE e.version_id = ?1
                \\ORDER BY c.id ASC, e.logical_offset ASC, e.id ASC
            );
            defer select.finalize();
            try select.bindInt64(1, @intCast(version_id));

            var record: ?[]u8 = null;
            defer if (record) |r| self.gpa.free(r);
            var payload: []const u8 = &.{};
            var current_chunk_id: ?u64 = null;

            while (try select.step()) {
                const logical_offset: u64 = @intCast(select.columnInt64(0));
                const length: u64 = @intCast(select.columnInt64(1));
                const chunk_offset: u64 = @intCast(select.columnInt64(2));
                const chunk_id: u64 = @intCast(select.columnInt64(3));
                if (logical_offset > info.size or length > info.size - logical_offset) {
                    return error.InvalidRecord;
                }

                if (current_chunk_id == null or current_chunk_id.? != chunk_id) {
                    if (record) |old| self.gpa.free(old);
                    record = null;
                    const tape_offset: u64 = @intCast(select.columnInt64(4));
                    const chunk_seq: u64 = @intCast(select.columnInt64(5));
                    const payload_len: u64 = @intCast(select.columnInt64(6));
                    const checksum_blob = select.columnBlob(7);
                    if (checksum_blob.len != format.CHECKSUM_BYTES) return error.ChecksumMismatch;
                    var checksum: [format.CHECKSUM_BYTES]u8 = undefined;
                    @memcpy(&checksum, checksum_blob);
                    const tape_state = try stateFromInt(select.columnInt64(8));
                    if (tape_state == .missing or select.columnIsNull(9)) return error.TapeMissing;
                    const slot: u32 = @intCast(select.columnInt64(9));
                    switch (tape_state) {
                        .foreign, .unformatted, .bad, .blank => return error.TapeUnavailable,
                        .active, .full, .needs_reclaim, .reclaiming => {},
                        .missing => unreachable,
                    }
                    const barcode = select.columnText(10);
                    try self.ensureLoadedTape(slot, barcode);

                    const loaded = try self.backend.readRecordAt(self.gpa, tape_offset);
                    record = loaded;
                    const decoded = try format.decodeChunkRecord(loaded);
                    if (decoded.seq != chunk_seq) return error.ChecksumMismatch;
                    if (decoded.payload.len != payload_len) return error.ChecksumMismatch;
                    if (!std.mem.eql(u8, &format.payloadHash(decoded.payload), &checksum)) {
                        return error.ChecksumMismatch;
                    }
                    payload = decoded.payload;
                    current_chunk_id = chunk_id;
                }

                if (chunk_offset > payload.len or length > payload.len - chunk_offset) {
                    return error.InvalidRecord;
                }
                const slice = payload[@intCast(chunk_offset)..][0..@intCast(length)];
                try staging.writeAt(version_id, logical_offset, slice);
            }
        }

        // Materialize full logical size, including zero-only and trailing
        // sparse/empty regions; publish the clean copy only after validating it.
        try staging.truncate(version_id, info.size);
        if (try staging.size(version_id) != info.size) return error.StagingDataMissing;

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
        var info = try namespace.getVersionInfo(idx, old_version_id);
        switch (info.state) {
            .staged => {
                if (info.size > 0 and try staging.size(old_version_id) < info.size) {
                    return error.StagingDataMissing;
                }
                return old_version_id;
            },
            .dead => return error.InvalidState,
            .archived => {
                if (info.staged_copy) {
                    const max_end = try versionMaxExtentEnd(idx, old_version_id);
                    if (max_end != 0 and try staging.size(old_version_id) < max_end) {
                        try idx.db.begin();
                        errdefer idx.db.rollback();
                        try namespace.setStagedCopy(idx, old_version_id, false);
                        try idx.db.commit();
                        try staging.remove(old_version_id);
                        info = try namespace.getVersionInfo(idx, old_version_id);
                    }
                }
                if (!info.staged_copy) {
                    try self.recallVersion(idx, staging, old_version_id, now_ns);
                    info = try namespace.getVersionInfo(idx, old_version_id);
                }
                // Editing requires the authoritative staged blob to cover the
                // full logical size. Materialize implied sparse zeros for old
                // short clean recalls before promoting.
                const max_end = try versionMaxExtentEnd(idx, old_version_id);
                var blob_size = try staging.size(old_version_id);
                if (max_end != 0 and blob_size < max_end) return error.StagingDataMissing;
                if (blob_size < info.size) {
                    try staging.truncate(old_version_id, info.size);
                    blob_size = try staging.size(old_version_id);
                }
                if (blob_size < info.size) return error.StagingDataMissing;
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
        try staging.remove(new_version_id);
        try staging.moveBlob(old_version_id, new_version_id);
        if (info.size > 0 and try staging.size(new_version_id) < info.size) {
            return error.StagingDataMissing;
        }
        try idx.db.commit();
        return new_version_id;
    }

    pub fn reclaimCandidates(
        self: *TapeEngine,
        idx: *Index,
        allocator: std.mem.Allocator,
        now_ns: i64,
    ) ![]u64 {
        var ids: std.ArrayList(u64) = .empty;
        errdefer ids.deinit(allocator);

        {
            var select = try idx.db.prepare(
                \\SELECT t.id,
                \\  COALESCE((SELECT SUM(c.payload_len) FROM chunks c WHERE c.tape_id = t.id), 0),
                \\  COALESCE((SELECT SUM(e.length)
                \\            FROM extents e
                \\            JOIN versions v ON v.id = e.version_id
                \\            JOIN chunks c ON c.id = e.chunk_id
                \\            WHERE c.tape_id = t.id AND v.state != 3), 0)
                \\FROM tapes t
                \\WHERE t.state IN (4, 5)
                \\ORDER BY t.id ASC
            );
            defer select.finalize();
            const percent: i128 = @intCast(self.policy.reclaim_dead_percent);
            while (try select.step()) {
                const id: u64 = @intCast(select.columnInt64(0));
                const used: u64 = @intCast(select.columnInt64(1));
                const live: u64 = @intCast(select.columnInt64(2));
                if (used == 0) continue;
                const dead: i128 = @as(i128, @intCast(used)) - @as(i128, @intCast(live));
                if (dead * 100 < @as(i128, @intCast(used)) * percent) continue;
                try ids.append(allocator, id);
            }
        }

        if (ids.items.len > 0) {
            try idx.db.begin();
            errdefer idx.db.rollback();
            for (ids.items) |id| {
                var update = try idx.db.prepare(
                    "UPDATE tapes SET state = ?2, updated_ns = ?3 WHERE id = ?1 AND state = 4",
                );
                defer update.finalize();
                try update.bindInt64(1, @intCast(id));
                try update.bindInt64(2, @intCast(@backingInt(types.TapeState.needs_reclaim)));
                try update.bindInt64(3, now_ns);
                if (try update.step()) return error.Sqlite;
            }
            try idx.db.commit();
        }

        return try ids.toOwnedSlice(allocator);
    }

    pub fn reclaimTape(
        self: *TapeEngine,
        idx: *Index,
        staging: *Staging,
        tape_id: u64,
        now_ns: i64,
    ) !void {
        const gpa = self.gpa;
        const row = try loadReclaimRow(gpa, idx, tape_id);
        defer gpa.free(row.barcode);

        if (row.state == .missing or row.slot == null) return error.TapeMissing;
        if (row.state == .reclaiming) {
            // A committed reclaim leaves no chunks on the source; finish its
            // erase/header/sync cleanup instead of treating it as a new job.
            if (try self.countChunksOnTape(idx, tape_id) == 0) {
                return self.finishReclaimCleanup(idx, tape_id, now_ns);
            }
            return error.TapeNotReclaimable;
        }
        switch (row.state) {
            .full, .needs_reclaim => {},
            else => return error.TapeNotReclaimable,
        }
        if (row.tape_uuid == null) return error.InvalidState;
        const slot = row.slot.?;
        const previous_state = row.state;

        {
            var update = try idx.db.prepare(
                "UPDATE tapes SET state = ?2, updated_ns = ?3 WHERE id = ?1",
            );
            defer update.finalize();
            try update.bindInt64(1, @intCast(tape_id));
            try update.bindInt64(2, @intCast(@backingInt(types.TapeState.reclaiming)));
            try update.bindInt64(3, now_ns);
            if (try update.step()) return error.Sqlite;
            if (idx.db.changes() != 1) return error.TapeNotFound;
        }

        const scratch_id = SCRATCH_ID_BASE + tape_id;
        var committed = false;
        errdefer if (!committed) {
            restoreReclaimState(idx, tape_id, previous_state, now_ns);
            staging.remove(scratch_id) catch {};
        };

        var old_chunk_ids: std.ArrayList(u64) = .empty;
        defer old_chunk_ids.deinit(gpa);
        {
            var select = try idx.db.prepare(
                "SELECT id FROM chunks WHERE tape_id = ?1 ORDER BY id ASC",
            );
            defer select.finalize();
            try select.bindInt64(1, @intCast(tape_id));
            while (try select.step()) {
                try old_chunk_ids.append(gpa, @intCast(select.columnInt64(0)));
            }
        }

        var live: std.ArrayList(LiveExtent) = .empty;
        defer live.deinit(gpa);
        {
            var select = try idx.db.prepare(
                \\SELECT e.id, e.version_id, e.logical_offset, e.length,
                \\       e.chunk_id, e.chunk_offset,
                \\       c.tape_offset, c.seq, c.payload_len, c.checksum
                \\FROM extents e
                \\JOIN chunks c ON c.id = e.chunk_id
                \\JOIN versions v ON v.id = e.version_id
                \\WHERE c.tape_id = ?1 AND v.state != 3
                \\ORDER BY c.id, e.chunk_offset, e.id
            );
            defer select.finalize();
            try select.bindInt64(1, @intCast(tape_id));
            while (try select.step()) {
                const checksum_blob = select.columnBlob(9);
                if (checksum_blob.len != format.CHECKSUM_BYTES) return error.ChecksumMismatch;
                var checksum: [format.CHECKSUM_BYTES]u8 = undefined;
                @memcpy(&checksum, checksum_blob);
                try live.append(gpa, .{
                    .extent_id = @intCast(select.columnInt64(0)),
                    .version_id = @intCast(select.columnInt64(1)),
                    .logical_offset = @intCast(select.columnInt64(2)),
                    .length = @intCast(select.columnInt64(3)),
                    .chunk_id = @intCast(select.columnInt64(4)),
                    .chunk_offset = @intCast(select.columnInt64(5)),
                    .tape_offset = @intCast(select.columnInt64(6)),
                    .chunk_seq = @intCast(select.columnInt64(7)),
                    .payload_len = @intCast(select.columnInt64(8)),
                    .checksum = checksum,
                });
            }
        }

        // No live data: remove dead chunk metadata while keeping the source
        // reclaiming, then erase/header/sync through resumable cleanup.
        if (live.items.len == 0) {
            try idx.db.begin();
            errdefer idx.db.rollback();
            try deleteTapeChunkRows(idx, old_chunk_ids.items);
            try idx.db.commit();
            committed = true;
            staging.remove(scratch_id) catch {};
            return self.finishReclaimCleanup(idx, tape_id, now_ns);
        }

        // Stage every live extent into scratch, verifying each source chunk once.
        var staged: std.ArrayList(StagedItem) = .empty;
        defer staged.deinit(gpa);

        try self.ensureLoadedTape(slot, row.barcode);
        try self.validateLoadedTapeIdentity(idx, tape_id, row.barcode);
        try staging.remove(scratch_id);
        var scratch_offset: u64 = 0;
        {
            var i: usize = 0;
            while (i < live.items.len) {
                const first = live.items[i];
                const record = try self.backend.readRecordAt(gpa, first.tape_offset);
                defer gpa.free(record);
                const decoded = try format.decodeChunkRecord(record);
                if (decoded.seq != first.chunk_seq) return error.ChecksumMismatch;
                if (decoded.payload.len != first.payload_len) return error.ChecksumMismatch;
                const actual_hash = format.payloadHash(decoded.payload);
                if (!std.mem.eql(u8, &actual_hash, &first.checksum)) return error.ChecksumMismatch;
                while (i < live.items.len and live.items[i].chunk_id == first.chunk_id) : (i += 1) {
                    const item = live.items[i];
                    const payload_len_actual: u64 = @intCast(decoded.payload.len);
                    if (item.chunk_offset > payload_len_actual or
                        item.length > payload_len_actual - item.chunk_offset)
                    {
                        return error.InvalidRecord;
                    }
                    const start: usize = @intCast(item.chunk_offset);
                    const len: usize = @intCast(item.length);
                    const slice = decoded.payload[start..][0..len];
                    try staging.writeAt(scratch_id, scratch_offset, slice);
                    try staged.append(gpa, .{
                        .extent_id = item.extent_id,
                        .version_id = item.version_id,
                        .logical_offset = item.logical_offset,
                        .length = item.length,
                        .scratch_offset = scratch_offset,
                    });
                    scratch_offset += item.length;
                }
            }
        }

        // Pack staged bytes sequentially into planned chunks.
        const clamped_target = @min(self.policy.chunk_target_bytes, @as(u64, std.math.maxInt(u32)));
        const chunk_capacity: u64 = @max(clamped_target, 1);
        var plan: std.ArrayList(PlannedChunk) = .empty;
        defer plan.deinit(gpa);
        var parts: std.ArrayList(PlannedPart) = .empty;
        defer parts.deinit(gpa);

        for (staged.items) |item| {
            var consumed: u64 = 0;
            while (consumed < item.length) {
                var need_new = plan.items.len == 0;
                if (!need_new) {
                    const cur = &plan.items[plan.items.len - 1];
                    if (cur.payload_len >= chunk_capacity) need_new = true;
                }
                if (need_new) {
                    try plan.append(gpa, .{
                        .payload_len = 0,
                        .parts_start = parts.items.len,
                        .parts_len = 0,
                    });
                }
                const chunk_index = plan.items.len - 1;
                const cur = &plan.items[chunk_index];
                const space = chunk_capacity - cur.payload_len;
                const piece = @min(space, item.length - consumed);
                const chunk_offset = cur.payload_len;
                try parts.append(gpa, .{
                    .extent_id = item.extent_id,
                    .version_id = item.version_id,
                    .logical_offset = item.logical_offset + consumed,
                    .chunk_offset = chunk_offset,
                    .length = piece,
                    .scratch_offset = item.scratch_offset + consumed,
                    .chunk_index = chunk_index,
                });
                cur.payload_len += piece;
                cur.parts_len += 1;
                consumed += piece;
            }
        }

        var required_record_bytes: u64 = 0;
        for (plan.items) |pc| {
            const payload_len_usize: usize = @intCast(pc.payload_len);
            required_record_bytes += @intCast(format.chunkRecordLen(payload_len_usize));
        }

        // Pick an independent appendable destination (active first, then blank
        // by id). Failed loads/identity/capacity checks simply reject a
        // candidate; live data is never erased onto the same cartridge.
        var dest: ?DestTape = null;
        {
            var select = try idx.db.prepare(
                \\SELECT id, slot, next_seq, barcode FROM tapes
                \\WHERE id != ?1 AND state IN (2, 3) AND slot IS NOT NULL
                \\ORDER BY CASE state WHEN 3 THEN 0 ELSE 1 END, id ASC
            );
            defer select.finalize();
            try select.bindInt64(1, @intCast(tape_id));
            while (try select.step()) {
                const cand_id: u64 = @intCast(select.columnInt64(0));
                const cand_slot: u32 = @intCast(select.columnInt64(1));
                const cand_next_seq: u64 = @intCast(select.columnInt64(2));
                const cand_barcode = select.columnText(3);
                self.ensureLoadedTape(cand_slot, cand_barcode) catch continue;
                self.validateLoadedTapeIdentity(idx, cand_id, cand_barcode) catch continue;
                const remaining = self.backend.remainingBytes() catch continue;
                if (remaining >= required_record_bytes) {
                    dest = .{ .id = cand_id, .slot = cand_slot, .next_seq = cand_next_seq };
                    break;
                }
            }
        }
        const target = dest orelse return error.ReclaimDeferred;
        const target_next_seq_after = target.next_seq + @as(u64, @intCast(plan.items.len));

        var new_chunks: std.ArrayList(NewChunk) = .empty;
        defer new_chunks.deinit(gpa);
        try writeReclaimPlan(
            gpa,
            self.backend,
            staging,
            scratch_id,
            target.id,
            target.next_seq,
            plan.items,
            parts.items,
            &new_chunks,
        );
        if (new_chunks.items.len != plan.items.len) return error.Sqlite;

        // Verify every destination record and make the destination durable
        // before committing replacement mappings.
        try self.verifyReclaimDestination(new_chunks.items);
        try self.backend.sync();

        try idx.db.begin();
        errdefer idx.db.rollback();

        var new_chunk_ids = try gpa.alloc(u64, new_chunks.items.len);
        defer gpa.free(new_chunk_ids);
        for (new_chunks.items, 0..) |chunk, ci| {
            var insert = try idx.db.prepare(
                \\INSERT INTO chunks (tape_id, seq, tape_offset, payload_len, checksum, created_ns)
                \\VALUES (?1, ?2, ?3, ?4, ?5, ?6)
            );
            defer insert.finalize();
            try insert.bindInt64(1, @intCast(chunk.tape_id));
            try insert.bindInt64(2, @intCast(chunk.seq));
            try insert.bindInt64(3, @intCast(chunk.tape_offset));
            try insert.bindInt64(4, @intCast(chunk.payload_len));
            try insert.bindBlob(5, &chunk.checksum);
            try insert.bindInt64(6, now_ns);
            if (try insert.step()) return error.Sqlite;
            const rowid = idx.db.lastInsertRowid();
            if (rowid <= 0) return error.Sqlite;
            new_chunk_ids[ci] = @intCast(rowid);
        }

        // Rewrite live extents onto the new chunks; split extents get extra rows.
        var part_i: usize = 0;
        while (part_i < parts.items.len) {
            const first = parts.items[part_i];
            {
                var update = try idx.db.prepare(
                    "UPDATE extents SET chunk_id = ?2, chunk_offset = ?3, length = ?4 WHERE id = ?1",
                );
                defer update.finalize();
                try update.bindInt64(1, @intCast(first.extent_id));
                try update.bindInt64(2, @intCast(new_chunk_ids[first.chunk_index]));
                try update.bindInt64(3, @intCast(first.chunk_offset));
                try update.bindInt64(4, @intCast(first.length));
                if (try update.step()) return error.Sqlite;
                if (idx.db.changes() != 1) return error.Sqlite;
            }
            var j = part_i + 1;
            while (j < parts.items.len and parts.items[j].extent_id == first.extent_id) : (j += 1) {
                const part = parts.items[j];
                var insert = try idx.db.prepare(
                    \\INSERT INTO extents (version_id, logical_offset, length, chunk_id, chunk_offset)
                    \\VALUES (?1, ?2, ?3, ?4, ?5)
                );
                defer insert.finalize();
                try insert.bindInt64(1, @intCast(part.version_id));
                try insert.bindInt64(2, @intCast(part.logical_offset));
                try insert.bindInt64(3, @intCast(part.length));
                try insert.bindInt64(4, @intCast(new_chunk_ids[part.chunk_index]));
                try insert.bindInt64(5, @intCast(part.chunk_offset));
                if (try insert.step()) return error.Sqlite;
            }
            part_i = j;
        }

        // Old source chunks are now unreferenced (live mappings moved); drop
        // remaining dead extents and chunk rows. The source tape row stays
        // reclaiming until its physical cleanup succeeds.
        try deleteTapeChunkRows(idx, old_chunk_ids.items);
        {
            var update = try idx.db.prepare(
                "UPDATE tapes SET state = ?2, next_seq = ?3, updated_ns = ?4 WHERE id = ?1",
            );
            defer update.finalize();
            try update.bindInt64(1, @intCast(target.id));
            try update.bindInt64(2, @intCast(@backingInt(types.TapeState.active)));
            try update.bindInt64(3, @intCast(target_next_seq_after));
            try update.bindInt64(4, now_ns);
            if (try update.step()) return error.Sqlite;
            if (idx.db.changes() != 1) return error.TapeNotFound;
        }

        try idx.db.commit();
        committed = true;
        staging.remove(scratch_id) catch {};

        try self.finishReclaimCleanup(idx, tape_id, now_ns);
    }

    fn countChunksOnTape(self: *TapeEngine, idx: *Index, tape_id: u64) !i64 {
        _ = self;
        var select = try idx.db.prepare("SELECT COUNT(*) FROM chunks WHERE tape_id = ?1");
        defer select.finalize();
        try select.bindInt64(1, @intCast(tape_id));
        if (!try select.step()) return error.Sqlite;
        return select.columnInt64(0);
    }

    fn ensureNoLiveExtentsOnTape(self: *TapeEngine, idx: *Index, tape_id: u64) !void {
        _ = self;
        var select = try idx.db.prepare(
            \\SELECT COUNT(*)
            \\FROM extents e
            \\JOIN chunks c ON c.id = e.chunk_id
            \\JOIN versions v ON v.id = e.version_id
            \\WHERE c.tape_id = ?1 AND v.state != 3
        );
        defer select.finalize();
        try select.bindInt64(1, @intCast(tape_id));
        if (!try select.step()) return error.Sqlite;
        if (select.columnInt64(0) != 0) return error.TapeHasLiveData;
    }

    fn validateLoadedTapeIdentity(
        self: *TapeEngine,
        idx: *Index,
        tape_id: u64,
        expected_barcode: []const u8,
    ) !void {
        return self.validateLoadedTapeIdentityInner(idx, tape_id, expected_barcode, false);
    }

    fn validateLoadedTapeIdentityInner(
        self: *TapeEngine,
        idx: *Index,
        tape_id: u64,
        expected_barcode: []const u8,
        allow_erased: bool,
    ) !void {
        var select = try idx.db.prepare("SELECT tape_uuid FROM tapes WHERE id = ?1");
        defer select.finalize();
        try select.bindInt64(1, @intCast(tape_id));
        if (!try select.step()) return error.TapeNotFound;
        if (select.columnIsNull(0)) return error.TapeIdentityMismatch;
        const blob = select.columnBlob(0);
        if (blob.len != 16) return error.TapeIdentityMismatch;
        var expected_uuid: [16]u8 = undefined;
        @memcpy(&expected_uuid, blob);

        const record = self.backend.readRecordAt(self.gpa, 0) catch |err| switch (err) {
            error.RecordNotFound => {
                if (allow_erased) return;
                return error.TapeIdentityMismatch;
            },
            else => return err,
        };
        defer self.gpa.free(record);
        const header = format.decodeHeader(record) catch return error.TapeIdentityMismatch;
        if (!std.mem.eql(u8, header.barcode, expected_barcode)) return error.TapeIdentityMismatch;
        if (!std.mem.eql(u8, &header.tape_uuid, &expected_uuid)) return error.TapeIdentityMismatch;
    }

    fn verifyReclaimDestination(self: *TapeEngine, chunks: []const NewChunk) !void {
        for (chunks) |chunk| {
            const record = try self.backend.readRecordAt(self.gpa, chunk.tape_offset);
            defer self.gpa.free(record);
            const decoded = format.decodeChunkRecord(record) catch return error.InvalidRecord;
            if (decoded.seq != chunk.seq) return error.ChecksumMismatch;
            if (decoded.payload.len != chunk.payload_len) return error.ChecksumMismatch;
            const hash = format.payloadHash(decoded.payload);
            if (!std.mem.eql(u8, &hash, &chunk.checksum)) return error.ChecksumMismatch;
        }
    }

    fn finishReclaimCleanup(
        self: *TapeEngine,
        idx: *Index,
        tape_id: u64,
        now_ns: i64,
    ) !void {
        const gpa = self.gpa;
        const row = try loadReclaimRow(gpa, idx, tape_id);
        defer gpa.free(row.barcode);
        if (row.state != .reclaiming) return error.InvalidState;
        if (row.slot == null) return error.TapeMissing;
        const uuid = row.tape_uuid orelse return error.InvalidState;
        const slot = row.slot.?;
        const header_len: u64 = @intCast(format.headerRecordLen(row.barcode.len));
        if (row.capacity_bytes < header_len) return error.TapeTooSmall;
        const header = try format.encodeHeader(gpa, .{
            .tape_uuid = uuid,
            .barcode = row.barcode,
            .capacity_bytes = row.capacity_bytes,
            .created_ns = row.created_ns,
        });
        defer gpa.free(header);

        try self.ensureLoadedTape(slot, row.barcode);
        // A previous cleanup attempt may have erased the source before its
        // header rewrite failed, so a missing header is allowed here; a
        // present header must still match the indexed identity.
        try self.validateLoadedTapeIdentityInner(idx, tape_id, row.barcode, true);
        try self.ensureNoLiveExtentsOnTape(idx, tape_id);
        try self.backend.erase();
        _ = try self.backend.writeRecord(header);
        try self.backend.sync();

        try idx.db.begin();
        errdefer idx.db.rollback();
        {
            var update = try idx.db.prepare(
                \\UPDATE tapes
                \\SET state = ?2, next_seq = 1, state_before_missing = NULL, updated_ns = ?3
                \\WHERE id = ?1 AND state = ?4
            );
            defer update.finalize();
            try update.bindInt64(1, @intCast(tape_id));
            try update.bindInt64(2, @intCast(@backingInt(types.TapeState.blank)));
            try update.bindInt64(3, now_ns);
            try update.bindInt64(4, @intCast(@backingInt(types.TapeState.reclaiming)));
            if (try update.step()) return error.Sqlite;
            if (idx.db.changes() != 1) return error.TapeNotFound;
        }
        try idx.db.commit();
    }

    fn ensureLoadedTape(self: *TapeEngine, slot: u32, expected_barcode: []const u8) !void {
        var inv = try self.backend.inventory(self.gpa);
        defer inv.deinit(self.gpa);
        var present = false;
        for (inv.slots) |slot_status| {
            if (slot_status.slot != slot or !slot_status.present) continue;
            const actual = slot_status.barcode orelse continue;
            if (!std.mem.eql(u8, actual, expected_barcode)) continue;
            present = true;
            break;
        }
        if (!present) return error.TapeMissing;
        if (inv.loaded_slot) |loaded| {
            if (loaded == slot) return;
            try self.backend.sync();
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
    barcode: []u8,
};

const ReclaimRow = struct {
    barcode: []u8,
    tape_uuid: ?[16]u8,
    state: types.TapeState,
    capacity_bytes: u64,
    slot: ?u32,
    next_seq: u64,
    created_ns: i64,
};

const LiveExtent = struct {
    extent_id: u64,
    version_id: u64,
    logical_offset: u64,
    length: u64,
    chunk_id: u64,
    chunk_offset: u64,
    tape_offset: u64,
    chunk_seq: u64,
    payload_len: u64,
    checksum: [format.CHECKSUM_BYTES]u8,
};

const StagedItem = struct {
    extent_id: u64,
    version_id: u64,
    logical_offset: u64,
    length: u64,
    scratch_offset: u64,
};

const PlannedPart = struct {
    extent_id: u64,
    version_id: u64,
    logical_offset: u64,
    chunk_offset: u64,
    length: u64,
    scratch_offset: u64,
    chunk_index: usize,
};

const PlannedChunk = struct {
    payload_len: u64,
    parts_start: usize,
    parts_len: usize,
};

const NewChunk = struct {
    tape_id: u64,
    seq: u64,
    tape_offset: u64,
    payload_len: u64,
    checksum: [format.CHECKSUM_BYTES]u8,
};

const DestTape = struct {
    id: u64,
    slot: u32,
    next_seq: u64,
};

fn loadReclaimRow(gpa: std.mem.Allocator, idx: *Index, tape_id: u64) !ReclaimRow {
    var select = try idx.db.prepare(
        \\SELECT barcode, tape_uuid, state, capacity_bytes, slot, next_seq, created_ns
        \\FROM tapes WHERE id = ?1
    );
    defer select.finalize();
    try select.bindInt64(1, @intCast(tape_id));
    if (!try select.step()) return error.TapeNotFound;
    const barcode = try gpa.dupe(u8, select.columnText(0));
    errdefer gpa.free(barcode);
    const uuid: ?[16]u8 = blk: {
        if (select.columnIsNull(1)) break :blk null;
        const blob = select.columnBlob(1);
        if (blob.len != 16) break :blk null;
        var parsed: [16]u8 = undefined;
        @memcpy(&parsed, blob);
        break :blk parsed;
    };
    return .{
        .barcode = barcode,
        .tape_uuid = uuid,
        .state = try stateFromInt(select.columnInt64(2)),
        .capacity_bytes = @intCast(select.columnInt64(3)),
        .slot = if (select.columnIsNull(4)) null else @intCast(select.columnInt64(4)),
        .next_seq = @intCast(select.columnInt64(5)),
        .created_ns = select.columnInt64(6),
    };
}

fn initPendingMetaKey(tape_id: u64, buf: *[64]u8) ![]const u8 {
    return try std.fmt.bufPrint(buf, "tape_init_pending_{d}", .{tape_id});
}

fn uuidToHex(uuid: [16]u8, out: *[32]u8) []const u8 {
    const digits = "0123456789abcdef";
    for (uuid, 0..) |b, i| {
        out[i * 2] = digits[b >> 4];
        out[i * 2 + 1] = digits[b & 0x0f];
    }
    return out[0..];
}

fn hexToUuid(text: []const u8) ?[16]u8 {
    if (text.len != 32) return null;
    var out: [16]u8 = undefined;
    for (&out, 0..) |*b, i| {
        const hi = std.fmt.charToDigit(text[i * 2], 16) catch return null;
        const lo = std.fmt.charToDigit(text[i * 2 + 1], 16) catch return null;
        b.* = @intCast((hi << 4) | lo);
    }
    return out;
}

fn loadPendingInitUuid(idx: *Index, key: []const u8) !?[16]u8 {
    var stmt = try idx.db.prepare("SELECT value FROM meta WHERE key = ?1");
    defer stmt.finalize();
    try stmt.bindText(1, key);
    if (!try stmt.step()) return null;
    return hexToUuid(stmt.columnText(0));
}

fn setPendingInitUuid(idx: *Index, key: []const u8, uuid: [16]u8) !void {
    var hex_buf: [32]u8 = undefined;
    const hex = uuidToHex(uuid, &hex_buf);
    try idx.db.begin();
    errdefer idx.db.rollback();
    var stmt = try idx.db.prepare("INSERT OR REPLACE INTO meta (key, value) VALUES (?1, ?2)");
    defer stmt.finalize();
    try stmt.bindText(1, key);
    try stmt.bindText(2, hex);
    if (try stmt.step()) return error.Sqlite;
    try idx.db.commit();
}

fn deletePendingInitUuidTx(idx: *Index, key: []const u8) !void {
    var stmt = try idx.db.prepare("DELETE FROM meta WHERE key = ?1");
    defer stmt.finalize();
    try stmt.bindText(1, key);
    if (try stmt.step()) return error.Sqlite;
}

fn versionMaxExtentEnd(idx: *Index, version_id: u64) !u64 {
    var stmt = try idx.db.prepare(
        "SELECT COALESCE(MAX(logical_offset + length), 0) FROM extents WHERE version_id = ?1",
    );
    defer stmt.finalize();
    try stmt.bindInt64(1, @intCast(version_id));
    if (!try stmt.step()) return error.Sqlite;
    return @intCast(stmt.columnInt64(0));
}

fn deleteTapeChunkRows(idx: *Index, old_chunk_ids: []const u64) !void {
    for (old_chunk_ids) |old_id| {
        var del_ext = try idx.db.prepare("DELETE FROM extents WHERE chunk_id = ?1");
        defer del_ext.finalize();
        try del_ext.bindInt64(1, @intCast(old_id));
        if (try del_ext.step()) return error.Sqlite;
    }
    for (old_chunk_ids) |old_id| {
        var del_chunk = try idx.db.prepare("DELETE FROM chunks WHERE id = ?1");
        defer del_chunk.finalize();
        try del_chunk.bindInt64(1, @intCast(old_id));
        if (try del_chunk.step()) return error.Sqlite;
    }
}

fn restoreReclaimState(idx: *Index, tape_id: u64, previous_state: types.TapeState, now_ns: i64) void {
    var update = idx.db.prepare(
        "UPDATE tapes SET state = ?2, updated_ns = ?3 WHERE id = ?1",
    ) catch return;
    defer update.finalize();
    update.bindInt64(1, @intCast(tape_id)) catch return;
    update.bindInt64(2, @intCast(@backingInt(previous_state))) catch return;
    update.bindInt64(3, now_ns) catch return;
    _ = update.step() catch return;
}

fn writeReclaimPlan(
    gpa: std.mem.Allocator,
    backend: TapeBackend,
    staging: *Staging,
    scratch_id: u64,
    dest_tape_id: u64,
    start_seq: u64,
    plan: []const PlannedChunk,
    parts: []const PlannedPart,
    out_chunks: *std.ArrayList(NewChunk),
) !void {
    for (plan, 0..) |pc, idx| {
        const payload_len: usize = @intCast(pc.payload_len);
        const payload = try gpa.alloc(u8, payload_len);
        defer gpa.free(payload);
        @memset(payload, 0);
        for (parts[pc.parts_start .. pc.parts_start + pc.parts_len]) |part| {
            const start: usize = @intCast(part.chunk_offset);
            const len: usize = @intCast(part.length);
            const got = try staging.readAt(scratch_id, part.scratch_offset, payload[start .. start + len]);
            if (got != len) return error.InvalidRecord;
        }
        const seq = start_seq + idx;
        const encoded = try format.encodeChunkRecord(gpa, seq, payload);
        defer gpa.free(encoded);
        const offset = try backend.writeRecord(encoded);
        try out_chunks.append(gpa, .{
            .tape_id = dest_tape_id,
            .seq = seq,
            .tape_offset = offset,
            .payload_len = @intCast(payload.len),
            .checksum = format.payloadHash(payload),
        });
    }
}

fn allZero(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (byte != 0) return false;
    }
    return true;
}

fn queryActiveTape(idx: *Index, gpa: std.mem.Allocator) !?TapeRow {
    var stmt = try idx.db.prepare(
        "SELECT id, slot, next_seq, barcode FROM tapes WHERE state = 3 ORDER BY id ASC LIMIT 1",
    );
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    const barcode = try gpa.dupe(u8, stmt.columnText(3));
    errdefer gpa.free(barcode);
    return .{
        .id = @intCast(stmt.columnInt64(0)),
        .slot = if (stmt.columnIsNull(1)) null else @intCast(stmt.columnInt64(1)),
        .next_seq = @intCast(stmt.columnInt64(2)),
        .barcode = barcode,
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
        if (try queryActiveTape(self.idx, self.engine.gpa)) |row| {
            defer self.engine.gpa.free(row.barcode);
            const slot = row.slot orelse return error.TapeMissing;
            try self.engine.ensureLoadedTape(slot, row.barcode);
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
            "SELECT id, slot, next_seq, barcode FROM tapes WHERE state = 2 AND slot IS NOT NULL ORDER BY id ASC",
        );
        defer stmt.finalize();
        while (try stmt.step()) {
            const id: u64 = @intCast(stmt.columnInt64(0));
            if (self.findPendingTape(id) != null) continue;
            const slot: u32 = @intCast(stmt.columnInt64(1));
            const next_seq: u64 = @intCast(stmt.columnInt64(2));
            try self.engine.ensureLoadedTape(slot, stmt.columnText(3));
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

fn reclaimTestVersionExtentCount(idx: *Index, version_id: u64) !i64 {
    var stmt = try idx.db.prepare("SELECT COUNT(*) FROM extents WHERE version_id = ?1");
    defer stmt.finalize();
    try stmt.bindInt64(1, @intCast(version_id));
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

test "seal: skips inodes with open handles until closed" {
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

    const file = try sealTestWriteFile(&env.core, "a", "abc", 2_000);
    const vid = file.current_version_id.?;
    const h = try env.core.openHandle(file.id, 0);

    try std.testing.expectEqual(
        @as(usize, 0),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_000, .pressure),
    );
    {
        const info = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expectEqual(global_types.VersionState.staged, info.state);
        try std.testing.expect(info.staged_copy);
    }
    try std.testing.expectEqual(@as(u64, 3), try env.core.staging.size(vid));
    try std.testing.expectEqual(@as(i64, 0), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks"));

    try env.core.closeHandle(h, 2_500);
    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 3_000, .pressure),
    );
    {
        const info = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expectEqual(global_types.VersionState.archived, info.state);
        try std.testing.expect(!info.staged_copy);
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(vid));
    try std.testing.expectEqual(@as(i64, 1), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks"));
}

test "reclaim: unavailable destination defers without erasing source" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{ "T1", "T2" };
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 1024,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);
    try env.engine.initializeTape(&env.core.index, "T2", 1_500);

    const a_bytes: [40]u8 = @splat('A');
    const b_bytes: [40]u8 = @splat('B');
    const fa = try sealTestWriteFile(&env.core, "a", &a_bytes, 2_000);
    const fb = try sealTestWriteFile(&env.core, "b", &b_bytes, 2_000);
    const va = fa.current_version_id.?;
    _ = fb.current_version_id.?;
    try std.testing.expectEqual(
        @as(usize, 2),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );
    try env.core.unlink(global_types.ROOT_ID, "b", 3_000);
    try env.core.index.db.exec("UPDATE tapes SET state = 4 WHERE id = 1");

    // Failed destination load must not authorize an erase of the source.
    env.emu.resetCounters();
    env.emu.failNextLoad();
    try std.testing.expectError(
        error.ReclaimDeferred,
        env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 4_000),
    );
    try std.testing.expectEqual(@as(u64, 0), env.emu.erase_calls);
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.full, infos[0].state);
        try std.testing.expectEqual(@as(u64, 80), infos[0].used_bytes);
        try std.testing.expectEqual(@as(u64, 40), infos[0].live_bytes);
    }
    try std.testing.expectEqual(@as(i64, 1), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks WHERE tape_id = 1"));
    try std.testing.expectEqual(@as(i64, 1), try reclaimTestVersionExtentCount(&env.core.index, va));
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(SCRATCH_ID_BASE + 1));

    // Failed capacity query is equally non-destructive.
    env.emu.resetCounters();
    env.emu.failNextRemaining();
    try std.testing.expectError(
        error.ReclaimDeferred,
        env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 4_100),
    );
    try std.testing.expectEqual(@as(u64, 0), env.emu.erase_calls);
    try std.testing.expectEqual(@as(i64, 1), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks WHERE tape_id = 1"));

    // A present-but-mismatched destination header is rejected before use.
    {
        var tape_file = try env.emu.dir.openFile(std.testing.io, "slot-2.tape", .{ .mode = .read_write });
        defer tape_file.close(std.testing.io);
        var byte: [1]u8 = undefined;
        const got = try tape_file.readPositionalAll(std.testing.io, &byte, 4 + 12);
        try std.testing.expectEqual(@as(usize, 1), got);
        byte[0] ^= 0xff;
        try tape_file.writePositionalAll(std.testing.io, &byte, 4 + 12);
    }
    env.emu.resetCounters();
    try std.testing.expectError(
        error.ReclaimDeferred,
        env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 4_200),
    );
    try std.testing.expectEqual(@as(u64, 0), env.emu.erase_calls);
    try std.testing.expectEqual(@as(i64, 1), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks WHERE tape_id = 1"));

    // Source records remain untouched and live data is still recallable.
    try env.engine.recallVersion(&env.core.index, &env.core.staging, va, 5_000);
    var buf: [40]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 40), try env.core.staging.readAt(va, 0, &buf));
    try std.testing.expectEqualSlices(u8, &a_bytes, &buf);
}

test "reclaim: destination write and sync failures preserve source and allow retry" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{ "T1", "T2" };
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 1024,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);
    try env.engine.initializeTape(&env.core.index, "T2", 1_500);

    const a_bytes: [40]u8 = @splat('A');
    const b_bytes: [40]u8 = @splat('B');
    const fa = try sealTestWriteFile(&env.core, "a", &a_bytes, 2_000);
    _ = try sealTestWriteFile(&env.core, "b", &b_bytes, 2_000);
    const va = fa.current_version_id.?;
    try std.testing.expectEqual(
        @as(usize, 2),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );
    try env.core.unlink(global_types.ROOT_ID, "b", 3_000);
    try env.core.index.db.exec("UPDATE tapes SET state = 4 WHERE id = 1");

    // Destination data write failure before commit.
    env.emu.resetCounters();
    env.emu.failNextWrites(1);
    try std.testing.expectError(
        error.WriteFailed,
        env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 4_000),
    );
    try std.testing.expectEqual(@as(u64, 0), env.emu.erase_calls);
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.full, infos[0].state);
        try std.testing.expectEqual(@as(u64, 80), infos[0].used_bytes);
        try std.testing.expectEqual(@as(u64, 40), infos[0].live_bytes);
        try std.testing.expectEqual(types.TapeState.blank, infos[1].state);
        try std.testing.expectEqual(@as(u64, 0), infos[1].used_bytes);
    }
    try std.testing.expectEqual(@as(i64, 1), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks WHERE tape_id = 1"));
    try std.testing.expectEqual(@as(i64, 0), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks WHERE tape_id = 2"));
    try std.testing.expectEqual(@as(i64, 1), try reclaimTestVersionExtentCount(&env.core.index, va));
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(SCRATCH_ID_BASE + 1));

    // Destination sync failure before commit: source maps stay intact.
    env.emu.resetCounters();
    env.emu.failSyncAt(3);
    try std.testing.expectError(
        error.SyncFailed,
        env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 4_100),
    );
    try std.testing.expectEqual(@as(u64, 0), env.emu.erase_calls);
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.full, infos[0].state);
        try std.testing.expectEqual(types.TapeState.blank, infos[1].state);
        try std.testing.expectEqual(@as(u64, 0), infos[1].used_bytes);
    }
    try std.testing.expectEqual(@as(i64, 1), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks WHERE tape_id = 1"));
    try std.testing.expectEqual(@as(i64, 0), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks WHERE tape_id = 2"));
    try std.testing.expectEqual(@as(i64, 1), try reclaimTestVersionExtentCount(&env.core.index, va));
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(SCRATCH_ID_BASE + 1));

    // Once the destination is writable and syncable, the retry succeeds.
    try env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 4_200);
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.blank, infos[0].state);
        try std.testing.expectEqual(types.TapeState.active, infos[1].state);
        try std.testing.expectEqual(@as(u64, 40), infos[1].live_bytes);
    }
    try env.engine.recallVersion(&env.core.index, &env.core.staging, va, 5_000);
    var buf: [40]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 40), try env.core.staging.readAt(va, 0, &buf));
    try std.testing.expectEqualSlices(u8, &a_bytes, &buf);
}

test "reclaim: failed commit preserves source mappings and live data" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{ "T1", "T2" };
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 1024,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);
    try env.engine.initializeTape(&env.core.index, "T2", 1_500);

    const a_bytes: [40]u8 = @splat('A');
    const b_bytes: [40]u8 = @splat('B');
    const fa = try sealTestWriteFile(&env.core, "a", &a_bytes, 2_000);
    _ = try sealTestWriteFile(&env.core, "b", &b_bytes, 2_000);
    const va = fa.current_version_id.?;
    try std.testing.expectEqual(
        @as(usize, 2),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );
    try env.core.unlink(global_types.ROOT_ID, "b", 3_000);
    try env.core.index.db.exec("UPDATE tapes SET state = 4 WHERE id = 1");

    try env.core.index.db.exec(
        "CREATE TRIGGER fail_reclaim_chunk BEFORE INSERT ON chunks BEGIN SELECT RAISE(ABORT, 'fail'); END",
    );
    try std.testing.expectError(
        error.Constraint,
        env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 4_000),
    );
    try std.testing.expectEqual(@as(i64, 1), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks WHERE tape_id = 1"));
    try std.testing.expectEqual(@as(i64, 0), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks WHERE tape_id = 2"));
    try std.testing.expectEqual(@as(i64, 1), try reclaimTestVersionExtentCount(&env.core.index, va));
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(SCRATCH_ID_BASE + 1));
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.full, infos[0].state);
        try std.testing.expectEqual(types.TapeState.blank, infos[1].state);
        try std.testing.expectEqual(@as(u64, 40), infos[0].live_bytes);
    }
    try env.engine.recallVersion(&env.core.index, &env.core.staging, va, 4_500);
    var buf: [40]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 40), try env.core.staging.readAt(va, 0, &buf));
    try std.testing.expectEqualSlices(u8, &a_bytes, &buf);

    try env.core.index.db.exec("DROP TRIGGER fail_reclaim_chunk");
    try env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 4_600);
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.blank, infos[0].state);
        try std.testing.expectEqual(types.TapeState.active, infos[1].state);
    }
}

test "reclaim: post-commit erase failure leaves source reclaiming and resumable" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{ "T1", "T2" };
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 1024,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);
    try env.engine.initializeTape(&env.core.index, "T2", 1_500);

    const a_bytes: [40]u8 = @splat('A');
    const b_bytes: [40]u8 = @splat('B');
    const fa = try sealTestWriteFile(&env.core, "a", &a_bytes, 2_000);
    _ = try sealTestWriteFile(&env.core, "b", &b_bytes, 2_000);
    const va = fa.current_version_id.?;
    try std.testing.expectEqual(
        @as(usize, 2),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );
    try env.core.unlink(global_types.ROOT_ID, "b", 3_000);
    try env.core.index.db.exec("UPDATE tapes SET state = 4 WHERE id = 1");

    env.emu.resetCounters();
    env.emu.failNextErases(1);
    try std.testing.expectError(
        error.EraseFailed,
        env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 4_000),
    );
    try std.testing.expectEqual(@as(u64, 1), env.emu.erase_calls);
    try std.testing.expectEqual(@as(i64, 0), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks WHERE tape_id = 1"));
    try std.testing.expectEqual(@as(i64, 1), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks WHERE tape_id = 2"));
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(SCRATCH_ID_BASE + 1));
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        // Source is not blank/reusable yet; live mapping already moved to T2.
        try std.testing.expectEqual(types.TapeState.reclaiming, infos[0].state);
        try std.testing.expectEqual(types.TapeState.active, infos[1].state);
        try std.testing.expectEqual(@as(u64, 40), infos[1].live_bytes);
    }
    try env.engine.recallVersion(&env.core.index, &env.core.staging, va, 4_200);
    var buf: [40]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 40), try env.core.staging.readAt(va, 0, &buf));
    try std.testing.expectEqualSlices(u8, &a_bytes, &buf);

    // Recovery finishes the erase/header/sync cleanup.
    try std.testing.expectEqual(@as(usize, 1), try env.engine.recoverReclaiming(&env.core.index, 4_500));
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.blank, infos[0].state);
        try std.testing.expectEqual(@as(u64, 1), infos[0].next_seq);
        try std.testing.expectEqual(types.TapeState.active, infos[1].state);
    }
    try std.testing.expectEqual(@as(usize, 0), try env.engine.recoverReclaiming(&env.core.index, 4_600));
}

test "reclaim: post-commit header failure resumes cleanup after erase" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{ "T1", "T2" };
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 1024,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);
    try env.engine.initializeTape(&env.core.index, "T2", 1_500);

    const a_bytes: [40]u8 = @splat('A');
    const b_bytes: [40]u8 = @splat('B');
    const fa = try sealTestWriteFile(&env.core, "a", &a_bytes, 2_000);
    _ = try sealTestWriteFile(&env.core, "b", &b_bytes, 2_000);
    const va = fa.current_version_id.?;
    try std.testing.expectEqual(
        @as(usize, 2),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );
    try env.core.unlink(global_types.ROOT_ID, "b", 3_000);
    try env.core.index.db.exec("UPDATE tapes SET state = 4 WHERE id = 1");

    env.emu.resetCounters();
    // Write 1 is the destination chunk record; write 2 is the source cleanup header.
    env.emu.failWriteAt(2);
    try std.testing.expectError(
        error.WriteFailed,
        env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 4_000),
    );
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.reclaiming, infos[0].state);
        try std.testing.expectEqual(types.TapeState.active, infos[1].state);
    }
    try std.testing.expectError(
        error.RecordNotFound,
        env.emu.backend().readRecordAt(alloc, 0),
    );
    try env.engine.recallVersion(&env.core.index, &env.core.staging, va, 4_200);
    var buf: [40]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 40), try env.core.staging.readAt(va, 0, &buf));
    try std.testing.expectEqualSlices(u8, &a_bytes, &buf);

    try std.testing.expectEqual(@as(usize, 1), try env.engine.recoverReclaiming(&env.core.index, 4_500));
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.blank, infos[0].state);
        try std.testing.expectEqual(types.TapeState.active, infos[1].state);
    }
}

test "seal: sync failure preserves staging and index; retry succeeds" {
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
    const f = try sealTestWriteFile(&env.core, "a", "abcdef", 2_000);
    const vid = f.current_version_id.?;

    env.emu.resetCounters();
    env.emu.failNextSyncs(1);
    try std.testing.expectError(
        error.SyncFailed,
        env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );
    {
        const info = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expectEqual(global_types.VersionState.staged, info.state);
        try std.testing.expect(info.staged_copy);
        try std.testing.expectEqual(@as(u64, 6), try env.core.staging.size(vid));
    }
    try std.testing.expectEqual(@as(i64, 0), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks"));
    try std.testing.expectEqual(@as(i64, 0), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM extents"));
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.blank, infos[0].state);
        try std.testing.expectEqual(@as(u64, 1), infos[0].next_seq);
    }

    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 3_000, .pressure),
    );
    const info = try namespace.getVersionInfo(&env.core.index, vid);
    try std.testing.expectEqual(global_types.VersionState.archived, info.state);
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.usageBytes());
}

test "seal: rollover sync failure happens before changing media" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{ "T1", "T2" };
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 32,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 1000);
    defer env.deinit();
    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);
    try env.engine.initializeTape(&env.core.index, "T2", 1_500);

    // Fill 10 chunks (880 record bytes) on T1, leaving only 40 payload bytes
    // free so the next chunk requires a rollover to T2.
    const prefill: [320]u8 = @splat('P');
    const prefill_file = try sealTestWriteFile(&env.core, "prefill", &prefill, 1_600);
    const prefill_vid = prefill_file.current_version_id.?;
    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 1_700, .pressure),
    );
    try std.testing.expectEqual(@as(i64, 10), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks WHERE tape_id = 1"));

    const f = try sealTestWriteFile(&env.core, "big", "abcdefghij", 2_000);
    const vid = f.current_version_id.?;
    env.emu.resetCounters();
    env.emu.failNextSyncs(1);
    try std.testing.expectError(
        error.SyncFailed,
        env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );
    // Sync failed before T1 was unloaded or T2 loaded; no new chunk committed.
    try std.testing.expectEqual(@as(?u32, 1), env.emu.loaded_slot);
    try std.testing.expectEqual(@as(i64, 10), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks"));
    try std.testing.expectEqual(@as(i64, 10), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM extents"));
    try std.testing.expectEqual(@as(u64, 10), try env.core.staging.size(vid));
    try std.testing.expectEqual(global_types.VersionState.staged, (try namespace.getVersionInfo(&env.core.index, vid)).state);
    try std.testing.expectEqual(global_types.VersionState.archived, (try namespace.getVersionInfo(&env.core.index, prefill_vid)).state);

    // Retry flushes T1, rolls to T2, and preserves prior T1 data.
    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 3_000, .pressure),
    );
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.usageBytes());
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.full, infos[0].state);
        try std.testing.expectEqual(types.TapeState.active, infos[1].state);
        try std.testing.expectEqual(@as(u64, 10), infos[1].used_bytes);
    }
    try env.engine.recallVersion(&env.core.index, &env.core.staging, prefill_vid, 4_000);
    try std.testing.expectEqual(@as(u64, 320), try env.core.staging.size(prefill_vid));
    try env.engine.recallVersion(&env.core.index, &env.core.staging, vid, 4_100);
    var buf: [10]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 10), try env.core.staging.readAt(vid, 0, &buf));
    try std.testing.expectEqualStrings("abcdefghij", &buf);
}

test "initializeTape: capacity query failure never erases; sync failure preserves index" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"T1"};
    var env = try SealTestEnv.init(&paths, &slots, .{}, 1_000, 1_000_000);
    defer env.deinit();
    try env.engine.scanInventory(&env.core.index, 1_000);

    env.emu.resetCounters();
    env.emu.failNextCapacity();
    try std.testing.expectError(
        error.ReadFailed,
        env.engine.initializeTape(&env.core.index, "T1", 1_500),
    );
    try std.testing.expectEqual(@as(u64, 0), env.emu.erase_calls);
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.unformatted, infos[0].state);
        try std.testing.expect(infos[0].tape_uuid == null);
    }

    env.emu.resetCounters();
    env.emu.failNextSyncs(1);
    try std.testing.expectError(
        error.SyncFailed,
        env.engine.initializeTape(&env.core.index, "T1", 1_600),
    );
    try std.testing.expectEqual(@as(u64, 1), env.emu.erase_calls);
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.unformatted, infos[0].state);
        try std.testing.expect(infos[0].tape_uuid == null);
    }
    // A second failed attempt (erase failure) must not overwrite the pending
    // identity and wedge the media header from attempt 1.
    env.emu.failNextErases(1);
    try std.testing.expectError(
        error.EraseFailed,
        env.engine.initializeTape(&env.core.index, "T1", 1_625),
    );
    // Retrying after failed sync + failed erase recognizes its pending identity.
    try env.engine.initializeTape(&env.core.index, "T1", 1_650);
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.blank, infos[0].state);
        try std.testing.expect(infos[0].tape_uuid != null);
    }
    // A failed index commit after the header write must also be retryable.
    try env.core.index.db.exec("CREATE TRIGGER fail_init_update BEFORE UPDATE ON tapes BEGIN SELECT RAISE(ABORT, 'fail'); END");
    try std.testing.expectError(
        error.Constraint,
        env.engine.initializeTape(&env.core.index, "T1", 1_700),
    );
    try env.core.index.db.exec("DROP TRIGGER fail_init_update");
    try env.engine.initializeTape(&env.core.index, "T1", 1_750);
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.blank, infos[0].state);
        try std.testing.expect(infos[0].tape_uuid != null);
    }
}

test "reclaim: missing UUID preflight refuses before mutation" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();
    const slots = [_]?[]const u8{ "T1", "T2" };
    var env = try SealTestEnv.init(&paths, &slots, .{ .chunk_target_bytes = 1024, .staging_low_watermark_bytes = 0 }, 1_000, 1_000_000);
    defer env.deinit();
    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_100);
    try env.engine.initializeTape(&env.core.index, "T2", 1_100);
    _ = try sealTestWriteFile(&env.core, "a", "abc", 1_200);
    _ = try env.engine.sealEligible(&env.core.index, &env.core.staging, 1_200, .pressure);
    try env.core.index.db.exec("UPDATE tapes SET state = 4, tape_uuid = NULL WHERE id = 1");
    const chunks_before = try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks");
    env.emu.resetCounters();
    try std.testing.expectError(
        error.InvalidState,
        env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 2_000),
    );
    try std.testing.expectEqual(@as(u64, 0), env.emu.erase_calls);
    try std.testing.expectEqual(@as(u64, 0), env.emu.write_calls);
    try std.testing.expectEqual(chunks_before, try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks"));
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.full, infos[0].state);
    }
}

test "initializeTape: refuses live open-unlinked, spanning, and dead-only rules" {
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

    // A live version spanning both tapes blocks reinitializing either cartridge.
    const span = try sealTestWriteFile(&env.core, "span", "abcdefghij", 2_000);
    _ = span;
    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );
    const extents_before = try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM extents");
    env.emu.resetCounters();
    try std.testing.expectError(
        error.TapeHasLiveData,
        env.engine.initializeTapeById(&env.core.index, 1, 3_000),
    );
    try std.testing.expectError(
        error.TapeHasLiveData,
        env.engine.initializeTapeById(&env.core.index, 2, 3_000),
    );
    try std.testing.expectEqual(@as(u64, 0), env.emu.erase_calls);
    try std.testing.expectEqual(extents_before, try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM extents"));
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.full, infos[0].state);
        try std.testing.expectEqual(types.TapeState.active, infos[1].state);
    }

    var paths2 = try TestPaths.init(alloc);
    defer paths2.deinit();
    const one = [_]?[]const u8{"T1"};
    var env2 = try SealTestEnv.init(&paths2, &one, .{
        .chunk_target_bytes = 64,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 1_000_000);
    defer env2.deinit();
    try env2.engine.scanInventory(&env2.core.index, 1_000);
    try env2.engine.initializeTape(&env2.core.index, "T1", 1_500);
    const f = try sealTestWriteFile(&env2.core, "open", "live", 2_000);
    try std.testing.expectEqual(
        @as(usize, 1),
        try env2.engine.sealEligible(&env2.core.index, &env2.core.staging, 2_500, .pressure),
    );
    const h = try env2.core.openHandle(f.id, 0);
    try env2.core.unlink(global_types.ROOT_ID, "open", 3_000);
    env2.emu.resetCounters();
    try std.testing.expectError(
        error.TapeHasLiveData,
        env2.engine.initializeTapeById(&env2.core.index, 1, 3_100),
    );
    try std.testing.expectEqual(@as(u64, 0), env2.emu.erase_calls);
    try env2.core.closeHandle(h, 3_200);

    // Once the unlinked version is dead, dead-only reinitialization is allowed.
    try env2.engine.initializeTapeById(&env2.core.index, 1, 3_300);
    try std.testing.expectEqual(@as(u64, 1), env2.emu.erase_calls);
    try std.testing.expectEqual(@as(i64, 0), try sealTestCount(&env2.core.index, "SELECT COUNT(*) FROM chunks"));
    {
        const infos = try env2.engine.listTapes(&env2.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.blank, infos[0].state);
    }
}

test "initializeTape: validates identity and refuses unknown prewritten media" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"T1"};
    var env = try SealTestEnv.init(&paths, &slots, .{}, 1_000, 1_000_000);
    defer env.deinit();
    try env.engine.scanInventory(&env.core.index, 1_000);

    // Truly blank unformatted media is allowed.
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);
    // Reinitializing known media whose header still matches is allowed.
    env.emu.resetCounters();
    try env.engine.initializeTape(&env.core.index, "T1", 1_600);
    try std.testing.expectEqual(@as(u64, 1), env.emu.erase_calls);

    // Corrupt the on-media identity; initialization must fail closed.
    {
        var tape_file = try env.emu.dir.openFile(std.testing.io, "slot-1.tape", .{ .mode = .read_write });
        defer tape_file.close(std.testing.io);
        var byte: [1]u8 = undefined;
        _ = try tape_file.readPositionalAll(std.testing.io, &byte, 4 + 12);
        byte[0] ^= 0xff;
        try tape_file.writePositionalAll(std.testing.io, &byte, 4 + 12);
    }
    env.emu.resetCounters();
    const extents_before = try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM extents");
    try std.testing.expectError(
        error.TapeIdentityMismatch,
        env.engine.initializeTapeById(&env.core.index, 1, 1_700),
    );
    try std.testing.expectEqual(@as(u64, 0), env.emu.erase_calls);
    try std.testing.expectEqual(extents_before, try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM extents"));

    // Unknown prewritten media on an unformatted indexed cartridge fails closed.
    var paths2 = try TestPaths.init(alloc);
    defer paths2.deinit();
    const slots2 = [_]?[]const u8{"T1"};
    var env2 = try SealTestEnv.init(&paths2, &slots2, .{}, 1_000, 1_000_000);
    defer env2.deinit();
    try env2.engine.scanInventory(&env2.core.index, 1_000);
    // Simulate prewritten media in the slot before lto_charm initialization.
    try env2.emu.backend().load(1);
    _ = try env2.emu.backend().writeRecord("preexisting");
    env2.emu.resetCounters();
    try std.testing.expectError(
        error.TapeUnknownMedia,
        env2.engine.initializeTapeById(&env2.core.index, 1, 1_500),
    );
    try std.testing.expectEqual(@as(u64, 0), env2.emu.erase_calls);
    {
        const infos = try env2.engine.listTapes(&env2.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.unformatted, infos[0].state);
    }

    // Unreadable existing media also fails closed without erasing.
    var paths3 = try TestPaths.init(alloc);
    defer paths3.deinit();
    var env3 = try SealTestEnv.init(&paths3, &slots2, .{}, 1_000, 1_000_000);
    defer env3.deinit();
    try env3.engine.scanInventory(&env3.core.index, 1_000);
    try env3.emu.backend().load(1);
    {
        var file = try env3.emu.dir.createFile(std.testing.io, "slot-1.tape", .{ .truncate = true, .read = true });
        defer file.close(std.testing.io);
        const raw = [_]u8{ 10, 0, 0, 0, 'a', 'b' };
        try file.writePositionalAll(std.testing.io, &raw, 0);
    }
    env3.emu.resetCounters();
    try std.testing.expectError(
        error.CorruptRecord,
        env3.engine.initializeTapeById(&env3.core.index, 1, 1_500),
    );
    try std.testing.expectEqual(@as(u64, 0), env3.emu.erase_calls);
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

test "recall: groups extents by chunk, reads each record once, and handles interleaved offsets" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"T1"};
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 64 * 1024,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 1_000_000);
    defer env.deinit();
    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);

    // 128 KiB logical file with 16 nonzero 4 KiB blocks at interleaved
    // offsets; the 16 nonzero blocks pack into exactly one 64 KiB chunk.
    const size: usize = 128 * 1024;
    const data = try alloc.alloc(u8, size);
    defer alloc.free(data);
    @memset(data, 0);
    var block: usize = 0;
    while (block < 32) : (block += 1) {
        if (block % 2 == 1) continue;
        const start = block * 4096;
        for (data[start .. start + 4096], 0..) |*b, i| b.* = @intCast((i + block) % 251 + 1);
    }
    const f = try sealTestWriteFile(&env.core, "sparsefile", data, 2_000);
    const vid = f.current_version_id.?;
    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );
    try std.testing.expectEqual(@as(i64, 16), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM extents"));
    try std.testing.expectEqual(@as(i64, 1), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks"));

    env.emu.resetCounters();
    try env.engine.recallVersion(&env.core.index, &env.core.staging, vid, 3_000);
    try std.testing.expectEqual(@as(u64, 1), env.emu.read_calls);
    try std.testing.expectEqual(@as(u64, size), try env.core.staging.size(vid));
    const out = try alloc.alloc(u8, size);
    defer alloc.free(out);
    try std.testing.expectEqual(@as(usize, size), try env.core.staging.readAt(vid, 0, out));
    try std.testing.expectEqualSlices(u8, data, out);
}

test "recall: multiple cartridges read once per chunk and corruption never publishes a partial copy" {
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

    const f = try sealTestWriteFile(&env.core, "big", "abcdefghij", 2_000);
    const vid = f.current_version_id.?;
    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );
    try std.testing.expectEqual(@as(i64, 3), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks"));

    env.emu.resetCounters();
    try env.engine.recallVersion(&env.core.index, &env.core.staging, vid, 3_000);
    try std.testing.expectEqual(@as(u64, 3), env.emu.read_calls);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 10), try env.core.staging.readAt(vid, 0, buf[0..10]));
    try std.testing.expectEqualStrings("abcdefghij", buf[0..10]);
    try env.core.evictCleanRecall(f.id);

    // Corrupt the second chunk record on T2; recall must fail and remove the
    // partially rebuilt clean copy rather than publishing it.
    var tape_offset: u64 = 0;
    {
        var stmt = try env.core.index.db.prepare("SELECT tape_offset FROM chunks WHERE seq = 1 AND tape_id = 2");
        defer stmt.finalize();
        try std.testing.expectEqual(true, try stmt.step());
        tape_offset = @intCast(stmt.columnInt64(0));
    }
    // Emulator file adds a 4-byte length prefix; chunk payload starts at 24.
    const flip_at = tape_offset + 4 + 24;
    {
        var tape_file = try env.emu.dir.openFile(std.testing.io, "slot-2.tape", .{ .mode = .read_write });
        defer tape_file.close(std.testing.io);
        var byte: [1]u8 = undefined;
        const got = try tape_file.readPositionalAll(std.testing.io, &byte, flip_at);
        try std.testing.expectEqual(@as(usize, 1), got);
        byte[0] ^= 0xff;
        try tape_file.writePositionalAll(std.testing.io, &byte, flip_at);
    }
    try std.testing.expectError(
        error.ChecksumMismatch,
        env.engine.recallVersion(&env.core.index, &env.core.staging, vid, 4_000),
    );
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(vid));
    try std.testing.expect(!(try namespace.getVersionInfo(&env.core.index, vid)).staged_copy);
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

test "reclaimCandidates: threshold, needs_reclaim transition, and ordering" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"T1"};
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 1024,
        .staging_low_watermark_bytes = 0,
        .reclaim_dead_percent = 25,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);

    const a_bytes: [40]u8 = @splat('A');
    const b_bytes: [40]u8 = @splat('B');
    _ = try sealTestWriteFile(&env.core, "a", &a_bytes, 2_000);
    _ = try sealTestWriteFile(&env.core, "b", &b_bytes, 2_000);

    try std.testing.expectEqual(
        @as(usize, 2),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );
    try env.core.unlink(global_types.ROOT_ID, "b", 3_000);

    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 1), infos.len);
        try std.testing.expectEqual(@as(u64, 80), infos[0].used_bytes);
        try std.testing.expectEqual(@as(u64, 40), infos[0].live_bytes);
        try std.testing.expectEqual(@as(u64, 40), infos[0].dead_bytes);
    }

    try env.core.index.db.exec("UPDATE tapes SET state = 4 WHERE id = 1");

    {
        const candidates = try env.engine.reclaimCandidates(&env.core.index, alloc, 4_000);
        defer alloc.free(candidates);
        try std.testing.expectEqual(@as(usize, 1), candidates.len);
        try std.testing.expectEqual(@as(u64, 1), candidates[0]);
    }
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.needs_reclaim, infos[0].state);
        try std.testing.expectEqual(@as(i64, 4_000), infos[0].updated_ns);
    }

    // Exactly 50% dead qualifies at a 50% threshold.
    try env.core.index.db.exec("UPDATE tapes SET state = 4 WHERE id = 1");
    env.engine.policy.reclaim_dead_percent = 50;
    {
        const candidates = try env.engine.reclaimCandidates(&env.core.index, alloc, 5_000);
        defer alloc.free(candidates);
        try std.testing.expectEqual(@as(usize, 1), candidates.len);
        try std.testing.expectEqual(@as(u64, 1), candidates[0]);
    }
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.needs_reclaim, infos[0].state);
        try std.testing.expectEqual(@as(i64, 5_000), infos[0].updated_ns);
    }

    // 40/80 = 50% dead does not qualify at 60%.
    try env.core.index.db.exec("UPDATE tapes SET state = 4 WHERE id = 1");
    env.engine.policy.reclaim_dead_percent = 60;
    {
        const candidates = try env.engine.reclaimCandidates(&env.core.index, alloc, 6_000);
        defer alloc.free(candidates);
        try std.testing.expectEqual(@as(usize, 0), candidates.len);
    }
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.full, infos[0].state);
        try std.testing.expectEqual(@as(i64, 5_000), infos[0].updated_ns);
    }
}

test "reclaimCandidates: returns qualifying tape ids sorted" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{ "T1", "T2", "T3" };
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 1024,
        .staging_low_watermark_bytes = 0,
        .reclaim_dead_percent = 25,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);
    try env.engine.initializeTape(&env.core.index, "T2", 1_500);
    try env.engine.initializeTape(&env.core.index, "T3", 1_500);

    const dead_bytes: [40]u8 = @splat('D');
    const live_bytes: [40]u8 = @splat('L');
    var name_a: [16]u8 = undefined;
    var name_b: [16]u8 = undefined;
    var now: i64 = 2_000;
    for (0..3) |i| {
        const a_name = try std.fmt.bufPrint(&name_a, "a{d}", .{i});
        const b_name = try std.fmt.bufPrint(&name_b, "b{d}", .{i});
        _ = try sealTestWriteFile(&env.core, a_name, &live_bytes, now);
        _ = try sealTestWriteFile(&env.core, b_name, &dead_bytes, now);
        try std.testing.expectEqual(
            @as(usize, 2),
            try env.engine.sealEligible(&env.core.index, &env.core.staging, now + 100, .pressure),
        );
        try env.core.unlink(global_types.ROOT_ID, b_name, now + 200);
        // Freeze the tape used by this batch so the next batch uses the next tape.
        try env.core.index.db.exec("UPDATE tapes SET state = 4 WHERE state = 3");
        now += 1_000;
    }

    // T2 is already in needs_reclaim; all three still qualify, sorted by id.
    try env.core.index.db.exec("UPDATE tapes SET state = 5 WHERE id = 2");
    const candidates = try env.engine.reclaimCandidates(&env.core.index, alloc, now + 1_000);
    defer alloc.free(candidates);
    try std.testing.expectEqual(@as(usize, 3), candidates.len);
    try std.testing.expectEqual(@as(u64, 1), candidates[0]);
    try std.testing.expectEqual(@as(u64, 2), candidates[1]);
    try std.testing.expectEqual(@as(u64, 3), candidates[2]);

    const infos = try env.engine.listTapes(&env.core.index, alloc);
    defer types.freeTapeInfos(alloc, infos);
    try std.testing.expectEqual(types.TapeState.needs_reclaim, infos[0].state);
    try std.testing.expectEqual(types.TapeState.needs_reclaim, infos[1].state);
    try std.testing.expectEqual(types.TapeState.needs_reclaim, infos[2].state);
}

test "reclaim with another tape rewrites live extents, frees source, returns blank" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{ "T1", "T2" };
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 1024,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);
    try env.engine.initializeTape(&env.core.index, "T2", 1_500);

    const a_bytes: [40]u8 = @splat('A');
    const b_bytes: [40]u8 = @splat('B');
    const fa = try sealTestWriteFile(&env.core, "a", &a_bytes, 2_000);
    const fb = try sealTestWriteFile(&env.core, "b", &b_bytes, 2_000);
    const va = fa.current_version_id.?;
    const vb = fb.current_version_id.?;

    try std.testing.expectEqual(
        @as(usize, 2),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );
    try env.core.unlink(global_types.ROOT_ID, "b", 3_000);

    var t1_uuid: [16]u8 = undefined;
    var t2_uuid: [16]u8 = undefined;
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 2), infos.len);
        t1_uuid = infos[0].tape_uuid orelse return error.TestExpectedUuid;
        t2_uuid = infos[1].tape_uuid orelse return error.TestExpectedUuid;
        try std.testing.expectEqual(@as(u64, 80), infos[0].used_bytes);
        try std.testing.expectEqual(@as(u64, 40), infos[0].live_bytes);
        try std.testing.expectEqual(types.TapeState.blank, infos[1].state);
    }

    try env.core.index.db.exec("UPDATE tapes SET state = 4 WHERE id = 1");
    try env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 4_000);

    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 2), infos.len);
        // Source T1 is blank with all usage gone.
        try std.testing.expectEqual(@as(u64, 1), infos[0].id);
        try std.testing.expectEqual(types.TapeState.blank, infos[0].state);
        try std.testing.expectEqual(@as(u64, 0), infos[0].used_bytes);
        try std.testing.expectEqual(@as(u64, 0), infos[0].live_bytes);
        try std.testing.expectEqual(@as(u64, 0), infos[0].dead_bytes);
        try std.testing.expectEqual(@as(u64, 1), infos[0].next_seq);
        try std.testing.expectEqual(@as(i64, 4_000), infos[0].updated_ns);
        try std.testing.expectEqual(t1_uuid, infos[0].tape_uuid orelse return error.TestExpectedUuid);
        // Target T2 is active and owns A's 40 bytes in one seq-1 chunk.
        try std.testing.expectEqual(@as(u64, 2), infos[1].id);
        try std.testing.expectEqual(types.TapeState.active, infos[1].state);
        try std.testing.expectEqual(@as(u64, 40), infos[1].used_bytes);
        try std.testing.expectEqual(@as(u64, 40), infos[1].live_bytes);
        try std.testing.expectEqual(@as(u64, 0), infos[1].dead_bytes);
        try std.testing.expectEqual(@as(u64, 2), infos[1].next_seq);
        try std.testing.expectEqual(@as(i64, 4_000), infos[1].updated_ns);
    }

    var new_chunk_id: u64 = 0;
    var new_tape_offset: u64 = 0;
    {
        try std.testing.expectEqual(
            @as(i64, 0),
            try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks WHERE tape_id = 1"),
        );
        var stmt = try env.core.index.db.prepare(
            "SELECT id, tape_id, seq, tape_offset, payload_len, checksum FROM chunks",
        );
        defer stmt.finalize();
        try std.testing.expectEqual(true, try stmt.step());
        new_chunk_id = @intCast(stmt.columnInt64(0));
        try std.testing.expectEqual(@as(i64, 2), stmt.columnInt64(1));
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(2));
        new_tape_offset = @intCast(stmt.columnInt64(3));
        try std.testing.expectEqual(@as(u64, 4 + format.headerRecordLen(2)), new_tape_offset);
        try std.testing.expectEqual(@as(i64, 40), stmt.columnInt64(4));
        const expected_hash = format.payloadHash(&a_bytes);
        try std.testing.expectEqualSlices(u8, &expected_hash, stmt.columnBlob(5));
        try std.testing.expectEqual(false, try stmt.step());
    }

    {
        var stmt = try env.core.index.db.prepare(
            "SELECT version_id, logical_offset, length, chunk_id, chunk_offset FROM extents ORDER BY id",
        );
        defer stmt.finalize();
        try std.testing.expectEqual(true, try stmt.step());
        try std.testing.expectEqual(@as(i64, @intCast(va)), stmt.columnInt64(0));
        try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(1));
        try std.testing.expectEqual(@as(i64, 40), stmt.columnInt64(2));
        try std.testing.expectEqual(@as(i64, @intCast(new_chunk_id)), stmt.columnInt64(3));
        try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(4));
        try std.testing.expectEqual(false, try stmt.step());
    }
    try std.testing.expectEqual(
        global_types.VersionState.dead,
        (try namespace.getVersionInfo(&env.core.index, vb)).state,
    );
    try std.testing.expectEqual(@as(i64, 0), try reclaimTestVersionExtentCount(&env.core.index, vb));
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(SCRATCH_ID_BASE + 1));
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.usageBytes());

    // T1 physical tape holds only a fresh header with the original identity.
    var header_len: u64 = 0;
    {
        const rec = try env.emu.backend().readRecordAt(alloc, 0);
        defer alloc.free(rec);
        const decoded = try format.decodeHeader(rec);
        try std.testing.expectEqual(t1_uuid, decoded.tape_uuid);
        try std.testing.expectEqualStrings("T1", decoded.barcode);
        try std.testing.expectEqual(@as(u64, 1_000_000), decoded.capacity_bytes);
        try std.testing.expectEqual(@as(i64, 1_500), decoded.created_ns);
        header_len = @intCast(rec.len);
    }
    try std.testing.expectError(
        error.RecordNotFound,
        env.emu.backend().readRecordAt(alloc, 4 + header_len),
    );
    try std.testing.expectEqual(
        @as(u64, 1_000_000 - header_len),
        try env.emu.backend().remainingBytes(),
    );

    // T2 keeps its header and carries the rewritten chunk payload.
    try env.emu.backend().unload();
    try env.emu.backend().load(2);
    {
        const rec0 = try env.emu.backend().readRecordAt(alloc, 0);
        defer alloc.free(rec0);
        const decoded = try format.decodeHeader(rec0);
        try std.testing.expectEqual(t2_uuid, decoded.tape_uuid);
        try std.testing.expectEqualStrings("T2", decoded.barcode);
        const rec = try env.emu.backend().readRecordAt(alloc, new_tape_offset);
        defer alloc.free(rec);
        const chunk = try format.decodeChunkRecord(rec);
        try std.testing.expectEqual(@as(u64, 1), chunk.seq);
        try std.testing.expectEqualSlices(u8, &a_bytes, chunk.payload);
    }

    try env.engine.recallVersion(&env.core.index, &env.core.staging, va, 5_000);
    try std.testing.expectEqual(@as(u64, 40), try env.core.staging.size(va));
    var buf: [40]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 40), try env.core.staging.readAt(va, 0, &buf));
    try std.testing.expectEqualSlices(u8, &a_bytes, &buf);
}

test "same-tape reclaim defers without erasing live data" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"T1"};
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 1024,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);

    const a_bytes: [40]u8 = @splat('A');
    const b_bytes: [40]u8 = @splat('B');
    const fa = try sealTestWriteFile(&env.core, "a", &a_bytes, 2_000);
    const fb = try sealTestWriteFile(&env.core, "b", &b_bytes, 2_000);
    const va = fa.current_version_id.?;
    const vb = fb.current_version_id.?;

    try std.testing.expectEqual(
        @as(usize, 2),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );
    try env.core.unlink(global_types.ROOT_ID, "b", 3_000);

    var t1_uuid: [16]u8 = undefined;
    var old_chunk_id: u64 = 0;
    var old_offset: u64 = 0;
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 1), infos.len);
        t1_uuid = infos[0].tape_uuid orelse return error.TestExpectedUuid;
        try std.testing.expectEqual(@as(u64, 80), infos[0].used_bytes);
        try std.testing.expectEqual(@as(u64, 40), infos[0].live_bytes);
    }
    {
        var stmt = try env.core.index.db.prepare("SELECT id, tape_offset FROM chunks");
        defer stmt.finalize();
        try std.testing.expectEqual(true, try stmt.step());
        old_chunk_id = @intCast(stmt.columnInt64(0));
        old_offset = @intCast(stmt.columnInt64(1));
    }

    try env.core.index.db.exec("UPDATE tapes SET state = 4 WHERE id = 1");
    env.emu.resetCounters();
    try std.testing.expectError(
        error.ReclaimDeferred,
        env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 4_000),
    );
    // No destructive I/O happened; the tape is left retryable as full/needs_reclaim.
    try std.testing.expectEqual(@as(u64, 0), env.emu.erase_calls);
    try std.testing.expectEqual(@as(u64, 0), env.emu.write_calls);
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(SCRATCH_ID_BASE + 1));
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.usageBytes());
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.full, infos[0].state);
        try std.testing.expectEqual(@as(u64, 80), infos[0].used_bytes);
        try std.testing.expectEqual(@as(u64, 40), infos[0].live_bytes);
        try std.testing.expectEqual(@as(u64, 2), infos[0].next_seq);
        try std.testing.expectEqual(t1_uuid, infos[0].tape_uuid orelse return error.TestExpectedUuid);
    }
    {
        var stmt = try env.core.index.db.prepare("SELECT id, tape_id, seq, tape_offset FROM chunks");
        defer stmt.finalize();
        try std.testing.expectEqual(true, try stmt.step());
        try std.testing.expectEqual(@as(i64, @intCast(old_chunk_id)), stmt.columnInt64(0));
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(1));
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(2));
        try std.testing.expectEqual(@as(i64, @intCast(old_offset)), stmt.columnInt64(3));
        try std.testing.expectEqual(false, try stmt.step());
    }
    try std.testing.expectEqual(
        global_types.VersionState.dead,
        (try namespace.getVersionInfo(&env.core.index, vb)).state,
    );
    try std.testing.expectEqual(@as(i64, 1), try reclaimTestVersionExtentCount(&env.core.index, va));

    // Original source records remain intact and recall restores live data.
    try env.engine.recallVersion(&env.core.index, &env.core.staging, va, 5_000);
    try std.testing.expectEqual(@as(u64, 40), try env.core.staging.size(va));
    var buf: [40]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 40), try env.core.staging.readAt(va, 0, &buf));
    try std.testing.expectEqualSlices(u8, &a_bytes, &buf);
}

test "reclaim errors restore state and clean scratch" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"T1"};
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 1024,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);

    // Blank tapes are not reclaimable and remain blank.
    try std.testing.expectError(
        error.TapeNotReclaimable,
        env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 2_000),
    );
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.blank, infos[0].state);
        try std.testing.expectEqual(@as(i64, 1_500), infos[0].updated_ns);
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(SCRATCH_ID_BASE + 1));

    const a_bytes: [40]u8 = @splat('A');
    const fa = try sealTestWriteFile(&env.core, "a", &a_bytes, 2_000);
    const va = fa.current_version_id.?;
    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );

    // Active tapes are not reclaimable either.
    try std.testing.expectError(
        error.TapeNotReclaimable,
        env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 2_600),
    );
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.active, infos[0].state);
    }

    // Unknown tape id -> TapeNotFound.
    try std.testing.expectError(
        error.TapeNotFound,
        env.engine.reclaimTape(&env.core.index, &env.core.staging, 99, 2_700),
    );

    try env.core.index.db.exec("UPDATE tapes SET state = 4 WHERE id = 1");

    // Missing tape state (and null slot) -> TapeMissing, state untouched.
    try env.core.index.db.exec(
        "UPDATE tapes SET state = 7, state_before_missing = 4, slot = NULL WHERE id = 1",
    );
    try std.testing.expectError(
        error.TapeMissing,
        env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 2_800),
    );
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.missing, infos[0].state);
        try std.testing.expectEqual(@as(?types.TapeState, .full), infos[0].state_before_missing);
        try std.testing.expect(infos[0].slot == null);
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(SCRATCH_ID_BASE + 1));

    // Still missing even when a slot is present.
    try env.core.index.db.exec("UPDATE tapes SET state = 7, slot = 1 WHERE id = 1");
    try std.testing.expectError(
        error.TapeMissing,
        env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 2_900),
    );

    // Full status with a null slot is also TapeMissing.
    try env.core.index.db.exec(
        "UPDATE tapes SET state = 4, state_before_missing = NULL, slot = NULL WHERE id = 1",
    );
    try std.testing.expectError(
        error.TapeMissing,
        env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 2_950),
    );

    // Restore a reclaimable full tape and corrupt its chunk payload: staging
    // fails checksum verification, restores full state, and removes scratch.
    try env.core.index.db.exec("UPDATE tapes SET state = 4, slot = 1 WHERE id = 1");
    var old_chunk_id: u64 = 0;
    var tape_offset: u64 = 0;
    {
        var stmt = try env.core.index.db.prepare("SELECT id, tape_offset FROM chunks");
        defer stmt.finalize();
        try std.testing.expectEqual(true, try stmt.step());
        old_chunk_id = @intCast(stmt.columnInt64(0));
        tape_offset = @intCast(stmt.columnInt64(1));
    }
    const flip_at = tape_offset + 4 + 24;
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
        env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 3_000),
    );
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 1), infos.len);
        try std.testing.expectEqual(types.TapeState.full, infos[0].state);
        try std.testing.expectEqual(@as(i64, 3_000), infos[0].updated_ns);
        try std.testing.expectEqual(@as(u64, 40), infos[0].used_bytes);
        try std.testing.expectEqual(@as(u64, 40), infos[0].live_bytes);
        try std.testing.expectEqual(@as(u64, 0), infos[0].dead_bytes);
        try std.testing.expectEqual(@as(u64, 2), infos[0].next_seq);
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(SCRATCH_ID_BASE + 1));
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.usageBytes());
    {
        var stmt = try env.core.index.db.prepare("SELECT id, tape_id, seq FROM chunks");
        defer stmt.finalize();
        try std.testing.expectEqual(true, try stmt.step());
        try std.testing.expectEqual(@as(i64, @intCast(old_chunk_id)), stmt.columnInt64(0));
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(1));
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(2));
        try std.testing.expectEqual(false, try stmt.step());
    }
    try std.testing.expectEqual(@as(i64, 1), try reclaimTestVersionExtentCount(&env.core.index, va));
}

test "reclaim with no live extents erases source and returns blank" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"T1"};
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 1024,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);

    const a_bytes: [40]u8 = @splat('A');
    const b_bytes: [40]u8 = @splat('B');
    _ = try sealTestWriteFile(&env.core, "a", &a_bytes, 2_000);
    _ = try sealTestWriteFile(&env.core, "b", &b_bytes, 2_000);
    try std.testing.expectEqual(
        @as(usize, 2),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );
    try env.core.unlink(global_types.ROOT_ID, "a", 3_000);
    try env.core.unlink(global_types.ROOT_ID, "b", 3_100);

    var t1_uuid: [16]u8 = undefined;
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        t1_uuid = infos[0].tape_uuid orelse return error.TestExpectedUuid;
        try std.testing.expectEqual(@as(u64, 80), infos[0].used_bytes);
        try std.testing.expectEqual(@as(u64, 0), infos[0].live_bytes);
        try std.testing.expectEqual(@as(u64, 80), infos[0].dead_bytes);
    }

    try env.core.index.db.exec("UPDATE tapes SET state = 5 WHERE id = 1");
    try env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 4_000);

    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 1), infos.len);
        try std.testing.expectEqual(types.TapeState.blank, infos[0].state);
        try std.testing.expectEqual(@as(u64, 0), infos[0].used_bytes);
        try std.testing.expectEqual(@as(u64, 0), infos[0].live_bytes);
        try std.testing.expectEqual(@as(u64, 0), infos[0].dead_bytes);
        try std.testing.expectEqual(@as(u64, 1), infos[0].next_seq);
        try std.testing.expectEqual(t1_uuid, infos[0].tape_uuid orelse return error.TestExpectedUuid);
    }
    try std.testing.expectEqual(@as(i64, 0), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks"));
    try std.testing.expectEqual(@as(i64, 0), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM extents"));
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(SCRATCH_ID_BASE + 1));
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.usageBytes());

    const header_len = format.headerRecordLen(2);
    {
        const rec = try env.emu.backend().readRecordAt(alloc, 0);
        defer alloc.free(rec);
        try std.testing.expectEqual(header_len, rec.len);
        const decoded = try format.decodeHeader(rec);
        try std.testing.expectEqual(t1_uuid, decoded.tape_uuid);
        try std.testing.expectEqualStrings("T1", decoded.barcode);
    }
    try std.testing.expectError(
        error.RecordNotFound,
        env.emu.backend().readRecordAt(alloc, 4 + header_len),
    );
    try std.testing.expectEqual(
        @as(u64, 1_000_000 - header_len),
        try env.emu.backend().remainingBytes(),
    );
}

test "reclaim packing splits extents and prefers active destination over lower-id blank" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{ "T1", "T2", "T3" };
    var env = try SealTestEnv.init(&paths, &slots, .{
        .chunk_target_bytes = 64,
        .staging_low_watermark_bytes = 0,
    }, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);
    try env.engine.initializeTape(&env.core.index, "T2", 1_500);
    try env.engine.initializeTape(&env.core.index, "T3", 1_500);

    const a_bytes: [40]u8 = @splat('A');
    const c_bytes: [30]u8 = @splat('C');
    const fa = try sealTestWriteFile(&env.core, "a", &a_bytes, 2_000);
    const va = fa.current_version_id.?;
    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );
    const fc = try sealTestWriteFile(&env.core, "c", &c_bytes, 3_000);
    const vc = fc.current_version_id.?;
    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 3_500, .pressure),
    );
    try std.testing.expectEqual(@as(i64, 2), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks WHERE tape_id = 1"));

    // T3 (active, id 3) must win over T2 (blank, id 2).
    try env.core.index.db.exec("UPDATE tapes SET state = 4 WHERE id = 1");
    try env.core.index.db.exec("UPDATE tapes SET state = 3 WHERE id = 3");
    try env.engine.reclaimTape(&env.core.index, &env.core.staging, 1, 4_000);

    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.blank, infos[0].state);
        try std.testing.expectEqual(@as(u64, 0), infos[0].used_bytes);
        try std.testing.expectEqual(types.TapeState.blank, infos[1].state);
        try std.testing.expectEqual(@as(u64, 0), infos[1].used_bytes);
        try std.testing.expectEqual(@as(u64, 1), infos[1].next_seq);
        try std.testing.expectEqual(types.TapeState.active, infos[2].state);
        try std.testing.expectEqual(@as(u64, 70), infos[2].used_bytes);
        try std.testing.expectEqual(@as(u64, 70), infos[2].live_bytes);
        try std.testing.expectEqual(@as(u64, 0), infos[2].dead_bytes);
        try std.testing.expectEqual(@as(u64, 3), infos[2].next_seq);
    }

    // Packed A(40) + C(24) in chunk seq 1, then C(6) in chunk seq 2.
    {
        var stmt = try env.core.index.db.prepare(
            "SELECT tape_id, seq, payload_len FROM chunks ORDER BY seq",
        );
        defer stmt.finalize();
        try std.testing.expectEqual(true, try stmt.step());
        try std.testing.expectEqual(@as(i64, 3), stmt.columnInt64(0));
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(1));
        try std.testing.expectEqual(@as(i64, 64), stmt.columnInt64(2));
        try std.testing.expectEqual(true, try stmt.step());
        try std.testing.expectEqual(@as(i64, 3), stmt.columnInt64(0));
        try std.testing.expectEqual(@as(i64, 2), stmt.columnInt64(1));
        try std.testing.expectEqual(@as(i64, 6), stmt.columnInt64(2));
        try std.testing.expectEqual(false, try stmt.step());
    }
    {
        var stmt = try env.core.index.db.prepare(
            \\SELECT e.version_id, e.logical_offset, e.length, c.seq, e.chunk_offset
            \\FROM extents e JOIN chunks c ON c.id = e.chunk_id
            \\ORDER BY e.version_id, e.logical_offset
        );
        defer stmt.finalize();
        try std.testing.expectEqual(true, try stmt.step());
        try std.testing.expectEqual(@as(i64, @intCast(va)), stmt.columnInt64(0));
        try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(1));
        try std.testing.expectEqual(@as(i64, 40), stmt.columnInt64(2));
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(3));
        try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(4));
        try std.testing.expectEqual(true, try stmt.step());
        try std.testing.expectEqual(@as(i64, @intCast(vc)), stmt.columnInt64(0));
        try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(1));
        try std.testing.expectEqual(@as(i64, 24), stmt.columnInt64(2));
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(3));
        try std.testing.expectEqual(@as(i64, 40), stmt.columnInt64(4));
        try std.testing.expectEqual(true, try stmt.step());
        try std.testing.expectEqual(@as(i64, @intCast(vc)), stmt.columnInt64(0));
        try std.testing.expectEqual(@as(i64, 24), stmt.columnInt64(1));
        try std.testing.expectEqual(@as(i64, 6), stmt.columnInt64(2));
        try std.testing.expectEqual(@as(i64, 2), stmt.columnInt64(3));
        try std.testing.expectEqual(@as(i64, 0), stmt.columnInt64(4));
        try std.testing.expectEqual(false, try stmt.step());
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(SCRATCH_ID_BASE + 1));
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.usageBytes());

    try env.engine.recallVersion(&env.core.index, &env.core.staging, va, 5_000);
    try env.engine.recallVersion(&env.core.index, &env.core.staging, vc, 5_000);
    var buf: [40]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 40), try env.core.staging.readAt(va, 0, &buf));
    try std.testing.expectEqualSlices(u8, &a_bytes, &buf);
    var cbuf: [32]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 30), try env.core.staging.readAt(vc, 0, cbuf[0..30]));
    try std.testing.expectEqualSlices(u8, &c_bytes, cbuf[0..30]);
}

test "engine: recoverReclaiming resets reclaiming tapes to needs_reclaim" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"T1"};
    var env = try SealTestEnv.init(&paths, &slots, .{}, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);
    _ = try sealTestWriteFile(&env.core, "live", "abcdef", 1_600);
    try std.testing.expectEqual(
        @as(usize, 1),
        try env.engine.sealEligible(&env.core.index, &env.core.staging, 1_700, .pressure),
    );
    try env.core.index.db.exec("UPDATE tapes SET state = 6 WHERE id = 1");

    try std.testing.expectEqual(@as(usize, 1), try env.engine.recoverReclaiming(&env.core.index, 2_000));
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 1), infos.len);
        try std.testing.expectEqual(types.TapeState.needs_reclaim, infos[0].state);
        try std.testing.expectEqual(@as(i64, 2_000), infos[0].updated_ns);
    }

    try std.testing.expectEqual(@as(usize, 0), try env.engine.recoverReclaiming(&env.core.index, 3_000));
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.needs_reclaim, infos[0].state);
        try std.testing.expectEqual(@as(i64, 2_000), infos[0].updated_ns);
    }
}

test "engine: initializeTapeById refuses barcode mismatch without erasing tape" {
    const alloc = std.testing.allocator;
    var paths = try TestPaths.init(alloc);
    defer paths.deinit();

    const slots = [_]?[]const u8{"T1"};
    var env = try SealTestEnv.init(&paths, &slots, .{}, 1_000, 1_000_000);
    defer env.deinit();

    try env.engine.scanInventory(&env.core.index, 1_000);
    try env.engine.initializeTape(&env.core.index, "T1", 1_500);
    var original_uuid: [16]u8 = undefined;
    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        original_uuid = infos[0].tape_uuid orelse return error.TestExpectedUuid;
    }
    const junk_offset = try env.emu.backend().writeRecord("junk");
    try env.core.index.db.exec("UPDATE tapes SET barcode = 'OTHER' WHERE id = 1");

    try std.testing.expectError(
        error.TapeMissing,
        env.engine.initializeTapeById(&env.core.index, 1, 2_000),
    );

    {
        const infos = try env.engine.listTapes(&env.core.index, alloc);
        defer types.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(types.TapeState.blank, infos[0].state);
        try std.testing.expectEqual(original_uuid, infos[0].tape_uuid orelse return error.TestExpectedUuid);
        try std.testing.expectEqual(@as(i64, 1_500), infos[0].created_ns);
    }
    {
        const rec = try env.emu.backend().readRecordAt(alloc, 0);
        defer alloc.free(rec);
        const header = try format.decodeHeader(rec);
        try std.testing.expectEqualStrings("T1", header.barcode);
        try std.testing.expectEqual(original_uuid, header.tape_uuid);
        try std.testing.expectEqual(@as(i64, 1_500), header.created_ns);
    }
    {
        const junk = try env.emu.backend().readRecordAt(alloc, junk_offset);
        defer alloc.free(junk);
        try std.testing.expectEqualStrings("junk", junk);
    }
}

test "seal: refuses barcode mismatch on active and blank tapes before writing" {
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
    const file = try sealTestWriteFile(&env.core, "a", "abcdef", 2_000);
    const vid = file.current_version_id.?;

    // Active tape row: acquireInitialTape path.
    try env.core.index.db.exec("UPDATE tapes SET state = 3, barcode = 'OTHER' WHERE id = 1");
    try std.testing.expectError(
        error.TapeMissing,
        env.engine.sealEligible(&env.core.index, &env.core.staging, 2_500, .pressure),
    );
    try std.testing.expectEqual(global_types.VersionState.staged, (try namespace.getVersionInfo(&env.core.index, vid)).state);
    try std.testing.expect((try namespace.getVersionInfo(&env.core.index, vid)).staged_copy);
    try std.testing.expectEqual(@as(u64, 6), try env.core.staging.size(vid));
    try std.testing.expectEqual(@as(i64, 0), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks"));
    try std.testing.expectEqual(@as(i64, 0), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM extents"));

    // Blank tape row: acquireNextBlankTape path.
    try env.core.index.db.exec("UPDATE tapes SET state = 2 WHERE id = 1");
    try std.testing.expectError(
        error.TapeMissing,
        env.engine.sealEligible(&env.core.index, &env.core.staging, 3_000, .pressure),
    );
    try std.testing.expectEqual(global_types.VersionState.staged, (try namespace.getVersionInfo(&env.core.index, vid)).state);
    try std.testing.expect((try namespace.getVersionInfo(&env.core.index, vid)).staged_copy);
    try std.testing.expectEqual(@as(u64, 6), try env.core.staging.size(vid));
    try std.testing.expectEqual(@as(i64, 0), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM chunks"));
    try std.testing.expectEqual(@as(i64, 0), try sealTestCount(&env.core.index, "SELECT COUNT(*) FROM extents"));
}
