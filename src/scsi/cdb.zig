const std = @import("std");

pub const Cdb = struct {
    bytes: [16]u8 = @splat(0),
    len: u8 = 0,
};

pub const ElementType = struct {
    pub const all: u8 = 0x00;
    pub const transport: u8 = 0x01;
    pub const storage: u8 = 0x02;
    pub const import_export: u8 = 0x03;
    pub const data_transfer: u8 = 0x04;
};

fn emptyCdb(len: u8) Cdb {
    return .{ .bytes = @splat(0), .len = len };
}

pub fn testUnitReady() Cdb {
    var cdb = emptyCdb(6);
    cdb.bytes[0] = 0x00;
    return cdb;
}

pub fn inquiry(evpd: bool, page_code: u8, alloc_len: u16) Cdb {
    var cdb = emptyCdb(6);
    cdb.bytes[0] = 0x12;
    cdb.bytes[1] = if (evpd) 0x01 else 0x00;
    cdb.bytes[2] = page_code;
    std.mem.writeInt(u16, cdb.bytes[3..][0..2], alloc_len, .big);
    return cdb;
}

pub fn rewind() Cdb {
    var cdb = emptyCdb(6);
    cdb.bytes[0] = 0x01;
    return cdb;
}

/// READ(6) for variable-length blocks: FIXED=0 and SILI=1 so underlength
/// blocks complete with GOOD status and residual transfer accounting.
pub fn read6(transfer_len: u24) Cdb {
    var cdb = emptyCdb(6);
    cdb.bytes[0] = 0x08;
    cdb.bytes[1] = 0x02; // SILI=1, FIXED=0
    std.mem.writeInt(u24, cdb.bytes[2..][0..3], transfer_len, .big);
    return cdb;
}

pub fn write6(transfer_len: u24) Cdb {
    var cdb = emptyCdb(6);
    cdb.bytes[0] = 0x0A;
    cdb.bytes[1] = 0x00;
    std.mem.writeInt(u24, cdb.bytes[2..][0..3], transfer_len, .big);
    return cdb;
}

/// WRITE FILEMARKS(6). Per the LTO SCSI reference, `count == 0` with
/// `immediate == false` synchronizes all buffered data and filemarks without
/// adding a filemark or advancing logical position.
pub fn writeFilemarks6(count: u24, immediate: bool) Cdb {
    var cdb = emptyCdb(6);
    cdb.bytes[0] = 0x10;
    cdb.bytes[1] = if (immediate) 0x01 else 0x00;
    std.mem.writeInt(u24, cdb.bytes[2..][0..3], count, .big);
    return cdb;
}

pub fn spaceEod() Cdb {
    var cdb = emptyCdb(6);
    cdb.bytes[0] = 0x11;
    cdb.bytes[1] = 0x03;
    return cdb;
}

pub fn erase6(long: bool, immediate: bool) Cdb {
    var cdb = emptyCdb(6);
    cdb.bytes[0] = 0x19;
    cdb.bytes[1] = (if (immediate) @as(u8, 0x02) else 0x00) |
        (if (long) @as(u8, 0x01) else 0x00);
    return cdb;
}

pub fn locate10(logical_object: u32, immediate: bool) Cdb {
    var cdb = emptyCdb(10);
    cdb.bytes[0] = 0x2B;
    cdb.bytes[1] = if (immediate) 0x01 else 0x00;
    std.mem.writeInt(u32, cdb.bytes[3..][0..4], logical_object, .big);
    cdb.bytes[8] = 0x00;
    return cdb;
}

pub fn readPositionShort() Cdb {
    var cdb = emptyCdb(10);
    cdb.bytes[0] = 0x34;
    cdb.bytes[1] = 0x00;
    return cdb;
}

pub fn logSense(page_code: u8, pc: u2, alloc_len: u16) Cdb {
    var cdb = emptyCdb(10);
    cdb.bytes[0] = 0x4D;
    cdb.bytes[1] = 0x00;
    cdb.bytes[2] = (@as(u8, pc) << 6) | (page_code & 0x3F);
    std.mem.writeInt(u16, cdb.bytes[7..][0..2], alloc_len, .big);
    return cdb;
}

pub fn moveMedium(transport_address: u16, source: u16, destination: u16) Cdb {
    var cdb = emptyCdb(12);
    cdb.bytes[0] = 0xA5;
    std.mem.writeInt(u16, cdb.bytes[2..][0..2], transport_address, .big);
    std.mem.writeInt(u16, cdb.bytes[4..][0..2], source, .big);
    std.mem.writeInt(u16, cdb.bytes[6..][0..2], destination, .big);
    return cdb;
}

pub fn readElementStatus(
    voltag: bool,
    element_type: u8,
    start_address: u16,
    num_elements: u16,
    alloc_len: u16,
) Cdb {
    var cdb = emptyCdb(12);
    cdb.bytes[0] = 0xB8;
    cdb.bytes[1] = (if (voltag) @as(u8, 0x10) else 0x00) | (element_type & 0x0F);
    std.mem.writeInt(u16, cdb.bytes[2..][0..2], start_address, .big);
    std.mem.writeInt(u16, cdb.bytes[4..][0..2], num_elements, .big);
    std.mem.writeInt(u16, cdb.bytes[7..][0..2], alloc_len, .big);
    return cdb;
}

pub const Inquiry = struct {
    device_type: u8,
    vendor: []const u8,
    product: []const u8,
    revision: []const u8,
};

fn trimTrailingPadding(bytes: []const u8) []const u8 {
    return std.mem.trimEnd(u8, bytes, " \x00");
}

pub fn parseInquiry(bytes: []const u8) error{Truncated}!Inquiry {
    if (bytes.len < 36) return error.Truncated;
    return .{
        .device_type = bytes[0] & 0x1F,
        .vendor = trimTrailingPadding(bytes[8..16]),
        .product = trimTrailingPadding(bytes[16..32]),
        .revision = trimTrailingPadding(bytes[32..36]),
    };
}

pub fn parseUnitSerialPage(bytes: []const u8) error{ Truncated, Malformed }![]const u8 {
    if (bytes.len < 4) return error.Truncated;
    if (bytes[1] != 0x80) return error.Malformed;
    const page_len: usize = bytes[3];
    if (bytes.len < 4 + page_len) return error.Truncated;
    return trimTrailingPadding(bytes[4 .. 4 + page_len]);
}

pub const Element = struct {
    element_type: u8,
    address: u16,
    full: bool,
    svalid: bool,
    source_address: u16,
    pvoltag: ?[]u8,
};

fn readU24(bytes: []const u8) u32 {
    return (@as(u32, bytes[0]) << 16) |
        (@as(u32, bytes[1]) << 8) |
        @as(u32, bytes[2]);
}

pub fn parseElementStatus(
    allocator: std.mem.Allocator,
    data: []const u8,
) error{ Truncated, Malformed, OutOfMemory }![]Element {
    if (data.len < 8) return error.Truncated;
    const report_byte_count: usize = readU24(data[5..8]);
    if (8 + report_byte_count > data.len) return error.Truncated;
    const report = data[8 .. 8 + report_byte_count];

    var elements: std.ArrayList(Element) = .empty;
    errdefer {
        for (elements.items) |element| {
            if (element.pvoltag) |tag| allocator.free(tag);
        }
        elements.deinit(allocator);
    }

    var offset: usize = 0;
    while (offset < report.len) {
        if (offset + 8 > report.len) return error.Truncated;
        const page_header = report[offset .. offset + 8];
        const element_type = page_header[0];
        const pvoltag_present = (page_header[1] & 0x80) != 0;
        const desc_len: usize = std.mem.readInt(u16, page_header[2..4], .big);
        const desc_byte_count: usize = readU24(page_header[5..8]);

        const desc_start = offset + 8;
        const desc_end = desc_start + desc_byte_count;
        if (desc_end > report.len) return error.Truncated;

        if (pvoltag_present and desc_len < 48) return error.Malformed;
        if (desc_byte_count > 0 and desc_len < 12) return error.Malformed;
        if (desc_len == 0) {
            if (desc_byte_count != 0) return error.Malformed;
        } else if (desc_byte_count % desc_len != 0) {
            return error.Malformed;
        }
        const count: usize = if (desc_len == 0) 0 else desc_byte_count / desc_len;
        if (desc_len * count > desc_byte_count) return error.Malformed;

        var i: usize = 0;
        while (i < count) : (i += 1) {
            const desc = report[desc_start + i * desc_len ..][0..desc_len];
            const address = std.mem.readInt(u16, desc[0..2], .big);
            const full = (desc[2] & 0x01) != 0;
            const svalid = (desc[9] & 0x80) != 0;
            const source_address = std.mem.readInt(u16, desc[10..12], .big);

            var tag: ?[]u8 = null;
            if (pvoltag_present) {
                const trimmed = trimTrailingPadding(desc[12..44]);
                if (trimmed.len > 0) tag = try allocator.dupe(u8, trimmed);
            }

            elements.append(allocator, .{
                .element_type = element_type,
                .address = address,
                .full = full,
                .svalid = svalid,
                .source_address = source_address,
                .pvoltag = tag,
            }) catch |err| {
                if (tag) |owned| allocator.free(owned);
                return err;
            };
        }

        offset = desc_end;
    }

    return try elements.toOwnedSlice(allocator);
}

pub fn freeElements(allocator: std.mem.Allocator, elements: []Element) void {
    for (elements) |element| {
        if (element.pvoltag) |tag| allocator.free(tag);
    }
    allocator.free(elements);
}

pub const ReadPosition = struct {
    bop: bool,
    eop: bool,
    logical_object_number: u32,
};

pub fn parseReadPositionShort(bytes: []const u8) error{Truncated}!ReadPosition {
    if (bytes.len < 20) return error.Truncated;
    return .{
        .bop = (bytes[0] & 0x80) != 0,
        .eop = (bytes[0] & 0x40) != 0,
        .logical_object_number = std.mem.readInt(u32, bytes[4..][0..4], .big),
    };
}

pub const TapeCapacity = struct {
    remaining_bytes: u64,
    capacity_bytes: u64,
};

const bytes_per_mib: u64 = 1_048_576;

fn mibToBytes(mib: u32) error{Malformed}!u64 {
    // 0xFFFFFFFF is the SCSI "not available" value for capacity log parameters.
    if (mib == std.math.maxInt(u32)) return error.Malformed;
    return std.math.mul(u64, @as(u64, mib), bytes_per_mib) catch error.Malformed;
}

pub fn parseTapeCapacityLog(bytes: []const u8) error{ Truncated, Malformed }!TapeCapacity {
    if (bytes.len < 4) return error.Truncated;
    if ((bytes[0] & 0x3F) != 0x31) return error.Malformed;
    const page_len: usize = std.mem.readInt(u16, bytes[2..4], .big);
    const end = @min(bytes.len, 4 + page_len);

    var remaining_bytes: ?u64 = null;
    var capacity_bytes: ?u64 = null;

    var pos: usize = 4;
    while (pos < end) {
        if (pos + 4 > end) return error.Truncated;
        const code = std.mem.readInt(u16, bytes[pos..][0..2], .big);
        const plen: usize = bytes[pos + 3];
        if (pos + 4 + plen > end) return error.Truncated;
        const value_bytes = bytes[pos + 4 .. pos + 4 + plen];

        if (code == 0x0001 or code == 0x0003) {
            if (plen < 4) return error.Malformed;
            const mib = std.mem.readInt(u32, value_bytes[0..4], .big);
            const value = try mibToBytes(mib);
            if (code == 0x0001) {
                remaining_bytes = value;
            } else {
                capacity_bytes = value;
            }
        }

        pos += 4 + plen;
    }

    return .{
        .remaining_bytes = remaining_bytes orelse return error.Malformed,
        .capacity_bytes = capacity_bytes orelse return error.Malformed,
    };
}

test "scsi cdb: builders emit exact CDB bytes and lengths" {
    const tur = testUnitReady();
    try std.testing.expectEqual(@as(u8, 6), tur.len);
    try std.testing.expectEqual(@as(u8, 0x00), tur.bytes[0]);

    const inq = inquiry(false, 0, 64);
    try std.testing.expectEqual(@as(u8, 6), inq.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x00, 0x00, 0x00, 0x40, 0x00 }, inq.bytes[0..6]);

    const inq_evpd = inquiry(true, 0x80, 255);
    try std.testing.expectEqual(@as(u8, 6), inq_evpd.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x01, 0x80, 0x00, 0xFF, 0x00 }, inq_evpd.bytes[0..6]);

    const rew = rewind();
    try std.testing.expectEqual(@as(u8, 6), rew.len);
    try std.testing.expectEqual(@as(u8, 0x01), rew.bytes[0]);

    const r6 = read6(0x010203);
    try std.testing.expectEqual(@as(u8, 6), r6.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x08, 0x02, 0x01, 0x02, 0x03, 0x00 }, r6.bytes[0..6]);

    const w6 = write6(0xFFFFFF);
    try std.testing.expectEqual(@as(u8, 6), w6.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x0A, 0x00, 0xFF, 0xFF, 0xFF, 0x00 }, w6.bytes[0..6]);

    const sync_fm = writeFilemarks6(0, false);
    try std.testing.expectEqual(@as(u8, 6), sync_fm.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x10, 0x00, 0x00, 0x00, 0x00, 0x00 }, sync_fm.bytes[0..6]);
    const fm2 = writeFilemarks6(2, true);
    try std.testing.expectEqualSlices(u8, &.{ 0x10, 0x01, 0x00, 0x00, 0x02, 0x00 }, fm2.bytes[0..6]);

    const space = spaceEod();
    try std.testing.expectEqual(@as(u8, 6), space.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x11, 0x03, 0x00, 0x00, 0x00, 0x00 }, space.bytes[0..6]);

    const erase_lo = erase6(true, false);
    try std.testing.expectEqual(@as(u8, 6), erase_lo.len);
    try std.testing.expectEqual(@as(u8, 0x19), erase_lo.bytes[0]);
    try std.testing.expectEqual(@as(u8, 0x01), erase_lo.bytes[1]);

    const erase_li = erase6(true, true);
    try std.testing.expectEqual(@as(u8, 0x03), erase_li.bytes[1]);
    const erase_none = erase6(false, false);
    try std.testing.expectEqual(@as(u8, 0x00), erase_none.bytes[1]);
    try std.testing.expectEqual(@as(u8, 0x19), erase_none.bytes[0]);

    const loc = locate10(0x11223344, false);
    try std.testing.expectEqual(@as(u8, 10), loc.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x2B, 0x00, 0x00, 0x11, 0x22, 0x33, 0x44, 0x00, 0x00, 0x00 }, loc.bytes[0..10]);

    const loc_imm = locate10(0x11223344, true);
    try std.testing.expectEqual(@as(u8, 0x01), loc_imm.bytes[1]);

    const rp = readPositionShort();
    try std.testing.expectEqual(@as(u8, 10), rp.len);
    try std.testing.expectEqual(@as(u8, 0x34), rp.bytes[0]);
    try std.testing.expectEqual(@as(u8, 0x00), rp.bytes[1]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0 }, rp.bytes[7..9]);

    const ls = logSense(0x31, 1, 256);
    try std.testing.expectEqual(@as(u8, 10), ls.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x4D, 0x00, 0x71, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00 }, ls.bytes[0..10]);

    const mm = moveMedium(1, 4096, 256);
    try std.testing.expectEqual(@as(u8, 12), mm.len);
    try std.testing.expectEqualSlices(u8, &.{ 0xA5, 0x00, 0x00, 0x01, 0x10, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00 }, mm.bytes[0..12]);

    const res = readElementStatus(true, 2, 0, 0, 0xFFFF);
    try std.testing.expectEqual(@as(u8, 12), res.len);
    try std.testing.expectEqual(@as(u8, 0xB8), res.bytes[0]);
    try std.testing.expectEqual(@as(u8, 0x12), res.bytes[1]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, res.bytes[2..6]);
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0xFF }, res.bytes[7..9]);
}

test "scsi cdb: inquiry and unit serial parsing trim padding and validate lengths" {
    var inq: [36]u8 = @splat(0);
    inq[0] = 8;
    @memcpy(inq[8..16], "IBM     ");
    @memcpy(inq[16..32], "3573-TL         ");
    @memcpy(inq[32..36], "A123");

    const parsed = try parseInquiry(&inq);
    try std.testing.expectEqual(@as(u8, 8), parsed.device_type);
    try std.testing.expectEqualStrings("IBM", parsed.vendor);
    try std.testing.expectEqualStrings("3573-TL", parsed.product);
    try std.testing.expectEqualStrings("A123", parsed.revision);
    try std.testing.expectError(error.Truncated, parseInquiry(inq[0..35]));

    const serial = [_]u8{ 0, 0x80, 0, 6, 'S', 'E', 'R', '1', ' ', ' ' };
    try std.testing.expectEqualStrings("SER1", try parseUnitSerialPage(&serial));

    const wrong_page = [_]u8{ 0, 0x81, 0, 0 };
    try std.testing.expectError(error.Malformed, parseUnitSerialPage(&wrong_page));
    const short_page = [_]u8{ 0, 0x80, 0 };
    try std.testing.expectError(error.Truncated, parseUnitSerialPage(&short_page));
    const short_body = [_]u8{ 0, 0x80, 0, 6, 'S' };
    try std.testing.expectError(error.Truncated, parseUnitSerialPage(&short_body));
}

test "scsi cdb: element status parser reads pages, descriptors, and volume tags" {
    const allocator = std.testing.allocator;
    var data: [168]u8 = @splat(0);

    // Outer header: 3 elements, 160 bytes of page data.
    data[3] = 3;
    data[7] = 160;

    // Storage page (type 2, PVolTag) at offset 8: header 8 + 2 * 48.
    const storage_off: usize = 8;
    data[storage_off + 0] = ElementType.storage;
    data[storage_off + 1] = 0x80;
    std.mem.writeInt(u16, data[storage_off + 2 ..][0..2], 48, .big);
    data[storage_off + 7] = 96;

    const d0 = storage_off + 8;
    std.mem.writeInt(u16, data[d0..][0..2], 4096, .big);
    data[d0 + 2] = 0x01;
    @memcpy(data[d0 + 12 .. d0 + 14], "T1");
    @memset(data[d0 + 14 .. d0 + 44], ' ');

    const d1 = d0 + 48;
    std.mem.writeInt(u16, data[d1..][0..2], 4097, .big);
    @memset(data[d1 + 12 .. d1 + 44], ' ');

    // Data transfer page (type 4, PVolTag) at offset 112: header 8 + 1 * 48.
    const dte_off: usize = 8 + 8 + 96;
    data[dte_off + 0] = ElementType.data_transfer;
    data[dte_off + 1] = 0x80;
    std.mem.writeInt(u16, data[dte_off + 2 ..][0..2], 48, .big);
    data[dte_off + 7] = 48;

    const e0 = dte_off + 8;
    std.mem.writeInt(u16, data[e0..][0..2], 256, .big);
    data[e0 + 2] = 0x01;
    data[e0 + 9] = 0x80;
    std.mem.writeInt(u16, data[e0 + 10 ..][0..2], 4096, .big);
    @memcpy(data[e0 + 12 .. e0 + 14], "T1");
    @memset(data[e0 + 14 .. e0 + 44], ' ');

    const elements = try parseElementStatus(allocator, &data);
    defer freeElements(allocator, elements);

    try std.testing.expectEqual(@as(usize, 3), elements.len);

    try std.testing.expectEqual(ElementType.storage, elements[0].element_type);
    try std.testing.expectEqual(@as(u16, 4096), elements[0].address);
    try std.testing.expect(elements[0].full);
    try std.testing.expect(!elements[0].svalid);
    try std.testing.expectEqual(@as(u16, 0), elements[0].source_address);
    try std.testing.expectEqualStrings("T1", elements[0].pvoltag.?);

    try std.testing.expectEqual(ElementType.storage, elements[1].element_type);
    try std.testing.expectEqual(@as(u16, 4097), elements[1].address);
    try std.testing.expect(!elements[1].full);
    try std.testing.expect(!elements[1].svalid);
    try std.testing.expectEqual(@as(u16, 0), elements[1].source_address);
    try std.testing.expect(elements[1].pvoltag == null);

    try std.testing.expectEqual(ElementType.data_transfer, elements[2].element_type);
    try std.testing.expectEqual(@as(u16, 256), elements[2].address);
    try std.testing.expect(elements[2].full);
    try std.testing.expect(elements[2].svalid);
    try std.testing.expectEqual(@as(u16, 4096), elements[2].source_address);
    try std.testing.expectEqualStrings("T1", elements[2].pvoltag.?);

    // Copies must not alias the input buffer.
    @memset(data[d0 + 12 .. d0 + 44], 'X');
    @memset(data[e0 + 12 .. e0 + 44], 'Y');
    try std.testing.expectEqualStrings("T1", elements[0].pvoltag.?);
    try std.testing.expectEqualStrings("T1", elements[2].pvoltag.?);

    // Malformed descriptor length (< 12).
    var bad_desc_len = data;
    std.mem.writeInt(u16, bad_desc_len[storage_off + 2 ..][0..2], 10, .big);
    try std.testing.expectError(error.Malformed, parseElementStatus(allocator, &bad_desc_len));

    // Page descriptor byte count beyond the input.
    var bad_page_count = data;
    bad_page_count[storage_off + 7] = 0xFF;
    try std.testing.expectError(error.Truncated, parseElementStatus(allocator, &bad_page_count));

    // PVolTag set but descriptor length < 48.
    var bad_pvol_len = data;
    std.mem.writeInt(u16, bad_pvol_len[storage_off + 2 ..][0..2], 24, .big);
    try std.testing.expectError(error.Malformed, parseElementStatus(allocator, &bad_pvol_len));

    // Outer header with fewer than 8 bytes.
    try std.testing.expectError(error.Truncated, parseElementStatus(allocator, data[0..7]));
}

test "scsi cdb: read position and tape capacity log parsing" {
    var rp: [20]u8 = @splat(0);
    rp[0] = 0x80;
    std.mem.writeInt(u32, rp[4..][0..4], 7, .big);
    const pos = try parseReadPositionShort(&rp);
    try std.testing.expect(pos.bop);
    try std.testing.expect(!pos.eop);
    try std.testing.expectEqual(@as(u32, 7), pos.logical_object_number);
    try std.testing.expectError(error.Truncated, parseReadPositionShort(rp[0..19]));

    // LOG SENSE page 0x31 with unknown param 0x0002, remaining 100 MiB, max 400 MiB.
    const log = [_]u8{
        0x31, 0x00, 0x00, 24,
        0x00, 0x02, 0x00, 4,
        0x00, 0x00, 0x00, 9,
        0x00, 0x01, 0x00, 4,
        0x00, 0x00, 0x00, 100,
        0x00, 0x03, 0x00, 4,
        0x00, 0x00, 0x01, 0x90,
    };
    const cap = try parseTapeCapacityLog(&log);
    try std.testing.expectEqual(@as(u64, 100 * 1_048_576), cap.remaining_bytes);
    try std.testing.expectEqual(@as(u64, 400 * 1_048_576), cap.capacity_bytes);

    // Missing maximum capacity parameter.
    const missing = [_]u8{
        0x31, 0x00, 0x00, 16,
        0x00, 0x02, 0x00, 4,
        0x00, 0x00, 0x00, 9,
        0x00, 0x01, 0x00, 4,
        0x00, 0x00, 0x00, 100,
    };
    try std.testing.expectError(error.Malformed, parseTapeCapacityLog(&missing));

    // Truncated parameter: declared page length 20, third parameter header only.
    var truncated: [24]u8 = @splat(0);
    truncated[0] = 0x31;
    truncated[3] = 20;
    @memcpy(truncated[4..12], &[_]u8{ 0x00, 0x02, 0x00, 4, 0x00, 0x00, 0x00, 9 });
    @memcpy(truncated[12..20], &[_]u8{ 0x00, 0x01, 0x00, 4, 0x00, 0x00, 0x00, 100 });
    @memcpy(truncated[20..24], &[_]u8{ 0x00, 0x03, 0x00, 4 });
    try std.testing.expectError(error.Truncated, parseTapeCapacityLog(&truncated));

    // Overflow/unknown sentinel value 0xFFFFFFFF -> Malformed.
    const overflow = [_]u8{
        0x31, 0x00, 0x00, 16,
        0x00, 0x01, 0x00, 4,
        0xFF, 0xFF, 0xFF, 0xFF,
        0x00, 0x03, 0x00, 4,
        0x00, 0x00, 0x01, 0x90,
    };
    try std.testing.expectError(error.Malformed, parseTapeCapacityLog(&overflow));

    // Wrong page code.
    var wrong_page = log;
    wrong_page[0] = 0x32;
    try std.testing.expectError(error.Malformed, parseTapeCapacityLog(&wrong_page));
}
