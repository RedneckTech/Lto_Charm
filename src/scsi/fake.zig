const std = @import("std");
const transport = @import("transport.zig");
const cdb = @import("cdb.zig");

pub const FakeModel = enum { tl2000, ts3100, storeever_1_8_g2 };

pub const FakeOptions = struct {
    model: FakeModel = .tl2000,
    slots: []const ?[]const u8 = &.{}, // null empty, "" present unlabelled, else barcode
    capacity_bytes: u64 = 8 * 1024 * 1024, // multiple of 1 MiB
    initial_loaded_slot: ?u32 = null,
    changer_vendor: ?[]const u8 = null,
    changer_product: ?[]const u8 = null,
    drive_vendor: []const u8 = "IBM",
    drive_product: []const u8 = "ULTRIUM-TD4",
    serial: []const u8 = "FAKE0001",
};

pub const FakeSlot = struct {
    barcode: ?[]u8 = null,
    present: bool = false,
};

const Addresses = struct {
    transport_element: u16,
    io_element: u16,
    drive_element: u16,
    storage_base: u16,
};

fn addressesFor(model: FakeModel) Addresses {
    return switch (model) {
        .tl2000, .ts3100 => .{
            .transport_element = 1,
            .io_element = 16,
            .drive_element = 256,
            .storage_base = 4096,
        },
        .storeever_1_8_g2 => .{
            .transport_element = 0,
            .io_element = 1000,
            .drive_element = 1,
            .storage_base = 1001,
        },
    };
}

fn defaultVendor(model: FakeModel) []const u8 {
    return switch (model) {
        .tl2000 => "DELL",
        .ts3100 => "IBM",
        .storeever_1_8_g2 => "HP",
    };
}

fn defaultProduct(model: FakeModel) []const u8 {
    return switch (model) {
        .tl2000 => "TL2000",
        .ts3100 => "3573-TL",
        .storeever_1_8_g2 => "1x8 G2 AUTOLDR",
    };
}

fn padded(comptime N: usize, src: []const u8) [N]u8 {
    var out: [N]u8 = @splat(' ');
    const n = @min(N, src.len);
    @memcpy(out[0..n], src[0..n]);
    return out;
}

fn writeU24(dest: []u8, value: usize) void {
    dest[0] = @intCast((value >> 16) & 0xFF);
    dest[1] = @intCast((value >> 8) & 0xFF);
    dest[2] = @intCast(value & 0xFF);
}

pub const FakeLibrary = struct {
    gpa: std.mem.Allocator,
    slots: []FakeSlot,
    loaded_slot: ?u32,
    position: usize,
    capacity_bytes: u64,
    fail_next_move: bool = false,
    fail_next_read_element: bool = false,
    fail_log_sense: bool = false,

    model: FakeModel,
    addresses: Addresses,
    changer_vendor: [8]u8,
    changer_product: [16]u8,
    drive_vendor: [8]u8,
    drive_product: [16]u8,
    serial: []u8,

    pub fn init(gpa: std.mem.Allocator, options: FakeOptions) !FakeLibrary {
        const slots = try gpa.alloc(FakeSlot, options.slots.len);
        var built: usize = 0;
        errdefer {
            for (slots[0..built]) |slot| {
                if (slot.barcode) |barcode| gpa.free(barcode);
            }
            gpa.free(slots);
        }

        for (options.slots, 0..) |entry, i| {
            var barcode: ?[]u8 = null;
            const present = entry != null;
            if (entry) |text| {
                if (text.len > 0) barcode = try gpa.dupe(u8, text);
            }
            slots[i] = .{ .barcode = barcode, .present = present };
            built = i + 1;
        }

        const serial = try gpa.dupe(u8, options.serial);
        errdefer gpa.free(serial);

        var loaded_slot: ?u32 = null;
        if (options.initial_loaded_slot) |slot| {
            if (slot == 0 or @as(usize, slot) > slots.len) return error.InvalidSlot;
            if (!slots[slot - 1].present) return error.SlotEmpty;
            loaded_slot = slot;
        }

        const model = options.model;
        return .{
            .gpa = gpa,
            .slots = slots,
            .loaded_slot = loaded_slot,
            .position = 0,
            .capacity_bytes = options.capacity_bytes,
            .model = model,
            .addresses = addressesFor(model),
            .changer_vendor = padded(8, options.changer_vendor orelse defaultVendor(model)),
            .changer_product = padded(16, options.changer_product orelse defaultProduct(model)),
            .drive_vendor = padded(8, options.drive_vendor),
            .drive_product = padded(16, options.drive_product),
            .serial = serial,
        };
    }

    pub fn deinit(self: *FakeLibrary) void {
        for (self.slots) |slot| {
            if (slot.barcode) |barcode| self.gpa.free(barcode);
        }
        self.gpa.free(self.slots);
        self.gpa.free(self.serial);
        self.* = undefined;
    }

    pub fn changerTransport(self: *FakeLibrary) transport.Transport {
        return .{
            .ctx = self,
            .vtable = &.{ .execute = executeChanger },
        };
    }

    fn executeChanger(ctx: *anyopaque, cmd: *const transport.Command, result: *transport.Result) transport.Error!void {
        const self: *FakeLibrary = @ptrCast(@alignCast(ctx));
        result.* = .{};
        switch (cmd.cdb[0]) {
            0x12 => self.inquiry(cmd, result),
            0xB8 => self.readElementStatus(cmd, result),
            0xA5 => self.moveMedium(cmd, result),
            else => setCheckCondition(result, 0x05, 0x20, 0),
        }
    }

    fn inquiry(self: *FakeLibrary, cmd: *const transport.Command, result: *transport.Result) void {
        const evpd = (cmd.cdb[1] & 0x01) != 0;
        if (evpd) {
            if (cmd.cdb[2] != 0x80) {
                setCheckCondition(result, 0x05, 0x24, 0);
                return;
            }
            var resp: [4 + 255]u8 = undefined;
            const serial_len = @min(self.serial.len, 255);
            resp[0] = 0;
            resp[1] = 0x80;
            resp[2] = 0;
            resp[3] = @intCast(serial_len);
            @memcpy(resp[4 .. 4 + serial_len], self.serial[0..serial_len]);
            copyResponse(cmd, result, resp[0 .. 4 + serial_len], std.mem.readInt(u16, cmd.cdb[3..][0..2], .big));
            return;
        }

        var resp: [36]u8 = @splat(0);
        resp[0] = 8;
        resp[4] = 31;
        @memcpy(resp[8..16], &self.changer_vendor);
        @memcpy(resp[16..32], &self.changer_product);
        @memcpy(resp[32..36], "0001");
        copyResponse(cmd, result, &resp, std.mem.readInt(u16, cmd.cdb[3..][0..2], .big));
    }

    fn readElementStatus(self: *FakeLibrary, cmd: *const transport.Command, result: *transport.Result) void {
        if (self.fail_next_read_element) {
            self.fail_next_read_element = false;
            setCheckCondition(result, 0x05, 0x24, 0);
            return;
        }

        const element_type = cmd.cdb[1] & 0x0F;
        const voltag = (cmd.cdb[1] & 0x10) != 0;
        const start_address = std.mem.readInt(u16, cmd.cdb[2..][0..2], .big);
        const num_elements = std.mem.readInt(u16, cmd.cdb[4..][0..2], .big);
        const alloc_len = std.mem.readInt(u16, cmd.cdb[7..][0..2], .big);

        switch (element_type) {
            cdb.ElementType.storage, cdb.ElementType.import_export, cdb.ElementType.data_transfer => {},
            else => {
                setCheckCondition(result, 0x05, 0x24, 0);
                return;
            },
        }

        var buffer: [16 + 256 * 48]u8 = undefined;
        @memset(buffer[0..16], 0);
        const desc_len: usize = if (voltag) 48 else 12;
        var used: usize = 16;
        var count: usize = 0;
        var first_address: u16 = 0;

        switch (element_type) {
            cdb.ElementType.storage => {
                for (self.slots, 0..) |slot, i| {
                    const address: u16 = self.addresses.storage_base + @as(u16, @intCast(i));
                    if (address < start_address) continue;
                    if (num_elements != 0 and count >= num_elements) break;
                    if (used + desc_len > buffer.len) break;

                    const is_loaded = if (self.loaded_slot) |loaded|
                        loaded == @as(u32, @intCast(i + 1))
                    else
                        false;
                    const full = slot.present and !is_loaded;
                    var barcode: ?[]const u8 = null;
                    if (full) {
                        if (slot.barcode) |tag| {
                            if (tag.len > 0) barcode = tag;
                        }
                    }
                    if (count == 0) first_address = address;
                    used = appendDescriptor(buffer[0..], used, desc_len, voltag, .{
                        .address = address,
                        .full = full,
                        .barcode = barcode,
                    });
                    count += 1;
                }
            },
            cdb.ElementType.import_export => {
                const address = self.addresses.io_element;
                if (address >= start_address and (num_elements == 0 or num_elements >= 1) and used + desc_len <= buffer.len) {
                    first_address = address;
                    used = appendDescriptor(buffer[0..], used, desc_len, voltag, .{
                        .address = address,
                        .full = false,
                    });
                    count = 1;
                }
            },
            cdb.ElementType.data_transfer => {
                const address = self.addresses.drive_element;
                if (address >= start_address and (num_elements == 0 or num_elements >= 1) and used + desc_len <= buffer.len) {
                    first_address = address;
                    var full = false;
                    var source_address: u16 = 0;
                    var barcode: ?[]const u8 = null;
                    if (self.loaded_slot) |loaded| {
                        full = true;
                        const idx: usize = @intCast(loaded - 1);
                        source_address = self.addresses.storage_base + @as(u16, @intCast(idx));
                        if (self.slots[idx].barcode) |tag| {
                            if (tag.len > 0) barcode = tag;
                        }
                    }
                    used = appendDescriptor(buffer[0..], used, desc_len, voltag, .{
                        .address = address,
                        .full = full,
                        .svalid = full,
                        .source_address = source_address,
                        .barcode = barcode,
                    });
                    count = 1;
                }
            },
            else => unreachable,
        }

        const report_bytes = used - 8;
        std.mem.writeInt(u16, buffer[0..2], first_address, .big);
        std.mem.writeInt(u16, buffer[2..4], @intCast(count), .big);
        buffer[4] = 0;
        writeU24(buffer[5..8], report_bytes);

        buffer[8] = element_type;
        buffer[9] = if (voltag) 0x80 else 0;
        std.mem.writeInt(u16, buffer[10..12], @intCast(desc_len), .big);
        buffer[12] = 0;
        writeU24(buffer[13..16], count * desc_len);

        copyResponse(cmd, result, buffer[0..used], alloc_len);
    }

    fn moveMedium(self: *FakeLibrary, cmd: *const transport.Command, result: *transport.Result) void {
        if (self.fail_next_move) {
            self.fail_next_move = false;
            setCheckCondition(result, 0x05, 0x21, 0);
            return;
        }

        // Transport ID is not validated; the client always sends 0.
        const source = std.mem.readInt(u16, cmd.cdb[4..][0..2], .big);
        const destination = std.mem.readInt(u16, cmd.cdb[6..][0..2], .big);
        const drive = self.addresses.drive_element;

        if (destination == drive and source != drive and self.loaded_slot == null) {
            if (source >= self.addresses.storage_base) {
                const offset: usize = @intCast(source - self.addresses.storage_base);
                if (offset < self.slots.len and self.slots[offset].present) {
                    self.loaded_slot = @intCast(offset + 1);
                    self.position = 0;
                    result.status = transport.Status.good;
                    result.residual = 0;
                    return;
                }
            }
        }

        if (source == drive and destination != drive) {
            if (self.loaded_slot) |loaded| {
                const expected_dest = self.addresses.storage_base + @as(u16, @intCast(loaded - 1));
                if (destination == expected_dest) {
                    self.loaded_slot = null;
                    self.position = 0;
                    result.status = transport.Status.good;
                    result.residual = 0;
                    return;
                }
            }
        }

        setCheckCondition(result, 0x05, 0x21, 0);
    }
};

const DescriptorInfo = struct {
    address: u16,
    full: bool,
    svalid: bool = false,
    source_address: u16 = 0,
    barcode: ?[]const u8 = null,
};

fn appendDescriptor(
    buffer: []u8,
    offset: usize,
    desc_len: usize,
    voltag: bool,
    info: DescriptorInfo,
) usize {
    const desc = buffer[offset .. offset + desc_len];
    @memset(desc, 0);
    std.mem.writeInt(u16, desc[0..2], info.address, .big);
    if (info.full) desc[2] = 0x01;
    if (info.svalid) desc[9] = 0x80;
    std.mem.writeInt(u16, desc[10..12], info.source_address, .big);
    if (voltag) {
        @memset(desc[12..44], ' ');
        if (info.barcode) |tag| {
            const n = @min(tag.len, 32);
            @memcpy(desc[12 .. 12 + n], tag[0..n]);
        }
    }
    return offset + desc_len;
}

fn copyResponse(
    cmd: *const transport.Command,
    result: *transport.Result,
    response: []const u8,
    alloc_len: u16,
) void {
    const limit = @min(cmd.data.len, @as(usize, alloc_len));
    const copied = @min(limit, response.len);
    if (copied > 0) @memcpy(cmd.data[0..copied], response[0..copied]);
    result.status = transport.Status.good;
    result.residual = @intCast(cmd.data.len - copied);
    result.sense_len = 0;
}

fn setCheckCondition(result: *transport.Result, key: u8, asc: u8, ascq: u8) void {
    result.* = .{};
    result.status = transport.Status.check_condition;
    result.sense[0] = 0x70;
    result.sense[2] = key & 0x0F;
    result.sense[12] = asc;
    result.sense[13] = ascq;
    result.sense_len = 18;
    result.residual = 0;
}
