const std = @import("std");

pub const LockType = enum(u32) {
    read = 0,
    write = 1,
    unlock = 2,
};

pub const LockRange = struct {
    start: u64,
    end: u64,
    kind: LockType,
    pid: u32,
    owner: u64,
};

pub const Error = error{ WouldBlock, Interrupted, OutOfMemory };

const InodeLocks = struct {
    posix: std.ArrayList(LockRange) = .empty,
    flock: std.ArrayList(LockRange) = .empty,
};

/// Advisory POSIX (fcntl) and BSD flock lock manager.
///
/// Each inode has two independent lock namespaces: POSIX locks (`flock=false`)
/// and BSD flock locks (`flock=true`). Ranges are inclusive `[start, end]`;
/// `std.math.maxInt(u64)` represents EOF. Same-owner locks never conflict and
/// a new lock replaces/trims any overlapping same-owner range.
pub const Manager = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    map: std.AutoHashMapUnmanaged(u64, InodeLocks) = .empty,

    pub fn init(io: std.Io, gpa: std.mem.Allocator) Manager {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(self: *Manager) void {
        var it = self.map.valueIterator();
        while (it.next()) |inode| {
            inode.posix.deinit(self.gpa);
            inode.flock.deinit(self.gpa);
        }
        self.map.deinit(self.gpa);
    }

    pub fn get(
        self: *Manager,
        inode_id: u64,
        owner: u64,
        flock: bool,
        query: LockRange,
    ) !?LockRange {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.firstConflictLocked(
            inode_id,
            flock,
            owner,
            query.start,
            query.end,
            query.kind,
        );
    }

    pub fn set(
        self: *Manager,
        inode_id: u64,
        flock: bool,
        want: LockRange,
        blocking: bool,
        cancel: ?*std.atomic.Value(bool),
    ) Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (want.kind == .unlock) {
            if (self.map.getPtr(inode_id)) |inode| {
                const list = listPtr(inode, flock);
                if (needsSplit(list, want.owner, want.start, want.end)) {
                    try list.ensureUnusedCapacity(self.gpa, 1);
                }
                removeOverlap(list, want.owner, want.start, want.end);
                self.removeIfEmpty(inode_id, inode);
            }
            self.cond.broadcast(self.io);
            return;
        }

        while (self.firstConflictLocked(
            inode_id,
            flock,
            want.owner,
            want.start,
            want.end,
            want.kind,
        ) != null) {
            if (!blocking) return error.WouldBlock;
            if (cancel) |flag| {
                if (flag.load(.acquire)) return error.Interrupted;
            }
            self.cond.waitUncancelable(self.io, &self.mutex);
        }
        if (blocking) {
            if (cancel) |flag| {
                if (flag.load(.acquire)) return error.Interrupted;
            }
        }

        try self.insertLocked(inode_id, flock, want);
        self.cond.broadcast(self.io);
    }

    pub fn releaseOwner(self: *Manager, inode_id: u64, owner: u64, flock: bool) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.map.getPtr(inode_id)) |inode| {
            const list = listPtr(inode, flock);
            var i: usize = 0;
            while (i < list.items.len) {
                if (list.items[i].owner == owner) {
                    _ = list.orderedRemove(i);
                } else {
                    i += 1;
                }
            }
            self.removeIfEmpty(inode_id, inode);
        }
        self.cond.broadcast(self.io);
    }

    pub fn wakeAll(self: *Manager) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.cond.broadcast(self.io);
    }

    fn firstConflictLocked(
        self: *Manager,
        inode_id: u64,
        flock: bool,
        owner: u64,
        start: u64,
        end: u64,
        query_kind: LockType,
    ) ?LockRange {
        const inode = self.map.getPtr(inode_id) orelse return null;
        const list = listPtr(inode, flock);
        for (list.items) |lock| {
            if (lock.owner == owner) continue;
            if (!rangesOverlap(lock.start, lock.end, start, end)) continue;
            if (query_kind != .write and lock.kind != .write) continue;
            return lock;
        }
        return null;
    }

    fn insertLocked(self: *Manager, inode_id: u64, flock: bool, want: LockRange) Error!void {
        const gop = try self.map.getOrPut(self.gpa, inode_id);
        errdefer if (!gop.found_existing) {
            _ = self.map.remove(inode_id);
        };
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const list = listPtr(gop.value_ptr, flock);
        // One slot for the new lock and one for a possible split piece of an
        // existing same-owner lock.
        try list.ensureUnusedCapacity(self.gpa, 2);
        removeOverlap(list, want.owner, want.start, want.end);
        list.appendAssumeCapacity(want);
    }

    fn removeIfEmpty(self: *Manager, inode_id: u64, inode: *InodeLocks) void {
        if (inode.posix.items.len == 0 and inode.flock.items.len == 0) {
            inode.posix.deinit(self.gpa);
            inode.flock.deinit(self.gpa);
            _ = self.map.remove(inode_id);
        }
    }
};

fn listPtr(inode: *InodeLocks, flock: bool) *std.ArrayList(LockRange) {
    return if (flock) &inode.flock else &inode.posix;
}

fn rangesOverlap(a_start: u64, a_end: u64, b_start: u64, b_end: u64) bool {
    return a_start <= b_end and b_start <= a_end;
}

fn needsSplit(list: *const std.ArrayList(LockRange), owner: u64, start: u64, end: u64) bool {
    for (list.items) |lock| {
        if (lock.owner != owner) continue;
        if (!rangesOverlap(lock.start, lock.end, start, end)) continue;
        if (lock.start < start and lock.end > end) return true;
    }
    return false;
}

/// Removes the `owner` portions of `list` overlapping `[start,end]`, splitting
/// an enclosing lock into up to two pieces. Callers must reserve one extra
/// slot when a split may occur.
fn removeOverlap(list: *std.ArrayList(LockRange), owner: u64, start: u64, end: u64) void {
    var i: usize = 0;
    while (i < list.items.len) {
        const lock = list.items[i];
        if (lock.owner != owner or !rangesOverlap(lock.start, lock.end, start, end)) {
            i += 1;
            continue;
        }
        const has_left = lock.start < start;
        const has_right = lock.end > end;
        if (has_left and has_right) {
            var right = lock;
            right.start = end + 1;
            list.items[i].end = start - 1;
            list.insertAssumeCapacity(i + 1, right);
            i += 2;
        } else if (has_left) {
            list.items[i].end = start - 1;
            i += 1;
        } else if (has_right) {
            list.items[i].start = end + 1;
            i += 1;
        } else {
            _ = list.orderedRemove(i);
        }
    }
}

const SetThreadResult = struct {
    done: std.atomic.Value(bool) = .init(false),
    err: ?Error = null,
};

fn setBlockingThread(
    manager: *Manager,
    inode_id: u64,
    flock: bool,
    want: LockRange,
    cancel: ?*std.atomic.Value(bool),
    result: *SetThreadResult,
) void {
    manager.set(inode_id, flock, want, true, cancel) catch |err| {
        result.err = err;
    };
    result.done.store(true, .release);
}

test "locks: conflict matrix and range overlap" {
    const allocator = std.testing.allocator;
    var mgr = Manager.init(std.testing.io, allocator);
    defer mgr.deinit();
    const inode: u64 = 1;

    // owner 10 takes read on [0,99].
    try mgr.set(inode, false, .{ .start = 0, .end = 99, .kind = .read, .pid = 11, .owner = 10 }, false, null);

    // A conflicting write query from owner 20 sees owner 10's read lock.
    {
        const conflict = try mgr.get(inode, 20, false, .{ .start = 50, .end = 60, .kind = .write, .pid = 22, .owner = 20 });
        try std.testing.expect(conflict != null);
        const c = conflict.?;
        try std.testing.expectEqual(@as(u64, 0), c.start);
        try std.testing.expectEqual(@as(u64, 99), c.end);
        try std.testing.expectEqual(LockType.read, c.kind);
        try std.testing.expectEqual(@as(u32, 11), c.pid);
        try std.testing.expectEqual(@as(u64, 10), c.owner);
    }

    // read/read is compatible for another owner.
    try mgr.set(inode, false, .{ .start = 0, .end = 99, .kind = .read, .pid = 21, .owner = 20 }, false, null);
    // Disjoint write ranges are compatible.
    try mgr.set(inode, false, .{ .start = 100, .end = 200, .kind = .write, .pid = 21, .owner = 20 }, false, null);

    // Boundary-touching write overlaps both existing ranges.
    try std.testing.expectError(
        error.WouldBlock,
        mgr.set(inode, false, .{ .start = 99, .end = 100, .kind = .write, .pid = 31, .owner = 30 }, false, null),
    );
    // Whole-range write conflicts with owner 20's write.
    try std.testing.expectError(
        error.WouldBlock,
        mgr.set(inode, false, .{ .start = 100, .end = 200, .kind = .write, .pid = 31, .owner = 30 }, false, null),
    );
    // Same owner as owner 10, but owner 20's read lock conflicts with write.
    try std.testing.expectError(
        error.WouldBlock,
        mgr.set(inode, false, .{ .start = 0, .end = 99, .kind = .write, .pid = 11, .owner = 10 }, false, null),
    );

    // Unlock owner 10's read lock; owner 20's query ignores its own locks.
    try mgr.set(inode, false, .{ .start = 0, .end = 99, .kind = .unlock, .pid = 0, .owner = 10 }, false, null);
    try std.testing.expect(try mgr.get(inode, 20, false, .{ .start = 0, .end = 99, .kind = .write, .pid = 22, .owner = 20 }) == null);
    // owner 20's write [100,200] is still visible to owner 30.
    {
        const conflict = try mgr.get(inode, 30, false, .{ .start = 150, .end = 160, .kind = .read, .pid = 33, .owner = 30 });
        try std.testing.expect(conflict != null);
        try std.testing.expectEqual(@as(u64, 100), conflict.?.start);
        try std.testing.expectEqual(@as(u64, 200), conflict.?.end);
        try std.testing.expectEqual(LockType.write, conflict.?.kind);
    }
}

test "locks: unlock splits ranges and same-owner replace; flock separate namespace" {
    const allocator = std.testing.allocator;
    var mgr = Manager.init(std.testing.io, allocator);
    defer mgr.deinit();
    const inode: u64 = 2;

    try mgr.set(inode, false, .{ .start = 0, .end = 99, .kind = .write, .pid = 10, .owner = 10 }, false, null);
    try mgr.set(inode, false, .{ .start = 10, .end = 19, .kind = .unlock, .pid = 0, .owner = 10 }, false, null);

    // The unlock split [0,99] into [0,9] and [20,99], leaving [10,19] free.
    {
        const c = try mgr.get(inode, 20, false, .{ .start = 0, .end = 9, .kind = .read, .pid = 20, .owner = 20 });
        try std.testing.expect(c != null);
        try std.testing.expectEqual(@as(u64, 0), c.?.start);
        try std.testing.expectEqual(@as(u64, 9), c.?.end);
    }
    try std.testing.expect(try mgr.get(inode, 20, false, .{ .start = 10, .end = 19, .kind = .read, .pid = 20, .owner = 20 }) == null);
    {
        const c = try mgr.get(inode, 20, false, .{ .start = 20, .end = 99, .kind = .read, .pid = 20, .owner = 20 });
        try std.testing.expect(c != null);
        try std.testing.expectEqual(@as(u64, 20), c.?.start);
        try std.testing.expectEqual(@as(u64, 99), c.?.end);
    }

    // Same-owner set replaces overlapping portions: read [0,50] trims/removes
    // the same owner's write locks, leaving read [0,50] and write [51,99].
    try mgr.set(inode, false, .{ .start = 0, .end = 50, .kind = .read, .pid = 10, .owner = 10 }, false, null);
    {
        const c = try mgr.get(inode, 20, false, .{ .start = 55, .end = 55, .kind = .write, .pid = 20, .owner = 20 });
        try std.testing.expect(c != null);
        try std.testing.expectEqual(LockType.write, c.?.kind);
        try std.testing.expectEqual(@as(u64, 51), c.?.start);
        try std.testing.expectEqual(@as(u64, 99), c.?.end);
    }
    {
        const c = try mgr.get(inode, 20, false, .{ .start = 25, .end = 25, .kind = .write, .pid = 20, .owner = 20 });
        try std.testing.expect(c != null);
        try std.testing.expectEqual(LockType.read, c.?.kind);
        try std.testing.expectEqual(@as(u64, 0), c.?.start);
        try std.testing.expectEqual(@as(u64, 50), c.?.end);
    }
    // The newly requested read lock covers the previously free gap too.
    {
        const c = try mgr.get(inode, 20, false, .{ .start = 10, .end = 19, .kind = .write, .pid = 20, .owner = 20 });
        try std.testing.expect(c != null);
        try std.testing.expectEqual(LockType.read, c.?.kind);
        try std.testing.expectEqual(@as(u64, 0), c.?.start);
        try std.testing.expectEqual(@as(u64, 50), c.?.end);
    }

    // BSD flock is a separate namespace from POSIX locks.
    const max = std.math.maxInt(u64);
    try mgr.set(inode, true, .{ .start = 0, .end = max, .kind = .write, .pid = 10, .owner = 10 }, false, null);
    {
        const c = try mgr.get(inode, 20, true, .{ .start = 0, .end = max, .kind = .write, .pid = 20, .owner = 20 });
        try std.testing.expect(c != null);
        try std.testing.expectEqual(LockType.write, c.?.kind);
        try std.testing.expectEqual(max, c.?.end);
    }
    // Beyond the POSIX range, the flock lock is invisible in the POSIX namespace.
    try std.testing.expect(try mgr.get(inode, 20, false, .{ .start = 120, .end = 130, .kind = .write, .pid = 20, .owner = 20 }) == null);

    // releaseOwner in the POSIX namespace leaves flock state intact.
    try mgr.releaseOwner(inode, 10, false);
    try std.testing.expect(try mgr.get(inode, 20, false, .{ .start = 0, .end = 99, .kind = .write, .pid = 20, .owner = 20 }) == null);
    try std.testing.expect(try mgr.get(inode, 20, true, .{ .start = 0, .end = max, .kind = .write, .pid = 20, .owner = 20 }) != null);

    try mgr.releaseOwner(inode, 10, true);
    try std.testing.expect(try mgr.get(inode, 20, true, .{ .start = 0, .end = max, .kind = .write, .pid = 20, .owner = 20 }) == null);
}

test "locks: blocking SETLKW waits for unlock and supports cancel" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var mgr = Manager.init(io, allocator);
    defer mgr.deinit();
    const inode: u64 = 3;

    try mgr.set(inode, false, .{ .start = 0, .end = 99, .kind = .write, .pid = 10, .owner = 10 }, false, null);

    var first: SetThreadResult = .{};
    const t1 = try std.Thread.spawn(.{}, setBlockingThread, .{
        &mgr,
        inode,
        false,
        LockRange{ .start = 0, .end = 99, .kind = .write, .pid = 20, .owner = 20 },
        null,
        &first,
    });
    try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(20), .awake);
    try std.testing.expect(!first.done.load(.acquire));
    // Unlock wakes owner 20's blocking SETLKW.
    try mgr.set(inode, false, .{ .start = 0, .end = 99, .kind = .unlock, .pid = 0, .owner = 10 }, false, null);
    t1.join();
    try std.testing.expect(first.done.load(.acquire));
    try std.testing.expect(first.err == null);
    // The blocking waiter now owns the write lock.
    try std.testing.expectError(
        error.WouldBlock,
        mgr.set(inode, false, .{ .start = 0, .end = 99, .kind = .write, .pid = 30, .owner = 30 }, false, null),
    );
    try mgr.releaseOwner(inode, 20, false);

    // Hold the lock again, then cancel a blocked waiter.
    try mgr.set(inode, false, .{ .start = 0, .end = 99, .kind = .write, .pid = 10, .owner = 10 }, false, null);
    var cancel = std.atomic.Value(bool).init(false);
    var second: SetThreadResult = .{};
    const t2 = try std.Thread.spawn(.{}, setBlockingThread, .{
        &mgr,
        inode,
        false,
        LockRange{ .start = 0, .end = 99, .kind = .write, .pid = 20, .owner = 20 },
        &cancel,
        &second,
    });
    try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(20), .awake);
    try std.testing.expect(!second.done.load(.acquire));
    cancel.store(true, .release);
    mgr.wakeAll();
    t2.join();
    try std.testing.expect(second.done.load(.acquire));
    try std.testing.expect(second.err != null);
    try std.testing.expectEqual(Error.Interrupted, second.err.?);

    // releaseOwner clears all remaining locks.
    try mgr.releaseOwner(inode, 20, false);
    try mgr.releaseOwner(inode, 10, false);
    try std.testing.expect(try mgr.get(inode, 40, false, .{ .start = 0, .end = 99, .kind = .write, .pid = 40, .owner = 40 }) == null);
}
