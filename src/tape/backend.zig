const std = @import("std");

pub const Error = error{
    InvalidSlot,
    SlotEmpty,
    DriveOccupied,
    DriveEmpty,
    TapeFull,
    RecordNotFound,
    CorruptRecord,
    LoadFailed,
    UnloadFailed,
    EraseFailed,
    WriteFailed,
    ReadFailed,
    SyncFailed,
};

pub const SlotStatus = struct { slot: u32, present: bool, barcode: ?[]u8 };

pub const Inventory = struct {
    slots: []SlotStatus,
    loaded_slot: ?u32,

    pub fn deinit(self: *Inventory, allocator: std.mem.Allocator) void {
        for (self.slots) |slot| {
            if (slot.barcode) |barcode| allocator.free(barcode);
        }
        allocator.free(self.slots);
    }
};

pub const TapeBackend = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        inventory: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error!Inventory,
        load: *const fn (ctx: *anyopaque, slot: u32) Error!void,
        unload: *const fn (ctx: *anyopaque) Error!void,
        erase: *const fn (ctx: *anyopaque) Error!void,
        writeRecord: *const fn (ctx: *anyopaque, bytes: []const u8) Error!u64,
        readRecordAt: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, offset: u64) Error![]u8,
        capacityBytes: *const fn (ctx: *anyopaque) Error!u64,
        remainingBytes: *const fn (ctx: *anyopaque) Error!u64,
        sync: *const fn (ctx: *anyopaque) Error!void,
    };

    pub fn inventory(self: TapeBackend, allocator: std.mem.Allocator) Error!Inventory {
        return self.vtable.inventory(self.ctx, allocator);
    }

    pub fn load(self: TapeBackend, slot: u32) Error!void {
        return self.vtable.load(self.ctx, slot);
    }

    pub fn unload(self: TapeBackend) Error!void {
        return self.vtable.unload(self.ctx);
    }

    pub fn erase(self: TapeBackend) Error!void {
        return self.vtable.erase(self.ctx);
    }

    /// Appends one record and returns the byte offset of its length prefix.
    pub fn writeRecord(self: TapeBackend, bytes: []const u8) Error!u64 {
        return self.vtable.writeRecord(self.ctx, bytes);
    }

    /// Reads the record starting at `offset`. Caller owns the returned slice.
    pub fn readRecordAt(self: TapeBackend, allocator: std.mem.Allocator, offset: u64) Error![]u8 {
        return self.vtable.readRecordAt(self.ctx, allocator, offset);
    }

    pub fn capacityBytes(self: TapeBackend) Error!u64 {
        return self.vtable.capacityBytes(self.ctx);
    }

    pub fn remainingBytes(self: TapeBackend) Error!u64 {
        return self.vtable.remainingBytes(self.ctx);
    }

    /// Flushes any buffered writes for the currently loaded cartridge and
    /// makes them durable before the caller changes media or commits records.
    pub fn sync(self: TapeBackend) Error!void {
        return self.vtable.sync(self.ctx);
    }
};
