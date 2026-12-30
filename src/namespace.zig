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

fn versionStateFromSql(value: i64) Error!types.VersionState {
    return switch (value) {
        1 => .staged,
        2 => .archived,
        3 => .dead,
        else => error.InvalidState,
    };
}

/// Allocates the next monotonically increasing inode id from `inode_seq`.
fn allocInodeId(idx: *Index) !u64 {
    var stmt = try idx.db.prepare("INSERT INTO inode_seq DEFAULT VALUES");
    defer stmt.finalize();
    if (try stmt.step()) return error.Sqlite;
    const rowid = idx.db.lastInsertRowid();
    if (rowid <= 0) return error.Sqlite;
    return @intCast(rowid);
}

pub const VersionInfo = struct {
    state: types.VersionState,
    staged_copy: bool,
    size: u64,
};

pub fn getVersionInfo(idx: *Index, version_id: u64) !VersionInfo {
    var stmt = try idx.db.prepare(
        "SELECT state, staged_copy, size FROM versions WHERE id = ?1",
    );
    defer stmt.finalize();
    try stmt.bindInt64(1, try toSqlId(version_id));
    if (!try stmt.step()) return error.NotFound;

    return .{
        .state = try versionStateFromSql(stmt.columnInt64(0)),
        .staged_copy = stmt.columnInt64(1) != 0,
        .size = @intCast(stmt.columnInt64(2)),
    };
}

pub fn setStagedCopy(idx: *Index, version_id: u64, staged_copy: bool) !void {
    var stmt = try idx.db.prepare(
        "UPDATE versions SET staged_copy = ?2 WHERE id = ?1",
    );
    defer stmt.finalize();
    try stmt.bindInt64(1, try toSqlId(version_id));
    try stmt.bindInt64(2, @intFromBool(staged_copy));
    if (try stmt.step()) return error.Sqlite;
    if (idx.db.changes() != 1) return error.NotFound;
}

pub fn hasOpenHandles(idx: *Index, inode_id: u64) !bool {
    var stmt = try idx.db.prepare(
        "SELECT 1 FROM open_handles WHERE inode_id = ?1 LIMIT 1",
    );
    defer stmt.finalize();
    try stmt.bindInt64(1, try toSqlId(inode_id));
    return try stmt.step();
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

    const inode_id = try allocInodeId(idx);
    var insert_inode = try idx.db.prepare(
        \\INSERT INTO inodes (
        \\    id, kind, mode, uid, gid, nlink, size,
        \\    atime_ns, mtime_ns, ctime_ns, current_version_id
        \\) VALUES (?1, ?2, ?3, ?4, ?5, 2, 0, ?6, ?6, ?6, NULL)
    );
    defer insert_inode.finalize();
    try insert_inode.bindInt64(1, try toSqlId(inode_id));
    try insert_inode.bindInt64(2, @intCast(@backingInt(types.Kind.dir)));
    try insert_inode.bindInt64(3, @intCast(mode & types.PERM_MASK));
    try insert_inode.bindInt64(4, @intCast(uid));
    try insert_inode.bindInt64(5, @intCast(gid));
    try insert_inode.bindInt64(6, now_ns);
    if (try insert_inode.step()) return error.Sqlite;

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

pub fn createFile(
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

    const inode_id = try allocInodeId(idx);
    {
        var insert_inode = try idx.db.prepare(
            \\INSERT INTO inodes (
            \\    id, kind, mode, uid, gid, nlink, size,
            \\    atime_ns, mtime_ns, ctime_ns, current_version_id
            \\) VALUES (?1, ?2, ?3, ?4, ?5, 1, 0, ?6, ?6, ?6, NULL)
        );
        defer insert_inode.finalize();
        try insert_inode.bindInt64(1, try toSqlId(inode_id));
        try insert_inode.bindInt64(2, @intCast(@backingInt(types.Kind.file)));
        try insert_inode.bindInt64(3, @intCast(mode & types.PERM_MASK));
        try insert_inode.bindInt64(4, @intCast(uid));
        try insert_inode.bindInt64(5, @intCast(gid));
        try insert_inode.bindInt64(6, now_ns);
        if (try insert_inode.step()) return error.Sqlite;
    }

    var version_id: u64 = undefined;
    {
        var insert_version = try idx.db.prepare(
            "INSERT INTO versions (inode_id, state, size, created_ns, staged_copy) VALUES (?1, ?2, 0, ?3, 1)",
        );
        defer insert_version.finalize();
        try insert_version.bindInt64(1, try toSqlId(inode_id));
        try insert_version.bindInt64(2, @intCast(@backingInt(types.VersionState.staged)));
        try insert_version.bindInt64(3, now_ns);
        if (try insert_version.step()) return error.Sqlite;
    }
    const version_rowid = idx.db.lastInsertRowid();
    if (version_rowid <= 0) return error.Sqlite;
    version_id = @intCast(version_rowid);

    {
        var set_version = try idx.db.prepare(
            "UPDATE inodes SET current_version_id = ?2 WHERE id = ?1",
        );
        defer set_version.finalize();
        try set_version.bindInt64(1, try toSqlId(inode_id));
        try set_version.bindInt64(2, try toSqlId(version_id));
        if (try set_version.step()) return error.Sqlite;
        if (idx.db.changes() != 1) return error.NotFound;
    }

    {
        var insert_dirent = try idx.db.prepare(
            "INSERT INTO dirents (parent_id, name, child_id) VALUES (?1, ?2, ?3)",
        );
        defer insert_dirent.finalize();
        try insert_dirent.bindInt64(1, try toSqlId(parent_id));
        try insert_dirent.bindBlob(2, name);
        try insert_dirent.bindInt64(3, try toSqlId(inode_id));
        if (try insert_dirent.step()) return error.Sqlite;
        if (idx.db.changes() != 1) return error.Sqlite;
    }

    {
        var update_parent = try idx.db.prepare(
            "UPDATE inodes SET mtime_ns = ?2, ctime_ns = ?2 WHERE id = ?1",
        );
        defer update_parent.finalize();
        try update_parent.bindInt64(1, try toSqlId(parent_id));
        try update_parent.bindInt64(2, now_ns);
        if (try update_parent.step()) return error.Sqlite;
        if (idx.db.changes() != 1) return error.NotFound;
    }

    const created = try getInode(idx, inode_id);
    try idx.db.commit();
    return created;
}

pub const FileTarget = struct {
    inode: types.Inode,
    version_id: u64,
};

/// Loads `inode_id` and verifies it is a regular file with an existing
/// current version row. Directories report `IsDir`, symlinks `NotFile`, and
/// missing or dangling version links `InvalidState`.
pub fn requireFileTarget(idx: *Index, inode_id: u64) !FileTarget {
    const inode = try getInode(idx, inode_id);
    switch (inode.kind) {
        .file => {},
        .dir => return error.IsDir,
        .symlink => return error.NotFile,
    }
    const version_id = inode.current_version_id orelse return error.InvalidState;

    var stmt = try idx.db.prepare("SELECT 1 FROM versions WHERE id = ?1 AND inode_id = ?2");
    defer stmt.finalize();
    try stmt.bindInt64(1, try toSqlId(version_id));
    try stmt.bindInt64(2, try toSqlId(inode_id));
    if (!try stmt.step()) return error.InvalidState;

    return .{ .inode = inode, .version_id = version_id };
}

/// Updates both the inode and its current version size, and stamps
/// `mtime_ns`/`ctime_ns`, in one transaction.
pub fn setFileSize(
    idx: *Index,
    inode_id: u64,
    version_id: u64,
    size: u64,
    now_ns: i64,
) !void {
    const sql_size = std.math.cast(i64, size) orelse return error.TooLarge;

    try idx.db.begin();
    errdefer idx.db.rollback();

    {
        var update_inode = try idx.db.prepare(
            "UPDATE inodes SET size = ?2, mtime_ns = ?3, ctime_ns = ?3 WHERE id = ?1",
        );
        defer update_inode.finalize();
        try update_inode.bindInt64(1, try toSqlId(inode_id));
        try update_inode.bindInt64(2, sql_size);
        try update_inode.bindInt64(3, now_ns);
        if (try update_inode.step()) return error.Sqlite;
        if (idx.db.changes() != 1) return error.NotFound;
    }

    {
        var update_version = try idx.db.prepare(
            "UPDATE versions SET size = ?2 WHERE id = ?1 AND inode_id = ?3",
        );
        defer update_version.finalize();
        try update_version.bindInt64(1, try toSqlId(version_id));
        try update_version.bindInt64(2, sql_size);
        try update_version.bindInt64(3, try toSqlId(inode_id));
        if (try update_version.step()) return error.Sqlite;
        if (idx.db.changes() != 1) return error.InvalidState;
    }

    try idx.db.commit();
}

pub fn touchAccessTime(idx: *Index, inode_id: u64, now_ns: i64) !void {
    var stmt = try idx.db.prepare("UPDATE inodes SET atime_ns = ?2 WHERE id = ?1");
    defer stmt.finalize();
    try stmt.bindInt64(1, try toSqlId(inode_id));
    try stmt.bindInt64(2, now_ns);
    if (try stmt.step()) return error.Sqlite;
    if (idx.db.changes() != 1) return error.NotFound;
}

pub fn chmod(idx: *Index, inode_id: u64, mode: u16, now_ns: i64) !void {
    var stmt = try idx.db.prepare(
        "UPDATE inodes SET mode = ?2, ctime_ns = ?3 WHERE id = ?1",
    );
    defer stmt.finalize();
    try stmt.bindInt64(1, try toSqlId(inode_id));
    try stmt.bindInt64(2, @intCast(mode & types.PERM_MASK));
    try stmt.bindInt64(3, now_ns);
    if (try stmt.step()) return error.Sqlite;
    if (idx.db.changes() != 1) return error.NotFound;
}

pub fn chown(
    idx: *Index,
    inode_id: u64,
    uid: ?u32,
    gid: ?u32,
    now_ns: i64,
) !void {
    // Non-directory inodes lose setuid/setgid on ownership change; directories
    // keep those bits.
    const keep_mode_mask: u16 = types.PERM_MASK & ~@as(u16, 0o6000);

    var stmt = try idx.db.prepare(
        \\UPDATE inodes
        \\SET uid = COALESCE(?2, uid),
        \\    gid = COALESCE(?3, gid),
        \\    mode = CASE WHEN kind != ?4 THEN mode & ?5 ELSE mode END,
        \\    ctime_ns = ?6
        \\WHERE id = ?1
    );
    defer stmt.finalize();
    try stmt.bindInt64(1, try toSqlId(inode_id));
    if (uid) |value| {
        try stmt.bindInt64(2, @intCast(value));
    } else {
        try stmt.bindNull(2);
    }
    if (gid) |value| {
        try stmt.bindInt64(3, @intCast(value));
    } else {
        try stmt.bindNull(3);
    }
    try stmt.bindInt64(4, @intCast(@backingInt(types.Kind.dir)));
    try stmt.bindInt64(5, @intCast(keep_mode_mask));
    try stmt.bindInt64(6, now_ns);
    if (try stmt.step()) return error.Sqlite;
    if (idx.db.changes() != 1) return error.NotFound;
}

pub fn utimens(
    idx: *Index,
    inode_id: u64,
    atime_ns: ?i64,
    mtime_ns: ?i64,
    now_ns: i64,
) !void {
    var stmt = try idx.db.prepare(
        "UPDATE inodes SET atime_ns = ?2, mtime_ns = ?3, ctime_ns = ?4 WHERE id = ?1",
    );
    defer stmt.finalize();
    try stmt.bindInt64(1, try toSqlId(inode_id));
    try stmt.bindInt64(2, atime_ns orelse now_ns);
    try stmt.bindInt64(3, mtime_ns orelse now_ns);
    try stmt.bindInt64(4, now_ns);
    if (try stmt.step()) return error.Sqlite;
    if (idx.db.changes() != 1) return error.NotFound;
}

pub fn link(
    idx: *Index,
    parent_id: u64,
    name: []const u8,
    target_id: u64,
    now_ns: i64,
) !void {
    try validateName(name, false);

    try idx.db.begin();
    errdefer idx.db.rollback();

    const parent = try getInode(idx, parent_id);
    if (parent.kind != .dir) return error.NotDir;

    const target = try getInode(idx, target_id);
    switch (target.kind) {
        .file => {},
        .dir => return error.IsDir,
        .symlink => return error.NotSupported,
    }

    {
        var existing = try idx.db.prepare("SELECT 1 FROM dirents WHERE parent_id = ?1 AND name = ?2");
        defer existing.finalize();
        try existing.bindInt64(1, try toSqlId(parent_id));
        try existing.bindBlob(2, name);
        if (try existing.step()) return error.AlreadyExists;
    }

    {
        var insert_dirent = try idx.db.prepare(
            "INSERT INTO dirents (parent_id, name, child_id) VALUES (?1, ?2, ?3)",
        );
        defer insert_dirent.finalize();
        try insert_dirent.bindInt64(1, try toSqlId(parent_id));
        try insert_dirent.bindBlob(2, name);
        try insert_dirent.bindInt64(3, try toSqlId(target_id));
        if (try insert_dirent.step()) return error.Sqlite;
        if (idx.db.changes() != 1) return error.Sqlite;
    }

    {
        var update_target = try idx.db.prepare(
            "UPDATE inodes SET nlink = nlink + 1, ctime_ns = ?2 WHERE id = ?1",
        );
        defer update_target.finalize();
        try update_target.bindInt64(1, try toSqlId(target_id));
        try update_target.bindInt64(2, now_ns);
        if (try update_target.step()) return error.Sqlite;
        if (idx.db.changes() != 1) return error.NotFound;
    }

    {
        var update_parent = try idx.db.prepare(
            "UPDATE inodes SET mtime_ns = ?2, ctime_ns = ?2 WHERE id = ?1",
        );
        defer update_parent.finalize();
        try update_parent.bindInt64(1, try toSqlId(parent_id));
        try update_parent.bindInt64(2, now_ns);
        if (try update_parent.step()) return error.Sqlite;
        if (idx.db.changes() != 1) return error.NotFound;
    }

    try idx.db.commit();
}

pub fn symlink(
    idx: *Index,
    parent_id: u64,
    name: []const u8,
    target: []const u8,
    uid: u32,
    gid: u32,
    now_ns: i64,
) !types.Inode {
    try validateName(name, false);
    if (target.len > types.MAX_SYMLINK_BYTES) return error.InvalidArgument;
    if (std.mem.indexOfAny(u8, target, "\x00") != null) return error.InvalidArgument;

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

    const inode_id = try allocInodeId(idx);
    {
        var insert_inode = try idx.db.prepare(
            \\INSERT INTO inodes (
            \\    id, kind, mode, uid, gid, nlink, size,
            \\    atime_ns, mtime_ns, ctime_ns, symlink_target, current_version_id
            \\) VALUES (?1, ?2, ?3, ?4, ?5, 1, ?6, ?7, ?7, ?7, ?8, NULL)
        );
        defer insert_inode.finalize();
        try insert_inode.bindInt64(1, try toSqlId(inode_id));
        try insert_inode.bindInt64(2, @intCast(@backingInt(types.Kind.symlink)));
        try insert_inode.bindInt64(3, @intCast(0o777));
        try insert_inode.bindInt64(4, @intCast(uid));
        try insert_inode.bindInt64(5, @intCast(gid));
        try insert_inode.bindInt64(6, @intCast(target.len));
        try insert_inode.bindInt64(7, now_ns);
        try insert_inode.bindBlob(8, target);
        if (try insert_inode.step()) return error.Sqlite;
    }

    {
        var insert_dirent = try idx.db.prepare(
            "INSERT INTO dirents (parent_id, name, child_id) VALUES (?1, ?2, ?3)",
        );
        defer insert_dirent.finalize();
        try insert_dirent.bindInt64(1, try toSqlId(parent_id));
        try insert_dirent.bindBlob(2, name);
        try insert_dirent.bindInt64(3, try toSqlId(inode_id));
        if (try insert_dirent.step()) return error.Sqlite;
        if (idx.db.changes() != 1) return error.Sqlite;
    }

    {
        var update_parent = try idx.db.prepare(
            "UPDATE inodes SET mtime_ns = ?2, ctime_ns = ?2 WHERE id = ?1",
        );
        defer update_parent.finalize();
        try update_parent.bindInt64(1, try toSqlId(parent_id));
        try update_parent.bindInt64(2, now_ns);
        if (try update_parent.step()) return error.Sqlite;
        if (idx.db.changes() != 1) return error.NotFound;
    }

    const created = try getInode(idx, inode_id);
    try idx.db.commit();
    return created;
}

pub fn readlink(
    idx: *Index,
    allocator: std.mem.Allocator,
    inode_id: u64,
) ![]u8 {
    var stmt = try idx.db.prepare(
        "SELECT kind, symlink_target FROM inodes WHERE id = ?1",
    );
    defer stmt.finalize();
    try stmt.bindInt64(1, try toSqlId(inode_id));
    if (!try stmt.step()) return error.NotFound;

    const kind = try kindFromSql(stmt.columnInt64(0));
    if (kind != .symlink) return error.NotSymlink;
    if (stmt.columnIsNull(1)) return error.InvalidState;
    return try allocator.dupe(u8, stmt.columnBlob(1));
}

/// Returns all version ids owned by an inode so callers can clean staging
/// blobs after finalizing a zero-link inode.
pub fn versionIdsForInode(
    idx: *Index,
    allocator: std.mem.Allocator,
    inode_id: u64,
) ![]u64 {
    var ids: std.ArrayList(u64) = .empty;
    errdefer ids.deinit(allocator);
    var stmt = try idx.db.prepare("SELECT id FROM versions WHERE inode_id = ?1 ORDER BY id ASC");
    defer stmt.finalize();
    try stmt.bindInt64(1, try toSqlId(inode_id));
    while (try stmt.step()) {
        try ids.append(allocator, @intCast(stmt.columnInt64(0)));
    }
    return try ids.toOwnedSlice(allocator);
}

/// Inodes left with no directory links by a prior process (unlink/rename
/// while open), to be finalized on restart after stale handles are cleared.
pub fn zeroLinkInodeIds(idx: *Index, allocator: std.mem.Allocator) ![]u64 {
    var ids: std.ArrayList(u64) = .empty;
    errdefer ids.deinit(allocator);
    var stmt = try idx.db.prepare(
        "SELECT id FROM inodes WHERE nlink = 0 AND kind = 1 ORDER BY id ASC",
    );
    defer stmt.finalize();
    while (try stmt.step()) {
        try ids.append(allocator, @intCast(stmt.columnInt64(0)));
    }
    return try ids.toOwnedSlice(allocator);
}

/// Archived versions with disposable clean recall copies. Staged versions
/// (dirty authoritative data) are deliberately excluded.
pub fn cleanRecallVersionIds(idx: *Index, allocator: std.mem.Allocator) ![]u64 {
    var ids: std.ArrayList(u64) = .empty;
    errdefer ids.deinit(allocator);
    var stmt = try idx.db.prepare(
        "SELECT id FROM versions WHERE state = 2 AND staged_copy = 1 ORDER BY id ASC",
    );
    defer stmt.finalize();
    while (try stmt.step()) {
        try ids.append(allocator, @intCast(stmt.columnInt64(0)));
    }
    return try ids.toOwnedSlice(allocator);
}

/// Marks every version of an unlinked inode dead and removes the inode row.
/// Requires the inode to have no remaining links. Returns the inode's current
/// version id so the caller can remove its staging blob after commit.
pub fn finalizeUnlinkedInode(idx: *Index, inode_id: u64, now_ns: i64) !?u64 {
    _ = now_ns;
    try idx.db.begin();
    errdefer idx.db.rollback();

    const inode = try getInode(idx, inode_id);
    if (inode.nlink != 0) return error.InvalidState;

    {
        var mark_dead = try idx.db.prepare(
            "UPDATE versions SET state = ?2, staged_copy = 0 WHERE inode_id = ?1",
        );
        defer mark_dead.finalize();
        try mark_dead.bindInt64(1, try toSqlId(inode_id));
        try mark_dead.bindInt64(2, @intCast(@backingInt(types.VersionState.dead)));
        if (try mark_dead.step()) return error.Sqlite;
    }
    {
        var delete_inode = try idx.db.prepare("DELETE FROM inodes WHERE id = ?1");
        defer delete_inode.finalize();
        try delete_inode.bindInt64(1, try toSqlId(inode_id));
        if (try delete_inode.step()) return error.Sqlite;
        if (idx.db.changes() != 1) return error.NotFound;
    }

    try idx.db.commit();
    return inode.current_version_id;
}

/// Removes a non-directory entry from `parent_id`. Returns the id of the
/// version whose state became dead when the last link was removed; the caller
/// removes its staging blob after the transaction commits. When the last link
/// is removed while open handles exist, the inode is kept with `nlink = 0`
/// and `null` is returned; the last close finalizes it.
pub fn unlink(
    idx: *Index,
    parent_id: u64,
    name: []const u8,
    now_ns: i64,
) !?u64 {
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

    const child = try getInode(idx, child_id);
    if (child.kind == .dir) return error.IsDir;

    {
        var delete_dirent = try idx.db.prepare(
            "DELETE FROM dirents WHERE parent_id = ?1 AND name = ?2",
        );
        defer delete_dirent.finalize();
        try delete_dirent.bindInt64(1, try toSqlId(parent_id));
        try delete_dirent.bindBlob(2, name);
        if (try delete_dirent.step()) return error.Sqlite;
        if (idx.db.changes() != 1) return error.NotFound;
    }

    var dead_version_id: ?u64 = null;
    if (child.nlink <= 1) {
        if (try hasOpenHandles(idx, child_id)) {
            var update_child = try idx.db.prepare(
                "UPDATE inodes SET nlink = 0, ctime_ns = ?2 WHERE id = ?1",
            );
            defer update_child.finalize();
            try update_child.bindInt64(1, try toSqlId(child_id));
            try update_child.bindInt64(2, now_ns);
            if (try update_child.step()) return error.Sqlite;
            if (idx.db.changes() != 1) return error.NotFound;
        } else {
            dead_version_id = child.current_version_id;
            {
                var mark_dead = try idx.db.prepare(
                    "UPDATE versions SET state = ?2, staged_copy = 0 WHERE inode_id = ?1",
                );
                defer mark_dead.finalize();
                try mark_dead.bindInt64(1, try toSqlId(child_id));
                try mark_dead.bindInt64(2, @intCast(@backingInt(types.VersionState.dead)));
                if (try mark_dead.step()) return error.Sqlite;
            }
            {
                var delete_inode = try idx.db.prepare("DELETE FROM inodes WHERE id = ?1");
                defer delete_inode.finalize();
                try delete_inode.bindInt64(1, try toSqlId(child_id));
                if (try delete_inode.step()) return error.Sqlite;
                if (idx.db.changes() != 1) return error.NotFound;
            }
        }
    } else {
        var update_child = try idx.db.prepare(
            "UPDATE inodes SET nlink = nlink - 1, ctime_ns = ?2 WHERE id = ?1",
        );
        defer update_child.finalize();
        try update_child.bindInt64(1, try toSqlId(child_id));
        try update_child.bindInt64(2, now_ns);
        if (try update_child.step()) return error.Sqlite;
        if (idx.db.changes() != 1) return error.NotFound;
    }

    {
        var update_parent = try idx.db.prepare(
            "UPDATE inodes SET mtime_ns = ?2, ctime_ns = ?2 WHERE id = ?1",
        );
        defer update_parent.finalize();
        try update_parent.bindInt64(1, try toSqlId(parent_id));
        try update_parent.bindInt64(2, now_ns);
        if (try update_parent.step()) return error.Sqlite;
        if (idx.db.changes() != 1) return error.NotFound;
    }

    try idx.db.commit();
    return dead_version_id;
}

/// Moves the entry `old_name` in `old_parent` to `new_name` in `new_parent`.
/// Returns the id of the version whose state became dead when an overwritten
/// target file lost its last link; the caller removes its staging blob after
/// the transaction commits.
pub fn rename(
    idx: *Index,
    old_parent_id: u64,
    old_name: []const u8,
    new_parent_id: u64,
    new_name: []const u8,
    now_ns: i64,
) !?u64 {
    try validateName(old_name, false);
    try validateName(new_name, false);

    try idx.db.begin();
    errdefer idx.db.rollback();

    const old_parent = try getInode(idx, old_parent_id);
    if (old_parent.kind != .dir) return error.NotDir;
    const new_parent = try getInode(idx, new_parent_id);
    if (new_parent.kind != .dir) return error.NotDir;

    const source_id: u64 = blk: {
        var stmt = try idx.db.prepare(
            "SELECT child_id FROM dirents WHERE parent_id = ?1 AND name = ?2",
        );
        defer stmt.finalize();
        try stmt.bindInt64(1, try toSqlId(old_parent_id));
        try stmt.bindBlob(2, old_name);
        if (!try stmt.step()) return error.NotFound;
        break :blk @intCast(stmt.columnInt64(0));
    };
    const source = try getInode(idx, source_id);

    // Same path is a no-op success.
    if (old_parent_id == new_parent_id and std.mem.eql(u8, old_name, new_name)) {
        try idx.db.commit();
        return null;
    }

    const target_id: ?u64 = blk: {
        var stmt = try idx.db.prepare(
            "SELECT child_id FROM dirents WHERE parent_id = ?1 AND name = ?2",
        );
        defer stmt.finalize();
        try stmt.bindInt64(1, try toSqlId(new_parent_id));
        try stmt.bindBlob(2, new_name);
        if (!try stmt.step()) break :blk null;
        break :blk @as(u64, @intCast(stmt.columnInt64(0)));
    };

    // Renaming a hard link onto another name for the same inode is a no-op.
    if (target_id) |tid| {
        if (tid == source_id) {
            try idx.db.commit();
            return null;
        }
    }

    const source_is_dir = source.kind == .dir;

    // Moving a directory into itself or one of its descendants is invalid.
    if (source_is_dir) {
        var current = new_parent_id;
        while (true) {
            if (current == source_id) return error.InvalidArgument;
            if (current == types.ROOT_ID) break;
            var stmt = try idx.db.prepare(
                "SELECT parent_id FROM dirents WHERE child_id = ?1 LIMIT 1",
            );
            defer stmt.finalize();
            try stmt.bindInt64(1, try toSqlId(current));
            if (!try stmt.step()) return error.InvalidState;
            current = @intCast(stmt.columnInt64(0));
        }
    }

    var target: ?types.Inode = null;
    if (target_id) |tid| {
        const target_inode = try getInode(idx, tid);
        if (source_is_dir and target_inode.kind != .dir) return error.NotDir;
        if (!source_is_dir and target_inode.kind == .dir) return error.IsDir;
        if (source_is_dir and target_inode.kind == .dir) {
            var has_children = try idx.db.prepare(
                "SELECT 1 FROM dirents WHERE parent_id = ?1 LIMIT 1",
            );
            defer has_children.finalize();
            try has_children.bindInt64(1, try toSqlId(tid));
            if (try has_children.step()) return error.NotEmpty;
        }
        target = target_inode;
    }

    var dead_version_id: ?u64 = null;

    if (target) |target_inode| {
        const tid = target_inode.id;
        {
            var delete_dirent = try idx.db.prepare(
                "DELETE FROM dirents WHERE parent_id = ?1 AND name = ?2",
            );
            defer delete_dirent.finalize();
            try delete_dirent.bindInt64(1, try toSqlId(new_parent_id));
            try delete_dirent.bindBlob(2, new_name);
            if (try delete_dirent.step()) return error.Sqlite;
            if (idx.db.changes() != 1) return error.NotFound;
        }

        if (target_inode.kind == .dir) {
            {
                var delete_inode = try idx.db.prepare("DELETE FROM inodes WHERE id = ?1");
                defer delete_inode.finalize();
                try delete_inode.bindInt64(1, try toSqlId(tid));
                if (try delete_inode.step()) return error.Sqlite;
                if (idx.db.changes() != 1) return error.NotFound;
            }
            {
                var update_parent = try idx.db.prepare(
                    "UPDATE inodes SET nlink = nlink - 1 WHERE id = ?1",
                );
                defer update_parent.finalize();
                try update_parent.bindInt64(1, try toSqlId(new_parent_id));
                if (try update_parent.step()) return error.Sqlite;
                if (idx.db.changes() != 1) return error.NotFound;
            }
        } else if (target_inode.nlink <= 1) {
            if (try hasOpenHandles(idx, tid)) {
                var update_target = try idx.db.prepare(
                    "UPDATE inodes SET nlink = 0, ctime_ns = ?2 WHERE id = ?1",
                );
                defer update_target.finalize();
                try update_target.bindInt64(1, try toSqlId(tid));
                try update_target.bindInt64(2, now_ns);
                if (try update_target.step()) return error.Sqlite;
                if (idx.db.changes() != 1) return error.NotFound;
            } else {
                dead_version_id = target_inode.current_version_id;
                {
                    var mark_dead = try idx.db.prepare(
                        "UPDATE versions SET state = ?2, staged_copy = 0 WHERE inode_id = ?1",
                    );
                    defer mark_dead.finalize();
                    try mark_dead.bindInt64(1, try toSqlId(tid));
                    try mark_dead.bindInt64(2, @intCast(@backingInt(types.VersionState.dead)));
                    if (try mark_dead.step()) return error.Sqlite;
                }
                {
                    var delete_inode = try idx.db.prepare("DELETE FROM inodes WHERE id = ?1");
                    defer delete_inode.finalize();
                    try delete_inode.bindInt64(1, try toSqlId(tid));
                    if (try delete_inode.step()) return error.Sqlite;
                    if (idx.db.changes() != 1) return error.NotFound;
                }
            }
        } else {
            var update_target = try idx.db.prepare(
                "UPDATE inodes SET nlink = nlink - 1, ctime_ns = ?2 WHERE id = ?1",
            );
            defer update_target.finalize();
            try update_target.bindInt64(1, try toSqlId(tid));
            try update_target.bindInt64(2, now_ns);
            if (try update_target.step()) return error.Sqlite;
            if (idx.db.changes() != 1) return error.NotFound;
        }
    }

    if (source_is_dir and old_parent_id != new_parent_id) {
        {
            var update_old_parent = try idx.db.prepare(
                "UPDATE inodes SET nlink = nlink - 1 WHERE id = ?1",
            );
            defer update_old_parent.finalize();
            try update_old_parent.bindInt64(1, try toSqlId(old_parent_id));
            if (try update_old_parent.step()) return error.Sqlite;
            if (idx.db.changes() != 1) return error.NotFound;
        }
        {
            var update_new_parent = try idx.db.prepare(
                "UPDATE inodes SET nlink = nlink + 1 WHERE id = ?1",
            );
            defer update_new_parent.finalize();
            try update_new_parent.bindInt64(1, try toSqlId(new_parent_id));
            if (try update_new_parent.step()) return error.Sqlite;
            if (idx.db.changes() != 1) return error.NotFound;
        }
    }

    {
        var update_dirent = try idx.db.prepare(
            "UPDATE dirents SET parent_id = ?3, name = ?4 WHERE parent_id = ?1 AND name = ?2",
        );
        defer update_dirent.finalize();
        try update_dirent.bindInt64(1, try toSqlId(old_parent_id));
        try update_dirent.bindBlob(2, old_name);
        try update_dirent.bindInt64(3, try toSqlId(new_parent_id));
        try update_dirent.bindBlob(4, new_name);
        if (try update_dirent.step()) return error.Sqlite;
        if (idx.db.changes() != 1) return error.NotFound;
    }

    {
        var update_source = try idx.db.prepare(
            "UPDATE inodes SET ctime_ns = ?2 WHERE id = ?1",
        );
        defer update_source.finalize();
        try update_source.bindInt64(1, try toSqlId(source_id));
        try update_source.bindInt64(2, now_ns);
        if (try update_source.step()) return error.Sqlite;
        if (idx.db.changes() != 1) return error.NotFound;
    }

    {
        var update_old_parent = try idx.db.prepare(
            "UPDATE inodes SET mtime_ns = ?2, ctime_ns = ?2 WHERE id = ?1",
        );
        defer update_old_parent.finalize();
        try update_old_parent.bindInt64(1, try toSqlId(old_parent_id));
        try update_old_parent.bindInt64(2, now_ns);
        if (try update_old_parent.step()) return error.Sqlite;
        if (idx.db.changes() != 1) return error.NotFound;
    }

    if (new_parent_id != old_parent_id) {
        var update_new_parent = try idx.db.prepare(
            "UPDATE inodes SET mtime_ns = ?2, ctime_ns = ?2 WHERE id = ?1",
        );
        defer update_new_parent.finalize();
        try update_new_parent.bindInt64(1, try toSqlId(new_parent_id));
        try update_new_parent.bindInt64(2, now_ns);
        if (try update_new_parent.step()) return error.Sqlite;
        if (idx.db.changes() != 1) return error.NotFound;
    }

    try idx.db.commit();
    return dead_version_id;
}
