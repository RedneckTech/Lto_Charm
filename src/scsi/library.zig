const std = @import("std");
const transport = @import("transport.zig");
const cdb = @import("cdb.zig");
const profile = @import("profile.zig");
const backend_mod = @import("../tape/backend.zig");
const fake = @import("fake.zig");

pub const Library = struct {
    pub const MoveError = error{
        NoMailSlot,
        MailSlotEmpty,
        MailSlotFull,
        SlotEmpty,
        SlotOccupied,
        InvalidSlot,
        MoveFailed,
        ReadFailed,
    };

    gpa: std.mem.Allocator,
    transport: transport.Transport,
    profile: profile.LibraryProfile,
    storage_addresses: []u16 = &.{},
    io_addresses: []u16 = &.{},
    drive_address: ?u16 = null,

    pub fn init(gpa: std.mem.Allocator, t: transport.Transport) !Library {
        var buf: [64]u8 = @splat(0);
        const inq = cdb.inquiry(false, 0, 64);
        var cmd = transport.Command{
            .cdb = inq.bytes,
            .cdb_len = inq.len,
            .direction = .from_device,
            .data = &buf,
        };
        var result = transport.Result{};
        t.execute(&cmd, &result) catch return error.ReadFailed;
        if (result.checkCondition() or result.status != transport.Status.good) return error.ReadFailed;

        const len = result.transferred(buf.len);
        const inquiry = cdb.parseInquiry(buf[0..len]) catch return error.ReadFailed;
        if (inquiry.device_type != 8) return error.ReadFailed;
        const prof = try profile.detectLibrary(inquiry.vendor, inquiry.product);

        return .{
            .gpa = gpa,
            .transport = t,
            .profile = prof,
        };
    }

    pub fn deinit(self: *Library) void {
        if (self.storage_addresses.len > 0) self.gpa.free(self.storage_addresses);
        self.storage_addresses = &.{};
        if (self.io_addresses.len > 0) self.gpa.free(self.io_addresses);
        self.io_addresses = &.{};
        self.drive_address = null;
    }

    fn clearIoAddresses(self: *Library) void {
        if (self.io_addresses.len > 0) self.gpa.free(self.io_addresses);
        self.io_addresses = &.{};
    }

    fn replaceIoAddresses(self: *Library, elements: []const cdb.Element) void {
        if (elements.len == 0) {
            self.clearIoAddresses();
            return;
        }
        const addresses = self.gpa.alloc(u16, elements.len) catch {
            self.clearIoAddresses();
            return;
        };
        for (elements, 0..) |element, i| addresses[i] = element.address;
        if (self.io_addresses.len > 0) self.gpa.free(self.io_addresses);
        self.io_addresses = addresses;
    }

    fn refreshIoAddresses(self: *Library) void {
        const io_elements = self.readElements(cdb.ElementType.import_export) catch {
            self.clearIoAddresses();
            return;
        };
        defer cdb.freeElements(self.gpa, io_elements);
        self.replaceIoAddresses(io_elements);
    }

    fn readElements(self: *Library, element_type: u8) backend_mod.Error![]cdb.Element {
        const buf = self.gpa.alloc(u8, 65_535) catch return error.ReadFailed;
        defer self.gpa.free(buf);

        const res_cdb = cdb.readElementStatus(true, element_type, 0, 0, 0xFFFF);
        var cmd = transport.Command{
            .cdb = res_cdb.bytes,
            .cdb_len = res_cdb.len,
            .direction = .from_device,
            .data = buf,
        };
        var result = transport.Result{};
        self.transport.execute(&cmd, &result) catch return error.ReadFailed;
        if (result.checkCondition() or result.status != transport.Status.good) return error.ReadFailed;

        const len = result.transferred(buf.len);
        return cdb.parseElementStatus(self.gpa, buf[0..len]) catch return error.ReadFailed;
    }

    pub fn inventory(self: *Library, allocator: std.mem.Allocator) backend_mod.Error!backend_mod.Inventory {
        const storage = try self.readElements(cdb.ElementType.storage);
        defer cdb.freeElements(self.gpa, storage);
        if (storage.len == 0 or storage.len > 64) return error.ReadFailed;

        const new_addresses = self.gpa.alloc(u16, storage.len) catch return error.ReadFailed;
        for (storage, 0..) |element, i| new_addresses[i] = element.address;
        const old_addresses = self.storage_addresses;
        self.storage_addresses = new_addresses;
        if (old_addresses.len > 0) self.gpa.free(old_addresses);

        self.refreshIoAddresses();

        const slots = allocator.alloc(backend_mod.SlotStatus, storage.len) catch return error.ReadFailed;
        var built: usize = 0;
        errdefer {
            for (slots[0..built]) |slot_status| {
                if (slot_status.barcode) |barcode| allocator.free(barcode);
            }
            allocator.free(slots);
        }

        for (storage, 0..) |element, i| {
            var barcode: ?[]u8 = null;
            if (element.full) {
                if (element.pvoltag) |tag| {
                    if (tag.len > 0) barcode = allocator.dupe(u8, tag) catch return error.ReadFailed;
                }
            }
            slots[i] = .{
                .slot = @intCast(i + 1),
                .present = element.full,
                .barcode = barcode,
            };
            built = i + 1;
        }

        const dtes = try self.readElements(cdb.ElementType.data_transfer);
        defer cdb.freeElements(self.gpa, dtes);

        var chosen: ?cdb.Element = null;
        for (dtes) |dte| {
            if (chosen == null or dte.address < chosen.?.address) chosen = dte;
        }
        const drive = chosen orelse return error.ReadFailed;
        self.drive_address = drive.address;
        var loaded_slot: ?u32 = null;

        if (drive.full) {
            if (!drive.svalid) return error.ReadFailed;
            var found: ?usize = null;
            for (self.storage_addresses, 0..) |address, i| {
                if (address == drive.source_address) {
                    found = i;
                    break;
                }
            }
            const idx = found orelse return error.ReadFailed;
            slots[idx].present = true;
            if (drive.pvoltag) |tag| {
                if (tag.len > 0) {
                    if (slots[idx].barcode) |old| {
                        allocator.free(old);
                        slots[idx].barcode = null;
                    }
                    slots[idx].barcode = allocator.dupe(u8, tag) catch return error.ReadFailed;
                }
            }
            loaded_slot = @intCast(idx + 1);
        }

        return .{
            .slots = slots,
            .loaded_slot = loaded_slot,
        };
    }

    pub fn load(self: *Library, slot: u32) backend_mod.Error!void {
        var inv = try self.inventory(self.gpa);
        defer inv.deinit(self.gpa);

        if (slot == 0 or @as(usize, slot) > inv.slots.len) return error.InvalidSlot;
        if (inv.loaded_slot != null) return error.DriveOccupied;
        const idx: usize = @intCast(slot - 1);
        if (!inv.slots[idx].present) return error.SlotEmpty;
        const drive = self.drive_address orelse return error.LoadFailed;

        const move = cdb.moveMedium(0, self.storage_addresses[idx], drive);
        var cmd = transport.Command{
            .cdb = move.bytes,
            .cdb_len = move.len,
            .direction = .none,
        };
        var result = transport.Result{};
        self.transport.execute(&cmd, &result) catch return error.LoadFailed;
        if (result.checkCondition() or result.status != transport.Status.good) return error.LoadFailed;
    }

    pub fn unload(self: *Library) backend_mod.Error!void {
        var inv = try self.inventory(self.gpa);
        defer inv.deinit(self.gpa);

        const loaded = inv.loaded_slot orelse return error.DriveEmpty;
        const drive = self.drive_address orelse return error.UnloadFailed;
        const idx: usize = @intCast(loaded - 1);

        const move = cdb.moveMedium(0, drive, self.storage_addresses[idx]);
        var cmd = transport.Command{
            .cdb = move.bytes,
            .cdb_len = move.len,
            .direction = .none,
        };
        var result = transport.Result{};
        self.transport.execute(&cmd, &result) catch return error.UnloadFailed;
        if (result.checkCondition() or result.status != transport.Status.good) return error.UnloadFailed;
    }

    pub fn importCartridge(self: *Library, slot: u32) Library.MoveError!void {
        var inv = self.inventory(self.gpa) catch return error.ReadFailed;
        defer inv.deinit(self.gpa);

        if (slot == 0 or @as(usize, slot) > inv.slots.len) return error.InvalidSlot;
        const idx: usize = @intCast(slot - 1);

        const io_elements = self.readElements(cdb.ElementType.import_export) catch return error.ReadFailed;
        defer cdb.freeElements(self.gpa, io_elements);
        var io_element: ?cdb.Element = null;
        for (io_elements) |element| {
            if (io_element == null or element.address < io_element.?.address) io_element = element;
        }
        const io = io_element orelse return error.NoMailSlot;
        if (!io.full) return error.MailSlotEmpty;
        if (inv.slots[idx].present) return error.SlotOccupied;

        const move = cdb.moveMedium(0, io.address, self.storage_addresses[idx]);
        var cmd = transport.Command{
            .cdb = move.bytes,
            .cdb_len = move.len,
            .direction = .none,
        };
        var result = transport.Result{};
        self.transport.execute(&cmd, &result) catch return error.MoveFailed;
        if (result.checkCondition() or result.status != transport.Status.good) return error.MoveFailed;
    }

    pub fn exportCartridge(self: *Library, slot: u32) Library.MoveError!void {
        var inv = self.inventory(self.gpa) catch return error.ReadFailed;
        defer inv.deinit(self.gpa);

        if (slot == 0 or @as(usize, slot) > inv.slots.len) return error.InvalidSlot;
        const idx: usize = @intCast(slot - 1);
        if (!inv.slots[idx].present) return error.SlotEmpty;

        const io_elements = self.readElements(cdb.ElementType.import_export) catch return error.ReadFailed;
        defer cdb.freeElements(self.gpa, io_elements);
        var io_element: ?cdb.Element = null;
        for (io_elements) |element| {
            if (io_element == null or element.address < io_element.?.address) io_element = element;
        }
        const io = io_element orelse return error.NoMailSlot;
        if (io.full) return error.MailSlotFull;

        const move = cdb.moveMedium(0, self.storage_addresses[idx], io.address);
        var cmd = transport.Command{
            .cdb = move.bytes,
            .cdb_len = move.len,
            .direction = .none,
        };
        var result = transport.Result{};
        self.transport.execute(&cmd, &result) catch return error.MoveFailed;
        if (result.checkCondition() or result.status != transport.Status.good) return error.MoveFailed;
    }
};

pub const MoveError = Library.MoveError;

test "scsi library: inventory reports slots, barcodes, and loaded-drive overlay" {
    const alloc = std.testing.allocator;

    const fake_lib = try alloc.create(fake.FakeLibrary);
    defer alloc.destroy(fake_lib);
    fake_lib.* = try fake.FakeLibrary.init(alloc, .{
        .model = .tl2000,
        .slots = &.{ "T1", null, "", "T4" },
    });
    defer fake_lib.deinit();

    var lib = try Library.init(alloc, fake_lib.changerTransport());
    defer lib.deinit();

    {
        var inv = try lib.inventory(alloc);
        defer inv.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 4), inv.slots.len);
        try std.testing.expect(inv.loaded_slot == null);

        try std.testing.expectEqual(@as(u32, 1), inv.slots[0].slot);
        try std.testing.expect(inv.slots[0].present);
        try std.testing.expectEqualStrings("T1", inv.slots[0].barcode.?);

        try std.testing.expectEqual(@as(u32, 2), inv.slots[1].slot);
        try std.testing.expect(!inv.slots[1].present);
        try std.testing.expect(inv.slots[1].barcode == null);

        try std.testing.expectEqual(@as(u32, 3), inv.slots[2].slot);
        try std.testing.expect(inv.slots[2].present);
        try std.testing.expect(inv.slots[2].barcode == null);

        try std.testing.expectEqual(@as(u32, 4), inv.slots[3].slot);
        try std.testing.expect(inv.slots[3].present);
        try std.testing.expectEqualStrings("T4", inv.slots[3].barcode.?);
    }

    try lib.load(1);
    try std.testing.expectEqual(@as(?u32, 1), fake_lib.loaded_slot);

    {
        var inv = try lib.inventory(alloc);
        defer inv.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 4), inv.slots.len);
        try std.testing.expectEqual(@as(?u32, 1), inv.loaded_slot);
        try std.testing.expect(inv.slots[0].present);
        try std.testing.expectEqualStrings("T1", inv.slots[0].barcode.?);
    }

    try lib.unload();
    try std.testing.expect(fake_lib.loaded_slot == null);

    {
        var inv = try lib.inventory(alloc);
        defer inv.deinit(alloc);
        try std.testing.expect(inv.loaded_slot == null);
        try std.testing.expect(inv.slots[0].present);
        try std.testing.expectEqualStrings("T1", inv.slots[0].barcode.?);
    }

    try std.testing.expectError(error.InvalidSlot, lib.load(0));
    try std.testing.expectError(error.InvalidSlot, lib.load(99));
    try std.testing.expectError(error.SlotEmpty, lib.load(2));
    try lib.load(1);
    try std.testing.expectEqual(@as(?u32, 1), fake_lib.loaded_slot);
    try std.testing.expectError(error.DriveOccupied, lib.load(4));
    try lib.unload();
    try std.testing.expect(fake_lib.loaded_slot == null);
    try std.testing.expectError(error.DriveEmpty, lib.unload());
}

test "scsi library: profiles, io element exclusion, and changer error mapping" {
    const alloc = std.testing.allocator;

    // HPE StoreEver 1/8 G2: mailslot must not appear as a storage slot.
    {
        const fake_lib = try alloc.create(fake.FakeLibrary);
        defer alloc.destroy(fake_lib);
        fake_lib.* = try fake.FakeLibrary.init(alloc, .{
            .model = .storeever_1_8_g2,
            .slots = &.{ "A", "B" },
        });
        defer fake_lib.deinit();

        var lib = try Library.init(alloc, fake_lib.changerTransport());
        defer lib.deinit();
        try std.testing.expectEqual(profile.LibraryModel.storeever_1_8_g2, lib.profile.model);

        var inv = try lib.inventory(alloc);
        defer inv.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 2), inv.slots.len);
        try std.testing.expectEqualStrings("A", inv.slots[0].barcode.?);
        try std.testing.expectEqualStrings("B", inv.slots[1].barcode.?);
    }

    // IBM TS3100: profile detection and load/unload.
    {
        const fake_lib = try alloc.create(fake.FakeLibrary);
        defer alloc.destroy(fake_lib);
        fake_lib.* = try fake.FakeLibrary.init(alloc, .{
            .model = .ts3100,
            .slots = &.{"X"},
        });
        defer fake_lib.deinit();

        var lib = try Library.init(alloc, fake_lib.changerTransport());
        defer lib.deinit();
        try std.testing.expectEqual(profile.LibraryModel.ts3100, lib.profile.model);

        var inv = try lib.inventory(alloc);
        defer inv.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), inv.slots.len);
        try std.testing.expectEqualStrings("X", inv.slots[0].barcode.?);

        try lib.load(1);
        try std.testing.expectEqual(@as(?u32, 1), fake_lib.loaded_slot);
        try lib.unload();
        try std.testing.expect(fake_lib.loaded_slot == null);
    }

    // Unsupported changer identity.
    {
        const fake_lib = try alloc.create(fake.FakeLibrary);
        defer alloc.destroy(fake_lib);
        fake_lib.* = try fake.FakeLibrary.init(alloc, .{
            .changer_vendor = "ACME",
            .changer_product = "BOX",
        });
        defer fake_lib.deinit();

        try std.testing.expectError(error.UnsupportedLibrary, Library.init(alloc, fake_lib.changerTransport()));
    }

    // Fault injection: MOVE MEDIUM and READ ELEMENT STATUS.
    {
        const fake_lib = try alloc.create(fake.FakeLibrary);
        defer alloc.destroy(fake_lib);
        fake_lib.* = try fake.FakeLibrary.init(alloc, .{
            .model = .tl2000,
            .slots = &.{"T1"},
        });
        defer fake_lib.deinit();

        var lib = try Library.init(alloc, fake_lib.changerTransport());
        defer lib.deinit();

        fake_lib.fail_next_move = true;
        try std.testing.expectError(error.LoadFailed, lib.load(1));
        try std.testing.expect(!fake_lib.fail_next_move);
        try std.testing.expect(fake_lib.loaded_slot == null);

        fake_lib.fail_next_read_element = true;
        try std.testing.expectError(error.ReadFailed, lib.inventory(alloc));
        try std.testing.expect(!fake_lib.fail_next_read_element);
    }
}

test "scsi library: mail-slot import and export move cartridges and report state" {
    const alloc = std.testing.allocator;

    const fake_lib = try alloc.create(fake.FakeLibrary);
    defer alloc.destroy(fake_lib);
    fake_lib.* = try fake.FakeLibrary.init(alloc, .{
        .model = .tl2000,
        .slots = &.{ "T1", null },
        .mail_slot = "M1",
    });
    defer fake_lib.deinit();

    var lib = try Library.init(alloc, fake_lib.changerTransport());
    defer lib.deinit();

    try lib.importCartridge(2);
    try std.testing.expect(fake_lib.slots[1].present);
    try std.testing.expectEqualStrings("M1", fake_lib.slots[1].barcode.?);
    try std.testing.expect(!fake_lib.io_present);
    try std.testing.expect(fake_lib.io_cartridge == null);
    try std.testing.expectEqual(@as(usize, 1), lib.io_addresses.len);
    try std.testing.expectEqual(fake_lib.addresses.io_element, lib.io_addresses[0]);
    {
        var inv = try lib.inventory(alloc);
        defer inv.deinit(alloc);
        try std.testing.expect(inv.slots[1].present);
        try std.testing.expectEqualStrings("M1", inv.slots[1].barcode.?);
    }

    try lib.exportCartridge(2);
    try std.testing.expect(!fake_lib.slots[1].present);
    try std.testing.expect(fake_lib.slots[1].barcode == null);
    try std.testing.expect(fake_lib.io_present);
    try std.testing.expectEqualStrings("M1", fake_lib.io_cartridge.?);
    {
        var inv = try lib.inventory(alloc);
        defer inv.deinit(alloc);
        try std.testing.expect(!inv.slots[1].present);
    }

    try std.testing.expectError(error.InvalidSlot, lib.importCartridge(0));
    try std.testing.expectError(error.InvalidSlot, lib.importCartridge(99));
    try std.testing.expectError(error.SlotEmpty, lib.exportCartridge(2));
}

test "scsi library: mail-slot error mapping" {
    const alloc = std.testing.allocator;

    // Empty mail slot: import reports MailSlotEmpty; export succeeds.
    {
        const fake_lib = try alloc.create(fake.FakeLibrary);
        defer alloc.destroy(fake_lib);
        fake_lib.* = try fake.FakeLibrary.init(alloc, .{
            .model = .tl2000,
            .slots = &.{"T1"},
            .mail_slot = null,
        });
        defer fake_lib.deinit();

        var lib = try Library.init(alloc, fake_lib.changerTransport());
        defer lib.deinit();

        try std.testing.expectError(error.MailSlotEmpty, lib.importCartridge(1));
        try std.testing.expect(fake_lib.slots[0].present);
        try std.testing.expect(!fake_lib.io_present);

        try lib.exportCartridge(1);
        try std.testing.expect(!fake_lib.slots[0].present);
        try std.testing.expect(fake_lib.io_present);
        try std.testing.expectEqualStrings("T1", fake_lib.io_cartridge.?);
    }

    // Full mail slot and occupied slot.
    {
        const fake_lib = try alloc.create(fake.FakeLibrary);
        defer alloc.destroy(fake_lib);
        fake_lib.* = try fake.FakeLibrary.init(alloc, .{
            .model = .tl2000,
            .slots = &.{"T1"},
            .mail_slot = "M1",
        });
        defer fake_lib.deinit();

        var lib = try Library.init(alloc, fake_lib.changerTransport());
        defer lib.deinit();

        try std.testing.expectError(error.MailSlotFull, lib.exportCartridge(1));
        try std.testing.expectError(error.SlotOccupied, lib.importCartridge(1));
    }

    // MOVE MEDIUM failure maps to MoveFailed.
    {
        const fake_lib = try alloc.create(fake.FakeLibrary);
        defer alloc.destroy(fake_lib);
        fake_lib.* = try fake.FakeLibrary.init(alloc, .{
            .model = .tl2000,
            .slots = &.{ "T1", null },
            .mail_slot = "M1",
        });
        defer fake_lib.deinit();

        var lib = try Library.init(alloc, fake_lib.changerTransport());
        defer lib.deinit();

        fake_lib.fail_next_move = true;
        try std.testing.expectError(error.MoveFailed, lib.importCartridge(2));
        try std.testing.expect(!fake_lib.fail_next_move);
        try std.testing.expect(fake_lib.io_present);
        try std.testing.expectEqualStrings("M1", fake_lib.io_cartridge.?);
        try std.testing.expect(!fake_lib.slots[1].present);
    }
}
