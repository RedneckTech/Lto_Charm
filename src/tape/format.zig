const std = @import("std");

pub const FORMAT_VERSION: u16 = 1;
pub const HEADER_MAGIC: [8]u8 = "LTOCHARM".*;
pub const CHUNK_MAGIC: [4]u8 = "CHNK".*;
pub const CHECKSUM_BYTES: usize = 32;
pub const HEADER_FIXED_BYTES: usize = 46; // before barcode bytes and checksum
pub const CHUNK_OVERHEAD: usize = 56; // 24-byte header + 32-byte checksum
pub const MAX_BARCODE_BYTES: usize = 1024;

pub const Error = error{
    InvalidMagic,
    UnsupportedVersion,
    Truncated,
    ChecksumMismatch,
    InvalidBarcode,
    PayloadTooLarge,
    InvalidRecord,
};

pub const TapeHeader = struct {
    tape_uuid: [16]u8,
    barcode: []const u8,
    capacity_bytes: u64,
    created_ns: i64,
};

pub const DecodedHeader = struct {
    tape_uuid: [16]u8,
    barcode: []const u8, // aliases the decoded bytes slice
    capacity_bytes: u64,
    created_ns: i64,
};

pub const DecodedChunk = struct { seq: u64, payload: []const u8 }; // payload aliases input

pub fn headerRecordLen(barcode_len: usize) usize {
    return HEADER_FIXED_BYTES + barcode_len + CHECKSUM_BYTES;
}

pub fn chunkRecordLen(payload_len: usize) usize {
    return payload_len + CHUNK_OVERHEAD;
}

pub fn encodeHeader(allocator: std.mem.Allocator, header: TapeHeader) ![]u8 {
    if (header.barcode.len == 0 or header.barcode.len > MAX_BARCODE_BYTES) {
        return error.InvalidBarcode;
    }

    const len = headerRecordLen(header.barcode.len);
    const out = try allocator.alloc(u8, len);

    @memcpy(out[0..8], &HEADER_MAGIC);
    std.mem.writeInt(u16, out[8..][0..2], FORMAT_VERSION, .little);
    std.mem.writeInt(u16, out[10..][0..2], 0, .little);
    @memcpy(out[12..28], &header.tape_uuid);
    std.mem.writeInt(u64, out[28..][0..8], header.capacity_bytes, .little);
    std.mem.writeInt(i64, out[36..][0..8], header.created_ns, .little);
    std.mem.writeInt(u16, out[44..][0..2], @intCast(header.barcode.len), .little);
    @memcpy(out[46 .. 46 + header.barcode.len], header.barcode);

    const body_len = len - CHECKSUM_BYTES;
    var digest: [CHECKSUM_BYTES]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(out[0..body_len], &digest, .{});
    @memcpy(out[body_len..], &digest);
    return out;
}

pub fn decodeHeader(bytes: []const u8) Error!DecodedHeader {
    if (bytes.len < HEADER_MAGIC.len) return error.Truncated;
    if (!std.mem.eql(u8, bytes[0..HEADER_MAGIC.len], &HEADER_MAGIC)) return error.InvalidMagic;
    if (bytes.len < 10) return error.Truncated;
    if (std.mem.readInt(u16, bytes[8..][0..2], .little) != FORMAT_VERSION) return error.UnsupportedVersion;
    if (bytes.len < HEADER_FIXED_BYTES) return error.Truncated;

    const barcode_len = std.mem.readInt(u16, bytes[44..][0..2], .little);
    if (barcode_len == 0 or barcode_len > MAX_BARCODE_BYTES) return error.InvalidRecord;

    const expected_len = headerRecordLen(@as(usize, barcode_len));
    if (bytes.len < expected_len) return error.Truncated;
    if (bytes.len > expected_len) return error.InvalidRecord;

    const body_len = expected_len - CHECKSUM_BYTES;
    var digest: [CHECKSUM_BYTES]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes[0..body_len], &digest, .{});
    if (!std.mem.eql(u8, &digest, bytes[body_len..])) return error.ChecksumMismatch;

    if (std.mem.readInt(u16, bytes[10..][0..2], .little) != 0) return error.InvalidRecord;

    var tape_uuid: [16]u8 = undefined;
    @memcpy(&tape_uuid, bytes[12..28]);

    return .{
        .tape_uuid = tape_uuid,
        .barcode = bytes[HEADER_FIXED_BYTES .. HEADER_FIXED_BYTES + barcode_len],
        .capacity_bytes = std.mem.readInt(u64, bytes[28..][0..8], .little),
        .created_ns = std.mem.readInt(i64, bytes[36..][0..8], .little),
    };
}

pub fn encodeChunkRecord(allocator: std.mem.Allocator, seq: u64, payload: []const u8) ![]u8 {
    if (seq == 0) return error.InvalidRecord;
    if (payload.len > std.math.maxInt(u32)) return error.PayloadTooLarge;

    const len = chunkRecordLen(payload.len);
    const out = try allocator.alloc(u8, len);

    @memcpy(out[0..4], &CHUNK_MAGIC);
    std.mem.writeInt(u16, out[4..][0..2], FORMAT_VERSION, .little);
    std.mem.writeInt(u16, out[6..][0..2], 0, .little);
    std.mem.writeInt(u64, out[8..][0..8], seq, .little);
    std.mem.writeInt(u32, out[16..][0..4], @intCast(payload.len), .little);
    std.mem.writeInt(u32, out[20..][0..4], 0, .little);
    @memcpy(out[24 .. 24 + payload.len], payload);

    const body_len = len - CHECKSUM_BYTES;
    var digest: [CHECKSUM_BYTES]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(out[0..body_len], &digest, .{});
    @memcpy(out[body_len..], &digest);
    return out;
}

pub fn decodeChunkRecord(bytes: []const u8) Error!DecodedChunk {
    if (bytes.len < CHUNK_MAGIC.len) return error.Truncated;
    if (!std.mem.eql(u8, bytes[0..CHUNK_MAGIC.len], &CHUNK_MAGIC)) return error.InvalidMagic;
    if (bytes.len < 6) return error.Truncated;
    if (std.mem.readInt(u16, bytes[4..][0..2], .little) != FORMAT_VERSION) return error.UnsupportedVersion;
    if (bytes.len < CHUNK_OVERHEAD) return error.Truncated;

    if (std.mem.readInt(u16, bytes[6..][0..2], .little) != 0) return error.InvalidRecord;

    const seq = std.mem.readInt(u64, bytes[8..][0..8], .little);
    if (seq == 0) return error.InvalidRecord;

    const payload_len = std.mem.readInt(u32, bytes[16..][0..4], .little);
    if (std.mem.readInt(u32, bytes[20..][0..4], .little) != 0) return error.InvalidRecord;

    const expected_len = chunkRecordLen(@as(usize, payload_len));
    if (bytes.len < expected_len) return error.Truncated;
    if (bytes.len > expected_len) return error.InvalidRecord;

    const body_len = expected_len - CHECKSUM_BYTES;
    var digest: [CHECKSUM_BYTES]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes[0..body_len], &digest, .{});
    if (!std.mem.eql(u8, &digest, bytes[body_len..])) return error.ChecksumMismatch;

    return .{ .seq = seq, .payload = bytes[24..body_len] };
}

pub fn payloadHash(payload: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(payload, &out, .{});
    return out;
}

test "format: header round-trip, layout, and checksum" {
    const alloc = std.testing.allocator;
    var uuid: [16]u8 = undefined;
    for (&uuid, 0..) |*b, i| b.* = @intCast(i);

    const encoded = try encodeHeader(alloc, .{
        .tape_uuid = uuid,
        .barcode = "BA001",
        .capacity_bytes = 123456,
        .created_ns = -5000,
    });
    defer alloc.free(encoded);

    try std.testing.expectEqual(headerRecordLen(5), encoded.len);
    try std.testing.expectEqualStrings("LTOCHARM", encoded[0..8]);
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, encoded[8..][0..2], .little));
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, encoded[10..][0..2], .little));
    try std.testing.expectEqualSlices(u8, &uuid, encoded[12..28]);
    try std.testing.expectEqual(@as(u64, 123456), std.mem.readInt(u64, encoded[28..][0..8], .little));
    try std.testing.expectEqual(@as(i64, -5000), std.mem.readInt(i64, encoded[36..][0..8], .little));
    try std.testing.expectEqual(@as(u16, 5), std.mem.readInt(u16, encoded[44..][0..2], .little));
    try std.testing.expectEqualStrings("BA001", encoded[46..51]);

    const decoded = try decodeHeader(encoded);
    try std.testing.expectEqual(uuid, decoded.tape_uuid);
    try std.testing.expectEqualStrings("BA001", decoded.barcode);
    try std.testing.expectEqual(@as(u64, 123456), decoded.capacity_bytes);
    try std.testing.expectEqual(@as(i64, -5000), decoded.created_ns);
    try std.testing.expectEqual(encoded.ptr + 46, decoded.barcode.ptr);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(encoded[0 .. encoded.len - 32], &digest, .{});
    try std.testing.expectEqualSlices(u8, &digest, encoded[encoded.len - 32 ..]);
}

test "format: header rejects invalid barcodes and corrupted bytes" {
    const alloc = std.testing.allocator;
    const uuid: [16]u8 = @splat(0);

    try std.testing.expectError(error.InvalidBarcode, encodeHeader(alloc, .{
        .tape_uuid = uuid,
        .barcode = "",
        .capacity_bytes = 0,
        .created_ns = 0,
    }));

    const big = try alloc.alloc(u8, MAX_BARCODE_BYTES + 1);
    defer alloc.free(big);
    @memset(big, 'A');
    try std.testing.expectError(error.InvalidBarcode, encodeHeader(alloc, .{
        .tape_uuid = uuid,
        .barcode = big,
        .capacity_bytes = 0,
        .created_ns = 0,
    }));

    const encoded = try encodeHeader(alloc, .{
        .tape_uuid = uuid,
        .barcode = "BA001",
        .capacity_bytes = 123456,
        .created_ns = -5000,
    });
    defer alloc.free(encoded);

    const bad = try alloc.dupe(u8, encoded);
    defer alloc.free(bad);

    // Flip a payload byte -> checksum mismatch.
    bad[12] ^= 0xff;
    try std.testing.expectError(error.ChecksumMismatch, decodeHeader(bad));
    bad[12] ^= 0xff;

    // Flip a magic byte -> invalid magic.
    bad[0] ^= 0xff;
    try std.testing.expectError(error.InvalidMagic, decodeHeader(bad));
    bad[0] ^= 0xff;

    // Set version bytes to 2 -> unsupported version.
    bad[8] = 2;
    bad[9] = 0;
    try std.testing.expectError(error.UnsupportedVersion, decodeHeader(bad));
    bad[8] = 1;

    // Truncate -> truncated.
    try std.testing.expectError(error.Truncated, decodeHeader(encoded[0 .. encoded.len - 1]));

    // Append extra byte -> invalid record.
    const extra = try alloc.alloc(u8, encoded.len + 1);
    defer alloc.free(extra);
    @memcpy(extra[0..encoded.len], encoded);
    extra[encoded.len] = 0;
    try std.testing.expectError(error.InvalidRecord, decodeHeader(extra));
}

test "format: chunk round-trip, layout, checksum, and payloadHash" {
    const alloc = std.testing.allocator;
    const payload = "abc\x00\xff";

    const rec = try encodeChunkRecord(alloc, 7, payload);
    defer alloc.free(rec);

    try std.testing.expectEqual(chunkRecordLen(payload.len), rec.len);
    try std.testing.expectEqualStrings("CHNK", rec[0..4]);
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, rec[4..][0..2], .little));
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, rec[6..][0..2], .little));
    try std.testing.expectEqual(@as(u64, 7), std.mem.readInt(u64, rec[8..][0..8], .little));
    try std.testing.expectEqual(@as(u32, 5), std.mem.readInt(u32, rec[16..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, rec[20..][0..4], .little));
    try std.testing.expectEqualSlices(u8, payload, rec[24..29]);

    const decoded = try decodeChunkRecord(rec);
    try std.testing.expectEqual(@as(u64, 7), decoded.seq);
    try std.testing.expectEqualSlices(u8, payload, decoded.payload);
    try std.testing.expectEqual(rec.ptr + 24, decoded.payload.ptr);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(rec[0 .. rec.len - 32], &digest, .{});
    try std.testing.expectEqualSlices(u8, &digest, rec[rec.len - 32 ..]);

    const expected_hash = [_]u8{
        0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea,
        0x41, 0x41, 0x40, 0xde, 0x5d, 0xae, 0x22, 0x23,
        0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17, 0x7a, 0x9c,
        0xb4, 0x10, 0xff, 0x61, 0xf2, 0x00, 0x15, 0xad,
    };
    const got_hash = payloadHash("abc");
    try std.testing.expectEqualSlices(u8, &expected_hash, &got_hash);
}

test "format: chunk rejects invalid seq, oversized payload, and corruption" {
    const alloc = std.testing.allocator;

    try std.testing.expectError(error.InvalidRecord, encodeChunkRecord(alloc, 0, "x"));

    const huge_len: usize = @as(usize, std.math.maxInt(u32)) + 1;
    const huge: []const u8 = @as([*]const u8, @ptrFromInt(0x1000))[0..huge_len];
    try std.testing.expectError(error.PayloadTooLarge, encodeChunkRecord(alloc, 1, huge));

    const payload = "abc\x00\xff";
    const rec = try encodeChunkRecord(alloc, 7, payload);
    defer alloc.free(rec);

    const bad = try alloc.dupe(u8, rec);
    defer alloc.free(bad);

    // Set version bytes to 2 -> unsupported version.
    bad[4] = 2;
    try std.testing.expectError(error.UnsupportedVersion, decodeChunkRecord(bad));
    bad[4] = 1;

    // Flip a payload byte -> checksum mismatch.
    bad[24] ^= 0xff;
    try std.testing.expectError(error.ChecksumMismatch, decodeChunkRecord(bad));
    bad[24] ^= 0xff;

    // Truncate -> truncated.
    try std.testing.expectError(error.Truncated, decodeChunkRecord(rec[0 .. rec.len - 1]));

    // Seq field zero -> invalid record.
    @memset(bad[8..16], 0);
    try std.testing.expectError(error.InvalidRecord, decodeChunkRecord(bad));
    @memcpy(bad[8..16], rec[8..16]);

    // Append extra byte -> invalid record.
    const extra = try alloc.alloc(u8, rec.len + 1);
    defer alloc.free(extra);
    @memcpy(extra[0..rec.len], rec);
    extra[rec.len] = 0;
    try std.testing.expectError(error.InvalidRecord, decodeChunkRecord(extra));
}
