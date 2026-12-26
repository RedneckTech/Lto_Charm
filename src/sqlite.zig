const std = @import("std");
const c = @import("sqlite_c");
const test_support = @import("test_support.zig");

pub const Error = error{ Sqlite, Busy, Locked, Constraint, Full, Corrupt, CantOpen, ReadOnly, IoError };

fn mapError(code: c_int) Error {
    return switch (code & 0xff) {
        c.SQLITE_BUSY => error.Busy,
        c.SQLITE_LOCKED => error.Locked,
        c.SQLITE_CONSTRAINT => error.Constraint,
        c.SQLITE_FULL => error.Full,
        c.SQLITE_CORRUPT, c.SQLITE_NOTADB => error.Corrupt,
        c.SQLITE_CANTOPEN => error.CantOpen,
        c.SQLITE_READONLY => error.ReadOnly,
        c.SQLITE_IOERR => error.IoError,
        else => error.Sqlite,
    };
}

fn check(rc: c_int) Error!void {
    if (rc != c.SQLITE_OK) return mapError(rc);
}

/// Non-null byte used as the data pointer for zero-length text/blob binds.
/// SQLite treats a NULL pointer with a length of 0 as SQL NULL, so binding an
/// empty slice must pass a valid pointer instead.
const empty_byte: u8 = 0;

pub const Db = struct {
    handle: *c.sqlite3,

    pub fn open(path: [:0]const u8) Error!Db {
        var raw: ?*c.sqlite3 = null;
        const rc = c.sqlite3_open_v2(
            path.ptr,
            &raw,
            c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE,
            null,
        );
        if (rc != c.SQLITE_OK) {
            if (raw) |h| _ = c.sqlite3_close(h);
            return mapError(rc);
        }
        const handle = raw orelse return error.Sqlite;
        var db = Db{ .handle = handle };
        errdefer db.close();
        try db.exec("PRAGMA busy_timeout=5000");
        try db.exec("PRAGMA foreign_keys=ON");
        try db.exec("PRAGMA journal_mode=WAL");
        try db.exec("PRAGMA synchronous=FULL");
        return db;
    }

    pub fn close(self: *Db) void {
        _ = c.sqlite3_close(self.handle);
    }

    pub fn exec(self: *Db, sql: [:0]const u8) Error!void {
        const rc = c.sqlite3_exec(self.handle, sql.ptr, null, null, null);
        if (rc != c.SQLITE_OK) return mapError(rc);
    }

    pub fn prepare(self: *Db, sql: [:0]const u8) Error!Stmt {
        var raw: ?*c.sqlite3_stmt = null;
        const rc = c.sqlite3_prepare_v2(self.handle, sql.ptr, @intCast(sql.len), &raw, null);
        if (rc != c.SQLITE_OK) return mapError(rc);
        const handle = raw orelse return error.Sqlite;
        return .{ .handle = handle };
    }

    pub fn lastInsertRowid(self: *Db) i64 {
        return @intCast(c.sqlite3_last_insert_rowid(self.handle));
    }

    pub fn changes(self: *Db) i64 {
        return @intCast(c.sqlite3_changes(self.handle));
    }

    pub fn errmsg(self: *Db) []const u8 {
        return std.mem.span(c.sqlite3_errmsg(self.handle));
    }

    pub fn begin(self: *Db) Error!void {
        try self.exec("BEGIN IMMEDIATE");
    }

    pub fn commit(self: *Db) Error!void {
        try self.exec("COMMIT");
    }

    pub fn rollback(self: *Db) void {
        if (self.inTransaction()) self.exec("ROLLBACK") catch {};
    }

    pub fn inTransaction(self: *Db) bool {
        return c.sqlite3_get_autocommit(self.handle) == 0;
    }
};

pub const Stmt = struct {
    handle: *c.sqlite3_stmt,

    pub fn finalize(self: *Stmt) void {
        _ = c.sqlite3_finalize(self.handle);
    }

    pub fn reset(self: *Stmt) void {
        _ = c.sqlite3_reset(self.handle);
    }

    pub fn bindInt64(self: *Stmt, index: c_int, value: i64) Error!void {
        try check(c.sqlite3_bind_int64(self.handle, index, value));
    }

    pub fn bindText(self: *Stmt, index: c_int, text: []const u8) Error!void {
        const ptr: [*c]const u8 = if (text.len == 0) &empty_byte else text.ptr;
        try check(c.sqlite3_bind_text(
            self.handle,
            index,
            ptr,
            @intCast(text.len),
            c.SQLITE_TRANSIENT,
        ));
    }

    pub fn bindBlob(self: *Stmt, index: c_int, bytes: []const u8) Error!void {
        const ptr: ?*const anyopaque = if (bytes.len == 0) @ptrCast(&empty_byte) else @ptrCast(bytes.ptr);
        try check(c.sqlite3_bind_blob(
            self.handle,
            index,
            ptr,
            @intCast(bytes.len),
            c.SQLITE_TRANSIENT,
        ));
    }

    pub fn bindNull(self: *Stmt, index: c_int) Error!void {
        try check(c.sqlite3_bind_null(self.handle, index));
    }

    /// Returns true when a row is available, false when the statement is done.
    pub fn step(self: *Stmt) Error!bool {
        const rc = c.sqlite3_step(self.handle);
        if (rc == c.SQLITE_ROW) return true;
        if (rc == c.SQLITE_DONE) return false;
        return mapError(rc);
    }

    pub fn columnInt64(self: *Stmt, index: c_int) i64 {
        return @intCast(c.sqlite3_column_int64(self.handle, index));
    }

    /// The returned slice is only valid until the next step/reset/finalize.
    pub fn columnText(self: *Stmt, index: c_int) []const u8 {
        const raw = c.sqlite3_column_text(self.handle, index);
        const len = c.sqlite3_column_bytes(self.handle, index);
        if (raw == null or len <= 0) return "";
        const ptr: [*]const u8 = @ptrCast(raw);
        return ptr[0..@intCast(len)];
    }

    /// The returned slice is only valid until the next step/reset/finalize.
    pub fn columnBlob(self: *Stmt, index: c_int) []const u8 {
        const raw = c.sqlite3_column_blob(self.handle, index);
        const len = c.sqlite3_column_bytes(self.handle, index);
        if (raw == null or len <= 0) return "";
        const ptr: [*]const u8 = @ptrCast(raw.?);
        return ptr[0..@intCast(len)];
    }

    pub fn columnIsNull(self: *Stmt, index: c_int) bool {
        return c.sqlite3_column_type(self.handle, index) == c.SQLITE_NULL;
    }
};

test "sqlite: vendored library version is 3.46.1" {
    try std.testing.expectEqualStrings("3.46.1", std.mem.span(c.sqlite3_libversion()));
}

test "sqlite: pragmas enable WAL, FULL sync, foreign keys" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.tmpPath(std.testing.allocator, &tmp, "pragmas.db");
    defer std.testing.allocator.free(path);

    var db = try Db.open(path);
    defer db.close();

    var journal = try db.prepare("PRAGMA journal_mode");
    defer journal.finalize();
    try std.testing.expectEqual(true, try journal.step());
    try std.testing.expectEqualStrings("wal", journal.columnText(0));
    try std.testing.expectEqual(false, try journal.step());

    var sync = try db.prepare("PRAGMA synchronous");
    defer sync.finalize();
    try std.testing.expectEqual(true, try sync.step());
    try std.testing.expectEqual(@as(i64, 2), sync.columnInt64(0));

    var foreign_keys = try db.prepare("PRAGMA foreign_keys");
    defer foreign_keys.finalize();
    try std.testing.expectEqual(true, try foreign_keys.step());
    try std.testing.expectEqual(@as(i64, 1), foreign_keys.columnInt64(0));
}

test "sqlite: prepared statements bind and read int, text, blob, null" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.tmpPath(std.testing.allocator, &tmp, "bind.db");
    defer std.testing.allocator.free(path);

    var db = try Db.open(path);
    defer db.close();
    try db.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, payload BLOB)");

    var insert = try db.prepare("INSERT INTO t (id, name, payload) VALUES (?1, ?2, ?3)");
    defer insert.finalize();

    try insert.bindInt64(1, 7);
    try insert.bindText(2, "seven");
    try insert.bindBlob(3, "a\x00b");
    try std.testing.expectEqual(false, try insert.step());

    insert.reset();
    try insert.bindInt64(1, 8);
    try insert.bindText(2, "empty");
    try insert.bindBlob(3, "");
    try std.testing.expectEqual(false, try insert.step());

    insert.reset();
    try insert.bindInt64(1, 9);
    try insert.bindNull(2);
    try insert.bindBlob(3, "");
    try std.testing.expectEqual(false, try insert.step());

    var select = try db.prepare("SELECT id, name, payload FROM t ORDER BY id");
    defer select.finalize();

    try std.testing.expectEqual(true, try select.step());
    try std.testing.expectEqual(@as(i64, 7), select.columnInt64(0));
    try std.testing.expectEqual(false, select.columnIsNull(1));
    try std.testing.expectEqualStrings("seven", select.columnText(1));
    try std.testing.expectEqualStrings("a\x00b", select.columnBlob(2));

    try std.testing.expectEqual(true, try select.step());
    try std.testing.expectEqual(@as(i64, 8), select.columnInt64(0));
    try std.testing.expectEqualStrings("empty", select.columnText(1));
    try std.testing.expectEqual(@as(usize, 0), select.columnBlob(2).len);

    try std.testing.expectEqual(true, try select.step());
    try std.testing.expectEqual(@as(i64, 9), select.columnInt64(0));
    try std.testing.expectEqual(true, select.columnIsNull(1));
    try std.testing.expectEqual(@as(usize, 0), select.columnBlob(2).len);

    try std.testing.expectEqual(false, try select.step());
}

test "sqlite: unique violation maps to error.Constraint" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.tmpPath(std.testing.allocator, &tmp, "unique.db");
    defer std.testing.allocator.free(path);

    var db = try Db.open(path);
    defer db.close();
    try db.exec("CREATE TABLE u (k TEXT PRIMARY KEY)");
    try db.exec("INSERT INTO u (k) VALUES ('same')");
    try std.testing.expectError(error.Constraint, db.exec("INSERT INTO u (k) VALUES ('same')"));
}

test "sqlite: rollback discards writes and commit keeps them" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_support.tmpPath(std.testing.allocator, &tmp, "txn.db");
    defer std.testing.allocator.free(path);

    var db = try Db.open(path);
    defer db.close();
    try db.exec("CREATE TABLE c (v INTEGER)");

    try db.begin();
    try std.testing.expect(db.inTransaction());
    try db.exec("INSERT INTO c (v) VALUES (1)");
    db.rollback();
    try std.testing.expect(!db.inTransaction());

    var count = try db.prepare("SELECT COUNT(*) FROM c");
    defer count.finalize();
    try std.testing.expectEqual(true, try count.step());
    try std.testing.expectEqual(@as(i64, 0), count.columnInt64(0));
    count.reset();

    try db.begin();
    try std.testing.expect(db.inTransaction());
    try db.exec("INSERT INTO c (v) VALUES (2)");
    try db.commit();
    try std.testing.expect(!db.inTransaction());

    try std.testing.expectEqual(true, try count.step());
    try std.testing.expectEqual(@as(i64, 1), count.columnInt64(0));

    db.rollback();
    try std.testing.expect(!db.inTransaction());
}
