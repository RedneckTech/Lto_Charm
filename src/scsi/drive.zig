const std = @import("std");
const transport = @import("transport.zig");
const cdb = @import("cdb.zig");
const sense = @import("sense.zig");
const profile = @import("profile.zig");
const backend_mod = @import("../tape/backend.zig");
const fake = @import("fake.zig");

pub const Options = struct {
    max_block_bytes: usize = 1024 * 1024, // 4..=0xFF_FFFF (SCSI READ/WRITE(6) 24-bit length limit)
    max_record_bytes: usize = 64 * 1024 * 1024 + 4096, // <= maxInt(u32)
    timeout_ms: u32 = 60_000,
    erase_timeout_ms: u32 = 4 * 60 * 60 * 1000,
};

fn optionsValid(options: Options) bool {
    return options.max_block_bytes >= 4 and
        options.max_block_bytes <= 0xFF_FFFF and
        options.max_record_bytes >= 4 and
        options.max_record_bytes <= std.math.maxInt(u32);
}

fn parsedSense(result: *const transport.Result) ?sense.Sense {
    const len = @min(@as(usize, result.sense_len), result.sense.len);
    return sense.Sense.parse(result.sense[0..len]);
}

pub const Drive = struct {
    gpa: std.mem.Allocator,
    transport: transport.Transport,
    profile: profile.DriveProfile,
    options: Options,
    position_valid: bool = false,
    next_block: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, transport_handle: transport.Transport, options: Options) !Drive {
        if (!optionsValid(options)) return error.InvalidOptions;

        var buf: [64]u8 = @splat(0);
        const inq = cdb.inquiry(false, 0, 64);
        var cmd = transport.Command{
            .cdb = inq.bytes,
            .cdb_len = inq.len,
            .direction = .from_device,
            .data = &buf,
            .timeout_ms = options.timeout_ms,
        };
        var result = transport.Result{};
        transport_handle.execute(&cmd, &result) catch return error.ReadFailed;
        if (result.checkCondition() or result.status != transport.Status.good) return error.ReadFailed;
        const parsed = cdb.parseInquiry(buf[0..result.transferred(64)]) catch return error.ReadFailed;
        if (parsed.device_type != 1) return error.ReadFailed;
        const drive_profile = profile.detectDrive(parsed.vendor, parsed.product) catch return error.UnsupportedDrive;

        return .{
            .gpa = gpa,
            .transport = transport_handle,
            .profile = drive_profile,
            .options = options,
            .position_valid = false,
            .next_block = 0,
        };
    }

    pub fn deinit(self: *Drive) void {
        _ = self;
    }

    pub fn invalidatePosition(self: *Drive) void {
        self.position_valid = false;
    }

    pub fn erase(self: *Drive) backend_mod.Error!void {
        self.position_valid = false;

        const rw = cdb.rewind();
        var cmd = transport.Command{
            .cdb = rw.bytes,
            .cdb_len = rw.len,
            .direction = .none,
            .timeout_ms = self.options.timeout_ms,
        };
        var result = transport.Result{};
        self.transport.execute(&cmd, &result) catch return error.EraseFailed;
        if (result.checkCondition()) {
            if (parsedSense(&result)) |s| {
                if (s.isMediumNotPresent()) return error.DriveEmpty;
            }
            return error.EraseFailed;
        }
        if (result.status != transport.Status.good) return error.EraseFailed;

        const er = cdb.erase6(true, false);
        cmd = .{
            .cdb = er.bytes,
            .cdb_len = er.len,
            .direction = .none,
            .timeout_ms = self.options.erase_timeout_ms,
        };
        result = .{};
        self.transport.execute(&cmd, &result) catch return error.EraseFailed;
        if (result.checkCondition()) {
            if (parsedSense(&result)) |s| {
                if (s.isMediumNotPresent()) return error.DriveEmpty;
            }
            return error.EraseFailed;
        }
        if (result.status != transport.Status.good) return error.EraseFailed;

        cmd = .{
            .cdb = rw.bytes,
            .cdb_len = rw.len,
            .direction = .none,
            .timeout_ms = self.options.timeout_ms,
        };
        result = .{};
        self.transport.execute(&cmd, &result) catch return error.EraseFailed;
        if (result.checkCondition() or result.status != transport.Status.good) return error.EraseFailed;

        self.next_block = 0;
        self.position_valid = true;
    }

    fn writeBlock(self: *Drive, data: []const u8) backend_mod.Error!void {
        const w = cdb.write6(@intCast(data.len));
        var cmd = transport.Command{
            .cdb = w.bytes,
            .cdb_len = w.len,
            .direction = .to_device,
            .data = @constCast(data),
            .timeout_ms = self.options.timeout_ms,
        };
        var result = transport.Result{};
        self.transport.execute(&cmd, &result) catch return error.WriteFailed;
        if (result.checkCondition()) {
            if (parsedSense(&result)) |s| {
                if (s.isMediumNotPresent()) return error.DriveEmpty;
                if (s.isVolumeOverflow() or (s.asc == 0x00 and s.ascq == 0x02)) return error.TapeFull;
            }
            return error.WriteFailed;
        }
        if (result.status != transport.Status.good) return error.WriteFailed;
        if (result.residual != 0) return error.WriteFailed;
    }

    pub fn writeRecord(self: *Drive, bytes: []const u8) backend_mod.Error!u64 {
        if (bytes.len == 0 or bytes.len > self.options.max_record_bytes) return error.WriteFailed;

        if (!self.position_valid) {
            const space = cdb.spaceEod();
            var cmd = transport.Command{
                .cdb = space.bytes,
                .cdb_len = space.len,
                .direction = .none,
                .timeout_ms = self.options.timeout_ms,
            };
            var result = transport.Result{};
            self.transport.execute(&cmd, &result) catch return error.WriteFailed;
            if (result.checkCondition()) {
                if (parsedSense(&result)) |s| {
                    if (s.isMediumNotPresent()) return error.DriveEmpty;
                }
                return error.WriteFailed;
            }
            if (result.status != transport.Status.good) return error.WriteFailed;

            var pos_buf: [20]u8 = @splat(0);
            const rp = cdb.readPositionShort();
            cmd = .{
                .cdb = rp.bytes,
                .cdb_len = rp.len,
                .direction = .from_device,
                .data = &pos_buf,
                .timeout_ms = self.options.timeout_ms,
            };
            result = .{};
            self.transport.execute(&cmd, &result) catch return error.WriteFailed;
            if (result.checkCondition()) {
                if (parsedSense(&result)) |s| {
                    if (s.isMediumNotPresent()) return error.DriveEmpty;
                }
                return error.WriteFailed;
            }
            if (result.status != transport.Status.good) return error.WriteFailed;
            const pos = cdb.parseReadPositionShort(pos_buf[0..result.transferred(20)]) catch return error.WriteFailed;
            self.next_block = pos.logical_object_number;
            self.position_valid = true;
        }

        const block_bytes = self.options.max_block_bytes;
        const total = 4 + bytes.len;
        const block_count: u64 = @intCast((total + block_bytes - 1) / block_bytes);

        const block0_len = @min(block_bytes, total);
        const block0 = self.gpa.alloc(u8, block0_len) catch {
            self.position_valid = false;
            return error.WriteFailed;
        };
        defer self.gpa.free(block0);
        std.mem.writeInt(u32, block0[0..4], @intCast(bytes.len), .little);
        const first_data = block0_len - 4;
        if (first_data > 0) @memcpy(block0[4..block0_len], bytes[0..first_data]);

        self.writeBlock(block0) catch |err| {
            self.position_valid = false;
            return err;
        };

        var offset = first_data;
        while (offset < bytes.len) {
            const chunk_len = @min(block_bytes, bytes.len - offset);
            self.writeBlock(bytes[offset .. offset + chunk_len]) catch |err| {
                self.position_valid = false;
                return err;
            };
            offset += chunk_len;
        }

        const record_offset = self.next_block;
        self.next_block += block_count;
        self.position_valid = true;
        return record_offset;
    }

    /// Flushes the drive's write buffer without adding a filemark or moving
    /// the logical position (WRITE FILEMARKS(6), count 0, IMMED=0).
    pub fn sync(self: *Drive) backend_mod.Error!void {
        const fm = cdb.writeFilemarks6(0, false);
        var cmd = transport.Command{
            .cdb = fm.bytes,
            .cdb_len = fm.len,
            .direction = .none,
            .timeout_ms = self.options.timeout_ms,
        };
        var result = transport.Result{};
        self.transport.execute(&cmd, &result) catch {
            self.position_valid = false;
            return error.SyncFailed;
        };
        if (result.checkCondition()) {
            self.position_valid = false;
            if (parsedSense(&result)) |s| {
                if (s.isMediumNotPresent()) return error.DriveEmpty;
                if (s.isVolumeOverflow() or (s.asc == 0x00 and s.ascq == 0x02)) return error.TapeFull;
            }
            return error.SyncFailed;
        }
        if (result.status != transport.Status.good) {
            self.position_valid = false;
            return error.SyncFailed;
        }
        if (result.residual != 0) {
            self.position_valid = false;
            return error.SyncFailed;
        }
    }

    fn readBlockInto(self: *Drive, data: []u8, eod_error: backend_mod.Error) backend_mod.Error!usize {
        const requested = data.len;
        if (requested == 0 or requested > 0xFF_FFFF) return error.ReadFailed;
        const r = cdb.read6(@intCast(requested));
        var cmd = transport.Command{
            .cdb = r.bytes,
            .cdb_len = r.len,
            .direction = .from_device,
            .data = data,
            .timeout_ms = self.options.timeout_ms,
        };
        var result = transport.Result{};
        self.transport.execute(&cmd, &result) catch return error.ReadFailed;
        if (result.checkCondition()) {
            if (parsedSense(&result)) |s| {
                if (s.isMediumNotPresent()) return error.DriveEmpty;
                if (s.isEod()) return eod_error;
            }
            // Preserve medium errors and other non-EOD CHECK CONDITIONs.
            return error.ReadFailed;
        }
        if (result.status != transport.Status.good) return error.ReadFailed;
        // Variable-block READ(6) reports actual length through the residual.
        // Reject overlength (negative) or inconsistent residuals.
        if (result.residual < 0) return error.ReadFailed;
        const residual: usize = @intCast(result.residual);
        if (residual > requested) return error.ReadFailed;
        return requested - residual;
    }

    pub fn readRecordAt(self: *Drive, allocator: std.mem.Allocator, offset: u64) backend_mod.Error![]u8 {
        if (offset > std.math.maxInt(u32)) return error.RecordNotFound;
        self.position_valid = false;

        const loc = cdb.locate10(@intCast(offset), false);
        var cmd = transport.Command{
            .cdb = loc.bytes,
            .cdb_len = loc.len,
            .direction = .none,
            .timeout_ms = self.options.timeout_ms,
        };
        var result = transport.Result{};
        self.transport.execute(&cmd, &result) catch return error.ReadFailed;
        if (result.checkCondition()) {
            if (parsedSense(&result)) |s| {
                if (s.isMediumNotPresent()) return error.DriveEmpty;
                if (s.isEod()) return error.RecordNotFound;
            }
            return error.ReadFailed;
        }
        if (result.status != transport.Status.good) return error.ReadFailed;

        const block_bytes = self.options.max_block_bytes;
        const scratch = allocator.alloc(u8, block_bytes) catch return error.ReadFailed;
        defer allocator.free(scratch);

        const first_got = try self.readBlockInto(scratch, error.RecordNotFound);
        if (first_got < 4) return error.CorruptRecord;
        const total_len: usize = @intCast(std.mem.readInt(u32, scratch[0..4], .little));
        if (total_len < 1 or total_len > self.options.max_record_bytes) return error.CorruptRecord;

        const out = allocator.alloc(u8, total_len) catch return error.ReadFailed;
        errdefer allocator.free(out);

        const expected_total = 4 + total_len;
        const expected_first_len = @min(block_bytes, expected_total);
        if (first_got != expected_first_len) return error.CorruptRecord;

        var copied: usize = @min(first_got - 4, total_len);
        if (copied > 0) @memcpy(out[0..copied], scratch[4 .. 4 + copied]);
        while (copied < total_len) {
            const got = try self.readBlockInto(scratch, error.CorruptRecord);
            const expected = @min(block_bytes, total_len - copied);
            if (got != expected) return error.CorruptRecord;
            @memcpy(out[copied .. copied + got], scratch[0..got]);
            copied += got;
        }
        return out;
    }

    pub fn capacityBytes(self: *Drive) backend_mod.Error!u64 {
        var buf: [256]u8 = @splat(0);
        const log = cdb.logSense(0x31, 1, 256);
        var cmd = transport.Command{
            .cdb = log.bytes,
            .cdb_len = log.len,
            .direction = .from_device,
            .data = &buf,
            .timeout_ms = self.options.timeout_ms,
        };
        var result = transport.Result{};
        self.transport.execute(&cmd, &result) catch return error.ReadFailed;
        if (result.checkCondition()) {
            if (parsedSense(&result)) |s| {
                if (s.isMediumNotPresent()) return error.DriveEmpty;
                if (s.sense_key == sense.SenseKey.illegal_request) return self.profile.native_capacity_bytes;
            }
            return error.ReadFailed;
        }
        if (result.status != transport.Status.good) return error.ReadFailed;
        const len = result.transferred(256);
        const cap = cdb.parseTapeCapacityLog(buf[0..len]) catch return error.ReadFailed;
        return cap.capacity_bytes;
    }

    pub fn remainingBytes(self: *Drive) backend_mod.Error!u64 {
        var buf: [256]u8 = @splat(0);
        const log = cdb.logSense(0x31, 1, 256);
        var cmd = transport.Command{
            .cdb = log.bytes,
            .cdb_len = log.len,
            .direction = .from_device,
            .data = &buf,
            .timeout_ms = self.options.timeout_ms,
        };
        var result = transport.Result{};
        self.transport.execute(&cmd, &result) catch return error.ReadFailed;
        if (result.checkCondition()) {
            if (parsedSense(&result)) |s| {
                if (s.isMediumNotPresent()) return error.DriveEmpty;
            }
            return error.ReadFailed;
        }
        if (result.status != transport.Status.good) return error.ReadFailed;
        const len = result.transferred(256);
        const cap = cdb.parseTapeCapacityLog(buf[0..len]) catch return error.ReadFailed;
        return cap.remaining_bytes;
    }
};

fn fillPattern(buf: []u8) void {
    for (buf, 0..) |*byte, i| {
        byte.* = @intCast((i % 251) + 1);
    }
}

test "scsi drive: framing splits large records across SCSI blocks and reads them back" {
    const alloc = std.testing.allocator;
    var fake_lib = try fake.FakeLibrary.init(alloc, .{
        .model = .tl2000,
        .slots = &.{"T1"},
        .capacity_bytes = 16 * 1024 * 1024,
        .initial_loaded_slot = 1,
    });
    defer fake_lib.deinit();

    var drive = try Drive.init(alloc, fake_lib.driveTransport(), .{
        .max_block_bytes = 256,
        .max_record_bytes = 4096,
    });
    defer drive.deinit();

    try std.testing.expectEqual(@as(u64, 0), try drive.writeRecord("short"));

    var pattern: [600]u8 = undefined;
    fillPattern(&pattern);
    try std.testing.expectEqual(@as(u64, 1), try drive.writeRecord(&pattern));
    try std.testing.expectEqual(@as(u64, 4), try drive.writeRecord("tail"));

    const first = try drive.readRecordAt(alloc, 0);
    defer alloc.free(first);
    try std.testing.expectEqualStrings("short", first);

    const second = try drive.readRecordAt(alloc, 1);
    defer alloc.free(second);
    try std.testing.expectEqualSlices(u8, &pattern, second);

    const third = try drive.readRecordAt(alloc, 4);
    defer alloc.free(third);
    try std.testing.expectEqualStrings("tail", third);

    try std.testing.expectError(error.RecordNotFound, drive.readRecordAt(alloc, 5));
    try std.testing.expectError(error.RecordNotFound, drive.readRecordAt(alloc, 999));

    fake_lib.position = 0;
    var reopened = try Drive.init(alloc, fake_lib.driveTransport(), .{
        .max_block_bytes = 256,
        .max_record_bytes = 4096,
    });
    defer reopened.deinit();

    const again = try reopened.readRecordAt(alloc, 1);
    defer alloc.free(again);
    try std.testing.expectEqualSlices(u8, &pattern, again);

    try std.testing.expectEqual(@as(u64, 5), try reopened.writeRecord("more"));

    try reopened.erase();
    try std.testing.expectEqual(@as(u64, 16 * 1024 * 1024), try reopened.remainingBytes());
    try std.testing.expectEqual(@as(u64, 0), try reopened.writeRecord("x"));
    const x = try reopened.readRecordAt(alloc, 0);
    defer alloc.free(x);
    try std.testing.expectEqualStrings("x", x);
}

test "scsi drive: buffered WRITE FILEMARKS sync flushes without moving position" {
    const alloc = std.testing.allocator;
    var fake_lib = try fake.FakeLibrary.init(alloc, .{
        .model = .tl2000,
        .slots = &.{"T1"},
        .capacity_bytes = 8 * 1024 * 1024,
        .initial_loaded_slot = 1,
    });
    defer fake_lib.deinit();

    var drive = try Drive.init(alloc, fake_lib.driveTransport(), .{
        .max_block_bytes = 256,
        .max_record_bytes = 4096,
    });
    defer drive.deinit();

    try std.testing.expectEqual(@as(u64, 0), try drive.writeRecord("a"));
    try std.testing.expectEqual(@as(u64, 1), try drive.writeRecord("b"));
    const blocks_before = fake_lib.slots[0].blocks.items.len;
    const position_before = fake_lib.position;

    try drive.sync();
    try std.testing.expectEqual(@as(usize, 1), fake_lib.write_filemarks_calls);
    try std.testing.expectEqual(@as(usize, 0), fake_lib.invalid_write_filemarks_calls);
    try std.testing.expectEqual(blocks_before, fake_lib.slots[0].blocks.items.len);
    try std.testing.expectEqual(position_before, fake_lib.position);
    // Logical block offsets continue where they left off after sync.
    try std.testing.expectEqual(@as(u64, 2), try drive.writeRecord("c"));

    // The fake enforces non-immediate, zero-count WRITE FILEMARKS only.
    const bad_count = cdb.writeFilemarks6(1, false);
    var cmd = transport.Command{ .cdb = bad_count.bytes, .cdb_len = bad_count.len, .direction = .none };
    var result = transport.Result{};
    try fake_lib.driveTransport().execute(&cmd, &result);
    try std.testing.expect(result.checkCondition());
    const bad_immed = cdb.writeFilemarks6(0, true);
    cmd = .{ .cdb = bad_immed.bytes, .cdb_len = bad_immed.len, .direction = .none };
    result = .{};
    try fake_lib.driveTransport().execute(&cmd, &result);
    try std.testing.expect(result.checkCondition());
    try std.testing.expectEqual(@as(usize, 2), fake_lib.invalid_write_filemarks_calls);

    // No medium present maps to DriveEmpty.
    try fake_lib.driveTransport().execute(&cmd, &result);
    var empty_fake = try fake.FakeLibrary.init(alloc, .{
        .model = .tl2000,
        .slots = &.{},
    });
    defer empty_fake.deinit();
    var empty_drive = try Drive.init(alloc, empty_fake.driveTransport(), .{});
    defer empty_drive.deinit();
    try std.testing.expectError(error.DriveEmpty, empty_drive.sync());
}

test "scsi drive: variable-block reads handle short/exact/final blocks, ILI, EOD, overlength and medium errors" {
    const alloc = std.testing.allocator;
    var fake_lib = try fake.FakeLibrary.init(alloc, .{
        .model = .tl2000,
        .slots = &.{"T1"},
        .capacity_bytes = 8 * 1024 * 1024,
        .initial_loaded_slot = 1,
    });
    defer fake_lib.deinit();

    var drive = try Drive.init(alloc, fake_lib.driveTransport(), .{
        .max_block_bytes = 64,
        .max_record_bytes = 4096,
    });
    defer drive.deinit();

    // Exact-size single block (4-byte framing + 60-byte payload = 64).
    const exact = try alloc.alloc(u8, 60);
    defer alloc.free(exact);
    fillPattern(exact);
    try std.testing.expectEqual(@as(u64, 0), try drive.writeRecord(exact));
    const got_exact = try drive.readRecordAt(alloc, 0);
    defer alloc.free(got_exact);
    try std.testing.expectEqualSlices(u8, exact, got_exact);

    // Short final continuation block (104 bytes -> 64 + 40).
    try drive.erase();
    const spanning = try alloc.alloc(u8, 100);
    defer alloc.free(spanning);
    fillPattern(spanning);
    try std.testing.expectEqual(@as(u64, 0), try drive.writeRecord(spanning));
    const got_span = try drive.readRecordAt(alloc, 0);
    defer alloc.free(got_span);
    try std.testing.expectEqualSlices(u8, spanning, got_span);

    // End of data (offset 2 is the first physical block past the 2-block record).
    try std.testing.expectError(error.RecordNotFound, drive.readRecordAt(alloc, 2));

    // Short header block.
    try drive.erase();
    try fake_lib.appendRawBlock(1, &.{ 1, 2 });
    fake_lib.position = 0;
    try std.testing.expectError(error.CorruptRecord, drive.readRecordAt(alloc, 0));

    // Truncated continuation block (header declares 100 payload, first block
    // full 64, continuation only 20 instead of expected 44).
    try drive.erase();
    var first_block: [64]u8 = @splat(0);
    std.mem.writeInt(u32, first_block[0..4], 100, .little);
    @memset(first_block[4..], 0xAA);
    try fake_lib.appendRawBlock(1, &first_block);
    const trunc_tail: [20]u8 = @splat(0xBB);
    try fake_lib.appendRawBlock(1, &trunc_tail);
    fake_lib.position = 0;
    try std.testing.expectError(error.CorruptRecord, drive.readRecordAt(alloc, 0));

    // Missing continuation (EOD mid-record) is corrupt, not RecordNotFound.
    try drive.erase();
    try fake_lib.appendRawBlock(1, &first_block);
    fake_lib.position = 0;
    try std.testing.expectError(error.CorruptRecord, drive.readRecordAt(alloc, 0));

    // Overlength block (100 > requested 64): SILI response is GOOD with a
    // negative residual, which the drive rejects.
    try drive.erase();
    var big_block: [100]u8 = @splat(0xCC);
    std.mem.writeInt(u32, big_block[0..4], 96, .little);
    try fake_lib.appendRawBlock(1, &big_block);
    fake_lib.position = 0;
    try std.testing.expectError(error.ReadFailed, drive.readRecordAt(alloc, 0));

    // ILI response when SILI=0 on an underlength block.
    try drive.erase();
    try fake_lib.appendRawBlock(1, "short");
    fake_lib.position = 0;
    {
        var ili_cmd = cdb.read6(10);
        ili_cmd.bytes[1] = 0x00; // SILI=0, FIXED=0
        var data: [10]u8 = @splat(0);
        var cmd = transport.Command{
            .cdb = ili_cmd.bytes,
            .cdb_len = ili_cmd.len,
            .direction = .from_device,
            .data = &data,
            .timeout_ms = 1000,
        };
        var result = transport.Result{};
        try fake_lib.driveTransport().execute(&cmd, &result);
        try std.testing.expect(result.checkCondition());
        const parsed = sense.Sense.parse(&result.sense) orelse return error.TestUnexpectedResult;
        try std.testing.expect(parsed.ili);
        try std.testing.expectEqual(@as(u32, 5), parsed.information);
        try std.testing.expectEqual(@as(i32, 5), result.residual);
    }

    // Medium errors are preserved, not mistaken for EOD/corruption.
    try drive.erase();
    _ = try drive.writeRecord("payload");
    fake_lib.position = 0;
    fake_lib.fail_next_read_medium = true;
    try std.testing.expectError(error.ReadFailed, drive.readRecordAt(alloc, 0));
    const retry = try drive.readRecordAt(alloc, 0);
    defer alloc.free(retry);
    try std.testing.expectEqualStrings("payload", retry);
}

test "scsi drive: capacity, remaining capacity, and log-sense fallback" {
    const alloc = std.testing.allocator;
    var fake_lib = try fake.FakeLibrary.init(alloc, .{
        .model = .tl2000,
        .slots = &.{"T1"},
        .capacity_bytes = 8 * 1024 * 1024,
        .initial_loaded_slot = 1,
    });
    defer fake_lib.deinit();

    var drive = try Drive.init(alloc, fake_lib.driveTransport(), .{
        .max_block_bytes = 1024 * 1024,
        .max_record_bytes = 2 * 1024 * 1024,
    });
    defer drive.deinit();

    try std.testing.expectEqual(@as(u64, 8 * 1024 * 1024), try drive.capacityBytes());
    try std.testing.expectEqual(@as(u64, 8 * 1024 * 1024), try drive.remainingBytes());

    const record = try alloc.alloc(u8, 1_048_576 - 4);
    defer alloc.free(record);
    fillPattern(record);
    try std.testing.expectEqual(@as(u64, 0), try drive.writeRecord(record));
    try std.testing.expectEqual(@as(u64, 7 * 1024 * 1024), try drive.remainingBytes());

    fake_lib.fail_log_sense = true;
    try std.testing.expectEqual(@as(u64, 800_000_000_000), try drive.capacityBytes());
    try std.testing.expectError(error.ReadFailed, drive.remainingBytes());

    var empty_fake = try fake.FakeLibrary.init(alloc, .{
        .model = .tl2000,
        .slots = &.{},
        .capacity_bytes = 8 * 1024 * 1024,
    });
    defer empty_fake.deinit();

    var empty = try Drive.init(alloc, empty_fake.driveTransport(), .{});
    defer empty.deinit();
    try std.testing.expectError(error.DriveEmpty, empty.capacityBytes());
    try std.testing.expectError(error.DriveEmpty, empty.remainingBytes());
    try std.testing.expectError(error.DriveEmpty, empty.erase());
    try std.testing.expectError(error.DriveEmpty, empty.writeRecord("x"));
    try std.testing.expectError(error.DriveEmpty, empty.readRecordAt(alloc, 0));
}

test "scsi drive: full tape, corrupt framing, and option validation" {
    const alloc = std.testing.allocator;
    var fake_lib = try fake.FakeLibrary.init(alloc, .{
        .model = .tl2000,
        .slots = &.{"T1"},
        .capacity_bytes = 1024 * 1024,
        .initial_loaded_slot = 1,
    });
    defer fake_lib.deinit();
    const transport_handle = fake_lib.driveTransport();

    const invalid_block_sizes = [_]usize{ 0, 3, 0x1000000 };
    for (invalid_block_sizes) |size| {
        try std.testing.expectError(error.InvalidOptions, Drive.init(alloc, transport_handle, .{ .max_block_bytes = size }));
    }
    try std.testing.expectError(error.InvalidOptions, Drive.init(alloc, transport_handle, .{ .max_record_bytes = 0 }));
    try std.testing.expectError(error.InvalidOptions, Drive.init(alloc, transport_handle, .{ .max_record_bytes = @as(usize, 0x1_0000_0000) }));

    var drive = try Drive.init(alloc, transport_handle, .{
        .max_block_bytes = 256 * 1024,
        .max_record_bytes = 2 * 1024 * 1024,
    });
    defer drive.deinit();

    const half = try alloc.alloc(u8, 512 * 1024);
    defer alloc.free(half);
    fillPattern(half);
    try std.testing.expectEqual(@as(u64, 0), try drive.writeRecord(half));
    try std.testing.expectEqual(@as(u64, 0), try drive.remainingBytes());
    try std.testing.expectError(error.TapeFull, drive.writeRecord(half));

    const first = try drive.readRecordAt(alloc, 0);
    defer alloc.free(first);
    try std.testing.expectEqualSlices(u8, half, first);

    const too_big = try alloc.alloc(u8, 2 * 1024 * 1024 + 1);
    defer alloc.free(too_big);
    try std.testing.expectError(error.WriteFailed, drive.writeRecord(too_big));

    var corrupt_fake = try fake.FakeLibrary.init(alloc, .{
        .model = .tl2000,
        .slots = &.{"T1"},
        .capacity_bytes = 8 * 1024 * 1024,
        .initial_loaded_slot = 1,
    });
    defer corrupt_fake.deinit();
    var corrupt_drive = try Drive.init(alloc, corrupt_fake.driveTransport(), .{
        .max_block_bytes = 256,
        .max_record_bytes = 4096,
    });
    defer corrupt_drive.deinit();

    try corrupt_fake.appendRawBlock(1, &[_]u8{ 1, 2 });
    corrupt_fake.position = 0;
    try std.testing.expectError(error.CorruptRecord, corrupt_drive.readRecordAt(alloc, 0));
    try corrupt_drive.erase();

    var block300: [256]u8 = @splat(0);
    std.mem.writeInt(u32, block300[0..4], 300, .little);
    try corrupt_fake.appendRawBlock(1, &block300);
    corrupt_fake.position = 0;
    try std.testing.expectError(error.CorruptRecord, corrupt_drive.readRecordAt(alloc, 0));
    try corrupt_drive.erase();

    var block_huge: [4]u8 = undefined;
    std.mem.writeInt(u32, &block_huge, 0x7FFFFFFF, .little);
    try corrupt_fake.appendRawBlock(1, &block_huge);
    corrupt_fake.position = 0;
    try std.testing.expectError(error.CorruptRecord, corrupt_drive.readRecordAt(alloc, 0));
    try corrupt_drive.erase();

    var block_two: [4]u8 = undefined;
    std.mem.writeInt(u32, &block_two, 2, .little);
    try corrupt_fake.appendRawBlock(1, &block_two);
    corrupt_fake.position = 0;
    try std.testing.expectError(error.CorruptRecord, corrupt_drive.readRecordAt(alloc, 0));
}
