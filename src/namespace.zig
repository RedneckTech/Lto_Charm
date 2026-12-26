const std = @import("std");
const Index = @import("index.zig").Index;
const types = @import("types.zig");

pub const Error = error{
    NotFound,
    AlreadyExists,
    NotDir,
    IsDir,
    NotEmpty,
    NotSymlink,
    NotFile,
    InvalidName,
    NameTooLong,
    InvalidArgument,
    NotSupported,
    TooLarge,
    InvalidState,
};

/// Validates an ordinary filesystem name. When `allow_dots` is false, the
/// special names "." and ".." are rejected as well.
pub fn validateName(name: []const u8, allow_dots: bool) Error!void {
    if (name.len == 0) return error.InvalidName;
    if (name.len > types.MAX_NAME_BYTES) return error.NameTooLong;
    if (std.mem.indexOfAny(u8, name, "/\x00") != null) return error.InvalidName;
    if (!allow_dots and (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, ".."))) {
        return error.InvalidName;
    }
}

fn toSqlId(inode_id: u64) Error!i64 {
    return std.math.cast(i64, inode_id) orelse error.NotFound;
}

fn kindFromSql(value: i64) Error!types.Kind {
    return switch (value) {
        1 => .file,
        2 => .dir,
        3 => .symlink,
        else => error.InvalidState,
    };
}

pub fn getInode(idx: *Index, inode_id: u64) !types.Inode {
    var stmt = try idx.db.prepare(
        \\SELECT id, generation, kind, mode, uid, gid, nlink, size,
        \\       atime_ns, mtime_ns, ctime_ns, current_version_id
        \\FROM inodes WHERE id = ?1
    );
    defer stmt.finalize();
    try stmt.bindInt64(1, try toSqlId(inode_id));
    if (!try stmt.step()) return error.NotFound;

    return .{
        .id = @intCast(stmt.columnInt64(0)),
        .generation = @intCast(stmt.columnInt64(1)),
        .kind = try kindFromSql(stmt.columnInt64(2)),
        .mode = @intCast(stmt.columnInt64(3)),
        .uid = @intCast(stmt.columnInt64(4)),
        .gid = @intCast(stmt.columnInt64(5)),
        .nlink = @intCast(stmt.columnInt64(6)),
        .size = @intCast(stmt.columnInt64(7)),
        .atime_ns = stmt.columnInt64(8),
        .mtime_ns = stmt.columnInt64(9),
        .ctime_ns = stmt.columnInt64(10),
        .current_version_id = if (stmt.columnIsNull(11)) null else @intCast(stmt.columnInt64(11)),
    };
}

pub fn lookup(idx: *Index, parent_id: u64, name: []const u8) !u64 {
    const parent = try getInode(idx, parent_id);
    if (parent.kind != .dir) return error.NotDir;

    if (std.mem.eql(u8, name, ".")) return parent_id;
    if (std.mem.eql(u8, name, "..")) {
        if (parent_id == types.ROOT_ID) return types.ROOT_ID;
        var stmt = try idx.db.prepare("SELECT parent_id FROM dirents WHERE child_id = ?1 LIMIT 1");
        defer stmt.finalize();
        try stmt.bindInt64(1, try toSqlId(parent_id));
        if (!try stmt.step()) return error.NotFound;
        return @intCast(stmt.columnInt64(0));
    }

    try validateName(name, false);

    var stmt = try idx.db.prepare("SELECT child_id FROM dirents WHERE parent_id = ?1 AND name = ?2");
    defer stmt.finalize();
    try stmt.bindInt64(1, try toSqlId(parent_id));
    try stmt.bindBlob(2, name);
    if (!try stmt.step()) return error.NotFound;
    return @intCast(stmt.columnInt64(0));
}

pub fn readdir(idx: *Index, allocator: std.mem.Allocator, dir_id: u64) ![]types.DirEntry {
    const dir = try getInode(idx, dir_id);
    if (dir.kind != .dir) return error.NotDir;

    var stmt = try idx.db.prepare(
        \\SELECT d.child_id, i.kind, d.name
        \\FROM dirents AS d
        \\JOIN inodes AS i ON i.id = d.child_id
        \\WHERE d.parent_id = ?1
        \\ORDER BY d.name ASC
    );
    defer stmt.finalize();
    try stmt.bindInt64(1, try toSqlId(dir_id));

    var entries: std.ArrayList(types.DirEntry) = .empty;
    errdefer {
        for (entries.items) |entry| allocator.free(entry.name);
        entries.deinit(allocator);
    }

    while (try stmt.step()) {
        const kind = try kindFromSql(stmt.columnInt64(1));
        const inode_id: u64 = @intCast(stmt.columnInt64(0));
        const name = try allocator.dupe(u8, stmt.columnBlob(2));
        entries.append(allocator, .{
            .inode_id = inode_id,
            .kind = kind,
            .name = name,
        }) catch |err| {
            allocator.free(name);
            return err;
        };
    }

    return try entries.toOwnedSlice(allocator);
}

pub fn freeDirEntries(allocator: std.mem.Allocator, entries: []types.DirEntry) void {
    for (entries) |entry| allocator.free(entry.name);
    allocator.free(entries);
}

pub fn mkdir(
    idx: *Index,
    parent_id: u64,
    name: []const u8,
    mode: u16,
    uid: u32,
    gid: u32,
    now_ns: i64,
) !types.Inode {
    try validateName(name, false);

    try idx.db.begin();
    errdefer idx.db.rollback();

    const parent = try getInode(idx, parent_id);
    if (parent.kind != .dir) return error.NotDir;

    {
        var existing = try idx.db.prepare("SELECT 1 FROM dirents WHERE parent_id = ?1 AND name = ?2");
        defer existing.finalize();
        try existing.bindInt64(1, try toSqlId(parent_id));
        try existing.bindBlob(2, name);
        if (try existing.step()) return error.AlreadyExists;
    }

    var inode_id: u64 = undefined;
    var insert_inode = try idx.db.prepare(
        \\INSERT INTO inodes (
        \\    kind, mode, uid, gid, nlink, size,
        \\    atime_ns, mtime_ns, ctime_ns, current_version_id
        \\) VALUES (?1, ?2, ?3, ?4, 2, 0, ?5, ?5, ?5, NULL)
    );
    defer insert_inode.finalize();
    try insert_inode.bindInt64(1, @intCast(@backingInt(types.Kind.dir)));
    try insert_inode.bindInt64(2, @intCast(mode & types.PERM_MASK));
    try insert_inode.bindInt64(3, @intCast(uid));
    try insert_inode.bindInt64(4, @intCast(gid));
    try insert_inode.bindInt64(5, now_ns);
    if (try insert_inode.step()) return error.Sqlite;
    const rowid = idx.db.lastInsertRowid();
    if (rowid <= 0) return error.Sqlite;
    inode_id = @intCast(rowid);

    var insert_dirent = try idx.db.prepare(
        "INSERT INTO dirents (parent_id, name, child_id) VALUES (?1, ?2, ?3)",
    );
    defer insert_dirent.finalize();
    try insert_dirent.bindInt64(1, try toSqlId(parent_id));
    try insert_dirent.bindBlob(2, name);
    try insert_dirent.bindInt64(3, try toSqlId(inode_id));
    if (try insert_dirent.step()) return error.Sqlite;
    if (idx.db.changes() != 1) return error.Sqlite;

    var update_parent = try idx.db.prepare(
        "UPDATE inodes SET nlink = nlink + 1, mtime_ns = ?2, ctime_ns = ?2 WHERE id = ?1",
    );
    defer update_parent.finalize();
    try update_parent.bindInt64(1, try toSqlId(parent_id));
    try update_parent.bindInt64(2, now_ns);
    if (try update_parent.step()) return error.Sqlite;
    if (idx.db.changes() != 1) return error.NotFound;

    const created = try getInode(idx, inode_id);
    try idx.db.commit();
    return created;
}

pub fn rmdir(idx: *Index, parent_id: u64, name: []const u8, now_ns: i64) !void {
    try validateName(name, false);

    try idx.db.begin();
    errdefer idx.db.rollback();

    const parent = try getInode(idx, parent_id);
    if (parent.kind != .dir) return error.NotDir;

    const child_id: u64 = blk: {
        var stmt = try idx.db.prepare(
            "SELECT child_id FROM dirents WHERE parent_id = ?1 AND name = ?2",
        );
        defer stmt.finalize();
        try stmt.bindInt64(1, try toSqlId(parent_id));
        try stmt.bindBlob(2, name);
        if (!try stmt.step()) return error.NotFound;
        break :blk @intCast(stmt.columnInt64(0));
    };

    if (child_id == types.ROOT_ID) return error.InvalidArgument;

    const target = try getInode(idx, child_id);
    if (target.kind != .dir) return error.NotDir;

    {
        var has_children = try idx.db.prepare("SELECT 1 FROM dirents WHERE parent_id = ?1 LIMIT 1");
        defer has_children.finalize();
        try has_children.bindInt64(1, try toSqlId(child_id));
        if (try has_children.step()) return error.NotEmpty;
    }

    var delete_dirent = try idx.db.prepare(
        "DELETE FROM dirents WHERE parent_id = ?1 AND name = ?2",
    );
    defer delete_dirent.finalize();
    try delete_dirent.bindInt64(1, try toSqlId(parent_id));
    try delete_dirent.bindBlob(2, name);
    if (try delete_dirent.step()) return error.Sqlite;
    if (idx.db.changes() != 1) return error.NotFound;

    var delete_inode = try idx.db.prepare("DELETE FROM inodes WHERE id = ?1");
    defer delete_inode.finalize();
    try delete_inode.bindInt64(1, try toSqlId(child_id));
    if (try delete_inode.step()) return error.Sqlite;
    if (idx.db.changes() != 1) return error.NotFound;

    var update_parent = try idx.db.prepare(
        "UPDATE inodes SET nlink = nlink - 1, mtime_ns = ?2, ctime_ns = ?2 WHERE id = ?1",
    );
    defer update_parent.finalize();
    try update_parent.bindInt64(1, try toSqlId(parent_id));
    try update_parent.bindInt64(2, now_ns);
    if (try update_parent.step()) return error.Sqlite;
    if (idx.db.changes() != 1) return error.NotFound;

    try idx.db.commit();
}
