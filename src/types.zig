pub const Kind = enum(u8) { file = 1, dir = 2, symlink = 3 };
pub const VersionState = enum(u8) { staged = 1, archived = 2, dead = 3 };
pub const ROOT_ID: u64 = 1;
pub const MAX_NAME_BYTES: usize = 255;
pub const MAX_SYMLINK_BYTES: usize = 4096;
pub const PERM_MASK: u16 = 0o7777;

pub const Statfs = struct {
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    bsize: u32,
    namelen: u32,
    frsize: u32,
};

pub const Inode = struct {
    id: u64,
    generation: u32,
    kind: Kind,
    mode: u16,
    uid: u32,
    gid: u32,
    nlink: u32,
    size: u64,
    atime_ns: i64,
    mtime_ns: i64,
    ctime_ns: i64,
    current_version_id: ?u64,
};

pub const DirEntry = struct {
    inode_id: u64,
    kind: Kind,
    name: []u8, // owned by the caller of Core.readdir; free via Core.freeDirEntries
};
