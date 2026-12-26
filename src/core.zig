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

pub const Core = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    index: Index,
    staging: Staging,

    pub const Options = struct {
        index_path: []const u8,
        staging_root: []const u8,
        now_ns: i64,
    };

    pub fn open(io: std.Io, gpa: std.mem.Allocator, options: Options) !Core {
        var index = try Index.open(gpa, .{
            .path = options.index_path,
            .now_ns = options.now_ns,
        });
        errdefer index.close();

        const staging = try Staging.init(io, options.staging_root);
        return .{
            .gpa = gpa,
            .io = io,
            .index = index,
            .staging = staging,
        };
    }

    pub fn close(self: *Core) void {
        self.staging.deinit();
        self.index.close();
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

    pub fn readFile(
        self: *Core,
        inode_id: u64,
        offset: u64,
        buffer: []u8,
        now_ns: i64,
    ) !usize {
        const target = try namespace.requireFileTarget(&self.index, inode_id);
        if (offset >= target.inode.size) return 0;

        const remaining = target.inode.size - offset;
        const n: usize = @intCast(@min(@as(u64, @intCast(buffer.len)), remaining));
        if (n == 0) return 0;

        _ = try self.staging.readAt(target.version_id, offset, buffer[0..n]);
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

        try self.staging.writeAt(target.version_id, offset, bytes);
        const new_size = @max(target.inode.size, offset + len);
        try namespace.setFileSize(&self.index, inode_id, target.version_id, new_size, now_ns);
        return bytes.len;
    }

    pub fn truncate(self: *Core, inode_id: u64, size: u64, now_ns: i64) !void {
        const target = try namespace.requireFileTarget(&self.index, inode_id);
        if (size > @as(u64, @intCast(std.math.maxInt(i64)))) return error.TooLarge;

        try self.staging.truncate(target.version_id, size);
        try namespace.setFileSize(&self.index, inode_id, target.version_id, size, now_ns);
    }

    pub fn fsyncFile(self: *Core, inode_id: u64) !void {
        const target = try namespace.requireFileTarget(&self.index, inode_id);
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

fn testRowCounts(core: *Core) ![3]i64 {
    var stmt = try core.index.db.prepare(
        "SELECT (SELECT COUNT(*) FROM inodes), (SELECT COUNT(*) FROM dirents), (SELECT COUNT(*) FROM versions)",
    );
    defer stmt.finalize();
    if (!try stmt.step()) return error.Sqlite;
    return .{ stmt.columnInt64(0), stmt.columnInt64(1), stmt.columnInt64(2) };
}
