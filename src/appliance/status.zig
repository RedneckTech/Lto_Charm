const std = @import("std");
const tape_types = @import("../tape/types.zig");
const backend_mod = @import("../tape/backend.zig");
const Core = @import("../core.zig").Core;
const json = @import("json.zig");

pub const SlotStatus = struct {
    slot: u32,
    present: bool,
    barcode: ?[]u8,
    tape_state: ?tape_types.TapeState,
};

pub const TapeStatus = struct {
    id: u64,
    barcode: []u8,
    state: tape_types.TapeState,
    slot: ?u32,
    capacity_bytes: u64,
    used_bytes: u64,
    live_bytes: u64,
    dead_bytes: u64,
    next_seq: u64,
};

pub const JobStatus = struct {
    id: u64,
    kind: tape_types.JobKind,
    state: tape_types.JobState,
    target_id: ?u64,
    attempts: u32,
    last_error: ?[]u8,
};

pub const ErrorStatus = struct {
    job_id: u64,
    kind: tape_types.JobKind,
    last_error: []u8,
    updated_ns: i64,
};

pub const Status = struct {
    now_ns: i64,
    started_ns: i64,
    paused: bool,
    maintenance_interval_ms: u32,
    staging_used_bytes: u64,
    staging_capacity_bytes: u64,
    staging_high_watermark_bytes: u64,
    staging_low_watermark_bytes: u64,
    staging_used_percent: u32,
    loaded_slot: ?u32,
    loaded_barcode: ?[]u8,
    total_live_bytes: u64,
    total_dead_bytes: u64,
    total_used_bytes: u64,
    total_capacity_bytes: u64,
    usable_tapes: u32,
    slots: []SlotStatus,
    tapes: []TapeStatus,
    jobs_current: []JobStatus,
    errors: []ErrorStatus,

    pub fn deinit(self: *Status, allocator: std.mem.Allocator) void {
        for (self.slots) |slot| {
            if (slot.barcode) |barcode| allocator.free(barcode);
        }
        allocator.free(self.slots);
        if (self.loaded_barcode) |barcode| allocator.free(barcode);
        for (self.tapes) |tape| allocator.free(tape.barcode);
        allocator.free(self.tapes);
        for (self.jobs_current) |job| {
            if (job.last_error) |err_text| allocator.free(err_text);
        }
        allocator.free(self.jobs_current);
        for (self.errors) |err_status| allocator.free(err_status.last_error);
        allocator.free(self.errors);
    }
};

fn emptySlice(comptime T: type) []T {
    return @constCast(&[_]T{});
}

fn boolText(value: bool) []const u8 {
    return if (value) "true" else "false";
}

fn kindFromInt(value: i64) ?tape_types.JobKind {
    return switch (value) {
        1 => .recall,
        2 => .seal_pressure,
        3 => .seal_idle,
        4 => .reclaim,
        5 => .inventory,
        6 => .tape_init,
        else => null,
    };
}

fn jobStateFromInt(value: i64) ?tape_types.JobState {
    return switch (value) {
        1 => .pending,
        2 => .running,
        else => null,
    };
}

pub fn build(
    allocator: std.mem.Allocator,
    core: *Core,
    backend: backend_mod.TapeBackend,
    paused: bool,
    started_ns: i64,
    now_ns: i64,
    maintenance_interval_ms: u32,
    max_errors: usize,
) !Status {
    const staging_used = try core.stagingUsageBytes();
    const statfs = try core.statfs();
    const staging_capacity = std.math.mul(
        u64,
        statfs.blocks,
        @as(u64, statfs.bsize),
    ) catch std.math.maxInt(u64);
    const used_percent: u32 = if (staging_capacity == 0) 0 else blk: {
        const pct = (@as(u128, staging_used) * 100) / @as(u128, staging_capacity);
        break :blk @intCast(@min(pct, @as(u128, std.math.maxInt(u32))));
    };

    var status = Status{
        .now_ns = now_ns,
        .started_ns = started_ns,
        .paused = paused,
        .maintenance_interval_ms = maintenance_interval_ms,
        .staging_used_bytes = staging_used,
        .staging_capacity_bytes = staging_capacity,
        .staging_high_watermark_bytes = 0,
        .staging_low_watermark_bytes = 0,
        .staging_used_percent = used_percent,
        .loaded_slot = null,
        .loaded_barcode = null,
        .total_live_bytes = 0,
        .total_dead_bytes = 0,
        .total_used_bytes = 0,
        .total_capacity_bytes = 0,
        .usable_tapes = 0,
        .slots = emptySlice(SlotStatus),
        .tapes = emptySlice(TapeStatus),
        .jobs_current = emptySlice(JobStatus),
        .errors = emptySlice(ErrorStatus),
    };
    errdefer status.deinit(allocator);

    const engine = if (core.tape) |*e| e else return status;
    status.staging_high_watermark_bytes = engine.policy.staging_high_watermark_bytes;
    status.staging_low_watermark_bytes = engine.policy.staging_low_watermark_bytes;

    // Inventory snapshot.
    {
        var inv = try backend.inventory(allocator);
        defer inv.deinit(allocator);

        const slots = try allocator.alloc(SlotStatus, inv.slots.len);
        for (slots) |*slot| {
            slot.* = .{ .slot = 0, .present = false, .barcode = null, .tape_state = null };
        }
        status.slots = slots;
        for (inv.slots, 0..) |src, i| {
            const barcode: ?[]u8 = if (src.barcode) |b| try allocator.dupe(u8, b) else null;
            slots[i] = .{
                .slot = src.slot,
                .present = src.present,
                .barcode = barcode,
                .tape_state = null,
            };
        }
        status.loaded_slot = inv.loaded_slot;
        if (inv.loaded_slot) |loaded_slot| {
            for (slots) |slot| {
                if (slot.slot == loaded_slot) {
                    if (slot.barcode) |barcode| {
                        status.loaded_barcode = try allocator.dupe(u8, barcode);
                    }
                    break;
                }
            }
        }
    }

    // Tape catalog snapshot.
    {
        const infos = try core.listTapes(allocator);
        defer core.freeTapeInfos(allocator, infos);

        const tapes = try allocator.alloc(TapeStatus, infos.len);
        for (tapes) |*tape| {
            tape.* = .{
                .id = 0,
                .barcode = emptySlice(u8),
                .state = .unformatted,
                .slot = null,
                .capacity_bytes = 0,
                .used_bytes = 0,
                .live_bytes = 0,
                .dead_bytes = 0,
                .next_seq = 0,
            };
        }
        status.tapes = tapes;
        for (infos, 0..) |info, i| {
            const barcode = try allocator.dupe(u8, info.barcode);
            tapes[i] = .{
                .id = info.id,
                .barcode = barcode,
                .state = info.state,
                .slot = info.slot,
                .capacity_bytes = info.capacity_bytes,
                .used_bytes = info.used_bytes,
                .live_bytes = info.live_bytes,
                .dead_bytes = info.dead_bytes,
                .next_seq = info.next_seq,
            };
            status.total_capacity_bytes += info.capacity_bytes;
            status.total_used_bytes += info.used_bytes;
            status.total_live_bytes += info.live_bytes;
            status.total_dead_bytes += info.dead_bytes;
            if (info.state == .blank or info.state == .active) {
                status.usable_tapes += 1;
            }
        }
    }

    // Link inventory slots to their tape records.
    for (status.slots) |*slot| {
        const barcode = slot.barcode orelse continue;
        for (status.tapes) |tape| {
            if (std.mem.eql(u8, tape.barcode, barcode)) {
                slot.tape_state = tape.state;
                break;
            }
        }
    }

    // Current (pending/running) jobs.
    {
        var current_list: std.ArrayList(JobStatus) = .empty;
        errdefer {
            for (current_list.items) |job| {
                if (job.last_error) |err_text| allocator.free(err_text);
            }
            current_list.deinit(allocator);
        }

        var stmt = try core.index.db.prepare(
            \\SELECT id, kind, state, target_id, attempts, last_error
            \\FROM jobs
            \\WHERE state IN (1, 2)
            \\ORDER BY priority ASC, id ASC
        );
        defer stmt.finalize();

        while (try stmt.step()) {
            const kind = kindFromInt(stmt.columnInt64(1)) orelse continue;
            const state = jobStateFromInt(stmt.columnInt64(2)) orelse continue;
            const target_id: ?u64 = if (stmt.columnIsNull(3))
                null
            else
                @intCast(stmt.columnInt64(3));
            const attempts_i64 = stmt.columnInt64(4);
            const attempts: u32 = @intCast(@min(@max(attempts_i64, 0), @as(i64, std.math.maxInt(u32))));
            const last_error: ?[]u8 = if (stmt.columnIsNull(5))
                null
            else
                try allocator.dupe(u8, stmt.columnText(5));
            errdefer if (last_error) |err_text| allocator.free(err_text);

            try current_list.append(allocator, .{
                .id = @intCast(stmt.columnInt64(0)),
                .kind = kind,
                .state = state,
                .target_id = target_id,
                .attempts = attempts,
                .last_error = last_error,
            });
        }
        status.jobs_current = try current_list.toOwnedSlice(allocator);
    }

    // Recent failed jobs.
    {
        var errors_list: std.ArrayList(ErrorStatus) = .empty;
        errdefer {
            for (errors_list.items) |err_status| allocator.free(err_status.last_error);
            errors_list.deinit(allocator);
        }

        var stmt = try core.index.db.prepare(
            \\SELECT id, kind, last_error, updated_ns
            \\FROM jobs
            \\WHERE state = 4 AND last_error IS NOT NULL
            \\ORDER BY updated_ns DESC, id DESC
            \\LIMIT ?1
        );
        defer stmt.finalize();
        const limit: i64 = std.math.cast(i64, max_errors) orelse std.math.maxInt(i64);
        try stmt.bindInt64(1, limit);

        while (try stmt.step()) {
            const kind = kindFromInt(stmt.columnInt64(1)) orelse continue;
            const message = try allocator.dupe(u8, stmt.columnText(2));
            errdefer allocator.free(message);

            try errors_list.append(allocator, .{
                .job_id = @intCast(stmt.columnInt64(0)),
                .kind = kind,
                .last_error = message,
                .updated_ns = stmt.columnInt64(3),
            });
        }
        status.errors = try errors_list.toOwnedSlice(allocator);
    }

    return status;
}

fn appendJsonString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: ?[]const u8) !void {
    if (value) |str| {
        try json.appendQuoted(out, allocator, str);
    } else {
        try out.appendSlice(allocator, "null");
    }
}

fn appendJsonOptionalU64(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: ?u64) !void {
    if (value) |v| {
        try out.print(allocator, "{d}", .{v});
    } else {
        try out.appendSlice(allocator, "null");
    }
}

fn appendSlotJson(out: *std.ArrayList(u8), allocator: std.mem.Allocator, slot: *const SlotStatus) !void {
    try out.print(allocator, "{{\"slot\":{d},\"present\":{s},\"barcode\":", .{
        slot.slot,
        boolText(slot.present),
    });
    try appendJsonString(out, allocator, slot.barcode);
    try out.appendSlice(allocator, ",\"tape_state\":");
    if (slot.tape_state) |state| {
        try json.appendQuoted(out, allocator, @tagName(state));
    } else {
        try out.appendSlice(allocator, "null");
    }
    try out.append(allocator, '}');
}

fn appendTapeJson(out: *std.ArrayList(u8), allocator: std.mem.Allocator, tape: *const TapeStatus) !void {
    try out.print(allocator, "{{\"id\":{d},\"barcode\":", .{tape.id});
    try json.appendQuoted(out, allocator, tape.barcode);
    try out.appendSlice(allocator, ",\"state\":");
    try json.appendQuoted(out, allocator, @tagName(tape.state));
    try out.appendSlice(allocator, ",\"slot\":");
    if (tape.slot) |slot| {
        try out.print(allocator, "{d}", .{slot});
    } else {
        try out.appendSlice(allocator, "null");
    }
    try out.print(
        allocator,
        ",\"capacity_bytes\":{d},\"used_bytes\":{d},\"live_bytes\":{d},\"dead_bytes\":{d},\"next_seq\":{d}}}",
        .{
            tape.capacity_bytes,
            tape.used_bytes,
            tape.live_bytes,
            tape.dead_bytes,
            tape.next_seq,
        },
    );
}

fn appendJobJson(out: *std.ArrayList(u8), allocator: std.mem.Allocator, job: *const JobStatus) !void {
    try out.print(allocator, "{{\"id\":{d},\"kind\":", .{job.id});
    try json.appendQuoted(out, allocator, @tagName(job.kind));
    try out.appendSlice(allocator, ",\"state\":");
    try json.appendQuoted(out, allocator, @tagName(job.state));
    try out.appendSlice(allocator, ",\"target_id\":");
    try appendJsonOptionalU64(out, allocator, job.target_id);
    try out.print(allocator, ",\"attempts\":{d},\"last_error\":", .{job.attempts});
    try appendJsonString(out, allocator, job.last_error);
    try out.append(allocator, '}');
}

fn appendErrorJson(out: *std.ArrayList(u8), allocator: std.mem.Allocator, err_status: *const ErrorStatus) !void {
    try out.print(allocator, "{{\"job_id\":{d},\"kind\":", .{err_status.job_id});
    try json.appendQuoted(out, allocator, @tagName(err_status.kind));
    try out.appendSlice(allocator, ",\"last_error\":");
    try json.appendQuoted(out, allocator, err_status.last_error);
    try out.print(allocator, ",\"updated_ns\":{d}}}", .{err_status.updated_ns});
}

pub fn renderJson(allocator: std.mem.Allocator, s: *const Status) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.print(
        allocator,
        "{{\"ok\":true,\"now_ns\":{d},\"started_ns\":{d},\"paused\":{s},\"maintenance_interval_ms\":{d}," ++
            "\"staging\":{{\"used_bytes\":{d},\"capacity_bytes\":{d},\"high_watermark_bytes\":{d},\"low_watermark_bytes\":{d},\"used_percent\":{d}}}," ++
            "\"drive\":{{\"loaded_slot\":",
        .{
            s.now_ns,
            s.started_ns,
            boolText(s.paused),
            s.maintenance_interval_ms,
            s.staging_used_bytes,
            s.staging_capacity_bytes,
            s.staging_high_watermark_bytes,
            s.staging_low_watermark_bytes,
            s.staging_used_percent,
        },
    );
    if (s.loaded_slot) |slot| {
        try out.print(allocator, "{d}", .{slot});
    } else {
        try out.appendSlice(allocator, "null");
    }
    try out.appendSlice(allocator, ",\"loaded_barcode\":");
    try appendJsonString(&out, allocator, s.loaded_barcode);
    try out.print(
        allocator,
        "}},\"capacity\":{{\"live_bytes\":{d},\"dead_bytes\":{d},\"used_bytes\":{d},\"capacity_bytes\":{d},\"usable_tapes\":{d}}},\"slots\":[",
        .{
            s.total_live_bytes,
            s.total_dead_bytes,
            s.total_used_bytes,
            s.total_capacity_bytes,
            s.usable_tapes,
        },
    );
    for (s.slots, 0..) |*slot, i| {
        if (i > 0) try out.append(allocator, ',');
        try appendSlotJson(&out, allocator, slot);
    }
    try out.appendSlice(allocator, "],\"tapes\":[");
    for (s.tapes, 0..) |*tape, i| {
        if (i > 0) try out.append(allocator, ',');
        try appendTapeJson(&out, allocator, tape);
    }
    try out.appendSlice(allocator, "],\"jobs\":{");
    var pending: u64 = 0;
    var running: u64 = 0;
    for (s.jobs_current) |job| {
        switch (job.state) {
            .pending => pending += 1,
            .running => running += 1,
            else => {},
        }
    }
    try out.print(allocator, "\"pending\":{d},\"running\":{d},\"current\":[", .{ pending, running });
    for (s.jobs_current, 0..) |*job, i| {
        if (i > 0) try out.append(allocator, ',');
        try appendJobJson(&out, allocator, job);
    }
    try out.appendSlice(allocator, "]},\"errors\":[");
    for (s.errors, 0..) |*err_status, i| {
        if (i > 0) try out.append(allocator, ',');
        try appendErrorJson(&out, allocator, err_status);
    }
    try out.appendSlice(allocator, "]}");
    return try out.toOwnedSlice(allocator);
}

pub fn renderInventoryJson(allocator: std.mem.Allocator, s: *const Status) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "{\"ok\":true,\"slots\":[");
    for (s.slots, 0..) |*slot, i| {
        if (i > 0) try out.append(allocator, ',');
        try appendSlotJson(&out, allocator, slot);
    }
    try out.appendSlice(allocator, "]}");
    return try out.toOwnedSlice(allocator);
}

pub fn renderTapesJson(allocator: std.mem.Allocator, s: *const Status) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "{\"ok\":true,\"tapes\":[");
    for (s.tapes, 0..) |*tape, i| {
        if (i > 0) try out.append(allocator, ',');
        try appendTapeJson(&out, allocator, tape);
    }
    try out.appendSlice(allocator, "]}");
    return try out.toOwnedSlice(allocator);
}

fn appendLine(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    first: *bool,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    if (!first.*) try out.append(allocator, '\n');
    first.* = false;
    try out.print(allocator, fmt, args);
}

fn appendSlotText(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    first: *bool,
    slot: *const SlotStatus,
) !void {
    const barcode = slot.barcode orelse "-";
    const state: []const u8 = if (slot.tape_state) |st| @tagName(st) else "-";
    try appendLine(
        out,
        allocator,
        first,
        "  slot={d} present={s} barcode={s} tape_state={s}",
        .{ slot.slot, boolText(slot.present), barcode, state },
    );
}

fn appendTapeText(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    first: *bool,
    tape: *const TapeStatus,
) !void {
    if (tape.slot) |slot| {
        try appendLine(
            out,
            allocator,
            first,
            "  id={d} barcode={s} state={s} slot={d} capacity_bytes={d} used_bytes={d} live_bytes={d} dead_bytes={d} next_seq={d}",
            .{
                tape.id,
                tape.barcode,
                @tagName(tape.state),
                slot,
                tape.capacity_bytes,
                tape.used_bytes,
                tape.live_bytes,
                tape.dead_bytes,
                tape.next_seq,
            },
        );
    } else {
        try appendLine(
            out,
            allocator,
            first,
            "  id={d} barcode={s} state={s} slot=- capacity_bytes={d} used_bytes={d} live_bytes={d} dead_bytes={d} next_seq={d}",
            .{
                tape.id,
                tape.barcode,
                @tagName(tape.state),
                tape.capacity_bytes,
                tape.used_bytes,
                tape.live_bytes,
                tape.dead_bytes,
                tape.next_seq,
            },
        );
    }
}

pub fn renderText(allocator: std.mem.Allocator, s: *const Status) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var first = true;

    const uptime_seconds: i64 = blk: {
        const diff: i128 = @as(i128, s.now_ns) - @as(i128, s.started_ns);
        if (diff <= 0) break :blk 0;
        break :blk @intCast(@divTrunc(diff, 1_000_000_000));
    };

    try appendLine(
        &out,
        allocator,
        &first,
        "daemon: ok paused={s} uptime_seconds={d} maintenance_interval_ms={d}",
        .{ boolText(s.paused), uptime_seconds, s.maintenance_interval_ms },
    );
    try appendLine(
        &out,
        allocator,
        &first,
        "staging: used_bytes={d} capacity_bytes={d} high_watermark_bytes={d} low_watermark_bytes={d} used_percent={d}",
        .{
            s.staging_used_bytes,
            s.staging_capacity_bytes,
            s.staging_high_watermark_bytes,
            s.staging_low_watermark_bytes,
            s.staging_used_percent,
        },
    );
    if (s.loaded_slot) |slot| {
        const barcode = s.loaded_barcode orelse "-";
        try appendLine(&out, allocator, &first, "drive: slot={d} tape={s}", .{ slot, barcode });
    } else {
        try appendLine(&out, allocator, &first, "drive: empty", .{});
    }
    try appendLine(
        &out,
        allocator,
        &first,
        "capacity: live_bytes={d} dead_bytes={d} used_bytes={d} capacity_bytes={d} usable_tapes={d}",
        .{
            s.total_live_bytes,
            s.total_dead_bytes,
            s.total_used_bytes,
            s.total_capacity_bytes,
            s.usable_tapes,
        },
    );
    try appendLine(&out, allocator, &first, "slots: {d}", .{s.slots.len});
    for (s.slots) |*slot| try appendSlotText(&out, allocator, &first, slot);
    try appendLine(&out, allocator, &first, "tapes: {d}", .{s.tapes.len});
    for (s.tapes) |*tape| try appendTapeText(&out, allocator, &first, tape);

    var pending: u64 = 0;
    var running: u64 = 0;
    for (s.jobs_current) |job| {
        switch (job.state) {
            .pending => pending += 1,
            .running => running += 1,
            else => {},
        }
    }
    try appendLine(&out, allocator, &first, "jobs: pending={d} running={d}", .{ pending, running });
    for (s.jobs_current) |job| {
        const last_err = job.last_error orelse "-";
        if (job.target_id) |target| {
            try appendLine(
                &out,
                allocator,
                &first,
                "  job id={d} kind={s} state={s} target={d} attempts={d} last_error={s}",
                .{ job.id, @tagName(job.kind), @tagName(job.state), target, job.attempts, last_err },
            );
        } else {
            try appendLine(
                &out,
                allocator,
                &first,
                "  job id={d} kind={s} state={s} target=- attempts={d} last_error={s}",
                .{ job.id, @tagName(job.kind), @tagName(job.state), job.attempts, last_err },
            );
        }
    }
    try appendLine(&out, allocator, &first, "errors: {d}", .{s.errors.len});
    for (s.errors) |err_status| {
        try appendLine(
            &out,
            allocator,
            &first,
            "  job_id={d} kind={s} last_error={s} updated_ns={d}",
            .{ err_status.job_id, @tagName(err_status.kind), err_status.last_error, err_status.updated_ns },
        );
    }
    return try out.toOwnedSlice(allocator);
}

pub fn renderInventoryText(allocator: std.mem.Allocator, s: *const Status) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var first = true;

    try appendLine(&out, allocator, &first, "slots: {d}", .{s.slots.len});
    for (s.slots) |*slot| try appendSlotText(&out, allocator, &first, slot);
    return try out.toOwnedSlice(allocator);
}

pub fn renderTapesText(allocator: std.mem.Allocator, s: *const Status) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var first = true;

    try appendLine(&out, allocator, &first, "tapes: {d}", .{s.tapes.len});
    for (s.tapes) |*tape| try appendTapeText(&out, allocator, &first, tape);
    return try out.toOwnedSlice(allocator);
}

const test_support = @import("../test_support.zig");
const TapePolicy = @import("../tape/engine.zig").TapePolicy;
const ROOT_ID = @import("../types.zig").ROOT_ID;

test "appliance status: builds snapshot from emulator Core and renders JSON/text" {
    const alloc = std.testing.allocator;
    const slots = [_]?[]const u8{ "T1", "T2" };
    const policy = TapePolicy{
        .staging_high_watermark_bytes = 4 * 1024 * 1024,
        .staging_low_watermark_bytes = 1024 * 1024,
    };
    var env = try test_support.TapeEnv.init(1_000, &slots, 8 * 1024 * 1024, policy);
    defer env.deinit();

    try env.core.initializeTape("T1", 1_000);

    const f = try env.core.createFile(ROOT_ID, "f", 0o644, 1000, 1000, 1_500);
    var data: [100]u8 = undefined;
    @memset(&data, 'x');
    _ = try env.core.writeFile(f.id, 0, &data, 1_500);
    const staging_used = try env.core.stagingUsageBytes();
    try std.testing.expectEqual(@as(u64, 100), staging_used);

    _ = try env.core.requestJob(.tape_init, 99999, 1_600);
    try std.testing.expectError(error.TapeNotFound, env.core.runPendingJobs(1_600, 10));

    const recall_id = try env.core.requestJob(.recall, 99999, 1_700);

    var status = try build(alloc, &env.core, env.emulator.backend(), false, 1_000, 2_000, 5_000, 5);
    defer status.deinit(alloc);

    try std.testing.expectEqual(@as(u64, 100), status.staging_used_bytes);
    try std.testing.expectEqual(@as(u64, 4 * 1024 * 1024), status.staging_high_watermark_bytes);
    try std.testing.expectEqual(@as(u64, 1024 * 1024), status.staging_low_watermark_bytes);
    const statfs = try env.core.statfs();
    const expected_capacity: u64 = statfs.blocks * @as(u64, statfs.bsize);
    try std.testing.expectEqual(expected_capacity, status.staging_capacity_bytes);

    try std.testing.expectEqual(@as(?u32, 1), status.loaded_slot);
    try std.testing.expectEqualStrings("T1", status.loaded_barcode.?);

    try std.testing.expectEqual(@as(usize, 2), status.slots.len);
    try std.testing.expectEqual(@as(u32, 1), status.slots[0].slot);
    try std.testing.expect(status.slots[0].present);
    try std.testing.expectEqualStrings("T1", status.slots[0].barcode.?);
    try std.testing.expectEqual(tape_types.TapeState.blank, status.slots[0].tape_state.?);
    try std.testing.expectEqual(@as(u32, 2), status.slots[1].slot);
    try std.testing.expect(status.slots[1].present);
    try std.testing.expectEqualStrings("T2", status.slots[1].barcode.?);
    try std.testing.expectEqual(tape_types.TapeState.unformatted, status.slots[1].tape_state.?);

    try std.testing.expectEqual(@as(usize, 2), status.tapes.len);
    try std.testing.expectEqualStrings("T1", status.tapes[0].barcode);
    try std.testing.expectEqual(tape_types.TapeState.blank, status.tapes[0].state);
    try std.testing.expectEqual(@as(u64, 8 * 1024 * 1024), status.tapes[0].capacity_bytes);
    try std.testing.expectEqualStrings("T2", status.tapes[1].barcode);
    try std.testing.expectEqual(tape_types.TapeState.unformatted, status.tapes[1].state);
    try std.testing.expectEqual(@as(u64, 0), status.tapes[1].capacity_bytes);
    try std.testing.expectEqual(@as(u32, 1), status.usable_tapes);
    try std.testing.expectEqual(@as(u64, 8 * 1024 * 1024), status.total_capacity_bytes);
    try std.testing.expectEqual(@as(u64, 0), status.total_used_bytes);

    try std.testing.expectEqual(@as(usize, 1), status.jobs_current.len);
    try std.testing.expectEqual(recall_id, status.jobs_current[0].id);
    try std.testing.expectEqual(tape_types.JobKind.recall, status.jobs_current[0].kind);
    try std.testing.expectEqual(tape_types.JobState.pending, status.jobs_current[0].state);
    try std.testing.expectEqual(@as(?u64, 99999), status.jobs_current[0].target_id);
    try std.testing.expectEqual(@as(u32, 0), status.jobs_current[0].attempts);
    try std.testing.expect(status.jobs_current[0].last_error == null);

    try std.testing.expectEqual(@as(usize, 1), status.errors.len);
    try std.testing.expectEqual(tape_types.JobKind.tape_init, status.errors[0].kind);
    try std.testing.expectEqualStrings("TapeNotFound", status.errors[0].last_error);
    try std.testing.expectEqual(@as(i64, 1_600), status.errors[0].updated_ns);
    try std.testing.expect(status.errors[0].job_id > 0);

    const json_out = try renderJson(alloc, &status);
    defer alloc.free(json_out);
    try std.testing.expect(std.mem.indexOf(u8, json_out, "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_out, "\"paused\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_out, "\"loaded_slot\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_out, "\"loaded_barcode\":\"T1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_out, "\"tape_state\":\"blank\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_out, "\"usable_tapes\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_out, "\"pending\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_out, "\"last_error\":\"TapeNotFound\"") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, json_out, '\n') == null);

    const text = try renderText(alloc, &status);
    defer alloc.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "daemon: ok paused=false uptime_seconds=0 maintenance_interval_ms=5000") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "staging: used_bytes=100 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "drive: slot=1 tape=T1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "capacity: live_bytes=0 dead_bytes=0 used_bytes=0 capacity_bytes=8388608 usable_tapes=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "slots: 2") != null);
    const job_line = try std.fmt.allocPrint(alloc, "job id={d} kind=recall state=pending target=99999", .{recall_id});
    defer alloc.free(job_line);
    try std.testing.expect(std.mem.indexOf(u8, text, job_line) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "errors: 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "tape_init") != null);
    try std.testing.expect(!std.mem.endsWith(u8, text, "\n"));

    const inv_json = try renderInventoryJson(alloc, &status);
    defer alloc.free(inv_json);
    try std.testing.expect(std.mem.indexOf(u8, inv_json, "{\"ok\":true,\"slots\":[") != null);
    try std.testing.expect(std.mem.indexOf(u8, inv_json, "\"barcode\":\"T1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, inv_json, "\"tape_state\":\"blank\"") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, inv_json, '\n') == null);

    const inv_text = try renderInventoryText(alloc, &status);
    defer alloc.free(inv_text);
    try std.testing.expect(std.mem.indexOf(u8, inv_text, "slots: 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, inv_text, "slot=1 present=true barcode=T1 tape_state=blank") != null);
    try std.testing.expect(!std.mem.endsWith(u8, inv_text, "\n"));

    const tapes_json = try renderTapesJson(alloc, &status);
    defer alloc.free(tapes_json);
    try std.testing.expect(std.mem.indexOf(u8, tapes_json, "{\"ok\":true,\"tapes\":[") != null);
    try std.testing.expect(std.mem.indexOf(u8, tapes_json, "\"barcode\":\"T1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, tapes_json, "\"capacity_bytes\":8388608") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, tapes_json, '\n') == null);

    const tapes_text = try renderTapesText(alloc, &status);
    defer alloc.free(tapes_text);
    try std.testing.expect(std.mem.indexOf(u8, tapes_text, "tapes: 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, tapes_text, "barcode=T1 state=blank") != null);
    try std.testing.expect(std.mem.indexOf(u8, tapes_text, "capacity_bytes=8388608") != null);
    try std.testing.expect(!std.mem.endsWith(u8, tapes_text, "\n"));
}
