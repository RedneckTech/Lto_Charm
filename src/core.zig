const std = @import("std");
const types = @import("types.zig");
const Inode = types.Inode;
const DirEntry = types.DirEntry;
const Kind = types.Kind;
const VersionState = types.VersionState;
const ROOT_ID = types.ROOT_ID;

const Index = @import("index.zig").Index;
const Staging = @import("staging.zig").Staging;
const namespace = @import("namespace.zig");
const test_support = @import("test_support.zig");
const TestEnv = test_support.TestEnv;
const TapeEnv = test_support.TapeEnv;
const tape_jobs = @import("tape/jobs.zig");
const tape_types = @import("tape/types.zig");
const TapeEngine = @import("tape/engine.zig").TapeEngine;
const TapePolicy = @import("tape/engine.zig").TapePolicy;
const Emulator = @import("tape/emulator.zig").Emulator;
const TapeBackend = @import("tape/backend.zig").TapeBackend;
const tape_format = @import("tape/format.zig");
const TapeInfo = tape_types.TapeInfo;

const JobError = error{
    AlreadyExists,
    ChecksumMismatch,
    Constraint,
    CorruptRecord,
    DriveEmpty,
    DriveOccupied,
    EraseFailed,
    FileNotFound,
    InvalidArgument,
    InvalidBarcode,
    InvalidMagic,
    InvalidName,
    InvalidRecord,
    InvalidSlot,
    InvalidState,
    InvalidTapeState,
    IsDir,
    JobNotFound,
    NameTooLong,
    NotDir,
    NotEmpty,
    NotFile,
    NotFound,
    NotSupported,
    NotSymlink,
    NoUsableTape,
    PathAlreadyExists,
    PayloadTooLarge,
    ReadFailed,
    ReclaimDeferred,
    RecordNotFound,
    SchemaTooNew,
    SlotEmpty,
    Sqlite,
    StagingDataMissing,
    SyncFailed,
    TapeFull,
    TapeHasLiveData,
    TapeIdentityMismatch,
    TapeMissing,
    TapeNotFound,
    TapeNotReclaimable,
    TapeTooSmall,
    TapeUnknownMedia,
    TapeUnavailable,
    TooLarge,
    Truncated,
    UnsupportedVersion,
    WriteFailed,
};

pub fn jobErrorFromName(name: []const u8) anyerror {
    inline for (@typeInfo(JobError).error_set.error_names.?) |error_name| {
        if (std.mem.eql(u8, error_name, name)) return @field(anyerror, error_name);
    }
    return error.JobFailed;
}

pub const Core = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    index: Index,
    staging: Staging,
    tape: ?TapeEngine = null,

    pub const Options = struct {
        index_path: []const u8,
        staging_root: []const u8,
        now_ns: i64,
        tape_backend: ?TapeBackend = null,
        tape_policy: TapePolicy = .{},
    };

    pub fn open(io: std.Io, gpa: std.mem.Allocator, options: Options) !Core {
        var index = try Index.open(gpa, .{
            .path = options.index_path,
            .now_ns = options.now_ns,
        });
        errdefer index.close();

        // Handles from a previous process cannot outlive it.
        try index.db.exec("DELETE FROM open_handles");

        var staging = try Staging.init(io, options.staging_root);
        errdefer staging.deinit();
        try reconcileAfterRestart(gpa, &index, &staging, options.now_ns);

        var tape: ?TapeEngine = null;
        if (options.tape_backend) |backend| {
            var engine = TapeEngine.init(io, gpa, backend, options.tape_policy);
            _ = try tape_jobs.recoverInterrupted(&index, options.now_ns);
            try engine.scanInventory(&index, options.now_ns);
            _ = try engine.recoverReclaiming(&index, options.now_ns);
            tape = engine;
        }

        return .{
            .gpa = gpa,
            .io = io,
            .index = index,
            .staging = staging,
            .tape = tape,
        };
    }

    pub fn close(self: *Core) void {
        self.staging.deinit();
        self.index.close();
    }

    pub fn refreshInventory(self: *Core, now_ns: i64) !void {
        const engine = if (self.tape) |*e| e else return error.NoTapeBackend;
        try engine.scanInventory(&self.index, now_ns);
    }

    pub fn initializeTape(self: *Core, barcode: []const u8, now_ns: i64) !void {
        const engine = if (self.tape) |*e| e else return error.NoTapeBackend;
        try self.refreshInventory(now_ns);
        const tape_id = (try engine.tapeIdByBarcode(&self.index, barcode)) orelse return error.TapeNotFound;
        const job_id = try self.requestJob(.tape_init, tape_id, now_ns);
        self.waitForJob(job_id, now_ns) catch |err| {
            // If this command reports failure (for example because a
            // higher-priority job failed first), it must not leave a queued
            // destructive init job that maintenance could execute later.
            tape_jobs.cancelPending(&self.index, job_id, now_ns, "Cancelled") catch {};
            return err;
        };
    }

    fn waitForJob(self: *Core, job_id: u64, now_ns: i64) !void {
        while (true) {
            const state = try tape_jobs.getState(&self.index, job_id);
            switch (state) {
                .pending, .running => {
                    const ran = try self.runPendingJobs(now_ns, 1);
                    if (ran == 0) break;
                },
                .done => return,
                .failed => {
                    var stmt = try self.index.db.prepare(
                        "SELECT last_error FROM jobs WHERE id = ?1",
                    );
                    defer stmt.finalize();
                    try stmt.bindInt64(1, @intCast(job_id));
                    if (!try stmt.step()) return error.JobNotFound;
                    if (stmt.columnIsNull(0)) return error.InvalidState;
                    return jobErrorFromName(stmt.columnText(0));
                },
            }
        }
        const final_state = try tape_jobs.getState(&self.index, job_id);
        if (final_state != .done) return error.InvalidState;
    }

    fn ensureRecalled(self: *Core, version_id: u64, now_ns: i64) !void {
        if (self.tape == null) return error.NoTapeBackend;
        const job_id = try self.requestJob(.recall, version_id, now_ns);
        try self.waitForJob(job_id, now_ns);
    }

    fn drainPendingJobs(self: *Core, now_ns: i64) !void {
        while (true) {
            const ran = self.runPendingJobs(now_ns, 64) catch |err| {
                if (err == error.ReclaimDeferred) continue;
                return err;
            };
            if (ran == 0) break;
        }
    }

    pub fn listTapes(self: *Core, allocator: std.mem.Allocator) ![]TapeInfo {
        const engine = if (self.tape) |*e| e else return error.NoTapeBackend;
        return engine.listTapes(&self.index, allocator);
    }

    pub fn freeTapeInfos(self: *Core, allocator: std.mem.Allocator, infos: []TapeInfo) void {
        _ = self;
        tape_types.freeTapeInfos(allocator, infos);
    }

    pub fn requestJob(self: *Core, kind: tape_types.JobKind, target_id: ?u64, now_ns: i64) !u64 {
        if (self.tape == null) return error.NoTapeBackend;
        return tape_jobs.enqueue(&self.index, kind, target_id, now_ns);
    }

    pub fn runPendingJobs(self: *Core, now_ns: i64, limit: usize) !usize {
        const engine = if (self.tape) |*e| e else return error.NoTapeBackend;
        var count: usize = 0;
        while (count < limit) {
            const job = (try tape_jobs.takeNext(&self.index, now_ns)) orelse break;
            engine.executeJob(&self.index, &self.staging, job, now_ns) catch |err| {
                try tape_jobs.fail(&self.index, job.id, now_ns, @errorName(err));
                return err;
            };
            try tape_jobs.complete(&self.index, job.id, now_ns);
            count += 1;
        }
        return count;
    }

    pub fn stagingUsageBytes(self: *Core) !u64 {
        return self.staging.usageBytes();
    }

    pub fn statfs(self: *Core) !types.Statfs {
        return self.staging.statfs();
    }

    pub fn openHandle(self: *Core, inode_id: u64, flags: u32) !u64 {
        const inode = try namespace.getInode(&self.index, inode_id);
        switch (inode.kind) {
            .file => {},
            .dir => return error.IsDir,
            .symlink => return error.NotFile,
        }
        var stmt = try self.index.db.prepare(
            "INSERT INTO open_handles (inode_id, flags) VALUES (?1, ?2)",
        );
        defer stmt.finalize();
        try stmt.bindInt64(1, @intCast(inode_id));
        try stmt.bindInt64(2, @intCast(flags));
        if (try stmt.step()) return error.Sqlite;
        const rowid = self.index.db.lastInsertRowid();
        if (rowid <= 0) return error.Sqlite;
        return @intCast(rowid);
    }

    pub fn getHandle(self: *Core, handle_id: u64) !HandleInfo {
        const id = std.math.cast(i64, handle_id) orelse return error.NotFound;
        var stmt = try self.index.db.prepare(
            "SELECT id, inode_id, flags FROM open_handles WHERE id = ?1",
        );
        defer stmt.finalize();
        try stmt.bindInt64(1, id);
        if (!try stmt.step()) return error.NotFound;
        return .{
            .id = @intCast(stmt.columnInt64(0)),
            .inode_id = @intCast(stmt.columnInt64(1)),
            .flags = @intCast(stmt.columnInt64(2)),
        };
    }

    pub fn closeHandle(self: *Core, handle_id: u64, now_ns: i64) !void {
        const handle = try self.getHandle(handle_id);
        {
            try self.index.db.begin();
            errdefer self.index.db.rollback();
            var stmt = try self.index.db.prepare("DELETE FROM open_handles WHERE id = ?1");
            defer stmt.finalize();
            try stmt.bindInt64(1, @intCast(handle.id));
            if (try stmt.step()) return error.Sqlite;
            if (self.index.db.changes() != 1) return error.NotFound;
            try self.index.db.commit();
        }
        // The handle row deletion stays committed even if a later cleanup step
        // fails; stale rows are cleared on the next Core.open.

        const remaining: i64 = blk: {
            var stmt = try self.index.db.prepare(
                "SELECT COUNT(*) FROM open_handles WHERE inode_id = ?1",
            );
            defer stmt.finalize();
            try stmt.bindInt64(1, @intCast(handle.inode_id));
            if (!try stmt.step()) return error.Sqlite;
            break :blk stmt.columnInt64(0);
        };
        if (remaining > 0) return;

        const inode = namespace.getInode(&self.index, handle.inode_id) catch |err| switch (err) {
            error.NotFound => return,
            else => return err,
        };

        if (inode.nlink == 0) {
            const version_ids = try namespace.versionIdsForInode(&self.index, self.gpa, handle.inode_id);
            defer self.gpa.free(version_ids);
            _ = try namespace.finalizeUnlinkedInode(
                &self.index,
                handle.inode_id,
                now_ns,
            );
            for (version_ids) |version_id| try self.staging.remove(version_id);
            return;
        }

        if (inode.kind == .file) {
            if (inode.current_version_id) |version_id| {
                const version = try namespace.getVersionInfo(&self.index, version_id);
                if (version.state == .archived and version.staged_copy) {
                    try self.index.db.begin();
                    errdefer self.index.db.rollback();
                    try namespace.setStagedCopy(&self.index, version_id, false);
                    try self.index.db.commit();
                    try self.staging.remove(version_id);
                }
            }
        }
    }

    pub fn getattr(self: *Core, inode_id: u64) !Inode {
        return namespace.getInode(&self.index, inode_id);
    }

    pub fn lookup(self: *Core, parent_id: u64, name: []const u8) !u64 {
        return namespace.lookup(&self.index, parent_id, name);
    }

    pub fn readdir(self: *Core, allocator: std.mem.Allocator, dir_id: u64) ![]DirEntry {
        return namespace.readdir(&self.index, allocator, dir_id);
    }

    pub fn freeDirEntries(self: *Core, allocator: std.mem.Allocator, entries: []DirEntry) void {
        _ = self;
        namespace.freeDirEntries(allocator, entries);
    }

    pub fn mkdir(
        self: *Core,
        parent_id: u64,
        name: []const u8,
        mode: u16,
        uid: u32,
        gid: u32,
        now_ns: i64,
    ) !Inode {
        return namespace.mkdir(&self.index, parent_id, name, mode, uid, gid, now_ns);
    }

    pub fn rmdir(self: *Core, parent_id: u64, name: []const u8, now_ns: i64) !void {
        return namespace.rmdir(&self.index, parent_id, name, now_ns);
    }

    pub fn link(
        self: *Core,
        parent_id: u64,
        name: []const u8,
        target_id: u64,
        now_ns: i64,
    ) !void {
        return namespace.link(&self.index, parent_id, name, target_id, now_ns);
    }

    pub fn symlink(
        self: *Core,
        parent_id: u64,
        name: []const u8,
        target: []const u8,
        uid: u32,
        gid: u32,
        now_ns: i64,
    ) !Inode {
        return namespace.symlink(&self.index, parent_id, name, target, uid, gid, now_ns);
    }

    pub fn readlink(self: *Core, allocator: std.mem.Allocator, inode_id: u64) ![]u8 {
        return namespace.readlink(&self.index, allocator, inode_id);
    }

    pub fn unlink(self: *Core, parent_id: u64, name: []const u8, now_ns: i64) !void {
        const dead_version_id = try namespace.unlink(&self.index, parent_id, name, now_ns);
        if (dead_version_id) |version_id| try self.staging.remove(version_id);
    }

    pub fn rename(
        self: *Core,
        old_parent: u64,
        old_name: []const u8,
        new_parent: u64,
        new_name: []const u8,
        now_ns: i64,
    ) !void {
        const dead_version_id = try namespace.rename(
            &self.index,
            old_parent,
            old_name,
            new_parent,
            new_name,
            now_ns,
        );
        if (dead_version_id) |version_id| try self.staging.remove(version_id);
    }

    pub fn createFile(
        self: *Core,
        parent_id: u64,
        name: []const u8,
        mode: u16,
        uid: u32,
        gid: u32,
        now_ns: i64,
    ) !Inode {
        return namespace.createFile(&self.index, parent_id, name, mode, uid, gid, now_ns);
    }

    fn stagedBlobAuthoritative(self: *Core, version_id: u64, logical_size: u64) !void {
        if (logical_size == 0) return;
        const blob_size = try self.staging.size(version_id);
        if (blob_size < logical_size) return error.StagingDataMissing;
    }

    fn maxExtentEnd(self: *Core, version_id: u64) !u64 {
        var stmt = try self.index.db.prepare(
            "SELECT COALESCE(MAX(logical_offset + length), 0) FROM extents WHERE version_id = ?1",
        );
        defer stmt.finalize();
        try stmt.bindInt64(1, @intCast(version_id));
        if (!try stmt.step()) return error.Sqlite;
        return @intCast(stmt.columnInt64(0));
    }

    /// Returns true when an archived clean recall blob is missing or shorter
    /// than the data actually covered by its extents. A shorter blob covering
    /// all extents (or a zero-extent all-zero/empty version) remains valid for
    /// compatibility with older short recall copies.
    fn cleanRecallNeedsRebuild(self: *Core, version_id: u64) !bool {
        const max_end = try self.maxExtentEnd(version_id);
        if (max_end == 0) return false;
        const blob_size = try self.staging.size(version_id);
        return blob_size < max_end;
    }

    fn invalidateCleanRecall(self: *Core, version_id: u64) !void {
        try self.index.db.begin();
        errdefer self.index.db.rollback();
        try namespace.setStagedCopy(&self.index, version_id, false);
        try self.index.db.commit();
        try self.staging.remove(version_id);
    }

    fn ensureArchivedCleanCopy(self: *Core, version_id: u64, now_ns: i64) !void {
        var info = try namespace.getVersionInfo(&self.index, version_id);
        if (info.state != .archived) return;
        if (info.staged_copy and try self.cleanRecallNeedsRebuild(version_id)) {
            try self.invalidateCleanRecall(version_id);
            info = try namespace.getVersionInfo(&self.index, version_id);
        }
        if (!info.staged_copy) try self.ensureRecalled(version_id, now_ns);
    }

    pub fn readFile(
        self: *Core,
        inode_id: u64,
        offset: u64,
        buffer: []u8,
        now_ns: i64,
    ) !usize {
        const target = try namespace.requireFileTarget(&self.index, inode_id);
        const version = try namespace.getVersionInfo(&self.index, target.version_id);
        switch (version.state) {
            .archived => try self.ensureArchivedCleanCopy(target.version_id, now_ns),
            .staged => try self.stagedBlobAuthoritative(target.version_id, target.inode.size),
            .dead => return error.InvalidState,
        }
        if (offset >= target.inode.size) return 0;

        const remaining = target.inode.size - offset;
        const n: usize = @intCast(@min(@as(u64, @intCast(buffer.len)), remaining));
        if (n == 0) return 0;

        const got = try self.staging.readAt(target.version_id, offset, buffer[0..n]);
        // Staged data must be complete; archived clean copies may be old short
        // recalls with implied zero-filled trailing sparse regions.
        if (version.state == .staged and got != n) return error.StagingDataMissing;
        try namespace.touchAccessTime(&self.index, inode_id, now_ns);
        return n;
    }

    pub fn writeFile(
        self: *Core,
        inode_id: u64,
        offset: u64,
        bytes: []const u8,
        now_ns: i64,
    ) !usize {
        const target = try namespace.requireFileTarget(&self.index, inode_id);
        const max_size: u64 = @intCast(std.math.maxInt(i64));
        const len: u64 = @intCast(bytes.len);
        if (offset > max_size or len > max_size - offset) return error.TooLarge;
        if (bytes.len == 0) return 0;

        const version = try namespace.getVersionInfo(&self.index, target.version_id);
        var version_id = target.version_id;
        switch (version.state) {
            .archived => {
                const engine = if (self.tape) |*e| e else return error.NoTapeBackend;
                try self.ensureArchivedCleanCopy(version_id, now_ns);
                version_id = try engine.promoteArchivedForEdit(
                    &self.index,
                    &self.staging,
                    inode_id,
                    now_ns,
                );
            },
            .staged => try self.stagedBlobAuthoritative(version_id, target.inode.size),
            .dead => return error.InvalidState,
        }
        try self.stagedBlobAuthoritative(version_id, target.inode.size);

        try self.staging.writeAt(version_id, offset, bytes);
        const new_size = @max(target.inode.size, offset + len);
        try namespace.setFileSize(&self.index, inode_id, version_id, new_size, now_ns);
        return bytes.len;
    }

    pub fn truncate(self: *Core, inode_id: u64, size: u64, now_ns: i64) !void {
        const target = try namespace.requireFileTarget(&self.index, inode_id);
        if (size > @as(u64, @intCast(std.math.maxInt(i64)))) return error.TooLarge;

        const version = try namespace.getVersionInfo(&self.index, target.version_id);
        var version_id = target.version_id;
        switch (version.state) {
            .archived => {
                const engine = if (self.tape) |*e| e else return error.NoTapeBackend;
                try self.ensureArchivedCleanCopy(version_id, now_ns);
                version_id = try engine.promoteArchivedForEdit(
                    &self.index,
                    &self.staging,
                    inode_id,
                    now_ns,
                );
            },
            .staged => try self.stagedBlobAuthoritative(version_id, target.inode.size),
            .dead => return error.InvalidState,
        }
        try self.stagedBlobAuthoritative(version_id, target.inode.size);

        try self.staging.truncate(version_id, size);
        try namespace.setFileSize(&self.index, inode_id, version_id, size, now_ns);
    }

    pub fn evictCleanRecall(self: *Core, inode_id: u64) !void {
        const target = try namespace.requireFileTarget(&self.index, inode_id);
        const version = try namespace.getVersionInfo(&self.index, target.version_id);
        if (version.state == .archived and version.staged_copy) {
            try self.index.db.begin();
            errdefer self.index.db.rollback();
            try namespace.setStagedCopy(&self.index, target.version_id, false);
            try self.index.db.commit();
            try self.staging.remove(target.version_id);
        }
    }

    pub fn runMaintenance(self: *Core, now_ns: i64) !void {
        const engine = if (self.tape) |*e| e else return error.NoTapeBackend;

        const usage = try self.stagingUsageBytes();
        if (usage >= engine.policy.staging_high_watermark_bytes) {
            _ = try self.requestJob(.seal_pressure, null, now_ns);
        }
        if (try engine.hasIdleStaged(&self.index, now_ns)) {
            _ = try self.requestJob(.seal_idle, null, now_ns);
        }
        try self.drainPendingJobs(now_ns);

        const candidates = try engine.reclaimCandidates(&self.index, self.gpa, now_ns);
        defer self.gpa.free(candidates);
        for (candidates) |tape_id| {
            _ = try self.requestJob(.reclaim, tape_id, now_ns);
        }
        try self.drainPendingJobs(now_ns);
    }

    pub fn fsyncFile(self: *Core, inode_id: u64) !void {
        const target = try namespace.requireFileTarget(&self.index, inode_id);
        const version = try namespace.getVersionInfo(&self.index, target.version_id);
        if (version.state == .staged) {
            try self.stagedBlobAuthoritative(target.version_id, target.inode.size);
        }
        try self.staging.sync(target.version_id);
    }

    pub fn chmod(self: *Core, inode_id: u64, mode: u16, now_ns: i64) !void {
        return namespace.chmod(&self.index, inode_id, mode, now_ns);
    }

    pub fn chown(
        self: *Core,
        inode_id: u64,
        uid: ?u32,
        gid: ?u32,
        now_ns: i64,
    ) !void {
        return namespace.chown(&self.index, inode_id, uid, gid, now_ns);
    }

    pub fn utimens(
        self: *Core,
        inode_id: u64,
        atime_ns: ?i64,
        mtime_ns: ?i64,
        now_ns: i64,
    ) !void {
        return namespace.utimens(&self.index, inode_id, atime_ns, mtime_ns, now_ns);
    }
};

/// Reconciles state after an unclean process exit: zero-link inodes are
/// finalized and their blobs removed, disposable clean recall copies are
/// evicted, while linked staged versions and unknown/scratch staging files are
/// left untouched.
fn reconcileAfterRestart(
    gpa: std.mem.Allocator,
    index: *Index,
    staging: *Staging,
    now_ns: i64,
) !void {
    const zero_ids = try namespace.zeroLinkInodeIds(index, gpa);
    defer gpa.free(zero_ids);
    for (zero_ids) |inode_id| {
        const version_ids = try namespace.versionIdsForInode(index, gpa, inode_id);
        defer gpa.free(version_ids);
        _ = try namespace.finalizeUnlinkedInode(index, inode_id, now_ns);
        for (version_ids) |version_id| try staging.remove(version_id);
    }

    const clean_ids = try namespace.cleanRecallVersionIds(index, gpa);
    defer gpa.free(clean_ids);
    if (clean_ids.len == 0) return;
    try index.db.begin();
    errdefer index.db.rollback();
    for (clean_ids) |version_id| {
        try namespace.setStagedCopy(index, version_id, false);
    }
    try index.db.commit();
    for (clean_ids) |version_id| try staging.remove(version_id);
}

pub const HandleInfo = struct { id: u64, inode_id: u64, flags: u32 };

test "core: root inode metadata and dot lookups" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();

    const root = try env.core.getattr(ROOT_ID);
    try std.testing.expectEqual(Kind.dir, root.kind);
    try std.testing.expectEqual(@as(u16, 0o755), root.mode);
    try std.testing.expectEqual(@as(u32, 0), root.uid);
    try std.testing.expectEqual(@as(u32, 0), root.gid);
    try std.testing.expectEqual(@as(u32, 2), root.nlink);
    try std.testing.expectEqual(@as(u64, 0), root.size);
    try std.testing.expectEqual(@as(i64, 1_000), root.mtime_ns);
    try std.testing.expectEqual(@as(?u64, null), root.current_version_id);

    try std.testing.expectEqual(ROOT_ID, try env.core.lookup(ROOT_ID, "."));
    try std.testing.expectEqual(ROOT_ID, try env.core.lookup(ROOT_ID, ".."));
}

test "core: lookup validates names and reports missing inodes" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();

    try std.testing.expectError(error.NotFound, env.core.lookup(ROOT_ID, "nope"));
    try std.testing.expectError(error.NotFound, env.core.getattr(999));
    try std.testing.expectError(error.InvalidName, env.core.lookup(ROOT_ID, ""));
    try std.testing.expectError(error.InvalidName, env.core.lookup(ROOT_ID, "a/b"));
    try std.testing.expectError(error.InvalidName, env.core.lookup(ROOT_ID, "a\x00b"));

    var long_name: [256]u8 = undefined;
    for (&long_name) |*c| c.* = 'a';
    try std.testing.expectError(error.NameTooLong, env.core.lookup(ROOT_ID, long_name[0..]));
    try std.testing.expectError(error.NotFound, env.core.lookup(ROOT_ID, long_name[0..255]));
}

test "core: readdir on empty root returns empty slice" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const entries = try env.core.readdir(std.testing.allocator, ROOT_ID);
    defer env.core.freeDirEntries(std.testing.allocator, entries);
    try std.testing.expectEqual(@as(usize, 0), entries.len);
}

test "mkdir/rmdir: directory creation, link counts, readdir ordering" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();

    const docs = try env.core.mkdir(ROOT_ID, "docs", 0o755, 1000, 1000, 1_100);
    try std.testing.expectEqual(Kind.dir, docs.kind);
    try std.testing.expectEqual(@as(u32, 2), docs.nlink);
    try std.testing.expectEqual(@as(u16, 0o755), docs.mode);
    try std.testing.expectEqual(@as(i64, 1_100), docs.ctime_ns);

    const root = try env.core.getattr(ROOT_ID);
    try std.testing.expectEqual(@as(u32, 3), root.nlink);
    try std.testing.expectEqual(@as(i64, 1_100), root.mtime_ns);

    _ = try env.core.mkdir(docs.id, "b", 0o700, 1000, 1000, 1_200);
    _ = try env.core.mkdir(docs.id, "a", 0o700, 1000, 1000, 1_300);
    try std.testing.expectEqual(@as(u32, 4), (try env.core.getattr(docs.id)).nlink);

    const entries = try env.core.readdir(std.testing.allocator, docs.id);
    defer env.core.freeDirEntries(std.testing.allocator, entries);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("a", entries[0].name);
    try std.testing.expectEqualStrings("b", entries[1].name);
    try std.testing.expectEqual(Kind.dir, entries[0].kind);

    try std.testing.expectEqual(docs.id, try env.core.lookup(ROOT_ID, "docs"));
    try std.testing.expectEqual(ROOT_ID, try env.core.lookup(docs.id, ".."));

    try env.core.rmdir(docs.id, "a", 1_400);
    try env.core.rmdir(docs.id, "b", 1_500);
    try std.testing.expectEqual(@as(u32, 2), (try env.core.getattr(docs.id)).nlink);
    try env.core.rmdir(ROOT_ID, "docs", 1_600);
    try std.testing.expectEqual(@as(u32, 2), (try env.core.getattr(ROOT_ID)).nlink);
    try std.testing.expectError(error.NotFound, env.core.getattr(docs.id));
}

test "directories: name boundaries and error cases" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    var long_name: [256]u8 = undefined;
    for (&long_name) |*c| c.* = 'a';

    const d255 = try env.core.mkdir(ROOT_ID, long_name[0..255], 0o755, 1000, 1000, 1_100);
    try std.testing.expectEqual(@as(u64, d255.id), try env.core.lookup(ROOT_ID, long_name[0..255]));
    try std.testing.expectError(error.NameTooLong, env.core.mkdir(ROOT_ID, long_name[0..], 0o755, 1000, 1000, 1_200));
    try std.testing.expectError(error.InvalidName, env.core.mkdir(ROOT_ID, "a/b", 0o755, 1000, 1000, 1_200));
    try std.testing.expectError(error.InvalidName, env.core.mkdir(ROOT_ID, ".", 0o755, 1000, 1000, 1_200));
    try std.testing.expectError(error.InvalidName, env.core.mkdir(ROOT_ID, "..", 0o755, 1000, 1000, 1_200));
    try std.testing.expectError(error.InvalidName, env.core.mkdir(ROOT_ID, "", 0o755, 1000, 1000, 1_200));
    try std.testing.expectError(error.InvalidName, env.core.mkdir(ROOT_ID, "a\x00b", 0o755, 1000, 1000, 1_200));
    try std.testing.expectError(error.AlreadyExists, env.core.mkdir(ROOT_ID, long_name[0..255], 0o755, 1000, 1000, 1_200));
    try std.testing.expectError(error.NotFound, env.core.mkdir(999, "x", 0o755, 1000, 1000, 1_200));

    _ = try env.core.mkdir(d255.id, "child", 0o755, 1000, 1000, 1_500);
    try std.testing.expectError(error.NotEmpty, env.core.rmdir(ROOT_ID, long_name[0..255], 1_500));
    const nested = try env.core.mkdir(ROOT_ID, "parent", 0o755, 1000, 1000, 1_500);
    _ = try env.core.mkdir(nested.id, "child", 0o755, 1000, 1000, 1_600);
    try std.testing.expectError(error.NotEmpty, env.core.rmdir(ROOT_ID, "parent", 1_700));
}

test "createFile: creates a staged empty version and dirent" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const f = try env.core.createFile(ROOT_ID, "a.txt", 0o644, 1000, 1001, 1_100);
    try std.testing.expectEqual(Kind.file, f.kind);
    try std.testing.expectEqual(@as(u32, 1), f.nlink);
    try std.testing.expectEqual(@as(u16, 0o644), f.mode);
    try std.testing.expectEqual(@as(u64, 0), f.size);
    const vid = f.current_version_id.?;

    var version_row = try env.core.index.db.prepare(
        "SELECT inode_id, state, size, created_ns FROM versions WHERE id = ?1",
    );
    defer version_row.finalize();
    try version_row.bindInt64(1, @intCast(vid));
    try std.testing.expectEqual(true, try version_row.step());
    try std.testing.expectEqual(@as(i64, @intCast(f.id)), version_row.columnInt64(0));
    try std.testing.expectEqual(@as(i64, @intCast(@backingInt(VersionState.staged))), version_row.columnInt64(1));
    try std.testing.expectEqual(@as(i64, 0), version_row.columnInt64(2));
    try std.testing.expectEqual(@as(i64, 1_100), version_row.columnInt64(3));
    try std.testing.expectEqual(false, try version_row.step());

    try std.testing.expectEqual(f.id, try env.core.lookup(ROOT_ID, "a.txt"));
    try std.testing.expectError(error.AlreadyExists, env.core.createFile(ROOT_ID, "a.txt", 0o644, 1000, 1001, 1_200));
}

test "file I/O: positional writes, sparse gaps, EOF, atime/mtime" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const f = try env.core.createFile(ROOT_ID, "a.txt", 0o644, 1000, 1001, 1_100);

    try std.testing.expectEqual(@as(usize, 5), try env.core.writeFile(f.id, 0, "hello", 2_000));
    const info = try env.core.getattr(f.id);
    try std.testing.expectEqual(@as(u64, 5), info.size);
    try std.testing.expectEqual(@as(i64, 2_000), info.mtime_ns);
    try std.testing.expectEqual(@as(i64, 2_000), info.ctime_ns);

    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 5), try env.core.readFile(f.id, 0, &buf, 2_100));
    try std.testing.expectEqualStrings("hello", buf[0..5]);
    try std.testing.expectEqual(@as(i64, 2_100), (try env.core.getattr(f.id)).atime_ns);

    // sparse gap: "hello" at 0, "xy" at 8 -> size 10, bytes 5..8 zero
    try std.testing.expectEqual(@as(usize, 2), try env.core.writeFile(f.id, 8, "xy", 2_200));
    try std.testing.expectEqual(@as(usize, 10), try env.core.readFile(f.id, 0, &buf, 2_300));
    try std.testing.expectEqualSlices(u8, "hello\x00\x00\x00xy", buf[0..10]);
    try std.testing.expectEqual(@as(usize, 0), try env.core.readFile(f.id, 20, &buf, 2_400));
    try std.testing.expectEqual(@as(usize, 4), try env.core.readFile(f.id, 0, buf[0..4], 2_400));

    // blob bytes beyond inode size are invisible
    try env.core.staging.writeAt(f.current_version_id.?, 100, "ZZ");
    try std.testing.expectEqual(@as(usize, 10), try env.core.readFile(f.id, 0, &buf, 2_500));
    try std.testing.expectEqualSlices(u8, "hello\x00\x00\x00xy", buf[0..10]);
}

test "truncate: shrink, grow sparse, bounds, and fsync" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const f = try env.core.createFile(ROOT_ID, "a.txt", 0o644, 1000, 1001, 1_100);
    _ = try env.core.writeFile(f.id, 0, "hello", 2_000);

    try env.core.truncate(f.id, 3, 2_100);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), try env.core.readFile(f.id, 0, &buf, 2_200));
    try std.testing.expectEqualStrings("hel", buf[0..3]);
    try env.core.truncate(f.id, 6, 2_300);
    try std.testing.expectEqual(@as(usize, 6), try env.core.readFile(f.id, 0, &buf, 2_400));
    try std.testing.expectEqualSlices(u8, "hel\x00\x00\x00", buf[0..6]);
    try std.testing.expectEqual(@as(i64, 2_300), (try env.core.getattr(f.id)).mtime_ns);

    try std.testing.expectError(error.TooLarge, env.core.truncate(f.id, std.math.maxInt(i64) + 1, 2_500));
    try std.testing.expectError(error.TooLarge, env.core.writeFile(f.id, std.math.maxInt(i64) - 1, "ab", 2_500));
    try std.testing.expectError(error.TooLarge, env.core.writeFile(f.id, std.math.maxInt(i64), "x", 2_500));
    try std.testing.expectEqual(@as(u64, 6), (try env.core.getattr(f.id)).size); // unchanged

    try env.core.fsyncFile(f.id);
    try std.testing.expectError(error.IsDir, env.core.writeFile(ROOT_ID, 0, "x", 2_500));
    try std.testing.expectError(error.IsDir, env.core.truncate(ROOT_ID, 0, 2_500));
    try std.testing.expectError(error.NotFound, env.core.writeFile(999, 0, "x", 2_500));
    try std.testing.expectError(error.NotDir, env.core.lookup(f.id, "x"));
    try std.testing.expectError(error.NotDir, env.core.mkdir(f.id, "x", 0o755, 1000, 1001, 2_500));
    try std.testing.expectError(error.NotDir, env.core.rmdir(ROOT_ID, "a.txt", 2_500));
}

test "createFile: failed creation leaves row counts unchanged" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    _ = try env.core.createFile(ROOT_ID, "a.txt", 0o644, 1000, 1001, 1_100);

    const before = try testRowCounts(&env.core);
    try std.testing.expectError(error.AlreadyExists, env.core.createFile(ROOT_ID, "a.txt", 0o644, 1000, 1001, 1_200));
    try std.testing.expectError(error.NotFound, env.core.createFile(999, "b.txt", 0o644, 1000, 1001, 1_300));
    try std.testing.expectError(error.InvalidName, env.core.createFile(ROOT_ID, "a/b", 0o644, 1000, 1001, 1_400));
    const after = try testRowCounts(&env.core);
    try std.testing.expectEqualSlices(i64, &before, &after);
}

test "file I/O: empty write creates no blob and leaves metadata unchanged" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const f = try env.core.createFile(ROOT_ID, "e.txt", 0o644, 1000, 1001, 1_100);
    const vid = f.current_version_id.?;

    try std.testing.expectEqual(@as(usize, 0), try env.core.writeFile(f.id, 0, "", 2_000));

    var name_buf: [32]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "{d}", .{vid});
    try std.testing.expectError(
        error.FileNotFound,
        env.core.staging.dir.statFile(env.core.io, name, .{}),
    );
    const info = try env.core.getattr(f.id);
    try std.testing.expectEqual(@as(u64, 0), info.size);
    try std.testing.expectEqual(@as(i64, 1_100), info.mtime_ns);
    try std.testing.expectEqual(@as(i64, 1_100), info.ctime_ns);
}

test "hard links: shared content survives unlinking one name" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const f = try env.core.createFile(ROOT_ID, "a", 0o644, 1000, 1001, 1_100);
    _ = try env.core.writeFile(f.id, 0, "abc", 1_200);
    try env.core.link(ROOT_ID, "b", f.id, 1_300);

    try std.testing.expectEqual(@as(u32, 2), (try env.core.getattr(f.id)).nlink);
    try std.testing.expectEqual(f.id, try env.core.lookup(ROOT_ID, "b"));
    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), try env.core.readFile(f.id, 0, &buf, 1_400));
    try std.testing.expectEqualStrings("abc", buf[0..3]);

    try env.core.unlink(ROOT_ID, "a", 1_500);
    try std.testing.expectEqual(@as(u32, 1), (try env.core.getattr(f.id)).nlink);
    try std.testing.expectEqual(@as(u64, 3), try env.core.staging.size(f.current_version_id.?));
    try std.testing.expectEqual(@as(usize, 3), try env.core.readFile(f.id, 0, &buf, 1_600));
    try std.testing.expectEqualStrings("abc", buf[0..3]);
}

test "schema v2: createFile marks staged_copy and unlink clears it" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const f = try env.core.createFile(ROOT_ID, "a", 0o644, 1000, 1001, 1_100);
    const vid = f.current_version_id.?;

    {
        var row = try env.core.index.db.prepare(
            "SELECT state, staged_copy FROM versions WHERE id = ?1",
        );
        defer row.finalize();
        try row.bindInt64(1, @intCast(vid));
        try std.testing.expectEqual(true, try row.step());
        try std.testing.expectEqual(@as(i64, 1), row.columnInt64(0));
        try std.testing.expectEqual(@as(i64, 1), row.columnInt64(1));
    }

    const info = try namespace.getVersionInfo(&env.core.index, vid);
    try std.testing.expectEqual(VersionState.staged, info.state);
    try std.testing.expectEqual(true, info.staged_copy);
    try std.testing.expectEqual(@as(u64, 0), info.size);
    try namespace.setStagedCopy(&env.core.index, vid, false);
    try std.testing.expectEqual(false, (try namespace.getVersionInfo(&env.core.index, vid)).staged_copy);
    try namespace.setStagedCopy(&env.core.index, vid, true);
    try std.testing.expectError(error.NotFound, namespace.getVersionInfo(&env.core.index, 999_999));
    try std.testing.expectError(error.NotFound, namespace.setStagedCopy(&env.core.index, 999_999, true));

    try env.core.unlink(ROOT_ID, "a", 1_200);

    var row = try env.core.index.db.prepare(
        "SELECT state, staged_copy, inode_id FROM versions WHERE id = ?1",
    );
    defer row.finalize();
    try row.bindInt64(1, @intCast(vid));
    try std.testing.expectEqual(true, try row.step());
    try std.testing.expectEqual(@as(i64, 3), row.columnInt64(0));
    try std.testing.expectEqual(@as(i64, 0), row.columnInt64(1));
    try std.testing.expect(row.columnIsNull(2));
}

test "schema v3: inode ids are never reused after unlink" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    try std.testing.expectEqual(ROOT_ID, (try env.core.getattr(ROOT_ID)).id);

    const a = try env.core.createFile(ROOT_ID, "a", 0o644, 1000, 1001, 1_100);
    const id1 = a.id;
    try env.core.unlink(ROOT_ID, "a", 1_200);
    const b = try env.core.createFile(ROOT_ID, "b", 0o644, 1000, 1001, 1_300);
    const id2 = b.id;
    try std.testing.expect(id2 > id1);
    try std.testing.expectEqual(@as(u64, 1), try env.core.lookup(ROOT_ID, "."));

    const d = try env.core.mkdir(ROOT_ID, "d", 0o755, 1000, 1001, 1_400);
    const s = try env.core.symlink(ROOT_ID, "s", "b", 1000, 1001, 1_500);
    try std.testing.expect(d.id > id2);
    try std.testing.expect(s.id > d.id);
}

test "unlink: last link marks version dead and removes staging blob" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const f = try env.core.createFile(ROOT_ID, "a", 0o644, 1000, 1001, 1_100);
    _ = try env.core.writeFile(f.id, 0, "abc", 1_200);
    const vid = f.current_version_id.?;
    try env.core.unlink(ROOT_ID, "a", 1_300);
    try std.testing.expectError(error.NotFound, env.core.lookup(ROOT_ID, "a"));
    try std.testing.expectError(error.NotFound, env.core.getattr(f.id));
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(vid));

    var version_row = try env.core.index.db.prepare(
        "SELECT state, inode_id FROM versions WHERE id = ?1",
    );
    defer version_row.finalize();
    try version_row.bindInt64(1, @intCast(vid));
    try std.testing.expectEqual(true, try version_row.step());
    try std.testing.expectEqual(
        @as(i64, @intCast(@backingInt(VersionState.dead))),
        version_row.columnInt64(0),
    );
    try std.testing.expect(version_row.columnIsNull(1));
}

test "symlink/readlink: target round-trip and kind checks" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const s = try env.core.symlink(ROOT_ID, "s", "target/path", 1000, 1001, 1_100);
    try std.testing.expectEqual(Kind.symlink, s.kind);
    try std.testing.expectEqual(@as(u16, 0o777), s.mode);
    try std.testing.expectEqual(@as(u64, 11), s.size);
    try std.testing.expectEqual(@as(?u64, null), s.current_version_id);

    const got = try env.core.readlink(std.testing.allocator, s.id);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("target/path", got);

    const f = try env.core.createFile(ROOT_ID, "f", 0o644, 1000, 1001, 1_200);
    try std.testing.expectError(error.NotSymlink, env.core.readlink(std.testing.allocator, f.id));
    var small_buf: [4]u8 = undefined;
    try std.testing.expectError(error.NotFile, env.core.readFile(s.id, 0, &small_buf, 1_300));
    try std.testing.expectError(error.InvalidArgument, env.core.symlink(ROOT_ID, "bad", "a\x00b", 1000, 1001, 1_300));
    var huge: [4097]u8 = undefined;
    for (&huge) |*c| c.* = 'x';
    try std.testing.expectError(error.InvalidArgument, env.core.symlink(ROOT_ID, "huge", &huge, 1000, 1001, 1_300));
}

test "link/unlink errors: wrong kinds, duplicates, missing names" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const f = try env.core.createFile(ROOT_ID, "f", 0o644, 1000, 1001, 1_100);
    const d = try env.core.mkdir(ROOT_ID, "d", 0o755, 1000, 1001, 1_100);
    const s = try env.core.symlink(ROOT_ID, "s", "f", 1000, 1001, 1_100);
    try env.core.link(ROOT_ID, "dup", f.id, 1_200);
    try std.testing.expectError(error.AlreadyExists, env.core.link(ROOT_ID, "dup", f.id, 1_300));
    try std.testing.expectError(error.IsDir, env.core.link(ROOT_ID, "ld", d.id, 1_300));
    try std.testing.expectError(error.NotSupported, env.core.link(ROOT_ID, "ls", s.id, 1_300));
    try std.testing.expectError(error.NotFound, env.core.link(ROOT_ID, "lm", 999, 1_300));
    try std.testing.expectError(error.IsDir, env.core.unlink(ROOT_ID, "d", 1_300));
    try std.testing.expectError(error.NotFound, env.core.unlink(ROOT_ID, "nope", 1_300));
    try std.testing.expectError(error.NotDir, env.core.rmdir(ROOT_ID, "f", 1_300));
    try std.testing.expectError(error.NotDir, env.core.rmdir(ROOT_ID, "s", 1_300));
}

test "metadata: chmod, chown, and utimens update inode fields" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const f = try env.core.createFile(ROOT_ID, "f", 0o644, 1000, 1001, 1_100);
    try env.core.chmod(f.id, 0o6755, 1_200);
    var info = try env.core.getattr(f.id);
    try std.testing.expectEqual(@as(u16, 0o6755), info.mode);
    try std.testing.expectEqual(@as(i64, 1_200), info.ctime_ns);

    try env.core.chown(f.id, 2000, null, 1_300);
    info = try env.core.getattr(f.id);
    try std.testing.expectEqual(@as(u32, 2000), info.uid);
    try std.testing.expectEqual(@as(u32, 1001), info.gid);
    try std.testing.expectEqual(@as(u16, 0o755), info.mode); // setuid/setgid cleared on non-dir

    try env.core.utimens(f.id, 5_000, null, 1_400);
    info = try env.core.getattr(f.id);
    try std.testing.expectEqual(@as(i64, 5_000), info.atime_ns);
    try std.testing.expectEqual(@as(i64, 1_400), info.mtime_ns);
    try std.testing.expectEqual(@as(i64, 1_400), info.ctime_ns);

    const d = try env.core.mkdir(ROOT_ID, "d", 0o2775, 1000, 1001, 1_500);
    try env.core.chown(d.id, 3000, 3001, 1_600);
    try std.testing.expectEqual(@as(u16, 0o2775), (try env.core.getattr(d.id)).mode); // dir bits kept
    try std.testing.expectError(error.NotFound, env.core.chmod(999, 0o600, 1_700));
    try std.testing.expectError(error.NotFound, env.core.chown(999, 1, 1, 1_700));
    try std.testing.expectError(error.NotFound, env.core.utimens(999, null, null, 1_700));
}

test "metadata: defaults, masking, and both-null chown" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const f = try env.core.createFile(ROOT_ID, "f", 0o644, 1000, 1001, 1_100);

    try env.core.chmod(f.id, 0o7777, 1_200);
    try std.testing.expectEqual(@as(u16, 0o7777), (try env.core.getattr(f.id)).mode);

    // both-null chown still updates ctime and clears setuid/setgid on non-dir
    try env.core.chown(f.id, null, null, 1_300);
    var info = try env.core.getattr(f.id);
    try std.testing.expectEqual(@as(u32, 1000), info.uid);
    try std.testing.expectEqual(@as(u32, 1001), info.gid);
    try std.testing.expectEqual(@as(u16, 0o1777), info.mode);
    try std.testing.expectEqual(@as(i64, 1_300), info.ctime_ns);

    try env.core.chown(f.id, null, 2000, 1_400);
    info = try env.core.getattr(f.id);
    try std.testing.expectEqual(@as(u32, 1000), info.uid);
    try std.testing.expectEqual(@as(u32, 2000), info.gid);

    try env.core.utimens(f.id, null, null, 1_500);
    info = try env.core.getattr(f.id);
    try std.testing.expectEqual(@as(i64, 1_500), info.atime_ns);
    try std.testing.expectEqual(@as(i64, 1_500), info.mtime_ns);
    try std.testing.expectEqual(@as(i64, 1_500), info.ctime_ns);
}

test "rename: files move within and across directories" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const d = try env.core.mkdir(ROOT_ID, "d", 0o755, 1000, 1001, 1_100);
    const f = try env.core.createFile(ROOT_ID, "f", 0o644, 1000, 1001, 1_200);
    _ = try env.core.writeFile(f.id, 0, "data", 1_300);

    try env.core.rename(ROOT_ID, "f", d.id, "g", 1_400);
    try std.testing.expectError(error.NotFound, env.core.lookup(ROOT_ID, "f"));
    try std.testing.expectEqual(f.id, try env.core.lookup(d.id, "g"));
    try std.testing.expectEqual(@as(i64, 1_400), (try env.core.getattr(f.id)).ctime_ns);
    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), try env.core.readFile(f.id, 0, &buf, 1_500));
    try std.testing.expectEqualStrings("data", buf[0..4]);

    const root_after_move = try env.core.getattr(ROOT_ID);
    try std.testing.expectEqual(@as(i64, 1_400), root_after_move.mtime_ns);
    try std.testing.expectEqual(@as(i64, 1_400), root_after_move.ctime_ns);
    const d_after_move = try env.core.getattr(d.id);
    try std.testing.expectEqual(@as(i64, 1_400), d_after_move.mtime_ns);
    try std.testing.expectEqual(@as(i64, 1_400), d_after_move.ctime_ns);

    // same path is a no-op success
    try env.core.rename(d.id, "g", d.id, "g", 1_600);
    try std.testing.expectEqual(@as(i64, 1_400), (try env.core.getattr(f.id)).ctime_ns);
    try std.testing.expectEqual(@as(i64, 1_400), (try env.core.getattr(d.id)).mtime_ns);
}

test "rename: overwrites files and frees replaced versions" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const src = try env.core.createFile(ROOT_ID, "src", 0o644, 1000, 1001, 1_100);
    _ = try env.core.writeFile(src.id, 0, "new", 1_200);
    const dst = try env.core.createFile(ROOT_ID, "dst", 0o644, 1000, 1001, 1_100);
    _ = try env.core.writeFile(dst.id, 0, "old", 1_200);
    const dst_vid = dst.current_version_id.?;

    try env.core.rename(ROOT_ID, "src", ROOT_ID, "dst", 1_300);
    try std.testing.expectEqual(src.id, try env.core.lookup(ROOT_ID, "dst"));
    try std.testing.expectError(error.NotFound, env.core.getattr(dst.id));
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(dst_vid));
    // versions row for dst_vid: state == dead, inode_id IS NULL
    var version_row = try env.core.index.db.prepare(
        "SELECT state, inode_id FROM versions WHERE id = ?1",
    );
    defer version_row.finalize();
    try version_row.bindInt64(1, @intCast(dst_vid));
    try std.testing.expectEqual(true, try version_row.step());
    try std.testing.expectEqual(
        @as(i64, @intCast(@backingInt(VersionState.dead))),
        version_row.columnInt64(0),
    );
    try std.testing.expect(version_row.columnIsNull(1));

    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), try env.core.readFile(src.id, 0, &buf, 1_400));
    try std.testing.expectEqualStrings("new", buf[0..3]);
}

test "rename: directory rules, link counts, and rollback" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const a = try env.core.mkdir(ROOT_ID, "a", 0o755, 1000, 1001, 1_100);
    const b = try env.core.mkdir(ROOT_ID, "b", 0o755, 1000, 1001, 1_100);
    _ = try env.core.mkdir(a.id, "child", 0o755, 1000, 1001, 1_200);

    // dir into its own descendant fails, state unchanged
    try std.testing.expectError(error.InvalidArgument, env.core.rename(ROOT_ID, "a", a.id, "a2", 1_300));
    try std.testing.expectEqual(a.id, try env.core.lookup(ROOT_ID, "a"));
    try std.testing.expectError(error.NotFound, env.core.lookup(a.id, "a2"));

    // move dir a into b: root nlink--, b nlink++
    try env.core.rename(ROOT_ID, "a", b.id, "a", 1_400);
    try std.testing.expectEqual(@as(u64, a.id), try env.core.lookup(b.id, "a"));
    try std.testing.expectEqual(@as(u32, 3), (try env.core.getattr(ROOT_ID)).nlink); // root: 2 + subdir b
    try std.testing.expectEqual(@as(u32, 3), (try env.core.getattr(b.id)).nlink); // b: 2 + subdir a

    // non-empty target dir rejected with no changes
    const c = try env.core.mkdir(ROOT_ID, "c", 0o755, 1000, 1001, 1_500);
    _ = try env.core.mkdir(c.id, "stuff", 0o755, 1000, 1001, 1_500);
    try std.testing.expectError(error.NotEmpty, env.core.rename(b.id, "a", ROOT_ID, "c", 1_600));
    try std.testing.expectEqual(@as(u64, a.id), try env.core.lookup(b.id, "a"));
    try std.testing.expectEqual(@as(u64, c.id), try env.core.lookup(ROOT_ID, "c"));

    // dir over empty dir succeeds; file over dir / dir over file rejected
    const empty = try env.core.mkdir(ROOT_ID, "empty", 0o755, 1000, 1001, 1_700);
    try env.core.rename(ROOT_ID, "c", ROOT_ID, "empty", 1_800);
    try std.testing.expectError(error.NotFound, env.core.getattr(empty.id));
    try std.testing.expectEqual(c.id, try env.core.lookup(ROOT_ID, "empty"));

    _ = try env.core.createFile(ROOT_ID, "f", 0o644, 1000, 1001, 1_900);
    try std.testing.expectError(error.NotDir, env.core.rename(ROOT_ID, "empty", ROOT_ID, "f", 2_000));
    try std.testing.expectError(error.IsDir, env.core.rename(ROOT_ID, "f", ROOT_ID, "empty", 2_000));
}

test "rename: overwriting a hard-linked target keeps other link and content" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const src = try env.core.createFile(ROOT_ID, "src", 0o644, 1000, 1001, 1_100);
    _ = try env.core.writeFile(src.id, 0, "new", 1_200);
    const dst = try env.core.createFile(ROOT_ID, "dst", 0o644, 1000, 1001, 1_100);
    _ = try env.core.writeFile(dst.id, 0, "old", 1_200);
    const dst_vid = dst.current_version_id.?;
    try env.core.link(ROOT_ID, "dst2", dst.id, 1_250);
    try std.testing.expectEqual(@as(u32, 2), (try env.core.getattr(dst.id)).nlink);

    try env.core.rename(ROOT_ID, "src", ROOT_ID, "dst", 1_300);
    try std.testing.expectEqual(src.id, try env.core.lookup(ROOT_ID, "dst"));
    try std.testing.expectEqual(dst.id, try env.core.lookup(ROOT_ID, "dst2"));
    try std.testing.expectEqual(@as(u32, 1), (try env.core.getattr(dst.id)).nlink);
    try std.testing.expectEqual(@as(u64, 3), try env.core.staging.size(dst_vid));

    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), try env.core.readFile(dst.id, 0, &buf, 1_400));
    try std.testing.expectEqualStrings("old", buf[0..3]);

    var version_row = try env.core.index.db.prepare(
        "SELECT state, inode_id FROM versions WHERE id = ?1",
    );
    defer version_row.finalize();
    try version_row.bindInt64(1, @intCast(dst_vid));
    try std.testing.expectEqual(true, try version_row.step());
    try std.testing.expectEqual(
        @as(i64, @intCast(@backingInt(VersionState.staged))),
        version_row.columnInt64(0),
    );
    try std.testing.expectEqual(@as(i64, @intCast(dst.id)), version_row.columnInt64(1));

    // renaming one hard link over another name of the same inode is a no-op
    try env.core.link(ROOT_ID, "dst3", src.id, 1_500);
    const before = try env.core.getattr(src.id);
    try env.core.rename(ROOT_ID, "dst", ROOT_ID, "dst3", 1_600);
    try std.testing.expectEqual(src.id, try env.core.lookup(ROOT_ID, "dst"));
    try std.testing.expectEqual(src.id, try env.core.lookup(ROOT_ID, "dst3"));
    const after = try env.core.getattr(src.id);
    try std.testing.expectEqual(@as(u32, 2), after.nlink);
    try std.testing.expectEqual(before.ctime_ns, after.ctime_ns);
}

test "rename: directory overwrite across parents preserves link counts" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const a = try env.core.mkdir(ROOT_ID, "a", 0o755, 1000, 1001, 1_100);
    const b = try env.core.mkdir(ROOT_ID, "b", 0o755, 1000, 1001, 1_100);
    const x = try env.core.mkdir(a.id, "x", 0o755, 1000, 1001, 1_200);
    const y = try env.core.mkdir(b.id, "y", 0o755, 1000, 1001, 1_200);

    try env.core.rename(a.id, "x", b.id, "y", 1_300);
    try std.testing.expectEqual(x.id, try env.core.lookup(b.id, "y"));
    try std.testing.expectError(error.NotFound, env.core.getattr(y.id));
    try std.testing.expectEqual(@as(u32, 4), (try env.core.getattr(ROOT_ID)).nlink); // root: 2 + a + b
    try std.testing.expectEqual(@as(u32, 2), (try env.core.getattr(a.id)).nlink); // a lost x
    try std.testing.expectEqual(@as(u32, 3), (try env.core.getattr(b.id)).nlink); // b kept one subdir (x)
    try std.testing.expectEqual(@as(u32, 2), (try env.core.getattr(x.id)).nlink);
}

test "rename: failed calls leave rows, links, metadata, and blobs unchanged" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const d = try env.core.mkdir(ROOT_ID, "d", 0o755, 1000, 1001, 1_100);
    _ = try env.core.mkdir(d.id, "sub", 0o755, 1000, 1001, 1_100);
    const c = try env.core.mkdir(ROOT_ID, "c", 0o755, 1000, 1001, 1_100);
    _ = try env.core.mkdir(c.id, "stuff", 0o755, 1000, 1001, 1_100);
    const f = try env.core.createFile(ROOT_ID, "f", 0o644, 1000, 1001, 1_200);
    _ = try env.core.writeFile(f.id, 0, "abc", 1_300);
    const t = try env.core.createFile(ROOT_ID, "t", 0o644, 1000, 1001, 1_200);
    _ = try env.core.writeFile(t.id, 0, "xyz", 1_300);
    const f_vid = f.current_version_id.?;
    const t_vid = t.current_version_id.?;

    const counts_before = try testRowCounts(&env.core);
    const root_before = try env.core.getattr(ROOT_ID);
    const d_before = try env.core.getattr(d.id);
    const c_before = try env.core.getattr(c.id);
    const f_before = try env.core.getattr(f.id);
    const t_before = try env.core.getattr(t.id);

    // non-empty target dir
    try std.testing.expectError(error.NotEmpty, env.core.rename(ROOT_ID, "d", ROOT_ID, "c", 2_000));
    // move dir into its descendant
    try std.testing.expectError(error.InvalidArgument, env.core.rename(ROOT_ID, "d", d.id, "moved", 2_000));
    // type mismatches
    try std.testing.expectError(error.IsDir, env.core.rename(ROOT_ID, "f", ROOT_ID, "c", 2_000));
    try std.testing.expectError(error.NotDir, env.core.rename(ROOT_ID, "d", ROOT_ID, "f", 2_000));
    // invalid names
    try std.testing.expectError(error.InvalidName, env.core.rename(ROOT_ID, "", ROOT_ID, "x", 2_000));
    try std.testing.expectError(error.InvalidName, env.core.rename(ROOT_ID, "f", ROOT_ID, "a/b", 2_000));
    var long_name: [256]u8 = undefined;
    for (&long_name) |*ch| ch.* = 'a';
    try std.testing.expectError(error.NameTooLong, env.core.rename(ROOT_ID, long_name[0..], ROOT_ID, "x", 2_000));
    // missing or non-directory parents
    try std.testing.expectError(error.NotFound, env.core.rename(ROOT_ID, "nope", ROOT_ID, "x", 2_000));
    try std.testing.expectError(error.NotFound, env.core.rename(999, "f", ROOT_ID, "x", 2_000));
    try std.testing.expectError(error.NotFound, env.core.rename(ROOT_ID, "f", 999, "x", 2_000));
    try std.testing.expectError(error.NotDir, env.core.rename(f.id, "f", ROOT_ID, "x", 2_000));
    try std.testing.expectError(error.NotDir, env.core.rename(ROOT_ID, "f", f.id, "x", 2_000));

    const counts_after = try testRowCounts(&env.core);
    try std.testing.expectEqualSlices(i64, &counts_before, &counts_after);
    const root_after = try env.core.getattr(ROOT_ID);
    try std.testing.expectEqual(root_before.nlink, root_after.nlink);
    try std.testing.expectEqual(root_before.mtime_ns, root_after.mtime_ns);
    try std.testing.expectEqual(root_before.ctime_ns, root_after.ctime_ns);
    try std.testing.expectEqual(d_before.nlink, (try env.core.getattr(d.id)).nlink);
    try std.testing.expectEqual(c_before.nlink, (try env.core.getattr(c.id)).nlink);
    try std.testing.expectEqual(f_before.ctime_ns, (try env.core.getattr(f.id)).ctime_ns);
    try std.testing.expectEqual(t_before.nlink, (try env.core.getattr(t.id)).nlink);
    try std.testing.expectEqual(d.id, try env.core.lookup(ROOT_ID, "d"));
    try std.testing.expectEqual(c.id, try env.core.lookup(ROOT_ID, "c"));
    try std.testing.expectEqual(f.id, try env.core.lookup(ROOT_ID, "f"));
    try std.testing.expectEqual(t.id, try env.core.lookup(ROOT_ID, "t"));
    try std.testing.expectEqual(@as(u64, 3), try env.core.staging.size(f_vid));
    try std.testing.expectEqual(@as(u64, 3), try env.core.staging.size(t_vid));

    var version_row = try env.core.index.db.prepare(
        "SELECT state, inode_id FROM versions WHERE id = ?1",
    );
    defer version_row.finalize();
    try version_row.bindInt64(1, @intCast(t_vid));
    try std.testing.expectEqual(true, try version_row.step());
    try std.testing.expectEqual(
        @as(i64, @intCast(@backingInt(VersionState.staged))),
        version_row.columnInt64(0),
    );
    try std.testing.expectEqual(@as(i64, @intCast(t.id)), version_row.columnInt64(1));
}

test "core: namespace and staged data survive close and reopen" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const index_path = try test_support.tmpPath(std.testing.allocator, &tmp, "index.db");
    defer std.testing.allocator.free(index_path);
    const staging_root = try test_support.tmpPath(std.testing.allocator, &tmp, "staging");
    defer std.testing.allocator.free(staging_root);

    var file_id: u64 = 0;
    {
        var core = try Core.open(std.testing.io, std.testing.allocator, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 1_000,
        });
        defer core.close();
        const d = try core.mkdir(ROOT_ID, "docs", 0o755, 1000, 1000, 1_100);
        const f = try core.createFile(d.id, "a.txt", 0o644, 1000, 1000, 1_200);
        file_id = f.id;
        _ = try core.writeFile(f.id, 0, "hello", 1_300);
        _ = try core.writeFile(f.id, 8, "xy", 1_400);
        const s = try core.symlink(d.id, "s", "a.txt", 1000, 1000, 1_500);
        _ = s;
    }
    {
        var core = try Core.open(std.testing.io, std.testing.allocator, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 9_999,
        });
        defer core.close();
        try std.testing.expectEqual(@as(i64, 1_100), (try core.getattr(ROOT_ID)).mtime_ns); // mkdir updated it
        const d_id = try core.lookup(ROOT_ID, "docs");
        try std.testing.expectEqual(file_id, try core.lookup(d_id, "a.txt"));
        const entries = try core.readdir(std.testing.allocator, d_id);
        defer core.freeDirEntries(std.testing.allocator, entries);
        try std.testing.expectEqual(@as(usize, 2), entries.len);
        var buf: [10]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 10), try core.readFile(file_id, 0, &buf, 10_000));
        try std.testing.expectEqualSlices(u8, "hello\x00\x00\x00xy", buf[0..10]);
    }
}

test "core tape plumbing: open scans inventory, initializeTape, listTapes, request/run jobs" {
    const alloc = std.testing.allocator;
    const slots = [_]?[]const u8{ null, "T1" };
    var env = try TapeEnv.init(1_000, &slots, 10_000, .{});
    defer env.deinit();

    {
        const infos = try env.core.listTapes(alloc);
        defer env.core.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 1), infos.len);
        try std.testing.expectEqualStrings("T1", infos[0].barcode);
        try std.testing.expectEqual(tape_types.TapeState.unformatted, infos[0].state);
        try std.testing.expectEqual(@as(?u32, 2), infos[0].slot);
        try std.testing.expect(infos[0].tape_uuid == null);
        try std.testing.expectEqual(@as(u64, 0), infos[0].capacity_bytes);
    }

    try env.core.initializeTape("T1", 1_100);
    {
        const infos = try env.core.listTapes(alloc);
        defer env.core.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 1), infos.len);
        try std.testing.expectEqualStrings("T1", infos[0].barcode);
        try std.testing.expectEqual(tape_types.TapeState.blank, infos[0].state);
        try std.testing.expect(infos[0].tape_uuid != null);
        try std.testing.expectEqual(@as(?u32, 2), infos[0].slot);
        try std.testing.expectEqual(@as(u64, 10_000), infos[0].capacity_bytes);
        try std.testing.expectEqual(@as(i64, 1_100), infos[0].created_ns);
        try std.testing.expectEqual(@as(i64, 1_100), infos[0].updated_ns);
    }

    try std.testing.expectError(error.TapeNotFound, env.core.initializeTape("MISSING", 1_150));

    const f = try env.core.createFile(ROOT_ID, "f", 0o644, 1000, 1000, 2_000);
    _ = try env.core.writeFile(f.id, 0, "abc", 2_000);
    const vid = f.current_version_id.?;
    try std.testing.expectEqual(@as(u64, 3), try env.core.stagingUsageBytes());

    const job = try env.core.requestJob(.seal_pressure, null, 2_000);
    try std.testing.expectEqual(@as(usize, 1), try env.core.runPendingJobs(2_000, 10));

    try std.testing.expectEqual(
        VersionState.archived,
        (try namespace.getVersionInfo(&env.core.index, vid)).state,
    );
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(vid));
    try std.testing.expectEqual(tape_types.JobState.done, try tape_jobs.getState(&env.core.index, job));
    {
        const infos = try env.core.listTapes(alloc);
        defer env.core.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 1), infos.len);
        try std.testing.expectEqual(tape_types.TapeState.active, infos[0].state);
        try std.testing.expectEqual(@as(u64, 3), infos[0].used_bytes);
    }
}

test "core tape queue: failure marks job failed and keeps staging; dedup/priority via requestJob" {
    const slots = [_]?[]const u8{"T1"};
    var env = try TapeEnv.init(1_000, &slots, 10_000, .{});
    defer env.deinit();

    try env.core.initializeTape("T1", 1_100);
    const f = try env.core.createFile(ROOT_ID, "f", 0o644, 1000, 1000, 1_200);
    _ = try env.core.writeFile(f.id, 0, "abc", 1_200);
    const vid = f.current_version_id.?;

    env.emulator.failNextWrites(1);
    const job = try env.core.requestJob(.seal_pressure, null, 2_000);
    try std.testing.expectError(error.WriteFailed, env.core.runPendingJobs(2_000, 10));
    try std.testing.expectEqual(tape_types.JobState.failed, try tape_jobs.getState(&env.core.index, job));
    {
        const info = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expectEqual(VersionState.staged, info.state);
        try std.testing.expect(info.staged_copy);
    }
    try std.testing.expectEqual(@as(u64, 3), try env.core.stagingUsageBytes());
    try std.testing.expectEqual(@as(u64, 3), try env.core.staging.size(vid));
    {
        var buf: [4]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 3), try env.core.staging.readAt(vid, 0, buf[0..3]));
        try std.testing.expectEqualStrings("abc", buf[0..3]);
    }

    // seal_idle (priority 30) is queued first, seal_pressure (priority 20) runs before it.
    const idle_job = try env.core.requestJob(.seal_idle, null, 2_100);
    const retry = try env.core.requestJob(.seal_pressure, null, 2_100);
    try std.testing.expect(retry != job);
    try std.testing.expect(retry != idle_job);
    try std.testing.expectEqual(@as(usize, 1), try env.core.runPendingJobs(2_100, 1));
    try std.testing.expectEqual(tape_types.JobState.done, try tape_jobs.getState(&env.core.index, retry));
    try std.testing.expectEqual(tape_types.JobState.pending, try tape_jobs.getState(&env.core.index, idle_job));
    try std.testing.expectEqual(
        VersionState.archived,
        (try namespace.getVersionInfo(&env.core.index, vid)).state,
    );
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());
    try std.testing.expectEqual(@as(usize, 1), try env.core.runPendingJobs(2_100, 10));
    try std.testing.expectEqual(tape_types.JobState.done, try tape_jobs.getState(&env.core.index, idle_job));

    const idle_a = try env.core.requestJob(.seal_idle, null, 2_200);
    const idle_b = try env.core.requestJob(.seal_idle, null, 2_300);
    try std.testing.expectEqual(idle_a, idle_b);
    try std.testing.expectEqual(@as(usize, 0), try env.core.runPendingJobs(2_300, 0));
    try std.testing.expectEqual(tape_types.JobState.pending, try tape_jobs.getState(&env.core.index, idle_a));
}

test "core tape no usable tape: uninitialized/foreign tapes not auto-used, seal job fails cleanly" {
    const alloc = std.testing.allocator;
    const slots = [_]?[]const u8{ "U1", "F1" };
    var env = try TapeEnv.init(1_000, &slots, 10_000, .{});
    defer env.deinit();

    try env.core.index.db.exec("UPDATE tapes SET state = 8 WHERE barcode = 'F1'");
    {
        const infos = try env.core.listTapes(alloc);
        defer env.core.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 2), infos.len);
        try std.testing.expectEqual(tape_types.TapeState.unformatted, infos[0].state);
        try std.testing.expectEqual(tape_types.TapeState.foreign, infos[1].state);
    }

    const f = try env.core.createFile(ROOT_ID, "f", 0o644, 1000, 1000, 1_200);
    _ = try env.core.writeFile(f.id, 0, "abc", 1_200);
    const vid = f.current_version_id.?;

    const failed_job = try env.core.requestJob(.seal_pressure, null, 2_000);
    try std.testing.expectError(error.NoUsableTape, env.core.runPendingJobs(2_000, 10));
    try std.testing.expectEqual(tape_types.JobState.failed, try tape_jobs.getState(&env.core.index, failed_job));
    {
        const info = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expectEqual(VersionState.staged, info.state);
        try std.testing.expect(info.staged_copy);
    }
    try std.testing.expectEqual(@as(u64, 3), try env.core.stagingUsageBytes());
    try std.testing.expectEqual(@as(u64, 3), try env.core.staging.size(vid));
    {
        const infos = try env.core.listTapes(alloc);
        defer env.core.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(tape_types.TapeState.unformatted, infos[0].state);
        try std.testing.expectEqual(tape_types.TapeState.foreign, infos[1].state);
    }

    try env.core.initializeTape("U1", 3_000);
    const seal_job = try env.core.requestJob(.seal_pressure, null, 3_100);
    try std.testing.expectEqual(@as(usize, 1), try env.core.runPendingJobs(3_100, 10));
    try std.testing.expectEqual(tape_types.JobState.done, try tape_jobs.getState(&env.core.index, seal_job));
    try std.testing.expectEqual(
        VersionState.archived,
        (try namespace.getVersionInfo(&env.core.index, vid)).state,
    );
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());
    {
        const infos = try env.core.listTapes(alloc);
        defer env.core.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 2), infos.len);
        try std.testing.expectEqual(tape_types.TapeState.active, infos[0].state);
        try std.testing.expectEqual(@as(u64, 3), infos[0].used_bytes);
        try std.testing.expectEqual(tape_types.TapeState.foreign, infos[1].state);
        try std.testing.expectEqual(@as(u64, 0), infos[1].used_bytes);
    }
}

test "core tape: APIs return NoTapeBackend when no backend is configured" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    try std.testing.expect(env.core.tape == null);
    try std.testing.expectError(error.NoTapeBackend, env.core.refreshInventory(1_100));
    try std.testing.expectError(error.NoTapeBackend, env.core.initializeTape("T1", 1_100));
    try std.testing.expectError(error.NoTapeBackend, env.core.listTapes(std.testing.allocator));
    try std.testing.expectError(error.NoTapeBackend, env.core.requestJob(.seal_pressure, null, 1_100));
    try std.testing.expectError(error.NoTapeBackend, env.core.runPendingJobs(1_100, 1));
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());
}

test "core: read archived file recalls clean copy; evict removes it and reread recalls" {
    const slots = [_]?[]const u8{"T1"};
    var env = try TapeEnv.init(1_000, &slots, 100_000, .{});
    defer env.deinit();

    try env.core.initializeTape("T1", 1_000);
    const f = try env.core.createFile(ROOT_ID, "a", 0o644, 1000, 1000, 1_100);
    _ = try env.core.writeFile(f.id, 0, "hello", 1_100);
    const vid = f.current_version_id.?;

    const job = try env.core.requestJob(.seal_pressure, null, 2_000);
    try std.testing.expectEqual(@as(usize, 1), try env.core.runPendingJobs(2_000, 10));
    try std.testing.expectEqual(
        tape_types.JobState.done,
        try tape_jobs.getState(&env.core.index, job),
    );
    {
        const info = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expectEqual(VersionState.archived, info.state);
        try std.testing.expect(!info.staged_copy);
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());

    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 5), try env.core.readFile(f.id, 0, &buf, 3_000));
    try std.testing.expectEqualStrings("hello", buf[0..5]);
    {
        const info = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expectEqual(VersionState.archived, info.state);
        try std.testing.expect(info.staged_copy);
    }
    try std.testing.expectEqual(@as(u64, 5), try env.core.stagingUsageBytes());

    try env.core.evictCleanRecall(f.id);
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());
    try std.testing.expect(!(try namespace.getVersionInfo(&env.core.index, vid)).staged_copy);

    try std.testing.expectEqual(@as(usize, 5), try env.core.readFile(f.id, 0, &buf, 4_000));
    try std.testing.expectEqualStrings("hello", buf[0..5]);
    try std.testing.expect((try namespace.getVersionInfo(&env.core.index, vid)).staged_copy);
}

test "core: write and truncate of archived file promote to staged version, old live until seal" {
    const slots = [_]?[]const u8{"T1"};
    var env = try TapeEnv.init(1_000, &slots, 100_000, .{});
    defer env.deinit();

    try env.core.initializeTape("T1", 1_000);
    const f = try env.core.createFile(ROOT_ID, "a", 0o644, 1000, 1000, 1_100);
    _ = try env.core.writeFile(f.id, 0, "hello", 1_100);
    const v1 = f.current_version_id.?;

    _ = try env.core.requestJob(.seal_pressure, null, 2_000);
    try std.testing.expectEqual(@as(usize, 1), try env.core.runPendingJobs(2_000, 10));
    {
        const info = try namespace.getVersionInfo(&env.core.index, v1);
        try std.testing.expectEqual(VersionState.archived, info.state);
        try std.testing.expect(!info.staged_copy);
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());

    try std.testing.expectEqual(@as(usize, 2), try env.core.writeFile(f.id, 1, "XY", 3_000));
    const v2 = (try env.core.getattr(f.id)).current_version_id.?;
    try std.testing.expect(v2 != v1);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 5), try env.core.readFile(f.id, 0, &buf, 3_100));
    try std.testing.expectEqualStrings("hXYlo", buf[0..5]);
    {
        const info1 = try namespace.getVersionInfo(&env.core.index, v1);
        try std.testing.expectEqual(VersionState.archived, info1.state);
        try std.testing.expect(!info1.staged_copy);
        const info2 = try namespace.getVersionInfo(&env.core.index, v2);
        try std.testing.expectEqual(VersionState.staged, info2.state);
        try std.testing.expect(info2.staged_copy);
        try std.testing.expectEqual(@as(u64, 5), info2.size);
    }
    try std.testing.expectEqual(@as(u64, 5), try env.core.stagingUsageBytes());

    _ = try env.core.requestJob(.seal_pressure, null, 3_200);
    try std.testing.expectEqual(@as(usize, 1), try env.core.runPendingJobs(3_200, 10));
    {
        const info1 = try namespace.getVersionInfo(&env.core.index, v1);
        try std.testing.expectEqual(VersionState.dead, info1.state);
        const info2 = try namespace.getVersionInfo(&env.core.index, v2);
        try std.testing.expectEqual(VersionState.archived, info2.state);
        try std.testing.expect(!info2.staged_copy);
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());
    try std.testing.expect(try testVersionExtentCount(&env.core, v1) > 0);

    try std.testing.expectEqual(@as(usize, 5), try env.core.readFile(f.id, 0, &buf, 3_300));
    try std.testing.expectEqualStrings("hXYlo", buf[0..5]);
    try env.core.evictCleanRecall(f.id);
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());

    try env.core.truncate(f.id, 3, 4_000);
    const v3 = (try env.core.getattr(f.id)).current_version_id.?;
    try std.testing.expect(v3 != v2);
    try std.testing.expectEqual(@as(usize, 3), try env.core.readFile(f.id, 0, &buf, 4_100));
    try std.testing.expectEqualStrings("hXY", buf[0..3]);

    _ = try env.core.requestJob(.seal_pressure, null, 4_200);
    try std.testing.expectEqual(@as(usize, 1), try env.core.runPendingJobs(4_200, 10));
    {
        const info2 = try namespace.getVersionInfo(&env.core.index, v2);
        try std.testing.expectEqual(VersionState.dead, info2.state);
        const info3 = try namespace.getVersionInfo(&env.core.index, v3);
        try std.testing.expectEqual(VersionState.archived, info3.state);
        try std.testing.expectEqual(@as(u64, 3), info3.size);
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());
    try std.testing.expectEqual(@as(usize, 3), try env.core.readFile(f.id, 0, &buf, 4_300));
    try std.testing.expectEqualStrings("hXY", buf[0..3]);
}

test "core: read archived file with missing tape fails TapeMissing, staging untouched; reinsert works" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const index_path = try test_support.tmpPath(alloc, &tmp, "index.db");
    defer alloc.free(index_path);
    const staging_root = try test_support.tmpPath(alloc, &tmp, "staging");
    defer alloc.free(staging_root);
    const library_root = try test_support.tmpPath(alloc, &tmp, "library");
    defer alloc.free(library_root);

    var file_id: u64 = 0;
    var vid: u64 = 0;
    {
        const slots = [_]?[]const u8{"T1"};
        var emulator = try Emulator.init(std.testing.io, alloc, library_root, .{
            .slots = &slots,
            .tape_capacity_bytes = 100_000,
        });
        var core = try Core.open(std.testing.io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 1_000,
            .tape_backend = emulator.backend(),
        });
        try core.initializeTape("T1", 1_000);
        const f = try core.createFile(ROOT_ID, "a", 0o644, 1000, 1000, 1_100);
        file_id = f.id;
        vid = f.current_version_id.?;
        _ = try core.writeFile(f.id, 0, "hello", 1_100);
        _ = try core.requestJob(.seal_pressure, null, 2_000);
        try std.testing.expectEqual(@as(usize, 1), try core.runPendingJobs(2_000, 10));
        try std.testing.expectEqual(@as(u64, 0), try core.stagingUsageBytes());
        core.close();
        emulator.deinit();
    }
    {
        const slots = [_]?[]const u8{null};
        var emulator = try Emulator.init(std.testing.io, alloc, library_root, .{
            .slots = &slots,
            .tape_capacity_bytes = 100_000,
        });
        var core = try Core.open(std.testing.io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 3_000,
            .tape_backend = emulator.backend(),
        });
        {
            const infos = try core.listTapes(alloc);
            defer core.freeTapeInfos(alloc, infos);
            try std.testing.expectEqual(@as(usize, 1), infos.len);
            try std.testing.expectEqual(tape_types.TapeState.missing, infos[0].state);
        }
        var buf: [16]u8 = undefined;
        try std.testing.expectError(error.TapeMissing, core.readFile(file_id, 0, &buf, 3_100));
        {
            const info = try namespace.getVersionInfo(&core.index, vid);
            try std.testing.expectEqual(VersionState.archived, info.state);
            try std.testing.expect(!info.staged_copy);
        }
        try std.testing.expectEqual(@as(u64, 0), try core.stagingUsageBytes());
        core.close();
        emulator.deinit();
    }
    {
        const slots = [_]?[]const u8{"T1"};
        var emulator = try Emulator.init(std.testing.io, alloc, library_root, .{
            .slots = &slots,
            .tape_capacity_bytes = 100_000,
        });
        var core = try Core.open(std.testing.io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 4_000,
            .tape_backend = emulator.backend(),
        });
        var buf: [16]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 5), try core.readFile(file_id, 0, &buf, 4_100));
        try std.testing.expectEqualStrings("hello", buf[0..5]);
        core.close();
        emulator.deinit();
    }
}

test "core: runMaintenance seals idle and pressure files and reclaims dead tapes" {
    const alloc = std.testing.allocator;
    const slots = [_]?[]const u8{ "T1", "T2" };
    var env = try TapeEnv.init(1_000, &slots, 100_000, .{
        .chunk_target_bytes = 100,
        .staging_low_watermark_bytes = 0,
        .staging_high_watermark_bytes = 10,
        .seal_idle_ns = 100,
        .reclaim_dead_percent = 25,
    });
    defer env.deinit();

    try env.core.initializeTape("T1", 1_000);
    try env.core.initializeTape("T2", 1_000);

    const a_bytes = "0123456789012345678901234567890123456789";
    const a = try env.core.createFile(ROOT_ID, "a", 0o644, 1000, 1000, 1_000);
    _ = try env.core.writeFile(a.id, 0, a_bytes, 1_000);
    const a_vid = a.current_version_id.?;

    try env.core.runMaintenance(2_000);
    {
        const info = try namespace.getVersionInfo(&env.core.index, a_vid);
        try std.testing.expectEqual(VersionState.archived, info.state);
        try std.testing.expect(!info.staged_copy);
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());
    {
        const infos = try env.core.listTapes(alloc);
        defer env.core.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 2), infos.len);
        try std.testing.expectEqual(tape_types.TapeState.active, infos[0].state);
        try std.testing.expectEqual(@as(u64, 40), infos[0].used_bytes);
        try std.testing.expectEqual(tape_types.TapeState.blank, infos[1].state);
    }

    const b_bytes = "abcdefghijklmnopqrstuvwxyz0123456789ABCD";
    const b = try env.core.createFile(ROOT_ID, "b", 0o644, 1000, 1000, 2_000);
    _ = try env.core.writeFile(b.id, 0, b_bytes, 2_000);
    _ = try env.core.requestJob(.seal_pressure, null, 2_000);
    try std.testing.expectEqual(@as(usize, 1), try env.core.runPendingJobs(2_000, 10));
    try env.core.unlink(ROOT_ID, "b", 2_100);
    try env.core.index.db.exec("UPDATE tapes SET state = 4 WHERE id = 1");

    try env.core.runMaintenance(3_000);
    {
        const infos = try env.core.listTapes(alloc);
        defer env.core.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 2), infos.len);
        try std.testing.expectEqual(tape_types.TapeState.blank, infos[0].state);
        try std.testing.expectEqual(@as(u64, 0), infos[0].used_bytes);
        try std.testing.expectEqual(tape_types.TapeState.active, infos[1].state);
        try std.testing.expectEqual(@as(u64, 40), infos[1].used_bytes);
    }

    var buf: [64]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 40), try env.core.readFile(a.id, 0, &buf, 4_000));
    try std.testing.expectEqualStrings(a_bytes, buf[0..40]);
    try env.core.evictCleanRecall(a.id);
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());
    try std.testing.expectEqual(@as(usize, 40), try env.core.readFile(a.id, 0, &buf, 4_100));
    try std.testing.expectEqualStrings(a_bytes, buf[0..40]);
    try env.core.evictCleanRecall(a.id);
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());

    // Watermark pressure: c is fresh (not idle) but crosses the high watermark.
    const c = try env.core.createFile(ROOT_ID, "c", 0o644, 1000, 1000, 4_200);
    _ = try env.core.writeFile(c.id, 0, "0123456789", 4_200);
    const c_vid = c.current_version_id.?;
    try env.core.runMaintenance(4_250);
    {
        const info = try namespace.getVersionInfo(&env.core.index, c_vid);
        try std.testing.expectEqual(VersionState.archived, info.state);
        try std.testing.expect(!info.staged_copy);
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());
}

test "core: runMaintenance with no usable tape returns NoUsableTape and keeps staging" {
    const alloc = std.testing.allocator;
    const slots = [_]?[]const u8{"U1"};
    var env = try TapeEnv.init(1_000, &slots, 10_000, .{ .seal_idle_ns = 0 });
    defer env.deinit();

    const f = try env.core.createFile(ROOT_ID, "f", 0o644, 1000, 1000, 1_100);
    _ = try env.core.writeFile(f.id, 0, "abc", 1_100);
    const vid = f.current_version_id.?;

    try std.testing.expectError(error.NoUsableTape, env.core.runMaintenance(2_000));
    {
        const info = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expectEqual(VersionState.staged, info.state);
        try std.testing.expect(info.staged_copy);
    }
    try std.testing.expectEqual(@as(u64, 3), try env.core.stagingUsageBytes());
    try std.testing.expectEqual(@as(u64, 3), try env.core.staging.size(vid));
    var buf: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), try env.core.staging.readAt(vid, 0, buf[0..3]));
    try std.testing.expectEqualStrings("abc", buf[0..3]);
    {
        const infos = try env.core.listTapes(alloc);
        defer env.core.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 1), infos.len);
        try std.testing.expectEqual(tape_types.TapeState.unformatted, infos[0].state);
    }
}

test "core: Phase 1B lifecycle write, seal, recall, edit, delete, reclaim across reopen" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const index_path = try test_support.tmpPath(alloc, &tmp, "index.db");
    defer alloc.free(index_path);
    const staging_root = try test_support.tmpPath(alloc, &tmp, "staging");
    defer alloc.free(staging_root);
    const library_root = try test_support.tmpPath(alloc, &tmp, "library");
    defer alloc.free(library_root);

    const slots = [_]?[]const u8{ "T1", "T2" };
    const capacity: u64 = 100_000;
    const policy: TapePolicy = .{
        .chunk_target_bytes = 64,
        .seal_idle_ns = 100,
        .staging_high_watermark_bytes = std.math.maxInt(u64),
        .staging_low_watermark_bytes = 0,
        .reclaim_dead_percent = 25,
    };

    var docs_id: u64 = 0;
    var a_id: u64 = 0;
    var a_v1: u64 = 0;
    var a_v2: u64 = 0;
    var b_vid: u64 = 0;
    var t1_uuid: [16]u8 = undefined;
    var t2_uuid: [16]u8 = undefined;

    // Phase A: full lifecycle on a fresh index.
    {
        const emu = try alloc.create(Emulator);
        defer alloc.destroy(emu);
        emu.* = try Emulator.init(std.testing.io, alloc, library_root, .{
            .slots = &slots,
            .tape_capacity_bytes = capacity,
        });
        defer emu.deinit();
        var core = try Core.open(std.testing.io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 1_000,
            .tape_backend = emu.backend(),
            .tape_policy = policy,
        });
        defer core.close();

        try core.initializeTape("T1", 1_001);
        try core.initializeTape("T2", 1_001);

        const docs = try core.mkdir(ROOT_ID, "docs", 0o755, 1000, 1000, 1_010);
        docs_id = docs.id;
        const fa = try core.createFile(docs.id, "a.txt", 0o644, 1000, 1000, 1_020);
        a_id = fa.id;
        a_v1 = fa.current_version_id.?;
        try std.testing.expectEqual(@as(usize, 11), try core.writeFile(fa.id, 0, "hello world", 1_020));

        // Idle maintenance seals a.txt to T1 (first blank tape by id).
        try core.runMaintenance(1_520);
        {
            const info = try namespace.getVersionInfo(&core.index, a_v1);
            try std.testing.expectEqual(VersionState.archived, info.state);
            try std.testing.expect(!info.staged_copy);
        }
        try std.testing.expectEqual(@as(u64, 0), try core.stagingUsageBytes());

        var buf: [32]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 11), try core.readFile(a_id, 0, &buf, 1_600));
        try std.testing.expectEqualStrings("hello world", buf[0..11]);
        try std.testing.expectEqual(@as(u64, 11), try core.stagingUsageBytes());
        try core.evictCleanRecall(a_id);
        try std.testing.expectEqual(@as(u64, 0), try core.stagingUsageBytes());
        try std.testing.expect(!(try namespace.getVersionInfo(&core.index, a_v1)).staged_copy);

        // Edit offset 0 of the archived file: recall, promote to a new staged
        // version, and keep the old archived version live until the new one seals.
        try std.testing.expectEqual(@as(usize, 5), try core.writeFile(a_id, 0, "HELLO", 1_700));
        a_v2 = (try core.getattr(a_id)).current_version_id.?;
        try std.testing.expect(a_v2 != a_v1);
        {
            const v2 = try namespace.getVersionInfo(&core.index, a_v2);
            try std.testing.expectEqual(VersionState.staged, v2.state);
            try std.testing.expect(v2.staged_copy);
            const v1 = try namespace.getVersionInfo(&core.index, a_v1);
            try std.testing.expectEqual(VersionState.archived, v1.state);
            try std.testing.expect(!v1.staged_copy);
        }
        try std.testing.expectEqual(@as(u64, 11), try core.stagingUsageBytes());
        try std.testing.expectEqual(@as(usize, 11), try core.readFile(a_id, 0, &buf, 1_720));
        try std.testing.expectEqualStrings("HELLO world", buf[0..11]);

        const seal_a = try core.requestJob(.seal_pressure, null, 1_750);
        try std.testing.expectEqual(@as(usize, 1), try core.runPendingJobs(1_750, 10));
        try std.testing.expectEqual(tape_types.JobState.done, try tape_jobs.getState(&core.index, seal_a));
        {
            const info = try namespace.getVersionInfo(&core.index, a_v2);
            try std.testing.expectEqual(VersionState.archived, info.state);
            try std.testing.expect(!info.staged_copy);
            const old = try namespace.getVersionInfo(&core.index, a_v1);
            try std.testing.expectEqual(VersionState.dead, old.state);
        }
        try std.testing.expectEqual(@as(u64, 0), try core.stagingUsageBytes());

        // Second file: 40 bytes, sealed on the same active tape T1, then unlinked.
        const b_bytes = "abcdefghijklmnopqrstuvwxyz0123456789ABCD";
        const fb = try core.createFile(ROOT_ID, "b.txt", 0o644, 1000, 1000, 1_800);
        b_vid = fb.current_version_id.?;
        try std.testing.expectEqual(@as(usize, 40), try core.writeFile(fb.id, 0, b_bytes, 1_800));
        _ = try core.requestJob(.seal_pressure, null, 1_850);
        try std.testing.expectEqual(@as(usize, 1), try core.runPendingJobs(1_850, 10));
        try std.testing.expectEqual(
            VersionState.archived,
            (try namespace.getVersionInfo(&core.index, b_vid)).state,
        );
        try core.unlink(ROOT_ID, "b.txt", 1_900);
        try std.testing.expectEqual(
            VersionState.dead,
            (try namespace.getVersionInfo(&core.index, b_vid)).state,
        );

        // T1 is now 51/62 dead bytes. Mark it full (the same state transition
        // the sealer applies when a tape runs out of room), then maintain.
        try core.index.db.exec("UPDATE tapes SET state = 4 WHERE barcode = 'T1'");
        try core.runMaintenance(1_950);

        const infos = try core.listTapes(alloc);
        defer core.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 2), infos.len);
        t1_uuid = infos[0].tape_uuid orelse return error.TestExpectedUuid;
        t2_uuid = infos[1].tape_uuid orelse return error.TestExpectedUuid;
        try std.testing.expectEqualStrings("T1", infos[0].barcode);
        try std.testing.expectEqual(tape_types.TapeState.blank, infos[0].state);
        try std.testing.expectEqual(@as(u64, 0), infos[0].used_bytes);
        try std.testing.expectEqual(@as(u64, 0), infos[0].live_bytes);
        try std.testing.expectEqual(@as(u64, 0), infos[0].dead_bytes);
        try std.testing.expectEqual(@as(u64, 1), infos[0].next_seq);
        try std.testing.expectEqualStrings("T2", infos[1].barcode);
        try std.testing.expectEqual(tape_types.TapeState.active, infos[1].state);
        try std.testing.expectEqual(@as(u64, 11), infos[1].used_bytes);
        try std.testing.expectEqual(@as(u64, 11), infos[1].live_bytes);
        try std.testing.expectEqual(@as(u64, 0), infos[1].dead_bytes);
        try std.testing.expectEqual(@as(u64, 2), infos[1].next_seq);

        // Reclaim moved a_v2's 11 live bytes to T2 as seq 1 and erased T1's chunks.
        {
            var stmt = try core.index.db.prepare(
                \\SELECT t.barcode, c.seq, c.payload_len
                \\FROM chunks c JOIN tapes t ON t.id = c.tape_id
                \\JOIN extents e ON e.chunk_id = c.id
                \\WHERE e.version_id = ?1
            );
            defer stmt.finalize();
            try stmt.bindInt64(1, @intCast(a_v2));
            try std.testing.expectEqual(true, try stmt.step());
            try std.testing.expectEqualStrings("T2", stmt.columnText(0));
            try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(1));
            try std.testing.expectEqual(@as(i64, 11), stmt.columnInt64(2));
            try std.testing.expectEqual(false, try stmt.step());
        }
        {
            var src_chunks = try core.index.db.prepare(
                "SELECT COUNT(*) FROM chunks WHERE tape_id = (SELECT id FROM tapes WHERE barcode = 'T1')",
            );
            defer src_chunks.finalize();
            try std.testing.expectEqual(true, try src_chunks.step());
            try std.testing.expectEqual(@as(i64, 0), src_chunks.columnInt64(0));
        }
        {
            var dead_extents = try core.index.db.prepare(
                "SELECT COUNT(*) FROM extents WHERE version_id = ?1",
            );
            defer dead_extents.finalize();
            try dead_extents.bindInt64(1, @intCast(b_vid));
            try std.testing.expectEqual(true, try dead_extents.step());
            try std.testing.expectEqual(@as(i64, 0), dead_extents.columnInt64(0));
        }
    }

    // Phase B: reopen the same index, staging, and emulated library.
    {
        const emu = try alloc.create(Emulator);
        defer alloc.destroy(emu);
        emu.* = try Emulator.init(std.testing.io, alloc, library_root, .{
            .slots = &slots,
            .tape_capacity_bytes = capacity,
        });
        defer emu.deinit();
        var core = try Core.open(std.testing.io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 5_000,
            .tape_backend = emu.backend(),
            .tape_policy = policy,
        });
        defer core.close();

        const infos = try core.listTapes(alloc);
        defer core.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 2), infos.len);
        try std.testing.expectEqualStrings("T1", infos[0].barcode);
        try std.testing.expectEqual(tape_types.TapeState.blank, infos[0].state);
        try std.testing.expectEqual(@as(?u32, 1), infos[0].slot);
        try std.testing.expectEqual(t1_uuid, infos[0].tape_uuid orelse return error.TestExpectedUuid);
        try std.testing.expectEqual(@as(u64, 0), infos[0].used_bytes);
        try std.testing.expectEqual(@as(u64, 1), infos[0].next_seq);
        try std.testing.expectEqualStrings("T2", infos[1].barcode);
        try std.testing.expectEqual(tape_types.TapeState.active, infos[1].state);
        try std.testing.expectEqual(@as(?u32, 2), infos[1].slot);
        try std.testing.expectEqual(t2_uuid, infos[1].tape_uuid orelse return error.TestExpectedUuid);
        try std.testing.expectEqual(@as(u64, 11), infos[1].used_bytes);
        try std.testing.expectEqual(@as(u64, 11), infos[1].live_bytes);
        try std.testing.expectEqual(@as(u64, 0), infos[1].dead_bytes);
        try std.testing.expectEqual(@as(u64, 2), infos[1].next_seq);

        // T1 physically holds only its fresh header; its old chunks are gone.
        try emu.backend().load(1);
        {
            const header_rec = try emu.backend().readRecordAt(alloc, 0);
            defer alloc.free(header_rec);
            const header = try tape_format.decodeHeader(header_rec);
            try std.testing.expectEqualStrings("T1", header.barcode);
            try std.testing.expectEqual(t1_uuid, header.tape_uuid);
        }
        try std.testing.expectError(
            error.RecordNotFound,
            emu.backend().readRecordAt(alloc, 4 + tape_format.headerRecordLen(2)),
        );
        try emu.backend().unload();

        // T2 holds the reclaimed chunk as seq 1.
        {
            var chunk_row = try core.index.db.prepare(
                \\SELECT c.seq, c.payload_len
                \\FROM chunks c JOIN tapes t ON t.id = c.tape_id
                \\WHERE t.barcode = 'T2'
            );
            defer chunk_row.finalize();
            try std.testing.expectEqual(true, try chunk_row.step());
            try std.testing.expectEqual(@as(i64, 1), chunk_row.columnInt64(0));
            try std.testing.expectEqual(@as(i64, 11), chunk_row.columnInt64(1));
            try std.testing.expectEqual(false, try chunk_row.step());
        }

        const docs_id2 = try core.lookup(ROOT_ID, "docs");
        try std.testing.expectEqual(docs_id, docs_id2);
        const a_id2 = try core.lookup(docs_id2, "a.txt");
        try std.testing.expectEqual(a_id, a_id2);
        try std.testing.expectError(error.NotFound, core.lookup(ROOT_ID, "b.txt"));
        const attr = try core.getattr(a_id2);
        try std.testing.expectEqual(@as(u64, 11), attr.size);
        try std.testing.expectEqual(a_v2, attr.current_version_id.?);

        // Read recalls from T2; evicting leaves staging clean.
        var buf: [32]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 11), try core.readFile(a_id2, 0, &buf, 5_100));
        try std.testing.expectEqualStrings("HELLO world", buf[0..11]);
        {
            const info = try namespace.getVersionInfo(&core.index, a_v2);
            try std.testing.expectEqual(VersionState.archived, info.state);
            try std.testing.expect(info.staged_copy);
        }
        try std.testing.expectEqual(@as(u64, 11), try core.stagingUsageBytes());
        try core.evictCleanRecall(a_id2);
        try std.testing.expectEqual(@as(u64, 0), try core.stagingUsageBytes());
        try std.testing.expectEqual(@as(u64, 0), try core.staging.size(a_v2));
        try std.testing.expect(!(try namespace.getVersionInfo(&core.index, a_v2)).staged_copy);
    }
}

test "core: reopen recovers tapes left in reclaiming state to needs_reclaim" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const index_path = try test_support.tmpPath(alloc, &tmp, "index.db");
    defer alloc.free(index_path);
    const staging_root = try test_support.tmpPath(alloc, &tmp, "staging");
    defer alloc.free(staging_root);
    const library_root = try test_support.tmpPath(alloc, &tmp, "library");
    defer alloc.free(library_root);

    const slots = [_]?[]const u8{"T1"};
    const capacity: u64 = 100_000;
    {
        const emu = try alloc.create(Emulator);
        defer alloc.destroy(emu);
        emu.* = try Emulator.init(std.testing.io, alloc, library_root, .{
            .slots = &slots,
            .tape_capacity_bytes = capacity,
        });
        defer emu.deinit();
        var core = try Core.open(std.testing.io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 1_000,
            .tape_backend = emu.backend(),
        });
        defer core.close();

        try core.initializeTape("T1", 1_000);
        const live = try core.createFile(ROOT_ID, "live", 0o644, 1000, 1000, 1_001);
        _ = try core.writeFile(live.id, 0, "abcdef", 1_001);
        _ = try core.requestJob(.seal_pressure, null, 1_100);
        try std.testing.expectEqual(@as(usize, 1), try core.runPendingJobs(1_100, 10));
        try core.index.db.exec("UPDATE tapes SET state = 6 WHERE barcode = 'T1'");
    }
    {
        const emu = try alloc.create(Emulator);
        defer alloc.destroy(emu);
        emu.* = try Emulator.init(std.testing.io, alloc, library_root, .{
            .slots = &slots,
            .tape_capacity_bytes = capacity,
        });
        defer emu.deinit();
        var core = try Core.open(std.testing.io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 2_000,
            .tape_backend = emu.backend(),
        });
        defer core.close();

        const infos = try core.listTapes(alloc);
        defer core.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(@as(usize, 1), infos.len);
        try std.testing.expectEqual(tape_types.TapeState.needs_reclaim, infos[0].state);
        try std.testing.expectEqual(@as(?u32, 1), infos[0].slot);
        try std.testing.expectEqual(@as(i64, 2_000), infos[0].updated_ns);
    }
}

test "core: committed reclaim cleanup resumes across two restarts" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const index_path = try test_support.tmpPath(alloc, &tmp, "index.db");
    defer alloc.free(index_path);
    const staging_root = try test_support.tmpPath(alloc, &tmp, "staging");
    defer alloc.free(staging_root);
    const library_root = try test_support.tmpPath(alloc, &tmp, "library");
    defer alloc.free(library_root);

    const slots = [_]?[]const u8{ "T1", "T2" };
    const capacity: u64 = 1_000_000;
    const policy: TapePolicy = .{ .chunk_target_bytes = 1024, .staging_low_watermark_bytes = 0 };

    // Session 1: reclaim commits new mappings on T2, then fails erasing T1.
    {
        const emu = try alloc.create(Emulator);
        defer alloc.destroy(emu);
        emu.* = try Emulator.init(std.testing.io, alloc, library_root, .{ .slots = &slots, .tape_capacity_bytes = capacity });
        defer emu.deinit();
        var core = try Core.open(std.testing.io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 1_000,
            .tape_backend = emu.backend(),
            .tape_policy = policy,
        });
        defer core.close();
        try core.initializeTape("T1", 1_100);
        try core.initializeTape("T2", 1_100);
        const a = try core.createFile(ROOT_ID, "a", 0o644, 1000, 1000, 1_200);
        _ = try core.writeFile(a.id, 0, "AAAA", 1_200);
        const b = try core.createFile(ROOT_ID, "b", 0o644, 1000, 1000, 1_200);
        _ = try core.writeFile(b.id, 0, "BBBB", 1_200);
        _ = try core.requestJob(.seal_pressure, null, 1_300);
        try std.testing.expectEqual(@as(usize, 1), try core.runPendingJobs(1_300, 10));
        try core.unlink(ROOT_ID, "b", 1_400);
        try core.index.db.exec("UPDATE tapes SET state = 4 WHERE barcode = 'T1'");
        emu.failNextErases(1);
        _ = try core.requestJob(.reclaim, 1, 1_500);
        try std.testing.expectError(error.EraseFailed, core.runPendingJobs(1_500, 10));
        const infos = try core.listTapes(alloc);
        defer core.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(tape_types.TapeState.reclaiming, infos[0].state);
        try std.testing.expectEqual(tape_types.TapeState.active, infos[1].state);
    }

    // Session 2: cleanup starts during open but sync fails, leaving T1 reclaiming.
    {
        const emu = try alloc.create(Emulator);
        defer alloc.destroy(emu);
        emu.* = try Emulator.init(std.testing.io, alloc, library_root, .{ .slots = &slots, .tape_capacity_bytes = capacity });
        defer emu.deinit();
        emu.failNextSyncs(1);
        var core = try Core.open(std.testing.io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 2_000,
            .tape_backend = emu.backend(),
            .tape_policy = policy,
        });
        defer core.close();
        const infos = try core.listTapes(alloc);
        defer core.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(tape_types.TapeState.reclaiming, infos[0].state);
        try std.testing.expectEqual(tape_types.TapeState.active, infos[1].state);

        const a_id = try core.lookup(ROOT_ID, "a");
        var buf: [4]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 4), try core.readFile(a_id, 0, &buf, 2_100));
        try std.testing.expectEqualStrings("AAAA", &buf);
        try core.evictCleanRecall(a_id);
    }

    // Session 3: the second restart finishes cleanup and data remains readable.
    {
        const emu = try alloc.create(Emulator);
        defer alloc.destroy(emu);
        emu.* = try Emulator.init(std.testing.io, alloc, library_root, .{ .slots = &slots, .tape_capacity_bytes = capacity });
        defer emu.deinit();
        var core = try Core.open(std.testing.io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 3_000,
            .tape_backend = emu.backend(),
            .tape_policy = policy,
        });
        defer core.close();
        const infos = try core.listTapes(alloc);
        defer core.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(tape_types.TapeState.blank, infos[0].state);
        try std.testing.expectEqual(@as(u64, 1), infos[0].next_seq);
        try std.testing.expectEqual(tape_types.TapeState.active, infos[1].state);

        const a_id = try core.lookup(ROOT_ID, "a");
        var buf: [4]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 4), try core.readFile(a_id, 0, &buf, 3_100));
        try std.testing.expectEqualStrings("AAAA", &buf);
    }
}

test "core: failed queued init is cancelled and never erased by maintenance or restart" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const index_path = try test_support.tmpPath(alloc, &tmp, "index.db");
    defer alloc.free(index_path);
    const staging_root = try test_support.tmpPath(alloc, &tmp, "staging");
    defer alloc.free(staging_root);
    const library_root = try test_support.tmpPath(alloc, &tmp, "library");
    defer alloc.free(library_root);
    const slots = [_]?[]const u8{"T1"};

    {
        const emu = try alloc.create(Emulator);
        defer alloc.destroy(emu);
        emu.* = try Emulator.init(std.testing.io, alloc, library_root, .{ .slots = &slots, .tape_capacity_bytes = 1_000_000 });
        defer emu.deinit();
        var core = try Core.open(std.testing.io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 1_000,
            .tape_backend = emu.backend(),
        });
        defer core.close();

        const f = try core.createFile(ROOT_ID, "staged", 0o644, 1000, 1000, 1_100);
        _ = try core.writeFile(f.id, 0, "data", 1_100);
        _ = try core.requestJob(.seal_pressure, null, 1_200);
        emu.resetCounters();
        // Higher-priority seal fails with NoUsableTape before tape_init runs.
        try std.testing.expectError(error.NoUsableTape, core.initializeTape("T1", 1_300));
        try std.testing.expectEqual(@as(u64, 0), emu.erase_calls);
        try std.testing.expectEqual(@as(usize, 0), try tape_jobs.pendingCount(&core.index));
        {
            var stmt = try core.index.db.prepare(
                "SELECT state, last_error FROM jobs WHERE kind = ?1",
            );
            defer stmt.finalize();
            try stmt.bindInt64(1, @intCast(@backingInt(tape_types.JobKind.tape_init)));
            try std.testing.expectEqual(true, try stmt.step());
            try std.testing.expectEqual(@as(i64, @intCast(@backingInt(tape_types.JobState.failed))), stmt.columnInt64(0));
            try std.testing.expectEqualStrings("Cancelled", stmt.columnText(1));
        }
        _ = try core.requestJob(.seal_pressure, null, 1_400);
        try std.testing.expectError(error.NoUsableTape, core.runMaintenance(1_400));
        try std.testing.expectEqual(@as(u64, 0), emu.erase_calls);
        {
            const infos = try core.listTapes(alloc);
            defer core.freeTapeInfos(alloc, infos);
            try std.testing.expectEqual(tape_types.TapeState.unformatted, infos[0].state);
        }
    }
    {
        const emu = try alloc.create(Emulator);
        defer alloc.destroy(emu);
        emu.* = try Emulator.init(std.testing.io, alloc, library_root, .{ .slots = &slots, .tape_capacity_bytes = 1_000_000 });
        defer emu.deinit();
        var core = try Core.open(std.testing.io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 2_000,
            .tape_backend = emu.backend(),
        });
        defer core.close();
        try std.testing.expectEqual(@as(usize, 0), try tape_jobs.pendingCount(&core.index));
        try core.runMaintenance(2_100);
        try std.testing.expectEqual(@as(u64, 0), emu.erase_calls);
        const infos = try core.listTapes(alloc);
        defer core.freeTapeInfos(alloc, infos);
        try std.testing.expectEqual(tape_types.TapeState.unformatted, infos[0].state);
    }
}

test "staging integrity: short or missing staged blobs fail closed" {
    const slots = [_]?[]const u8{"T1"};
    var env = try TapeEnv.init(1_000, &slots, 1_000_000, .{
        .chunk_target_bytes = 4096,
        .staging_low_watermark_bytes = 0,
        .seal_idle_ns = 0,
    });
    defer env.deinit();
    try env.core.initializeTape("T1", 1_100);
    const f = try env.core.createFile(ROOT_ID, "f", 0o644, 1000, 1000, 1_200);
    _ = try env.core.writeFile(f.id, 0, "abcdef", 1_200);
    const vid = f.current_version_id.?;

    // Truncated authoritative tail.
    try env.core.staging.truncate(vid, 2);
    var buf: [16]u8 = undefined;
    try std.testing.expectError(error.StagingDataMissing, env.core.readFile(f.id, 0, &buf, 1_300));
    try std.testing.expectError(error.StagingDataMissing, env.core.writeFile(f.id, 0, "X", 1_400));
    try std.testing.expectEqual(@as(u64, 2), try env.core.staging.size(vid));
    try std.testing.expectError(error.StagingDataMissing, env.core.truncate(f.id, 10, 1_500));
    try std.testing.expectError(error.StagingDataMissing, env.core.fsyncFile(f.id));
    _ = try env.core.requestJob(.seal_pressure, null, 1_600);
    try std.testing.expectError(error.StagingDataMissing, env.core.runPendingJobs(1_600, 10));
    try std.testing.expectEqual(VersionState.staged, (try namespace.getVersionInfo(&env.core.index, vid)).state);
    try std.testing.expect((try namespace.getVersionInfo(&env.core.index, vid)).staged_copy);
    try std.testing.expectEqual(@as(i64, 0), try testVersionExtentCount(&env.core, vid));

    // Deleted authoritative blob.
    try env.core.staging.remove(vid);
    try std.testing.expectError(error.StagingDataMissing, env.core.readFile(f.id, 0, &buf, 1_700));
    try std.testing.expectError(error.StagingDataMissing, env.core.writeFile(f.id, 0, "Y", 1_700));
    try std.testing.expectError(error.StagingDataMissing, env.core.fsyncFile(f.id));
    _ = try env.core.requestJob(.seal_idle, null, 1_800);
    try std.testing.expectError(error.StagingDataMissing, env.core.runPendingJobs(1_800, 10));
    try std.testing.expectEqual(VersionState.staged, (try namespace.getVersionInfo(&env.core.index, vid)).state);
    try std.testing.expectEqual(@as(i64, 0), try testVersionExtentCount(&env.core, vid));
}

test "staging integrity: sparse tails, all-zero, and empty files reconstruct fully" {
    const slots = [_]?[]const u8{"T1"};
    var env = try TapeEnv.init(1_000, &slots, 1_000_000, .{
        .chunk_target_bytes = 4096,
        .staging_low_watermark_bytes = 0,
        .seal_idle_ns = 0,
    });
    defer env.deinit();
    try env.core.initializeTape("T1", 1_100);
    const now: i64 = 1_200;

    // Trailing sparse zeros materialize to full logical size on new recall.
    const sparse = try env.core.createFile(ROOT_ID, "sparse", 0o644, 1000, 1000, now);
    _ = try env.core.writeFile(sparse.id, 0, "abc", now);
    try env.core.truncate(sparse.id, 5000, now);
    _ = try env.core.requestJob(.seal_pressure, null, now + 100);
    try std.testing.expectEqual(@as(usize, 1), try env.core.runPendingJobs(now + 100, 10));
    const svid = sparse.current_version_id.?;
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(svid));
    var buf: [100]u8 = @splat(0xff);
    try std.testing.expectEqual(@as(usize, 100), try env.core.readFile(sparse.id, 4500, &buf, now + 200));
    for (buf) |b| try std.testing.expectEqual(@as(u8, 0), b);
    try std.testing.expectEqual(@as(u64, 5000), try env.core.staging.size(svid));

    // Old short clean recall (covers extents, omits trailing sparse zeros) works.
    try env.core.evictCleanRecall(sparse.id);
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(svid));
    // The single 4 KiB scan block covering "abc" is an extent; an old short
    // recall copied that extent but omitted the trailing sparse 904 bytes.
    try env.core.staging.truncate(svid, 4096);
    try env.core.staging.writeAt(svid, 0, "abc");
    {
        var stmt = try env.core.index.db.prepare("UPDATE versions SET staged_copy = 1 WHERE id = ?1");
        defer stmt.finalize();
        try stmt.bindInt64(1, @intCast(svid));
        if (try stmt.step()) return error.Sqlite;
    }
    @memset(&buf, 0xff);
    try std.testing.expectEqual(@as(usize, 100), try env.core.readFile(sparse.id, 4500, &buf, now + 300));
    for (buf) |b| try std.testing.expectEqual(@as(u8, 0), b);
    try std.testing.expectEqual(@as(u64, 4096), try env.core.staging.size(svid));

    // Editing the old short copy materializes full size before promoting.
    try std.testing.expectEqual(@as(usize, 1), try env.core.writeFile(sparse.id, 4000, "Z", now + 400));
    @memset(&buf, 0xff);
    try std.testing.expectEqual(@as(usize, 100), try env.core.readFile(sparse.id, 4000, &buf, now + 401));
    try std.testing.expectEqual(@as(u8, 'Z'), buf[0]);
    try std.testing.expectEqual(@as(usize, 100), try env.core.readFile(sparse.id, 4500, &buf, now + 402));
    for (buf) |b| try std.testing.expectEqual(@as(u8, 0), b);
    try std.testing.expectEqual(@as(u64, 5000), try env.core.staging.size((try env.core.getattr(sparse.id)).current_version_id.?));

    // All-zero archived file: zero extents alone are not corruption; fresh
    // recall still writes a full-size zero blob.
    const zero_file = try env.core.createFile(ROOT_ID, "zero", 0o644, 1000, 1000, now + 500);
    const zeros: [8192]u8 = @splat(0);
    _ = try env.core.writeFile(zero_file.id, 0, &zeros, now + 500);
    _ = try env.core.requestJob(.seal_pressure, null, now + 600);
    _ = try env.core.runPendingJobs(now + 600, 10);
    const zvid = zero_file.current_version_id.?;
    try std.testing.expectEqual(VersionState.archived, (try namespace.getVersionInfo(&env.core.index, zvid)).state);
    try std.testing.expectEqual(@as(i64, 0), try testVersionExtentCount(&env.core, zvid));
    try env.core.evictCleanRecall(zero_file.id);
    try std.testing.expectEqual(@as(usize, 1), try env.core.readFile(zero_file.id, 0, buf[0..1], now + 700));
    try std.testing.expectEqual(@as(u8, 0), buf[0]);
    try std.testing.expectEqual(@as(u64, 8192), try env.core.staging.size(zvid));
    // Stale staged_copy flag with a missing blob on a zero-extent version stays
    // readable as zeros (compatible old clean recall, not corruption).
    try env.core.evictCleanRecall(zero_file.id);
    {
        var stmt = try env.core.index.db.prepare("UPDATE versions SET staged_copy = 1 WHERE id = ?1");
        defer stmt.finalize();
        try stmt.bindInt64(1, @intCast(zvid));
        if (try stmt.step()) return error.Sqlite;
    }
    @memset(&buf, 0xff);
    try std.testing.expectEqual(@as(usize, 100), try env.core.readFile(zero_file.id, 100, &buf, now + 800));
    for (buf) |b| try std.testing.expectEqual(@as(u8, 0), b);

    // Empty file archives and recalls with size 0 and no blob.
    const empty = try env.core.createFile(ROOT_ID, "empty", 0o644, 1000, 1000, now + 900);
    _ = try env.core.requestJob(.seal_idle, null, now + 1000);
    _ = try env.core.runPendingJobs(now + 1000, 10);
    const evid = empty.current_version_id.?;
    try std.testing.expectEqual(VersionState.archived, (try namespace.getVersionInfo(&env.core.index, evid)).state);
    try env.core.evictCleanRecall(empty.id);
    try std.testing.expectEqual(@as(usize, 0), try env.core.readFile(empty.id, 0, &buf, now + 1100));
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(evid));
}

test "staging integrity: stale clean copies rebuild from tape and partial edits are safe" {
    const slots = [_]?[]const u8{"T1"};
    var env = try TapeEnv.init(1_000, &slots, 1_000_000, .{
        .chunk_target_bytes = 4096,
        .staging_low_watermark_bytes = 0,
    });
    defer env.deinit();
    try env.core.initializeTape("T1", 1_100);
    const f = try env.core.createFile(ROOT_ID, "hello", 0o644, 1000, 1000, 1_200);
    _ = try env.core.writeFile(f.id, 0, "hello", 1_200);
    _ = try env.core.requestJob(.seal_pressure, null, 1_300);
    _ = try env.core.runPendingJobs(1_300, 10);
    const vid = f.current_version_id.?;

    // Stale staged_copy flag with a missing blob rebuilds from tape.
    try env.core.index.db.exec("UPDATE versions SET staged_copy = 1");
    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 5), try env.core.readFile(f.id, 0, &buf, 1_400));
    try std.testing.expectEqualStrings("hello", buf[0..5]);
    try std.testing.expectEqual(@as(u64, 5), try env.core.staging.size(vid));

    // Truncated disposable clean copy also rebuilds from tape.
    try env.core.staging.truncate(vid, 2);
    try std.testing.expectEqual(@as(usize, 5), try env.core.readFile(f.id, 0, &buf, 1_500));
    try std.testing.expectEqualStrings("hello", buf[0..5]);
    try std.testing.expectEqual(@as(u64, 5), try env.core.staging.size(vid));

    // Partial edit / write on a damaged staged version is refused untouched.
    const staged = try env.core.createFile(ROOT_ID, "staged", 0o644, 1000, 1000, 1_600);
    _ = try env.core.writeFile(staged.id, 0, "abcdef", 1_600);
    const svid = staged.current_version_id.?;
    try env.core.staging.truncate(svid, 3);
    try std.testing.expectError(error.StagingDataMissing, env.core.writeFile(staged.id, 1, "ZZ", 1_700));
    try std.testing.expectEqual(@as(u64, 3), try env.core.staging.size(svid));
    var small: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), try env.core.staging.readAt(svid, 0, &small));
    try std.testing.expectEqualStrings("abc", small[0..3]);
}

test "core: restart reconciles zero-link inodes, hard links, dirty data and scratch" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const index_path = try test_support.tmpPath(alloc, &tmp, "index.db");
    defer alloc.free(index_path);
    const staging_root = try test_support.tmpPath(alloc, &tmp, "staging");
    defer alloc.free(staging_root);

    var gone_inode: u64 = 0;
    var gone_vid: u64 = 0;
    var overwritten_inode: u64 = 0;
    var overwritten_vid: u64 = 0;
    var dirty_inode: u64 = 0;
    var dirty_vid: u64 = 0;

    {
        var core = try Core.open(std.testing.io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 1_000,
        });
        defer core.close();

        // Unlink while open -> nlink 0, then process "crashes" with handle open.
        const gone = try core.createFile(ROOT_ID, "gone", 0o644, 1000, 1000, 1_100);
        _ = try core.writeFile(gone.id, 0, "gone", 1_100);
        gone_inode = gone.id;
        gone_vid = gone.current_version_id.?;
        _ = try core.openHandle(gone.id, 0);
        try core.unlink(ROOT_ID, "gone", 1_200);

        // Rename over an open target -> target inode nlink 0.
        const old = try core.createFile(ROOT_ID, "old", 0o644, 1000, 1000, 1_100);
        _ = try core.writeFile(old.id, 0, "old", 1_100);
        overwritten_inode = old.id;
        overwritten_vid = old.current_version_id.?;
        const new_file = try core.createFile(ROOT_ID, "new", 0o644, 1000, 1000, 1_100);
        _ = try core.writeFile(new_file.id, 0, "new", 1_100);
        _ = try core.openHandle(old.id, 0);
        try core.rename(ROOT_ID, "new", ROOT_ID, "old", 1_300);

        // Surviving hard link with dirty staged data.
        const dirty = try core.createFile(ROOT_ID, "dirty", 0o644, 1000, 1000, 1_100);
        _ = try core.writeFile(dirty.id, 0, "dirty", 1_100);
        dirty_inode = dirty.id;
        dirty_vid = dirty.current_version_id.?;
        try core.link(ROOT_ID, "linked2", dirty.id, 1_100);
        _ = try core.openHandle(dirty.id, 0);
        try core.unlink(ROOT_ID, "dirty", 1_400);

        // A recovery scratch blob that must not be touched.
        try core.staging.writeAt((@as(u64, 1) << 63) + 1, 0, "scratch");
    }

    // First reopen reconciles and second reopen confirms idempotence.
    for (0..2) |round| {
        var core = try Core.open(std.testing.io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 2_000 + @as(i64, @intCast(round)) * 1_000,
        });
        defer core.close();

        var handle_count = try core.index.db.prepare("SELECT COUNT(*) FROM open_handles");
        defer handle_count.finalize();
        try std.testing.expectEqual(true, try handle_count.step());
        try std.testing.expectEqual(@as(i64, 0), handle_count.columnInt64(0));

        // Zero-link inodes are finalized and their blobs removed.
        try std.testing.expectError(error.NotFound, core.getattr(gone_inode));
        try std.testing.expectError(error.NotFound, core.getattr(overwritten_inode));
        try std.testing.expectEqual(@as(u64, 0), try core.staging.size(gone_vid));
        try std.testing.expectEqual(@as(u64, 0), try core.staging.size(overwritten_vid));
        {
            const g = try namespace.getVersionInfo(&core.index, gone_vid);
            try std.testing.expectEqual(VersionState.dead, g.state);
            try std.testing.expect(!g.staged_copy);
        }

        // Surviving hard link keeps its dirty staged data.
        const linked_id = try core.lookup(ROOT_ID, "linked2");
        try std.testing.expectEqual(dirty_inode, linked_id);
        try std.testing.expectError(error.NotFound, core.lookup(ROOT_ID, "dirty"));
        var buf: [8]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 5), try core.readFile(linked_id, 0, &buf, 2_500));
        try std.testing.expectEqualStrings("dirty", buf[0..5]);
        try std.testing.expectEqual(@as(u64, 5), try core.staging.size(dirty_vid));
        try std.testing.expect((try namespace.getVersionInfo(&core.index, dirty_vid)).staged_copy);

        // Rename survivor keeps new data; recovery scratch preserved.
        const final_id = try core.lookup(ROOT_ID, "old");
        try std.testing.expectEqual(@as(usize, 3), try core.readFile(final_id, 0, &buf, 2_500));
        try std.testing.expectEqualStrings("new", buf[0..3]);
        try std.testing.expectEqual(@as(u64, 7), try core.staging.size((@as(u64, 1) << 63) + 1));
        var scratch: [7]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 7), try core.staging.readAt((@as(u64, 1) << 63) + 1, 0, &scratch));
        try std.testing.expectEqualStrings("scratch", &scratch);
    }
}

test "core: restart evicts disposable clean recalls but keeps dirty staged data" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const index_path = try test_support.tmpPath(alloc, &tmp, "index.db");
    defer alloc.free(index_path);
    const staging_root = try test_support.tmpPath(alloc, &tmp, "staging");
    defer alloc.free(staging_root);
    const library_root = try test_support.tmpPath(alloc, &tmp, "library");
    defer alloc.free(library_root);
    const slots = [_]?[]const u8{"T1"};
    const policy: TapePolicy = .{ .chunk_target_bytes = 1024, .staging_low_watermark_bytes = 0 };
    var archived_vid: u64 = 0;
    var dirty_vid: u64 = 0;

    {
        const emu = try alloc.create(Emulator);
        defer alloc.destroy(emu);
        emu.* = try Emulator.init(std.testing.io, alloc, library_root, .{ .slots = &slots, .tape_capacity_bytes = 1_000_000 });
        defer emu.deinit();
        var core = try Core.open(std.testing.io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 1_000,
            .tape_backend = emu.backend(),
            .tape_policy = policy,
        });
        defer core.close();
        try core.initializeTape("T1", 1_100);
        const archived = try core.createFile(ROOT_ID, "archived", 0o644, 1000, 1000, 1_200);
        _ = try core.writeFile(archived.id, 0, "archive", 1_200);
        archived_vid = archived.current_version_id.?;
        _ = try core.requestJob(.seal_pressure, null, 1_300);
        _ = try core.runPendingJobs(1_300, 10);
        var buf: [8]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 7), try core.readFile(archived.id, 0, &buf, 1_400));
        try std.testing.expectEqualStrings("archive", buf[0..7]);
        try std.testing.expect((try namespace.getVersionInfo(&core.index, archived_vid)).staged_copy);
        try std.testing.expectEqual(@as(u64, 7), try core.staging.size(archived_vid));
        const dirty = try core.createFile(ROOT_ID, "dirty", 0o644, 1000, 1000, 1_500);
        _ = try core.writeFile(dirty.id, 0, "dirty", 1_500);
        dirty_vid = dirty.current_version_id.?;
        try core.staging.writeAt((@as(u64, 1) << 63) + 9, 0, "scratch");
    }

    for (0..2) |round| {
        const emu = try alloc.create(Emulator);
        defer alloc.destroy(emu);
        emu.* = try Emulator.init(std.testing.io, alloc, library_root, .{ .slots = &slots, .tape_capacity_bytes = 1_000_000 });
        defer emu.deinit();
        var core = try Core.open(std.testing.io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 2_000 + @as(i64, @intCast(round)) * 1_000,
            .tape_backend = emu.backend(),
            .tape_policy = policy,
        });
        defer core.close();
        try std.testing.expect(!(try namespace.getVersionInfo(&core.index, archived_vid)).staged_copy);
        try std.testing.expectEqual(@as(u64, 0), try core.staging.size(archived_vid));
        try std.testing.expect((try namespace.getVersionInfo(&core.index, dirty_vid)).staged_copy);
        try std.testing.expectEqual(@as(u64, 5), try core.staging.size(dirty_vid));
        try std.testing.expectEqual(@as(u64, 7), try core.staging.size((@as(u64, 1) << 63) + 9));
        const archived_id = try core.lookup(ROOT_ID, "archived");
        const dirty_id = try core.lookup(ROOT_ID, "dirty");
        var buf: [8]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 7), try core.readFile(archived_id, 0, &buf, 2_500));
        try std.testing.expectEqualStrings("archive", buf[0..7]);
        try std.testing.expectEqual(@as(usize, 5), try core.readFile(dirty_id, 0, &buf, 2_500));
        try std.testing.expectEqualStrings("dirty", buf[0..5]);
    }
}

test "open handles: unlink defers deletion until the last close" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const f = try env.core.createFile(ROOT_ID, "a", 0o644, 1000, 1001, 1_100);
    _ = try env.core.writeFile(f.id, 0, "data", 1_200);
    const vid = f.current_version_id.?;

    const h1 = try env.core.openHandle(f.id, 0o2);
    const h2 = try env.core.openHandle(f.id, 0o2);
    const info1 = try env.core.getHandle(h1);
    try std.testing.expectEqual(h1, info1.id);
    try std.testing.expectEqual(f.id, info1.inode_id);
    try std.testing.expectEqual(@as(u32, 0o2), info1.flags);
    const info2 = try env.core.getHandle(h2);
    try std.testing.expectEqual(h2, info2.id);
    try std.testing.expectEqual(f.id, info2.inode_id);
    try std.testing.expectEqual(@as(u32, 0o2), info2.flags);
    try std.testing.expectError(error.NotFound, env.core.getHandle(999));

    const dir = try env.core.mkdir(ROOT_ID, "d", 0o755, 1000, 1001, 1_100);
    const sym = try env.core.symlink(ROOT_ID, "s", "a", 1000, 1001, 1_100);
    try std.testing.expectError(error.IsDir, env.core.openHandle(dir.id, 0));
    try std.testing.expectError(error.NotFile, env.core.openHandle(sym.id, 0));
    try std.testing.expectError(error.NotFound, env.core.openHandle(999, 0));

    try env.core.unlink(ROOT_ID, "a", 1_300);
    try std.testing.expectError(error.NotFound, env.core.lookup(ROOT_ID, "a"));
    const attr = try env.core.getattr(f.id);
    try std.testing.expectEqual(@as(u32, 0), attr.nlink);
    try std.testing.expectEqual(@as(i64, 1_300), attr.ctime_ns);

    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), try env.core.readFile(f.id, 0, &buf, 1_400));
    try std.testing.expectEqualStrings("data", buf[0..4]);
    try std.testing.expectEqual(@as(u64, 4), try env.core.staging.size(vid));
    try std.testing.expectEqual(
        VersionState.staged,
        (try namespace.getVersionInfo(&env.core.index, vid)).state,
    );

    try env.core.closeHandle(h1, 1_500);
    _ = try env.core.getattr(f.id);
    try env.core.closeHandle(h2, 1_600);
    try std.testing.expectError(error.NotFound, env.core.getattr(f.id));

    {
        var stmt = try env.core.index.db.prepare(
            "SELECT COUNT(*) FROM versions WHERE state = 3 AND staged_copy = 0 AND inode_id IS NULL",
        );
        defer stmt.finalize();
        try std.testing.expectEqual(true, try stmt.step());
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(0));
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(vid));
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());
    try std.testing.expectError(error.NotFound, env.core.closeHandle(h1, 1_700));
}

test "open handles: rename over an open target keeps old data until close" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();
    const src = try env.core.createFile(ROOT_ID, "new", 0o644, 1000, 1001, 1_100);
    _ = try env.core.writeFile(src.id, 0, "new", 1_200);
    const dst = try env.core.createFile(ROOT_ID, "old", 0o644, 1000, 1001, 1_100);
    _ = try env.core.writeFile(dst.id, 0, "old", 1_200);
    const old_vid = dst.current_version_id.?;
    const h = try env.core.openHandle(dst.id, 0o2);

    try env.core.rename(ROOT_ID, "new", ROOT_ID, "old", 1_300);
    try std.testing.expectEqual(src.id, try env.core.lookup(ROOT_ID, "old"));
    const old_attr = try env.core.getattr(dst.id);
    try std.testing.expectEqual(@as(u32, 0), old_attr.nlink);
    try std.testing.expectEqual(@as(i64, 1_300), old_attr.ctime_ns);

    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), try env.core.readFile(dst.id, 0, &buf, 1_400));
    try std.testing.expectEqualStrings("old", buf[0..3]);
    try std.testing.expectEqual(@as(u64, 3), try env.core.staging.size(old_vid));

    try env.core.closeHandle(h, 1_500);
    try std.testing.expectError(error.NotFound, env.core.getattr(dst.id));
    {
        var stmt = try env.core.index.db.prepare(
            "SELECT state, inode_id FROM versions WHERE id = ?1",
        );
        defer stmt.finalize();
        try stmt.bindInt64(1, @intCast(old_vid));
        try std.testing.expectEqual(true, try stmt.step());
        try std.testing.expectEqual(
            @as(i64, @intCast(@backingInt(VersionState.dead))),
            stmt.columnInt64(0),
        );
        try std.testing.expect(stmt.columnIsNull(1));
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(old_vid));
    try std.testing.expectEqual(@as(usize, 3), try env.core.readFile(src.id, 0, &buf, 1_600));
    try std.testing.expectEqualStrings("new", buf[0..3]);
}

test "open handles: last close evicts clean recall but keeps dirty staging" {
    const slots = [_]?[]const u8{"T1"};
    var env = try TapeEnv.init(1_000, &slots, 100_000, .{});
    defer env.deinit();
    try env.core.initializeTape("T1", 1_000);

    const f = try env.core.createFile(ROOT_ID, "hello", 0o644, 1000, 1000, 1_100);
    _ = try env.core.writeFile(f.id, 0, "hello", 1_100);
    const vid = f.current_version_id.?;
    _ = try env.core.requestJob(.seal_pressure, null, 2_000);
    try std.testing.expectEqual(@as(usize, 1), try env.core.runPendingJobs(2_000, 10));
    {
        const sealed = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expectEqual(VersionState.archived, sealed.state);
        try std.testing.expect(!sealed.staged_copy);
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());

    const h = try env.core.openHandle(f.id, 0);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 5), try env.core.readFile(f.id, 0, &buf, 3_000));
    try std.testing.expectEqualStrings("hello", buf[0..5]);
    {
        const recalled = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expectEqual(VersionState.archived, recalled.state);
        try std.testing.expect(recalled.staged_copy);
    }
    try std.testing.expectEqual(@as(u64, 5), try env.core.staging.size(vid));

    try env.core.closeHandle(h, 3_100);
    {
        const evicted = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expectEqual(VersionState.archived, evicted.state);
        try std.testing.expect(!evicted.staged_copy);
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.staging.size(vid));
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());

    const d = try env.core.createFile(ROOT_ID, "dirty", 0o644, 1000, 1000, 4_000);
    _ = try env.core.writeFile(d.id, 0, "x", 4_000);
    const dvid = d.current_version_id.?;
    const dh = try env.core.openHandle(d.id, 0);
    try env.core.closeHandle(dh, 4_100);
    {
        const dirty = try namespace.getVersionInfo(&env.core.index, dvid);
        try std.testing.expectEqual(VersionState.staged, dirty.state);
        try std.testing.expect(dirty.staged_copy);
    }
    try std.testing.expectEqual(@as(u64, 1), try env.core.staging.size(dvid));
}

test "open handles: Core.open clears stale open_handles rows" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const index_path = try test_support.tmpPath(alloc, &tmp, "index.db");
    defer alloc.free(index_path);
    const staging_root = try test_support.tmpPath(alloc, &tmp, "staging");
    defer alloc.free(staging_root);

    {
        var core = try Core.open(std.testing.io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 1_000,
        });
        defer core.close();
        try core.index.db.exec("INSERT INTO open_handles (inode_id, flags) SELECT 1, 0");
        var count = try core.index.db.prepare("SELECT COUNT(*) FROM open_handles");
        defer count.finalize();
        try std.testing.expectEqual(true, try count.step());
        try std.testing.expectEqual(@as(i64, 1), count.columnInt64(0));
    }
    {
        var core = try Core.open(std.testing.io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = 2_000,
        });
        defer core.close();
        var count = try core.index.db.prepare("SELECT COUNT(*) FROM open_handles");
        defer count.finalize();
        try std.testing.expectEqual(true, try count.step());
        try std.testing.expectEqual(@as(i64, 0), count.columnInt64(0));
    }
}

test "core: statfs delegates and reports writable capacity" {
    var env = try TestEnv.init(1_000);
    defer env.deinit();

    const st = try env.core.statfs();
    try std.testing.expect(st.blocks > 0);
    try std.testing.expect(st.bsize >= 512);
    try std.testing.expect(st.frsize >= 512);
    try std.testing.expect(st.namelen > 0);
    try std.testing.expect(st.bavail <= st.blocks);
}

fn testVersionExtentCount(core: *Core, version_id: u64) !i64 {
    var stmt = try core.index.db.prepare("SELECT COUNT(*) FROM extents WHERE version_id = ?1");
    defer stmt.finalize();
    try stmt.bindInt64(1, @intCast(version_id));
    if (!try stmt.step()) return error.Sqlite;
    return stmt.columnInt64(0);
}

fn testRowCounts(core: *Core) ![3]i64 {
    var stmt = try core.index.db.prepare(
        "SELECT (SELECT COUNT(*) FROM inodes), (SELECT COUNT(*) FROM dirents), (SELECT COUNT(*) FROM versions)",
    );
    defer stmt.finalize();
    if (!try stmt.step()) return error.Sqlite;
    return .{ stmt.columnInt64(0), stmt.columnInt64(1), stmt.columnInt64(2) };
}
