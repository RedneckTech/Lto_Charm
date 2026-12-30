const std = @import("std");
const types = @import("types.zig");
const Index = @import("../index.zig").Index;
const test_support = @import("../test_support.zig");

pub const Job = struct {
    id: u64,
    kind: types.JobKind,
    priority: i64,
    state: types.JobState,
    target_id: ?u64,
    attempts: u32,
};

pub const Error = error{ JobNotFound, InvalidState };

pub fn priorityFor(kind: types.JobKind) i64 {
    return switch (kind) {
        .recall => 10,
        .seal_pressure => 20,
        .seal_idle => 30,
        .reclaim => 40,
        .inventory, .tape_init => 50,
    };
}

pub fn enqueue(idx: *Index, kind: types.JobKind, target_id: ?u64, now_ns: i64) !u64 {
    const db = &idx.db;
    const kind_int: i64 = @intCast(@backingInt(kind));

    // Existing pending or running job with the same kind and NULL-safe target.
    {
        var find = try db.prepare(
            \\SELECT id FROM jobs
            \\WHERE kind = ?1 AND state IN (1, 2)
            \\  AND ((target_id = ?2) OR (target_id IS NULL AND ?2 IS NULL))
            \\ORDER BY id ASC LIMIT 1
        );
        defer find.finalize();

        try find.bindInt64(1, kind_int);
        if (target_id) |tid| {
            try find.bindInt64(2, @intCast(tid));
        } else {
            try find.bindNull(2);
        }
        if (try find.step()) {
            return @intCast(find.columnInt64(0));
        }
    }

    {
        var insert = try db.prepare(
            \\INSERT INTO jobs (
            \\    kind, priority, state, target_id, attempts, last_error, created_ns, updated_ns
            \\) VALUES (?1, ?2, 1, ?3, 0, NULL, ?4, ?4)
        );
        defer insert.finalize();

        try insert.bindInt64(1, kind_int);
        try insert.bindInt64(2, priorityFor(kind));
        if (target_id) |tid| {
            try insert.bindInt64(3, @intCast(tid));
        } else {
            try insert.bindNull(3);
        }
        try insert.bindInt64(4, now_ns);
        if (try insert.step()) return error.Sqlite;
    }

    return @intCast(db.lastInsertRowid());
}

pub fn takeNext(idx: *Index, now_ns: i64) !?Job {
    const db = &idx.db;
    try db.begin();
    errdefer db.rollback();

    var found: ?Job = null;
    {
        var select = try db.prepare(
            \\SELECT id, kind, priority, state, target_id, attempts
            \\FROM jobs
            \\WHERE state = 1
            \\ORDER BY priority ASC, id ASC
            \\LIMIT 1
        );
        defer select.finalize();

        if (try select.step()) {
            const target_id: ?u64 = if (select.columnIsNull(4)) null else @intCast(select.columnInt64(4));
            found = Job{
                .id = @intCast(select.columnInt64(0)),
                .kind = @fromBackingInt(@as(u8, @intCast(select.columnInt64(1)))),
                .priority = select.columnInt64(2),
                .state = @fromBackingInt(@as(u8, @intCast(select.columnInt64(3)))),
                .target_id = target_id,
                .attempts = @intCast(select.columnInt64(5)),
            };
        }
    }

    const job = found orelse {
        try db.commit();
        return null;
    };

    {
        var update = try db.prepare(
            "UPDATE jobs SET state = 2, attempts = attempts + 1, updated_ns = ?2 WHERE id = ?1",
        );
        defer update.finalize();

        try update.bindInt64(1, @intCast(job.id));
        try update.bindInt64(2, now_ns);
        if (try update.step()) return error.Sqlite;
        if (db.changes() != 1) return error.JobNotFound;
    }

    try db.commit();

    return Job{
        .id = job.id,
        .kind = job.kind,
        .priority = job.priority,
        .state = .running,
        .target_id = job.target_id,
        .attempts = job.attempts + 1,
    };
}

pub fn complete(idx: *Index, job_id: u64, now_ns: i64) !void {
    const db = &idx.db;
    var stmt = try db.prepare(
        "UPDATE jobs SET state = 3, last_error = NULL, updated_ns = ?2 WHERE id = ?1",
    );
    defer stmt.finalize();

    try stmt.bindInt64(1, @intCast(job_id));
    try stmt.bindInt64(2, now_ns);
    if (try stmt.step()) return error.Sqlite;
    if (db.changes() != 1) return error.JobNotFound;
}

pub fn fail(idx: *Index, job_id: u64, now_ns: i64, message: []const u8) !void {
    const db = &idx.db;
    var stmt = try db.prepare(
        "UPDATE jobs SET state = 4, last_error = ?3, updated_ns = ?2 WHERE id = ?1",
    );
    defer stmt.finalize();

    try stmt.bindInt64(1, @intCast(job_id));
    try stmt.bindInt64(2, now_ns);
    try stmt.bindText(3, message);
    if (try stmt.step()) return error.Sqlite;
    if (db.changes() != 1) return error.JobNotFound;
}

pub fn getState(idx: *Index, job_id: u64) !types.JobState {
    const db = &idx.db;
    var stmt = try db.prepare("SELECT state FROM jobs WHERE id = ?1");
    defer stmt.finalize();

    try stmt.bindInt64(1, @intCast(job_id));
    if (!try stmt.step()) return error.JobNotFound;
    return @fromBackingInt(@as(u8, @intCast(stmt.columnInt64(0))));
}

pub fn pendingCount(idx: *Index) !usize {
    const db = &idx.db;
    var stmt = try db.prepare("SELECT COUNT(*) FROM jobs WHERE state = 1");
    defer stmt.finalize();

    if (!try stmt.step()) return error.Sqlite;
    return @intCast(stmt.columnInt64(0));
}

/// Cancels a pending or running job so it cannot execute after a caller has
/// already reported failure to its client.
pub fn cancelPending(idx: *Index, job_id: u64, now_ns: i64, message: []const u8) !void {
    var stmt = try idx.db.prepare(
        "UPDATE jobs SET state = 4, last_error = ?3, updated_ns = ?2 WHERE id = ?1 AND state IN (1, 2)",
    );
    defer stmt.finalize();
    try stmt.bindInt64(1, @intCast(job_id));
    try stmt.bindInt64(2, now_ns);
    try stmt.bindText(3, message);
    if (try stmt.step()) return error.Sqlite;
}

pub fn recoverInterrupted(idx: *Index, now_ns: i64) !usize {
    const db = &idx.db;
    try db.begin();
    errdefer db.rollback();

    var changed: i64 = 0;
    // Never blindly replay interrupted destructive jobs. Pending or running
    // tape init/reclaim work is failed closed; operators can reissue it, and
    // reclaim cleanup is resumed separately by TapeEngine.recoverReclaiming.
    {
        var stmt = try db.prepare(
            \\UPDATE jobs
            \\SET state = 4, last_error = 'Interrupted', updated_ns = ?1
            \\WHERE state IN (1, 2) AND kind IN (?2, ?3)
        );
        defer stmt.finalize();
        try stmt.bindInt64(1, now_ns);
        try stmt.bindInt64(2, @intCast(@backingInt(types.JobKind.reclaim)));
        try stmt.bindInt64(3, @intCast(@backingInt(types.JobKind.tape_init)));
        if (try stmt.step()) return error.Sqlite;
        changed = db.changes();
    }
    {
        var stmt = try db.prepare("UPDATE jobs SET state = 1, updated_ns = ?1 WHERE state = 2");
        defer stmt.finalize();

        try stmt.bindInt64(1, now_ns);
        if (try stmt.step()) return error.Sqlite;
        changed += db.changes();
    }

    try db.commit();
    return @intCast(changed);
}

test "jobs: priorities order recall, seal_pressure, seal_idle, reclaim, inventory/tape_init" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.tmpPath(alloc, &tmp, "jobs_priority.db");
    defer alloc.free(path);

    var idx = try Index.open(alloc, .{ .path = path, .now_ns = 1_000 });
    defer idx.close();

    // Enqueue in reverse priority order with distinct targets.
    const inventory_id = try enqueue(&idx, .inventory, 4, 1_000);
    const tape_init_id = try enqueue(&idx, .tape_init, 5, 1_000);
    _ = try enqueue(&idx, .reclaim, 3, 1_000);
    _ = try enqueue(&idx, .seal_idle, 6, 1_000);
    _ = try enqueue(&idx, .seal_pressure, 7, 1_000);
    _ = try enqueue(&idx, .recall, 8, 1_000);

    const expected = [_]types.JobKind{
        .recall,
        .seal_pressure,
        .seal_idle,
        .reclaim,
        .inventory, // tied at priority 50 with tape_init; FIFO by id
        .tape_init,
    };
    for (expected) |kind| {
        const job = (try takeNext(&idx, 2_000)) orelse return error.TestExpectedJob;
        try std.testing.expectEqual(kind, job.kind);
    }

    // inventory was enqueued before tape_init, so its id must be lower.
    try std.testing.expect(inventory_id < tape_init_id);

    try std.testing.expectEqual(@as(?Job, null), try takeNext(&idx, 2_000));
}

test "jobs: dedup pending/running same kind and target, new job after completion/failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.tmpPath(alloc, &tmp, "jobs_dedup.db");
    defer alloc.free(path);

    var idx = try Index.open(alloc, .{ .path = path, .now_ns = 1_000 });
    defer idx.close();

    const first = try enqueue(&idx, .recall, 5, 1_000);
    try std.testing.expectEqual(first, try enqueue(&idx, .recall, 5, 1_100));

    const other = try enqueue(&idx, .recall, 6, 1_200);
    try std.testing.expect(other != first);

    const null_a = try enqueue(&idx, .recall, null, 1_300);
    try std.testing.expectEqual(null_a, try enqueue(&idx, .recall, null, 1_400));

    // takeNext picks the lowest id (first), marking it running with attempts=1.
    const taken = (try takeNext(&idx, 1_500)) orelse return error.TestExpectedJob;
    try std.testing.expectEqual(first, taken.id);
    try std.testing.expectEqual(types.JobState.running, taken.state);
    try std.testing.expectEqual(@as(u32, 1), taken.attempts);
    try std.testing.expectEqual(@as(?u64, 5), taken.target_id);
    try std.testing.expectEqual(types.JobState.running, try getState(&idx, first));

    // Enqueueing the same kind+target while running returns the running id.
    try std.testing.expectEqual(first, try enqueue(&idx, .recall, 5, 1_600));

    // Completing allows a fresh job to be enqueued.
    try complete(&idx, first, 1_700);
    try std.testing.expectEqual(types.JobState.done, try getState(&idx, first));
    const after_done = try enqueue(&idx, .recall, 5, 1_800);
    try std.testing.expect(after_done != first);

    // Failing another job also allows a fresh job to be enqueued.
    const second = (try takeNext(&idx, 1_900)) orelse return error.TestExpectedJob;
    try std.testing.expectEqual(other, second.id);
    try fail(&idx, second.id, 2_000, "boom");
    try std.testing.expectEqual(types.JobState.failed, try getState(&idx, second.id));
    const after_fail = try enqueue(&idx, .recall, 6, 2_100);
    try std.testing.expect(after_fail != other);

    // Null-target dedup is NULL-safe in both directions.
    try std.testing.expect(after_fail != null_a);
    try std.testing.expect(after_fail != after_done);
    try std.testing.expectEqual(null_a, try enqueue(&idx, .recall, null, 2_200));
}

test "jobs: takeNext, complete, fail, getState, pendingCount" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.tmpPath(alloc, &tmp, "jobs_states.db");
    defer alloc.free(path);

    var idx = try Index.open(alloc, .{ .path = path, .now_ns = 1_000 });
    defer idx.close();

    try std.testing.expectEqual(@as(usize, 0), try pendingCount(&idx));
    try std.testing.expectEqual(@as(?Job, null), try takeNext(&idx, 1_000));

    try std.testing.expectError(error.JobNotFound, getState(&idx, 999));
    try std.testing.expectError(error.JobNotFound, complete(&idx, 999, 1_000));
    try std.testing.expectError(error.JobNotFound, fail(&idx, 999, 1_000, "missing"));

    const a = try enqueue(&idx, .seal_idle, 1, 1_000);
    const b = try enqueue(&idx, .inventory, 2, 1_000);
    try std.testing.expectEqual(@as(usize, 2), try pendingCount(&idx));
    try std.testing.expectEqual(types.JobState.pending, try getState(&idx, a));
    try std.testing.expectEqual(types.JobState.pending, try getState(&idx, b));

    const taken = (try takeNext(&idx, 1_100)) orelse return error.TestExpectedJob;
    try std.testing.expectEqual(a, taken.id);
    try std.testing.expectEqual(types.JobState.running, try getState(&idx, a));
    try std.testing.expectEqual(@as(usize, 1), try pendingCount(&idx));

    try complete(&idx, a, 1_200);
    try std.testing.expectEqual(types.JobState.done, try getState(&idx, a));
    try std.testing.expectEqual(@as(usize, 1), try pendingCount(&idx));

    const taken_b = (try takeNext(&idx, 1_300)) orelse return error.TestExpectedJob;
    try std.testing.expectEqual(b, taken_b.id);
    try fail(&idx, b, 1_400, "disk full");
    try std.testing.expectEqual(types.JobState.failed, try getState(&idx, b));
    try std.testing.expectEqual(@as(usize, 0), try pendingCount(&idx));

    // last_error behavior: complete clears, fail stores.
    var row = try idx.db.prepare("SELECT last_error FROM jobs WHERE id = ?1");
    defer row.finalize();
    try row.bindInt64(1, @intCast(b));
    try std.testing.expectEqual(true, try row.step());
    try std.testing.expectEqualStrings("disk full", row.columnText(0));
}

test "jobs: interrupted destructive jobs fail closed instead of replaying" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.tmpPath(alloc, &tmp, "jobs_destructive.db");
    defer alloc.free(path);

    var idx = try Index.open(alloc, .{ .path = path, .now_ns = 1_000 });
    defer idx.close();

    const running_init = try enqueue(&idx, .tape_init, 1, 1_000);
    const pending_init = try enqueue(&idx, .tape_init, 2, 1_000);
    const running_reclaim = try enqueue(&idx, .reclaim, 3, 1_000);
    const pending_reclaim = try enqueue(&idx, .reclaim, 4, 1_000);
    const running_seal = try enqueue(&idx, .seal_pressure, null, 1_000);
    const pending_recall = try enqueue(&idx, .recall, 5, 1_000);

    // Mark one of each kind running.
    try idx.db.exec("UPDATE jobs SET state = 2 WHERE id IN (1, 3, 5, 6)");

    const changed = try recoverInterrupted(&idx, 2_000);
    // Four destructive jobs fail closed; two non-destructive running jobs resume.
    try std.testing.expectEqual(@as(usize, 6), changed);
    try std.testing.expectEqual(types.JobState.failed, try getState(&idx, running_init));
    try std.testing.expectEqual(types.JobState.failed, try getState(&idx, pending_init));
    try std.testing.expectEqual(types.JobState.failed, try getState(&idx, running_reclaim));
    try std.testing.expectEqual(types.JobState.failed, try getState(&idx, pending_reclaim));
    try std.testing.expectEqual(types.JobState.pending, try getState(&idx, running_seal));
    try std.testing.expectEqual(types.JobState.pending, try getState(&idx, pending_recall));
    {
        var stmt = try idx.db.prepare("SELECT last_error FROM jobs WHERE id = ?1");
        defer stmt.finalize();
        try stmt.bindInt64(1, @intCast(running_init));
        try std.testing.expectEqual(true, try stmt.step());
        try std.testing.expectEqualStrings("Interrupted", stmt.columnText(0));
    }
    // A subsequent recovery is a no-op.
    try std.testing.expectEqual(@as(usize, 0), try recoverInterrupted(&idx, 2_100));
}

test "jobs: persistence and interrupted-job recovery across reopen" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.tmpPath(alloc, &tmp, "jobs_recover.db");
    defer alloc.free(path);

    var first: u64 = undefined;
    var other: u64 = undefined;

    {
        var idx = try Index.open(alloc, .{ .path = path, .now_ns = 1_000 });
        defer idx.close();

        first = try enqueue(&idx, .recall, 10, 1_000);
        other = try enqueue(&idx, .inventory, 11, 1_000);

        const running = (try takeNext(&idx, 1_100)) orelse return error.TestExpectedJob;
        try std.testing.expectEqual(first, running.id);
        try std.testing.expectEqual(@as(u32, 1), running.attempts);
        try std.testing.expectEqual(types.JobState.running, try getState(&idx, first));
    }

    {
        var idx = try Index.open(alloc, .{ .path = path, .now_ns = 99_000 });
        defer idx.close();

        // State survived the close/reopen.
        try std.testing.expectEqual(types.JobState.running, try getState(&idx, first));
        try std.testing.expectEqual(types.JobState.pending, try getState(&idx, other));
        try std.testing.expectEqual(@as(usize, 1), try pendingCount(&idx));

        try std.testing.expectEqual(@as(usize, 1), try recoverInterrupted(&idx, 99_100));
        try std.testing.expectEqual(types.JobState.pending, try getState(&idx, first));
        try std.testing.expectEqual(@as(usize, 2), try pendingCount(&idx));
        try std.testing.expectEqual(@as(usize, 0), try recoverInterrupted(&idx, 99_200));

        // Attempts preserved and incremented by the next take.
        const resumed = (try takeNext(&idx, 99_300)) orelse return error.TestExpectedJob;
        try std.testing.expectEqual(first, resumed.id);
        try std.testing.expectEqual(@as(u32, 2), resumed.attempts);
        try std.testing.expectEqual(types.JobState.running, resumed.state);
    }
}
