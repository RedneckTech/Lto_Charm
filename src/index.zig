const std = @import("std");
const Sqlite = @import("sqlite.zig");
const types = @import("types.zig");
const test_support = @import("test_support.zig");

pub const SCHEMA_VERSION: i64 = 1;

const migration_v1_sql =
    \\CREATE TABLE meta (
    \\    key TEXT PRIMARY KEY,
    \\    value TEXT NOT NULL
    \\) STRICT;
    \\
    \\CREATE TABLE inodes (
    \\    id INTEGER PRIMARY KEY,
    \\    generation INTEGER NOT NULL DEFAULT 1,
    \\    kind INTEGER NOT NULL CHECK (kind IN (1, 2, 3)),
    \\    mode INTEGER NOT NULL CHECK (mode >= 0 AND mode <= 4095),
    \\    uid INTEGER NOT NULL,
    \\    gid INTEGER NOT NULL,
    \\    nlink INTEGER NOT NULL CHECK (nlink >= 0),
    \\    size INTEGER NOT NULL CHECK (size >= 0),
    \\    atime_ns INTEGER NOT NULL,
    \\    mtime_ns INTEGER NOT NULL,
    \\    ctime_ns INTEGER NOT NULL,
    \\    symlink_target BLOB,
    \\    current_version_id INTEGER
    \\) STRICT;
    \\
    \\CREATE TABLE dirents (
    \\    parent_id INTEGER NOT NULL REFERENCES inodes(id) ON DELETE CASCADE,
    \\    name BLOB NOT NULL,
    \\    child_id INTEGER NOT NULL REFERENCES inodes(id) ON DELETE CASCADE,
    \\    PRIMARY KEY (parent_id, name)
    \\) STRICT, WITHOUT ROWID;
    \\
    \\CREATE INDEX dirents_child ON dirents(child_id);
    \\
    \\CREATE TABLE versions (
    \\    id INTEGER PRIMARY KEY,
    \\    inode_id INTEGER REFERENCES inodes(id) ON DELETE SET NULL,
    \\    state INTEGER NOT NULL CHECK (state IN (1, 2, 3)),
    \\    size INTEGER NOT NULL CHECK (size >= 0),
    \\    created_ns INTEGER NOT NULL
    \\) STRICT;
    \\
    \\CREATE INDEX versions_inode ON versions(inode_id);
;

pub const Index = struct {
    gpa: std.mem.Allocator,
    db: Sqlite.Db,

    pub const OpenOptions = struct {
        path: []const u8,
        now_ns: i64,
    };

    /// Opens (or creates) the index database at `options.path`.
    /// A fresh database is migrated to schema v1 and seeded with the root inode.
    pub fn open(gpa: std.mem.Allocator, options: OpenOptions) !Index {
        const path_z = try gpa.dupeSentinel(u8, options.path, 0);
        defer gpa.free(path_z);

        var db = try Sqlite.Db.open(path_z);
        errdefer db.close();

        const version: i64 = blk: {
            var stmt = try db.prepare("PRAGMA user_version");
            defer stmt.finalize();
            if (!try stmt.step()) return error.Sqlite;
            break :blk stmt.columnInt64(0);
        };

        if (version > SCHEMA_VERSION) return error.SchemaTooNew;

        if (version < SCHEMA_VERSION) {
            try db.begin();
            errdefer db.rollback();

            if (version == 0) {
                try db.exec(migration_v1_sql);
                try insertRootInode(&db, options.now_ns);
            }
            try db.exec("PRAGMA user_version = 1");
            try db.commit();
        }

        return .{ .gpa = gpa, .db = db };
    }

    pub fn close(self: *Index) void {
        self.db.close();
    }
};

fn insertRootInode(db: *Sqlite.Db, now_ns: i64) !void {
    var stmt = try db.prepare(
        \\INSERT INTO inodes (
        \\    id, generation, kind, mode, uid, gid, nlink, size,
        \\    atime_ns, mtime_ns, ctime_ns, symlink_target, current_version_id
        \\) VALUES (?1, 1, ?2, ?3, 0, 0, 2, 0, ?4, ?4, ?4, NULL, NULL)
    );
    defer stmt.finalize();

    try stmt.bindInt64(1, @intCast(types.ROOT_ID));
    try stmt.bindInt64(2, @intCast(@backingInt(types.Kind.dir)));
    try stmt.bindInt64(3, @intCast(types.PERM_MASK & 0o755));
    try stmt.bindInt64(4, now_ns);
    if (try stmt.step()) return error.Sqlite;
}

test "index: creates schema v1 and root inode at now_ns" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.tmpPath(alloc, &tmp, "index.db");
    defer alloc.free(path);

    var idx = try Index.open(alloc, .{ .path = path, .now_ns = 1_000 });
    defer idx.close();

    var version = try idx.db.prepare("PRAGMA user_version");
    defer version.finalize();
    try std.testing.expectEqual(true, try version.step());
    try std.testing.expectEqual(@as(i64, 1), version.columnInt64(0));
    try std.testing.expectEqual(false, try version.step());

    var tables = try idx.db.prepare(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name IN ('meta', 'inodes', 'dirents', 'versions') AND sql LIKE '%STRICT%'",
    );
    defer tables.finalize();
    try std.testing.expectEqual(true, try tables.step());
    try std.testing.expectEqual(@as(i64, 4), tables.columnInt64(0));

    var indexes = try idx.db.prepare(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name IN ('dirents_child', 'versions_inode')",
    );
    defer indexes.finalize();
    try std.testing.expectEqual(true, try indexes.step());
    try std.testing.expectEqual(@as(i64, 2), indexes.columnInt64(0));

    var inode_count = try idx.db.prepare("SELECT COUNT(*) FROM inodes");
    defer inode_count.finalize();
    try std.testing.expectEqual(true, try inode_count.step());
    try std.testing.expectEqual(@as(i64, 1), inode_count.columnInt64(0));

    var dirent_count = try idx.db.prepare("SELECT COUNT(*) FROM dirents");
    defer dirent_count.finalize();
    try std.testing.expectEqual(true, try dirent_count.step());
    try std.testing.expectEqual(@as(i64, 0), dirent_count.columnInt64(0));

    var row = try idx.db.prepare(
        "SELECT id, generation, kind, mode, uid, gid, nlink, size, atime_ns, mtime_ns, ctime_ns, symlink_target, current_version_id FROM inodes WHERE id = 1",
    );
    defer row.finalize();
    try std.testing.expectEqual(true, try row.step());
    try std.testing.expectEqual(@as(i64, 1), row.columnInt64(0));
    try std.testing.expectEqual(@as(i64, 1), row.columnInt64(1));
    try std.testing.expectEqual(@as(i64, 2), row.columnInt64(2));
    try std.testing.expectEqual(@as(i64, 0o755), row.columnInt64(3));
    try std.testing.expectEqual(@as(i64, 0), row.columnInt64(4));
    try std.testing.expectEqual(@as(i64, 0), row.columnInt64(5));
    try std.testing.expectEqual(@as(i64, 2), row.columnInt64(6));
    try std.testing.expectEqual(@as(i64, 0), row.columnInt64(7));
    try std.testing.expectEqual(@as(i64, 1_000), row.columnInt64(8));
    try std.testing.expectEqual(@as(i64, 1_000), row.columnInt64(9));
    try std.testing.expectEqual(@as(i64, 1_000), row.columnInt64(10));
    try std.testing.expect(row.columnIsNull(11));
    try std.testing.expect(row.columnIsNull(12));
    try std.testing.expectEqual(false, try row.step());
}

test "index: reopen preserves root and rejects newer schema" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.tmpPath(alloc, &tmp, "reopen.db");
    defer alloc.free(path);

    {
        var idx = try Index.open(alloc, .{ .path = path, .now_ns = 1_000 });
        defer idx.close();
    }

    {
        var idx = try Index.open(alloc, .{ .path = path, .now_ns = 9_999 });
        defer idx.close();

        var row = try idx.db.prepare("SELECT atime_ns, mtime_ns, ctime_ns FROM inodes WHERE id = 1");
        defer row.finalize();
        try std.testing.expectEqual(true, try row.step());
        try std.testing.expectEqual(@as(i64, 1_000), row.columnInt64(0));
        try std.testing.expectEqual(@as(i64, 1_000), row.columnInt64(1));
        try std.testing.expectEqual(@as(i64, 1_000), row.columnInt64(2));
        try std.testing.expectEqual(false, try row.step());

        try idx.db.exec("PRAGMA user_version = 2");
    }

    try std.testing.expectError(
        error.SchemaTooNew,
        Index.open(alloc, .{ .path = path, .now_ns = 20_000 }),
    );
    try std.testing.expectError(
        error.SchemaTooNew,
        Index.open(alloc, .{ .path = path, .now_ns = 20_000 }),
    );
}
