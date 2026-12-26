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
