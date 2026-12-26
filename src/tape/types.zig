const std = @import("std");

pub const TapeState = enum(u8) {
    unformatted = 1,
    blank = 2,
    active = 3,
    full = 4,
    needs_reclaim = 5,
    reclaiming = 6,
    missing = 7,
    foreign = 8,
    bad = 9,
};

pub const JobKind = enum(u8) {
    recall = 1,
    seal_pressure = 2,
    seal_idle = 3,
    reclaim = 4,
    inventory = 5,
    tape_init = 6,
};

pub const JobState = enum(u8) { pending = 1, running = 2, done = 3, failed = 4 };

pub const SealMode = enum { pressure, idle };

pub const TapeInfo = struct {
    id: u64,
    barcode: []u8, // owned by the slice; free with freeTapeInfos
    tape_uuid: ?[16]u8,
    state: TapeState,
    capacity_bytes: u64,
    used_bytes: u64,
    live_bytes: u64,
    dead_bytes: u64,
    slot: ?u32,
    next_seq: u64,
    state_before_missing: ?TapeState,
    created_ns: i64,
    updated_ns: i64,
};

pub fn freeTapeInfos(allocator: std.mem.Allocator, infos: []TapeInfo) void {
    for (infos) |info| allocator.free(info.barcode);
    allocator.free(infos);
}

test "tape types: enum backing values match schema" {
    try std.testing.expectEqual(@as(u8, 2), @backingInt(TapeState.blank));
    try std.testing.expectEqual(@as(u8, 9), @backingInt(TapeState.bad));
    try std.testing.expectEqual(@as(u8, 1), @backingInt(JobKind.recall));
    try std.testing.expectEqual(@as(u8, 4), @backingInt(JobState.failed));
}
