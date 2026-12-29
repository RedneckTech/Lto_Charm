const std = @import("std");
const Sqlite = @import("sqlite.zig");
const types = @import("types.zig");
const test_support = @import("test_support.zig");

pub const SCHEMA_VERSION: i64 = 3;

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

const migration_v2_sql =
    \\ALTER TABLE versions ADD COLUMN staged_copy INTEGER NOT NULL DEFAULT 0 CHECK (staged_copy IN (0, 1));
    \\UPDATE versions SET staged_copy = 1 WHERE state = 1;
    \\
    \\CREATE TABLE tapes (
    \\    id INTEGER PRIMARY KEY,
    \\    barcode TEXT NOT NULL UNIQUE,
    \\    tape_uuid BLOB UNIQUE,
    \\    state INTEGER NOT NULL CHECK (state IN (1, 2, 3, 4, 5, 6, 7, 8, 9)),
    \\    capacity_bytes INTEGER NOT NULL DEFAULT 0 CHECK (capacity_bytes >= 0),
    \\    slot INTEGER,
    \\    next_seq INTEGER NOT NULL DEFAULT 1 CHECK (next_seq >= 1),
    \\    state_before_missing INTEGER,
    \\    created_ns INTEGER NOT NULL,
    \\    updated_ns INTEGER NOT NULL
    \\) STRICT;
    \\
    \\CREATE TABLE chunks (
    \\    id INTEGER PRIMARY KEY,
    \\    tape_id INTEGER NOT NULL REFERENCES tapes(id),
    \\    seq INTEGER NOT NULL CHECK (seq >= 1),
    \\    tape_offset INTEGER NOT NULL CHECK (tape_offset >= 0),
    \\    payload_len INTEGER NOT NULL CHECK (payload_len > 0),
    \\    checksum BLOB NOT NULL,
    \\    created_ns INTEGER NOT NULL,
    \\    UNIQUE (tape_id, seq)
    \\) STRICT;
    \\
    \\CREATE TABLE extents (
    \\    id INTEGER PRIMARY KEY,
    \\    version_id INTEGER NOT NULL REFERENCES versions(id) ON DELETE CASCADE,
    \\    logical_offset INTEGER NOT NULL CHECK (logical_offset >= 0),
    \\    length INTEGER NOT NULL CHECK (length > 0),
    \\    chunk_id INTEGER NOT NULL REFERENCES chunks(id),
    \\    chunk_offset INTEGER NOT NULL CHECK (chunk_offset >= 0),
    \\    UNIQUE (version_id, logical_offset)
    \\) STRICT;
    \\
    \\CREATE INDEX extents_chunk ON extents(chunk_id);
    \\CREATE INDEX extents_version ON extents(version_id);
    \\
    \\CREATE TABLE jobs (
    \\    id INTEGER PRIMARY KEY,
    \\    kind INTEGER NOT NULL CHECK (kind IN (1, 2, 3, 4, 5, 6)),
    \\    priority INTEGER NOT NULL,
    \\    state INTEGER NOT NULL CHECK (state IN (1, 2, 3, 4)),
    \\    target_id INTEGER,
    \\    attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    \\    last_error TEXT,
    \\    created_ns INTEGER NOT NULL,
    \\    updated_ns INTEGER NOT NULL
    \\) STRICT;
    \\
    \\CREATE INDEX jobs_state_priority ON jobs(state, priority, id);
;

const migration_v3_sql =
    \\CREATE TABLE inode_seq (
    \\    id INTEGER PRIMARY KEY AUTOINCREMENT
    \\) STRICT;
    \\INSERT INTO inode_seq (id) SELECT MAX(id) FROM inodes;
    \\
    \\CREATE TABLE open_handles (
    \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    inode_id INTEGER NOT NULL REFERENCES inodes(id) ON DELETE CASCADE,
    \\    flags INTEGER NOT NULL
    \\) STRICT;
    \\CREATE INDEX open_handles_inode ON open_handles(inode_id);
;

pub const Index = struct {
    gpa: std.mem.Allocator,
    db: Sqlite.Db,

    pub const OpenOptions = struct {
        path: []const u8,
        now_ns: i64,
    };

    /// Opens (or creates) the index database at `options.path`.
    /// Migrations run sequentially in one transaction; a fresh database is
    /// migrated to the current schema and seeded with the root inode.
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
            if (version <= 1) {
                try db.exec(migration_v2_sql);
            }
            if (version <= 2) {
                try db.exec(migration_v3_sql);
            }
            try db.exec("PRAGMA user_version = 3");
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

test "index: creates schema v3 and root inode at now_ns" {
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
    try std.testing.expectEqual(@as(i64, 3), version.columnInt64(0));
    try std.testing.expectEqual(false, try version.step());

    var tables = try idx.db.prepare(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name IN ('meta', 'inodes', 'dirents', 'versions', 'tapes', 'chunks', 'extents', 'jobs', 'inode_seq', 'open_handles') AND sql LIKE '%STRICT%'",
    );
    defer tables.finalize();
    try std.testing.expectEqual(true, try tables.step());
    try std.testing.expectEqual(@as(i64, 10), tables.columnInt64(0));

    var indexes = try idx.db.prepare(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name IN ('dirents_child', 'versions_inode', 'extents_chunk', 'extents_version', 'jobs_state_priority', 'open_handles_inode')",
    );
    defer indexes.finalize();
    try std.testing.expectEqual(true, try indexes.step());
    try std.testing.expectEqual(@as(i64, 6), indexes.columnInt64(0));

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

        try idx.db.exec("PRAGMA user_version = 4");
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

test "index: migrates v1 database to v3 preserving data" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.tmpPath(alloc, &tmp, "migrate_v1.db");
    defer alloc.free(path);

    {
        var db = try Sqlite.Db.open(path);
        defer db.close();
        try db.exec(migration_v1_sql);
        try insertRootInode(&db, 1_000);
        try db.exec(
            \\INSERT INTO inodes (
            \\    id, generation, kind, mode, uid, gid, nlink, size,
            \\    atime_ns, mtime_ns, ctime_ns, symlink_target, current_version_id
            \\) VALUES (2, 1, 1, 420, 1000, 1000, 1, 5, 1000, 1000, 1000, NULL, 1)
        );
        try db.exec(
            \\INSERT INTO versions (id, inode_id, state, size, created_ns)
            \\VALUES (1, 2, 1, 5, 1000), (2, 2, 3, 7, 1000)
        );
        try db.exec("PRAGMA user_version = 1");
    }

    var idx = try Index.open(alloc, .{ .path = path, .now_ns = 2_000 });
    defer idx.close();

    var version = try idx.db.prepare("PRAGMA user_version");
    defer version.finalize();
    try std.testing.expectEqual(true, try version.step());
    try std.testing.expectEqual(@as(i64, 3), version.columnInt64(0));

    var v3_tables = try idx.db.prepare(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name IN ('inode_seq', 'open_handles') AND sql LIKE '%STRICT%'",
    );
    defer v3_tables.finalize();
    try std.testing.expectEqual(true, try v3_tables.step());
    try std.testing.expectEqual(@as(i64, 2), v3_tables.columnInt64(0));

    var seq_row = try idx.db.prepare("SELECT MAX(id) FROM inode_seq");
    defer seq_row.finalize();
    try std.testing.expectEqual(true, try seq_row.step());
    try std.testing.expect(seq_row.columnInt64(0) >= 2);

    var handles = try idx.db.prepare("SELECT COUNT(*) FROM open_handles");
    defer handles.finalize();
    try std.testing.expectEqual(true, try handles.step());
    try std.testing.expectEqual(@as(i64, 0), handles.columnInt64(0));

    var staged = try idx.db.prepare("SELECT state, staged_copy, size FROM versions WHERE id = 1");
    defer staged.finalize();
    try std.testing.expectEqual(true, try staged.step());
    try std.testing.expectEqual(@as(i64, 1), staged.columnInt64(0));
    try std.testing.expectEqual(@as(i64, 1), staged.columnInt64(1));
    try std.testing.expectEqual(@as(i64, 5), staged.columnInt64(2));

    var dead = try idx.db.prepare("SELECT state, staged_copy, size FROM versions WHERE id = 2");
    defer dead.finalize();
    try std.testing.expectEqual(true, try dead.step());
    try std.testing.expectEqual(@as(i64, 3), dead.columnInt64(0));
    try std.testing.expectEqual(@as(i64, 0), dead.columnInt64(1));
    try std.testing.expectEqual(@as(i64, 7), dead.columnInt64(2));

    var root = try idx.db.prepare("SELECT id, atime_ns, mtime_ns, ctime_ns FROM inodes WHERE id = 1");
    defer root.finalize();
    try std.testing.expectEqual(true, try root.step());
    try std.testing.expectEqual(@as(i64, 1), root.columnInt64(0));
    try std.testing.expectEqual(@as(i64, 1_000), root.columnInt64(1));
    try std.testing.expectEqual(@as(i64, 1_000), root.columnInt64(2));
    try std.testing.expectEqual(@as(i64, 1_000), root.columnInt64(3));
}

test "index: migrates v2 database to v3 preserving data and seeding inode_seq" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.tmpPath(alloc, &tmp, "migrate_v2.db");
    defer alloc.free(path);

    {
        var db = try Sqlite.Db.open(path);
        defer db.close();
        try db.exec(migration_v1_sql);
        try insertRootInode(&db, 1_000);
        try db.exec(migration_v2_sql);
        try db.exec(
            \\INSERT INTO inodes (
            \\    id, generation, kind, mode, uid, gid, nlink, size,
            \\    atime_ns, mtime_ns, ctime_ns, symlink_target, current_version_id
            \\) VALUES (5, 1, 1, 420, 1000, 1000, 1, 0, 1000, 1000, 1000, NULL, NULL)
        );
        try db.exec("PRAGMA user_version = 2");
    }

    var idx = try Index.open(alloc, .{ .path = path, .now_ns = 2_000 });
    defer idx.close();

    var version = try idx.db.prepare("PRAGMA user_version");
    defer version.finalize();
    try std.testing.expectEqual(true, try version.step());
    try std.testing.expectEqual(@as(i64, 3), version.columnInt64(0));

    var inode5 = try idx.db.prepare("SELECT id FROM inodes WHERE id = 5");
    defer inode5.finalize();
    try std.testing.expectEqual(true, try inode5.step());
    try std.testing.expectEqual(@as(i64, 5), inode5.columnInt64(0));
    try std.testing.expectEqual(false, try inode5.step());

    var seq = try idx.db.prepare("SELECT MAX(id) FROM inode_seq");
    defer seq.finalize();
    try std.testing.expectEqual(true, try seq.step());
    try std.testing.expect(seq.columnInt64(0) >= 5);

    var handles = try idx.db.prepare("SELECT COUNT(*) FROM open_handles");
    defer handles.finalize();
    try std.testing.expectEqual(true, try handles.step());
    try std.testing.expectEqual(@as(i64, 0), handles.columnInt64(0));
}
