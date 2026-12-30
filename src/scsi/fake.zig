const std = @import("std");
const transport = @import("transport.zig");
const cdb = @import("cdb.zig");

pub const FakeModel = enum { tl2000, ts3100, storeever_1_8_g2 };

pub const FakeOptions = struct {
    model: FakeModel = .tl2000,
    slots: []const ?[]const u8 = &.{}, // null empty, "" present unlabelled, else barcode
    mail_slot: ?[]const u8 = null, // null empty, "" present unlabelled, else barcode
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
    blocks: std.ArrayList([]u8) = .empty,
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

fn readU24(src: []const u8) u32 {
    return (@as(u32, src[0]) << 16) |
        (@as(u32, src[1]) << 8) |
        @as(u32, src[2]);
}

fn usedBytes(blocks: []const []u8) u64 {
    var total: u64 = 0;
    for (blocks) |block| total += @as(u64, @intCast(block.len));
    return total;
}

pub const FakeLibrary = struct {
    gpa: std.mem.Allocator,
    slots: []FakeSlot,
    loaded_slot: ?u32,
    io_present: bool,
    io_cartridge: ?[]u8,
    position: usize,
    capacity_bytes: u64,
    fail_next_move: bool = false,
    fail_next_read_element: bool = false,
    fail_log_sense: bool = false,
    fail_next_read_medium: bool = false,
    write_filemarks_calls: usize = 0,
    invalid_write_filemarks_calls: usize = 0,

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
            for (slots[0..built]) |*slot| {
                if (slot.barcode) |barcode| gpa.free(barcode);
                for (slot.blocks.items) |block| gpa.free(block);
                slot.blocks.deinit(gpa);
            }
            gpa.free(slots);
        }

        for (options.slots, 0..) |entry, i| {
            var barcode: ?[]u8 = null;
            const present = entry != null;
            if (entry) |text| {
                if (text.len > 0) barcode = try gpa.dupe(u8, text);
            }
            slots[i] = .{ .barcode = barcode, .present = present, .blocks = .empty };
            built = i + 1;
        }

        var io_present = false;
        var io_cartridge: ?[]u8 = null;
        errdefer if (io_cartridge) |barcode| gpa.free(barcode);
        if (options.mail_slot) |entry| {
            io_present = true;
            if (entry.len > 0) io_cartridge = try gpa.dupe(u8, entry);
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
            .io_present = io_present,
            .io_cartridge = io_cartridge,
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
        for (self.slots) |*slot| {
            if (slot.barcode) |barcode| self.gpa.free(barcode);
            for (slot.blocks.items) |block| self.gpa.free(block);
            slot.blocks.deinit(self.gpa);
        }
        self.gpa.free(self.slots);
        if (self.io_cartridge) |barcode| self.gpa.free(barcode);
        self.gpa.free(self.serial);
        self.* = undefined;
    }

    pub fn changerTransport(self: *FakeLibrary) transport.Transport {
        return .{
            .ctx = self,
            .vtable = &.{ .execute = executeChanger },
        };
    }

    pub fn driveTransport(self: *FakeLibrary) transport.Transport {
        return .{
            .ctx = self,
            .vtable = &.{ .execute = executeDrive },
        };
    }

    pub fn appendRawBlock(self: *FakeLibrary, slot: u32, bytes: []const u8) !void {
        if (slot == 0 or @as(usize, slot) > self.slots.len) return error.InvalidSlot;
        const copy = try self.gpa.dupe(u8, bytes);
        errdefer self.gpa.free(copy);
        try self.slots[slot - 1].blocks.append(self.gpa, copy);
    }

    fn loadedBlocks(self: *FakeLibrary) *std.ArrayList([]u8) {
        const idx: usize = @intCast(self.loaded_slot.? - 1);
        return &self.slots[idx].blocks;
    }

    fn clearBlocks(self: *FakeLibrary, blocks: *std.ArrayList([]u8)) void {
        for (blocks.items) |block| self.gpa.free(block);
        blocks.clearRetainingCapacity();
    }

    fn executeDrive(ctx: *anyopaque, cmd: *const transport.Command, result: *transport.Result) transport.Error!void {
        const self: *FakeLibrary = @ptrCast(@alignCast(ctx));
        result.* = .{};
        if (cmd.cdb[0] == 0x12) {
            self.inquiryWith(cmd, result, 1, self.drive_vendor[0..], self.drive_product[0..]);
            return;
        }
        if (self.loaded_slot == null) {
            setCheckCondition(result, 0x02, 0x3A, 0);
            return;
        }
        switch (cmd.cdb[0]) {
            0x0A => try self.driveWrite6(cmd, result),
            0x10 => self.driveWriteFilemarks6(cmd, result),
            0x08 => self.driveRead6(cmd, result),
            0x2B => self.driveLocate10(cmd, result),
            0x11 => self.driveSpace6(cmd, result),
            0x01 => self.driveRewind(result),
            0x34 => self.driveReadPosition(cmd, result),
            0x19 => self.driveErase6(cmd, result),
            0x4D => self.driveLogSense(cmd, result),
            else => setCheckCondition(result, 0x05, 0x20, 0),
        }
    }

    fn driveWrite6(self: *FakeLibrary, cmd: *const transport.Command, result: *transport.Result) transport.Error!void {
        const length: usize = @intCast(readU24(cmd.cdb[2..5]));
        if (cmd.data.len < length) return error.TransportFailed;
        const blocks = self.loadedBlocks();
        const used = usedBytes(blocks.items);
        if (used + @as(u64, @intCast(length)) > self.capacity_bytes) {
            setCheckCondition(result, 0x0D, 0x00, 0x02);
            return;
        }
        if (self.position < blocks.items.len) {
            while (blocks.items.len > self.position) {
                const removed = blocks.pop().?;
                self.gpa.free(removed);
            }
        }
        const copy = self.gpa.dupe(u8, cmd.data[0..length]) catch return error.TransportFailed;
        blocks.append(self.gpa, copy) catch {
            self.gpa.free(copy);
            return error.TransportFailed;
        };
        self.position += 1;
        result.status = transport.Status.good;
        result.residual = 0;
    }

    fn driveWriteFilemarks6(self: *FakeLibrary, cmd: *const transport.Command, result: *transport.Result) void {
        const immediate = (cmd.cdb[1] & 0x01) != 0;
        const count = readU24(cmd.cdb[2..5]);
        if (immediate or count != 0) {
            self.invalid_write_filemarks_calls += 1;
            setCheckCondition(result, 0x05, 0x24, 0);
            return;
        }
        // count 0 + IMMED=0 synchronizes buffered data and writes no filemark;
        // logical position and stored blocks are unchanged.
        self.write_filemarks_calls += 1;
        result.status = transport.Status.good;
        result.residual = 0;
        result.sense_len = 0;
    }

    fn driveRead6(self: *FakeLibrary, cmd: *const transport.Command, result: *transport.Result) void {
        const requested: usize = @intCast(readU24(cmd.cdb[2..5]));
        const available = @min(requested, cmd.data.len);
        const sili = (cmd.cdb[1] & 0x02) != 0;
        const fixed = (cmd.cdb[1] & 0x01) != 0;
        if (fixed) {
            setCheckCondition(result, 0x05, 0x24, 0);
            return;
        }
        if (self.fail_next_read_medium) {
            self.fail_next_read_medium = false;
            setCheckCondition(result, 0x03, 0x11, 0x00);
            return;
        }
        const blocks = self.loadedBlocks();
        if (self.position >= blocks.items.len) {
            setCheckCondition(result, 0x08, 0x00, 0x05);
            return;
        }
        const block = blocks.items[self.position];
        const copy_len = @min(available, block.len);
        if (copy_len > 0) @memcpy(cmd.data[0..copy_len], block[0..copy_len]);
        self.position += 1;

        // Variable-block READ(6): residual is requested - actual block length.
        // A negative residual reports an overlength block.
        const residual: i64 = @as(i64, @intCast(requested)) - @as(i64, @intCast(block.len));
        if (sili) {
            // Table 17: FIXED=0, SILI=1 permits underlength and (with mode
            // block length 0) overlength responses as GOOD status; actual
            // length is checked via the residual.
            result.* = .{};
            result.status = transport.Status.good;
            result.residual = @intCast(std.math.clamp(residual, std.math.minInt(i32), std.math.maxInt(i32)));
            result.sense_len = 0;
            return;
        }
        if (block.len == requested) {
            result.* = .{};
            result.status = transport.Status.good;
            result.residual = 0;
            return;
        }
        // FIXED=0, SILI=0 incorrect length: CHECK CONDITION with ILI and
        // INFORMATION (0/0000), position after the block.
        result.* = .{};
        result.status = transport.Status.check_condition;
        result.sense[0] = 0xF0;
        result.sense[2] = 0x20;
        if (residual >= 0) {
            std.mem.writeInt(u32, result.sense[3..7], @intCast(@min(residual, std.math.maxInt(u32))), .big);
        } else {
            const magnitude: u32 = @intCast(@min(-residual, std.math.maxInt(u32)));
            std.mem.writeInt(u32, result.sense[3..7], 0 -% magnitude, .big);
        }
        result.sense_len = 18;
        result.residual = @intCast(std.math.clamp(residual, std.math.minInt(i32), std.math.maxInt(i32)));
    }

    fn driveLocate10(self: *FakeLibrary, cmd: *const transport.Command, result: *transport.Result) void {
        const object: u32 = std.mem.readInt(u32, cmd.cdb[3..7], .big);
        const blocks = self.loadedBlocks();
        if (@as(u64, object) > blocks.items.len) {
            setCheckCondition(result, 0x08, 0x00, 0x05);
            return;
        }
        self.position = @intCast(object);
        result.status = transport.Status.good;
        result.residual = 0;
    }

    fn driveSpace6(self: *FakeLibrary, cmd: *const transport.Command, result: *transport.Result) void {
        const code = cmd.cdb[1] & 0x07;
        if (code == 3) {
            self.position = self.loadedBlocks().items.len;
            result.status = transport.Status.good;
            result.residual = 0;
            return;
        }
        if (code != 0) {
            setCheckCondition(result, 0x05, 0x24, 0);
            return;
        }
        const raw = readU24(cmd.cdb[2..5]);
        const delta: i64 = if ((raw & 0x0080_0000) != 0)
            @as(i64, raw) - 0x0100_0000
        else
            @as(i64, raw);
        const length: i64 = @intCast(self.loadedBlocks().items.len);
        var next: i64 = @as(i64, @intCast(self.position)) + delta;
        if (next < 0) next = 0;
        if (next > length) next = length;
        self.position = @intCast(next);
        result.status = transport.Status.good;
        result.residual = 0;
    }

    fn driveRewind(self: *FakeLibrary, result: *transport.Result) void {
        self.position = 0;
        result.status = transport.Status.good;
        result.residual = 0;
    }

    fn driveReadPosition(self: *FakeLibrary, cmd: *const transport.Command, result: *transport.Result) void {
        if ((cmd.cdb[1] & 0x1F) != 0) {
            setCheckCondition(result, 0x05, 0x24, 0);
            return;
        }
        var resp: [20]u8 = @splat(0);
        if (self.position == 0) resp[0] = 0x80;
        const position: u32 = @intCast(@min(self.position, std.math.maxInt(u32)));
        std.mem.writeInt(u32, resp[4..8], position, .big);
        std.mem.writeInt(u32, resp[8..12], position, .big);
        const copied = @min(resp.len, cmd.data.len);
        if (copied > 0) @memcpy(cmd.data[0..copied], resp[0..copied]);
        result.status = transport.Status.good;
        result.residual = @intCast(cmd.data.len - copied);
        result.sense_len = 0;
    }

    fn driveErase6(self: *FakeLibrary, cmd: *const transport.Command, result: *transport.Result) void {
        if ((cmd.cdb[1] & 0x01) == 0) {
            setCheckCondition(result, 0x05, 0x24, 0);
            return;
        }
        self.clearBlocks(self.loadedBlocks());
        self.position = 0;
        result.status = transport.Status.good;
        result.residual = 0;
    }

    fn driveLogSense(self: *FakeLibrary, cmd: *const transport.Command, result: *transport.Result) void {
        if ((cmd.cdb[2] & 0x3F) != 0x31) {
            setCheckCondition(result, 0x05, 0x24, 0);
            return;
        }
        if (self.fail_log_sense) {
            setCheckCondition(result, 0x05, 0x24, 0);
            return;
        }
        const blocks = self.loadedBlocks();
        const max_mib: u32 = @intCast(@min(self.capacity_bytes / 1_048_576, std.math.maxInt(u32)));
        const used = usedBytes(blocks.items);
        const remaining: u64 = if (self.capacity_bytes > used) self.capacity_bytes - used else 0;
        const remaining_mib: u32 = @intCast(@min(remaining / 1_048_576, std.math.maxInt(u32)));

        var resp: [28]u8 = @splat(0);
        resp[0] = 0x31;
        resp[3] = 24;
        resp[4] = 0x00;
        resp[5] = 0x02;
        resp[6] = 0x00;
        resp[7] = 4;
        resp[12] = 0x00;
        resp[13] = 0x01;
        resp[14] = 0x00;
        resp[15] = 4;
        std.mem.writeInt(u32, resp[16..20], remaining_mib, .big);
        resp[20] = 0x00;
        resp[21] = 0x03;
        resp[22] = 0x00;
        resp[23] = 4;
        std.mem.writeInt(u32, resp[24..28], max_mib, .big);

        const copied = @min(resp.len, cmd.data.len);
        if (copied > 0) @memcpy(cmd.data[0..copied], resp[0..copied]);
        result.status = transport.Status.good;
        result.residual = @intCast(cmd.data.len - copied);
        result.sense_len = 0;
    }

    fn executeChanger(ctx: *anyopaque, cmd: *const transport.Command, result: *transport.Result) transport.Error!void {
        const self: *FakeLibrary = @ptrCast(@alignCast(ctx));
        result.* = .{};
        switch (cmd.cdb[0]) {
            0x12 => self.inquiryWith(cmd, result, 8, self.changer_vendor[0..], self.changer_product[0..]),
            0xB8 => self.readElementStatus(cmd, result),
            0xA5 => self.moveMedium(cmd, result),
            else => setCheckCondition(result, 0x05, 0x20, 0),
        }
    }

    fn inquiryWith(
        self: *FakeLibrary,
        cmd: *const transport.Command,
        result: *transport.Result,
        device_type: u8,
        vendor: []const u8,
        product: []const u8,
    ) void {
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
        resp[0] = device_type;
        resp[4] = 31;
        @memcpy(resp[8..16], vendor[0..8]);
        @memcpy(resp[16..32], product[0..16]);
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
                    var barcode: ?[]const u8 = null;
                    if (self.io_present) {
                        if (self.io_cartridge) |tag| {
                            if (tag.len > 0) barcode = tag;
                        }
                    }
                    used = appendDescriptor(buffer[0..], used, desc_len, voltag, .{
                        .address = address,
                        .full = self.io_present,
                        .barcode = barcode,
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

        const io = self.addresses.io_element;
        if (source == io and destination >= self.addresses.storage_base and self.io_present) {
            const offset: usize = @intCast(destination - self.addresses.storage_base);
            if (offset < self.slots.len and !self.slots[offset].present) {
                const slot = &self.slots[offset];
                if (slot.barcode) |old| self.gpa.free(old);
                slot.barcode = self.io_cartridge;
                slot.present = true;
                self.io_cartridge = null;
                self.io_present = false;
                result.status = transport.Status.good;
                result.residual = 0;
                return;
            }
        }

        if (destination == io and source >= self.addresses.storage_base and !self.io_present) {
            const offset: usize = @intCast(source - self.addresses.storage_base);
            if (offset < self.slots.len and self.slots[offset].present) {
                const slot = &self.slots[offset];
                self.io_cartridge = slot.barcode;
                self.io_present = true;
                slot.barcode = null;
                slot.present = false;
                self.clearBlocks(&slot.blocks);
                result.status = transport.Status.good;
                result.residual = 0;
                return;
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
