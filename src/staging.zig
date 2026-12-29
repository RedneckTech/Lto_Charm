const std = @import("std");
const types = @import("types.zig");
const test_support = @import("test_support.zig");

pub const SCRATCH_ID_BASE: u64 = 1 << 63; // never a SQLite version id (max i64)

pub const Staging = struct {
    io: std.Io,
    dir: std.Io.Dir,

    pub fn init(io: std.Io, root_path: []const u8) !Staging {
        const dir = try std.Io.Dir.cwd().createDirPathOpen(io, root_path, .{
            .open_options = .{ .iterate = true },
        });
        return .{ .io = io, .dir = dir };
    }

    pub fn deinit(self: *Staging) void {
        self.dir.close(self.io);
    }

    /// Reads up to `buffer.len` bytes at `offset` into `buffer`.
    /// `buffer` is zero-filled before reading; a missing blob yields 0.
    pub fn readAt(self: *Staging, version_id: u64, offset: u64, buffer: []u8) !usize {
        @memset(buffer, 0);
        var name_buf: [32]u8 = undefined;
        const name = try blobName(version_id, &name_buf);
        var file = self.dir.openFile(self.io, name, .{ .mode = .read_only }) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        defer file.close(self.io);
        return try file.readPositionalAll(self.io, buffer, offset);
    }

    pub fn writeAt(self: *Staging, version_id: u64, offset: u64, bytes: []const u8) !void {
        var name_buf: [32]u8 = undefined;
        const name = try blobName(version_id, &name_buf);
        var created = true;
        var file = self.dir.createFile(self.io, name, .{
            .truncate = false,
            .read = true,
            .exclusive = true,
        }) catch |err| switch (err) {
            error.PathAlreadyExists => blk: {
                created = false;
                break :blk try self.dir.createFile(self.io, name, .{ .truncate = false, .read = true });
            },
            else => return err,
        };
        defer file.close(self.io);
        if (created) try self.syncDir();
        try file.writePositionalAll(self.io, bytes, offset);
    }

    pub fn truncate(self: *Staging, version_id: u64, new_size: u64) !void {
        var name_buf: [32]u8 = undefined;
        const name = try blobName(version_id, &name_buf);
        var created = false;
        var file = self.dir.openFile(self.io, name, .{ .mode = .read_write }) catch |err| switch (err) {
            error.FileNotFound => blk: {
                if (new_size == 0) return;
                created = true;
                break :blk try self.dir.createFile(self.io, name, .{ .truncate = false, .read = true });
            },
            else => return err,
        };
        defer file.close(self.io);
        if (created) try self.syncDir();
        try file.setLength(self.io, new_size);
    }

    pub fn remove(self: *Staging, version_id: u64) !void {
        var name_buf: [32]u8 = undefined;
        const name = try blobName(version_id, &name_buf);
        self.dir.deleteFile(self.io, name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    /// Renames blob `from_version_id` to `to_version_id`. If the source blob is absent
    /// (e.g. a zero-length recall) this is a no-op. The destination is replaced if present;
    /// the staging directory is synced after the rename.
    pub fn moveBlob(self: *Staging, from_version_id: u64, to_version_id: u64) !void {
        if (from_version_id == to_version_id) return;
        var from_buf: [32]u8 = undefined;
        const from_name = try blobName(from_version_id, &from_buf);
        var to_buf: [32]u8 = undefined;
        const to_name = try blobName(to_version_id, &to_buf);
        self.dir.rename(from_name, self.dir, to_name, self.io) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        try self.syncDir();
    }

    pub fn statfs(self: *Staging) !types.Statfs {
        const LinuxStatfs = extern struct {
            f_type: i64,
            f_bsize: i64,
            f_blocks: u64,
            f_bfree: u64,
            f_bavail: u64,
            f_files: u64,
            f_ffree: u64,
            f_fsid: [2]i32,
            f_namelen: i64,
            f_frsize: i64,
            f_flags: i64,
            f_spare: [4]i64,
        };
        var raw: LinuxStatfs = undefined;
        const rc = std.os.linux.syscall2(.fstatfs, @intCast(self.dir.handle), @intFromPtr(&raw));
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {},
            .BADF => return error.BadFileDescriptor,
            .NOTDIR => return error.NotDir,
            .NOMEM => return error.OutOfMemory,
            else => return error.Unexpected,
        }
        return .{
            .blocks = raw.f_blocks,
            .bfree = raw.f_bfree,
            .bavail = raw.f_bavail,
            .files = raw.f_files,
            .ffree = raw.f_ffree,
            .bsize = clampStatfsSize(raw.f_bsize),
            .namelen = clampStatfsNamelen(raw.f_namelen),
            .frsize = clampStatfsSize(raw.f_frsize),
        };
    }

    /// Sum of sizes of all blob files currently in the staging root (including scratch ids).
    pub fn usageBytes(self: *Staging) !u64 {
        var it = self.dir.iterate();
        var total: u64 = 0;
        while (try it.next(self.io)) |entry| {
            const stat = self.dir.statFile(self.io, entry.name, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            if (stat.kind != .file) continue;
            total += stat.size;
        }
        return total;
    }

    pub fn size(self: *Staging, version_id: u64) !u64 {
        var name_buf: [32]u8 = undefined;
        const name = try blobName(version_id, &name_buf);
        const stat = self.dir.statFile(self.io, name, .{}) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        return stat.size;
    }

    pub fn sync(self: *Staging, version_id: u64) !void {
        var name_buf: [32]u8 = undefined;
        const name = try blobName(version_id, &name_buf);
        var file = self.dir.openFile(self.io, name, .{ .mode = .read_write }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer file.close(self.io);
        try file.sync(self.io);
        try self.syncDir();
    }

    /// Flushes the staging directory entry table so newly created blobs survive
    /// a crash. `File.sync` on the blob alone only guarantees its contents and
    /// inode metadata, not its name in the parent directory.
    fn syncDir(self: *Staging) !void {
        const dir_file = try self.dir.openFile(self.io, ".", .{
            .allow_directory = true,
            .mode = .read_only,
        });
        defer dir_file.close(self.io);
        try dir_file.sync(self.io);
    }
};

fn clampStatfsSize(raw: i64) u32 {
    if (raw <= 0) return 4096;
    const capped: u64 = @min(@as(u64, @intCast(raw)), std.math.maxInt(u32));
    return @intCast(@max(capped, 512));
}

fn clampStatfsNamelen(raw: i64) u32 {
    if (raw <= 0) return 255;
    return @intCast(@min(@as(u64, @intCast(raw)), std.math.maxInt(u32)));
}

fn blobName(version_id: u64, buf: *[32]u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "{d}", .{version_id});
}

test "staging: positional round-trip, holes, and missing blobs" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_support.tmpPath(alloc, &tmp, "stage");
    defer alloc.free(root);

    var stage = try Staging.init(std.testing.io, root);
    defer stage.deinit();

    try stage.writeAt(7, 0, "hello");
    try stage.writeAt(7, 5, " world");
    try std.testing.expectEqual(@as(u64, 11), try stage.size(7));

    var buf: [16]u8 = @splat(0xff);
    try std.testing.expectEqual(@as(usize, 5), try stage.readAt(7, 6, buf[0..5]));
    try std.testing.expectEqualStrings("world", buf[0..5]);

    @memset(&buf, 0xff);
    try std.testing.expectEqual(@as(usize, 0), try stage.readAt(7, 100, buf[0..4]));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0 }, buf[0..4]);

    @memset(&buf, 0xff);
    try std.testing.expectEqual(@as(usize, 0), try stage.readAt(99, 0, buf[0..4]));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0 }, buf[0..4]);

    // Sparse write creates a hole of zeroes before the written bytes.
    try stage.writeAt(8, 10, "z");
    try std.testing.expectEqual(@as(u64, 11), try stage.size(8));
    @memset(&buf, 0xff);
    try std.testing.expectEqual(@as(usize, 10), try stage.readAt(8, 0, buf[0..10]));
    const ten_zeroes: [10]u8 = @splat(0);
    try std.testing.expectEqualSlices(u8, &ten_zeroes, buf[0..10]);
    try std.testing.expectEqual(@as(usize, 1), try stage.readAt(8, 10, buf[0..1]));
    try std.testing.expectEqual(@as(u8, 'z'), buf[0]);

    try stage.sync(7);
    try stage.sync(99);
}

test "staging: truncate grows sparse and shrinks, remove deletes blob" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_support.tmpPath(alloc, &tmp, "stage");
    defer alloc.free(root);

    var stage = try Staging.init(std.testing.io, root);
    defer stage.deinit();

    try stage.writeAt(1, 0, "abcdef");
    try stage.truncate(1, 3);
    try std.testing.expectEqual(@as(u64, 3), try stage.size(1));
    var buf: [16]u8 = @splat(0xff);
    try std.testing.expectEqual(@as(usize, 3), try stage.readAt(1, 0, buf[0..3]));
    try std.testing.expectEqualStrings("abc", buf[0..3]);

    try stage.truncate(1, 10);
    try std.testing.expectEqual(@as(u64, 10), try stage.size(1));
    @memset(&buf, 0xff);
    try std.testing.expectEqual(@as(usize, 10), try stage.readAt(1, 0, buf[0..10]));
    const shrunk: [10]u8 = .{ 'a', 'b', 'c', 0, 0, 0, 0, 0, 0, 0 };
    try std.testing.expectEqualSlices(u8, &shrunk, buf[0..10]);

    try stage.remove(1);
    try std.testing.expectEqual(@as(u64, 0), try stage.size(1));
    @memset(&buf, 0xff);
    try std.testing.expectEqual(@as(usize, 0), try stage.readAt(1, 0, buf[0..4]));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0 }, buf[0..4]);
    try stage.remove(1);
    try stage.truncate(1, 0);

    // Truncating a missing blob to a nonzero size creates it, zero-filled.
    try stage.truncate(2, 5);
    try std.testing.expectEqual(@as(u64, 5), try stage.size(2));
    @memset(&buf, 0xff);
    try std.testing.expectEqual(@as(usize, 5), try stage.readAt(2, 0, buf[0..5]));
    const five_zeroes: [5]u8 = @splat(0);
    try std.testing.expectEqualSlices(u8, &five_zeroes, buf[0..5]);

    // Truncating a missing blob to size 0 does not create it.
    try stage.truncate(3, 0);
    try std.testing.expectError(error.FileNotFound, stage.dir.statFile(std.testing.io, "3", .{}));
}

test "staging: moveBlob renames blobs, missing source is a no-op, usageBytes sums files" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_support.tmpPath(alloc, &tmp, "stage");
    defer alloc.free(root);

    var stage = try Staging.init(std.testing.io, root);
    defer stage.deinit();

    try stage.writeAt(1, 0, "abc");
    try stage.writeAt(2, 0, "de");
    try std.testing.expectEqual(@as(u64, 5), try stage.usageBytes());

    try stage.moveBlob(1, 3);
    try std.testing.expectEqual(@as(u64, 3), try stage.size(3));
    try std.testing.expectEqual(@as(u64, 0), try stage.size(1));
    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), try stage.readAt(3, 0, buf[0..3]));
    try std.testing.expectEqualStrings("abc", buf[0..3]);

    // Moving over an existing destination replaces it.
    try stage.writeAt(4, 0, "zzzz");
    try stage.moveBlob(2, 4);
    try std.testing.expectEqual(@as(u64, 2), try stage.size(4));
    try std.testing.expectEqual(@as(usize, 2), try stage.readAt(4, 0, buf[0..2]));
    try std.testing.expectEqualStrings("de", buf[0..2]);
    try std.testing.expectEqual(@as(u64, 5), try stage.usageBytes());

    // Missing source is a no-op success and leaves the destination alone.
    try stage.moveBlob(99, 4);
    try std.testing.expectEqual(@as(u64, 2), try stage.size(4));
    try std.testing.expectEqual(@as(u64, 5), try stage.usageBytes());

    // Scratch ids are included in usage; non-file entries are ignored.
    try stage.writeAt(SCRATCH_ID_BASE + 1, 0, "xyz");
    try std.testing.expectEqual(@as(u64, 8), try stage.usageBytes());
    try stage.dir.createDir(std.testing.io, "subdir", .default_dir);
    try std.testing.expectEqual(@as(u64, 8), try stage.usageBytes());
}

test "staging: sync flushes directory entry for newly created blobs" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_support.tmpPath(alloc, &tmp, "stage");
    defer alloc.free(root);

    var stage = try Staging.init(std.testing.io, root);
    defer stage.deinit();

    // Syncing a missing blob stays a success.
    try stage.sync(1);

    // A blob created by writeAt can be fsynced immediately.
    try stage.writeAt(2, 0, "fresh");
    try stage.sync(2);

    // A blob created by truncate can be fsynced immediately.
    try stage.truncate(3, 4);
    try stage.sync(3);

    // The directory-sync helper succeeds on the staging directory.
    try stage.syncDir();
    try stage.syncDir();
}

test "staging: statfs reports positive capacity and sane fields" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_support.tmpPath(alloc, &tmp, "stage");
    defer alloc.free(root);

    var stage = try Staging.init(std.testing.io, root);
    defer stage.deinit();

    const st = try stage.statfs();
    try std.testing.expect(st.blocks > 0);
    try std.testing.expect(st.bsize >= 512);
    try std.testing.expect(st.frsize >= 512);
    try std.testing.expect(st.namelen > 0);
    try std.testing.expect(st.bfree <= st.blocks);
    try std.testing.expect(st.bavail <= st.bfree);
}
