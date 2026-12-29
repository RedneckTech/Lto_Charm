//! FUSE kernel ABI definitions mirroring `/usr/include/linux/fuse.h`
//! (kernel protocol 7.45, negotiated protocol minor 31).
//! Structs use `extern struct` so native x86_64 layout matches the kernel's
//! C ABI; do not change field order or widths without re-checking the header.

const std = @import("std");
const abi = @This();

// Version and limits.
pub const KERNEL_MAJOR: u32 = 7;
pub const KERNEL_MINOR: u32 = 45;
pub const PROTOCOL_MINOR: u32 = 31;
pub const ROOT_ID: u64 = 1;
pub const MAX_READ: usize = 128 * 1024;
pub const MAX_WRITE: usize = 128 * 1024;
pub const MAX_REQUEST: usize = MAX_WRITE + @sizeOf(InHeader) + @sizeOf(WriteIn);
pub const MIN_READ_BUFFER: usize = 8192;

// Opcodes (enum fuse_opcode).
pub const LOOKUP: u32 = 1;
pub const FORGET: u32 = 2;
pub const GETATTR: u32 = 3;
pub const SETATTR: u32 = 4;
pub const READLINK: u32 = 5;
pub const SYMLINK: u32 = 6;
pub const MKNOD: u32 = 8;
pub const MKDIR: u32 = 9;
pub const UNLINK: u32 = 10;
pub const RMDIR: u32 = 11;
pub const RENAME: u32 = 12;
pub const LINK: u32 = 13;
pub const OPEN: u32 = 14;
pub const READ: u32 = 15;
pub const WRITE: u32 = 16;
pub const STATFS: u32 = 17;
pub const RELEASE: u32 = 18;
pub const FSYNC: u32 = 20;
pub const SETXATTR: u32 = 21;
pub const GETXATTR: u32 = 22;
pub const LISTXATTR: u32 = 23;
pub const REMOVEXATTR: u32 = 24;
pub const FLUSH: u32 = 25;
pub const INIT: u32 = 26;
pub const OPENDIR: u32 = 27;
pub const READDIR: u32 = 28;
pub const RELEASEDIR: u32 = 29;
pub const FSYNCDIR: u32 = 30;
pub const GETLK: u32 = 31;
pub const SETLK: u32 = 32;
pub const SETLKW: u32 = 33;
pub const ACCESS: u32 = 34;
pub const CREATE: u32 = 35;
pub const INTERRUPT: u32 = 36;
pub const BMAP: u32 = 37;
pub const DESTROY: u32 = 38;
pub const IOCTL: u32 = 39;
pub const POLL: u32 = 40;
pub const BATCH_FORGET: u32 = 42;
pub const FALLOCATE: u32 = 43;
pub const READDIRPLUS: u32 = 44;
pub const RENAME2: u32 = 45;
pub const LSEEK: u32 = 46;
pub const COPY_FILE_RANGE: u32 = 47;
pub const SYNCFS: u32 = 50;
pub const TMPFILE: u32 = 51;
pub const STATX: u32 = 52;

// INIT request/reply flags.
pub const FUSE_EXPORT_SUPPORT: u32 = 1 << 4;
pub const FUSE_POSIX_LOCKS: u32 = 1 << 1;
pub const FUSE_FLOCK_LOCKS: u32 = 1 << 10;
pub const INIT_FLAGS: u32 = FUSE_POSIX_LOCKS | FUSE_FLOCK_LOCKS | FUSE_EXPORT_SUPPORT;

// Release flags.
pub const FUSE_RELEASE_FLUSH: u32 = 1 << 0;
pub const FUSE_RELEASE_FLOCK_UNLOCK: u32 = 1 << 1;

// Lock flags.
pub const FUSE_LK_FLOCK: u32 = 1 << 0;

// Flags for fuse_setattr_in.valid.
pub const FATTR_MODE: u32 = 1 << 0;
pub const FATTR_UID: u32 = 1 << 1;
pub const FATTR_GID: u32 = 1 << 2;
pub const FATTR_SIZE: u32 = 1 << 3;
pub const FATTR_ATIME: u32 = 1 << 4;
pub const FATTR_MTIME: u32 = 1 << 5;
pub const FATTR_FH: u32 = 1 << 6;
pub const FATTR_ATIME_NOW: u32 = 1 << 7;
pub const FATTR_MTIME_NOW: u32 = 1 << 8;
pub const FATTR_CTIME: u32 = 1 << 10;

// Flags returned by the OPEN request.
pub const FOPEN_DIRECT_IO: u32 = 1 << 0;
pub const FOPEN_KEEP_CACHE: u32 = 1 << 1;
pub const FOPEN_NONSEEKABLE: u32 = 1 << 2;

// POSIX lock types (struct fuse_file_lock.type / LkIn).
pub const F_RDLCK: i32 = 0;
pub const F_WRLCK: i32 = 1;
pub const F_UNLCK: i32 = 2;

// RENAME2 flags.
pub const RENAME_NOREPLACE: u32 = 1 << 0;
pub const RENAME_EXCHANGE: u32 = 1 << 1;
pub const RENAME_WHITEOUT: u32 = 1 << 2;

// File mode type bits.
pub const S_IFMT: u32 = 0o170000;
pub const S_IFREG: u32 = 0o100000;
pub const S_IFDIR: u32 = 0o040000;
pub const S_IFLNK: u32 = 0o120000;

// Directory entry types.
pub const DT_UNKNOWN: u32 = 0;
pub const DT_FIFO: u32 = 1;
pub const DT_CHR: u32 = 2;
pub const DT_DIR: u32 = 4;
pub const DT_BLK: u32 = 6;
pub const DT_REG: u32 = 8;
pub const DT_LNK: u32 = 10;
pub const DT_SOCK: u32 = 12;

// Open flags (Linux x86_64 values).
pub const O_WRONLY: u32 = 1;
pub const O_RDWR: u32 = 2;
pub const O_CREAT: u32 = 0o100;
pub const O_EXCL: u32 = 0o200;
pub const O_TRUNC: u32 = 0o1000;
pub const O_APPEND: u32 = 0o2000;
pub const O_DIRECTORY: u32 = 0o200000;

pub const Attr = extern struct {
    ino: u64,
    size: u64,
    blocks: u64,
    atime: u64,
    mtime: u64,
    ctime: u64,
    atimensec: u32,
    mtimensec: u32,
    ctimensec: u32,
    mode: u32,
    nlink: u32,
    uid: u32,
    gid: u32,
    rdev: u32,
    blksize: u32,
    flags: u32,
};

pub const Kstatfs = extern struct {
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    bsize: u32,
    namelen: u32,
    frsize: u32,
    padding: u32,
    spare: [6]u32,
};

pub const FileLock = extern struct {
    start: u64,
    end: u64,
    type: u32,
    pid: u32,
};

pub const EntryOut = extern struct {
    nodeid: u64,
    generation: u64,
    entry_valid: u64,
    attr_valid: u64,
    entry_valid_nsec: u32,
    attr_valid_nsec: u32,
    attr: Attr,
};

pub const ForgetIn = extern struct {
    nlookup: u64,
};

pub const BatchForgetIn = extern struct {
    count: u32,
    dummy: u32,
};

pub const GetattrIn = extern struct {
    getattr_flags: u32,
    dummy: u32,
    fh: u64,
};

pub const AttrOut = extern struct {
    attr_valid: u64,
    attr_valid_nsec: u32,
    dummy: u32,
    attr: Attr,
};

pub const MknodIn = extern struct {
    mode: u32,
    rdev: u32,
    umask: u32,
    padding: u32,
};

pub const MkdirIn = extern struct {
    mode: u32,
    umask: u32,
};

pub const RenameIn = extern struct {
    newdir: u64,
};

pub const Rename2In = extern struct {
    newdir: u64,
    flags: u32,
    padding: u32,
};

pub const LinkIn = extern struct {
    oldnodeid: u64,
};

pub const SetattrIn = extern struct {
    valid: u32,
    padding: u32,
    fh: u64,
    size: u64,
    lock_owner: u64,
    atime: u64,
    mtime: u64,
    ctime: u64,
    atimensec: u32,
    mtimensec: u32,
    ctimensec: u32,
    mode: u32,
    unused4: u32,
    uid: u32,
    gid: u32,
    unused5: u32,
};

pub const OpenIn = extern struct {
    flags: u32,
    open_flags: u32,
};

pub const CreateIn = extern struct {
    flags: u32,
    mode: u32,
    umask: u32,
    open_flags: u32,
};

pub const OpenOut = extern struct {
    fh: u64,
    open_flags: u32,
    backing_id: i32,
};

pub const ReleaseIn = extern struct {
    fh: u64,
    flags: u32,
    release_flags: u32,
    lock_owner: u64,
};

pub const FlushIn = extern struct {
    fh: u64,
    unused: u32,
    padding: u32,
    lock_owner: u64,
};

pub const ReadIn = extern struct {
    fh: u64,
    offset: u64,
    size: u32,
    read_flags: u32,
    lock_owner: u64,
    flags: u32,
    padding: u32,
};

pub const WriteIn = extern struct {
    fh: u64,
    offset: u64,
    size: u32,
    write_flags: u32,
    lock_owner: u64,
    flags: u32,
    padding: u32,
};

pub const WriteOut = extern struct {
    size: u32,
    padding: u32,
};

pub const StatfsOut = extern struct {
    st: Kstatfs,
};

pub const FsyncIn = extern struct {
    fh: u64,
    fsync_flags: u32,
    padding: u32,
};

pub const SetxattrIn = extern struct {
    size: u32,
    flags: u32,
    setxattr_flags: u32,
    padding: u32,
};

pub const GetxattrIn = extern struct {
    size: u32,
    padding: u32,
};

pub const GetxattrOut = extern struct {
    size: u32,
    padding: u32,
};

pub const LkIn = extern struct {
    fh: u64,
    owner: u64,
    lk: FileLock,
    lk_flags: u32,
    padding: u32,
};

pub const LkOut = extern struct {
    lk: FileLock,
};

pub const AccessIn = extern struct {
    mask: u32,
    padding: u32,
};

pub const InitIn = extern struct {
    major: u32,
    minor: u32,
    max_readahead: u32,
    flags: u32,
    flags2: u32,
    unused: [11]u32,
};

pub const InitOut = extern struct {
    major: u32,
    minor: u32,
    max_readahead: u32,
    flags: u32,
    max_background: u16,
    congestion_threshold: u16,
    max_write: u32,
    time_gran: u32,
    max_pages: u16,
    map_alignment: u16,
    flags2: u32,
    max_stack_depth: u32,
    request_timeout: u16,
    unused: [11]u16,
};

pub const InterruptIn = extern struct {
    unique: u64,
};

pub const InHeader = extern struct {
    len: u32,
    opcode: u32,
    unique: u64,
    nodeid: u64,
    uid: u32,
    gid: u32,
    pid: u32,
    total_extlen: u16,
    padding: u16,
};

pub const OutHeader = extern struct {
    len: u32,
    @"error": i32,
    unique: u64,
};

/// Fixed portion of `struct fuse_dirent`; the entry name follows at offset 24
/// and each record is padded to an 8-byte boundary.
pub const DirentHeader = extern struct {
    ino: u64,
    off: u64,
    namelen: u32,
    type: u32,
};

test "fuse abi: export support flag included in INIT_FLAGS" {
    try std.testing.expectEqual(@as(u32, 16), abi.FUSE_EXPORT_SUPPORT);
    try std.testing.expectEqual(@as(u32, 1042), abi.INIT_FLAGS);
}

test "fuse abi: struct sizes match Linux fuse.h (7.45)" {
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(abi.InHeader));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(abi.OutHeader));
    try std.testing.expectEqual(@as(usize, 88), @sizeOf(abi.Attr));
    try std.testing.expectEqual(@as(usize, 128), @sizeOf(abi.EntryOut));
    try std.testing.expectEqual(@as(usize, 104), @sizeOf(abi.AttrOut));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(abi.GetattrIn));
    try std.testing.expectEqual(@as(usize, 88), @sizeOf(abi.SetattrIn));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(abi.MknodIn));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(abi.MkdirIn));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(abi.RenameIn));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(abi.Rename2In));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(abi.LinkIn));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(abi.OpenIn));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(abi.CreateIn));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(abi.OpenOut));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(abi.ReleaseIn));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(abi.FlushIn));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(abi.ReadIn));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(abi.WriteIn));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(abi.WriteOut));
    try std.testing.expectEqual(@as(usize, 80), @sizeOf(abi.Kstatfs));
    try std.testing.expectEqual(@as(usize, 80), @sizeOf(abi.StatfsOut));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(abi.FsyncIn));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(abi.SetxattrIn));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(abi.GetxattrIn));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(abi.GetxattrOut));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(abi.FileLock));
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(abi.LkIn));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(abi.LkOut));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(abi.AccessIn));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(abi.InitIn));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(abi.InitOut));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(abi.ForgetIn));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(abi.BatchForgetIn));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(abi.InterruptIn));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(abi.DirentHeader));

    try std.testing.expectEqual(@as(usize, 8), @offsetOf(abi.InHeader, "unique"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(abi.InHeader, "nodeid"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(abi.InHeader, "uid"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(abi.OutHeader, "unique"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(abi.EntryOut, "attr"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(abi.AttrOut, "attr"));
    try std.testing.expectEqual(@as(usize, 20), @offsetOf(abi.DirentHeader, "type"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(abi.LkIn, "lk"));
}

test "fuse abi: key constants" {
    try std.testing.expectEqual(@as(u32, 1), abi.LOOKUP);
    try std.testing.expectEqual(@as(u32, 2), abi.FORGET);
    try std.testing.expectEqual(@as(u32, 3), abi.GETATTR);
    try std.testing.expectEqual(@as(u32, 4), abi.SETATTR);
    try std.testing.expectEqual(@as(u32, 5), abi.READLINK);
    try std.testing.expectEqual(@as(u32, 6), abi.SYMLINK);
    try std.testing.expectEqual(@as(u32, 8), abi.MKNOD);
    try std.testing.expectEqual(@as(u32, 9), abi.MKDIR);
    try std.testing.expectEqual(@as(u32, 10), abi.UNLINK);
    try std.testing.expectEqual(@as(u32, 11), abi.RMDIR);
    try std.testing.expectEqual(@as(u32, 12), abi.RENAME);
    try std.testing.expectEqual(@as(u32, 13), abi.LINK);
    try std.testing.expectEqual(@as(u32, 14), abi.OPEN);
    try std.testing.expectEqual(@as(u32, 15), abi.READ);
    try std.testing.expectEqual(@as(u32, 16), abi.WRITE);
    try std.testing.expectEqual(@as(u32, 17), abi.STATFS);
    try std.testing.expectEqual(@as(u32, 18), abi.RELEASE);
    try std.testing.expectEqual(@as(u32, 20), abi.FSYNC);
    try std.testing.expectEqual(@as(u32, 21), abi.SETXATTR);
    try std.testing.expectEqual(@as(u32, 22), abi.GETXATTR);
    try std.testing.expectEqual(@as(u32, 23), abi.LISTXATTR);
    try std.testing.expectEqual(@as(u32, 24), abi.REMOVEXATTR);
    try std.testing.expectEqual(@as(u32, 25), abi.FLUSH);
    try std.testing.expectEqual(@as(u32, 26), abi.INIT);
    try std.testing.expectEqual(@as(u32, 27), abi.OPENDIR);
    try std.testing.expectEqual(@as(u32, 28), abi.READDIR);
    try std.testing.expectEqual(@as(u32, 29), abi.RELEASEDIR);
    try std.testing.expectEqual(@as(u32, 30), abi.FSYNCDIR);
    try std.testing.expectEqual(@as(u32, 31), abi.GETLK);
    try std.testing.expectEqual(@as(u32, 32), abi.SETLK);
    try std.testing.expectEqual(@as(u32, 33), abi.SETLKW);
    try std.testing.expectEqual(@as(u32, 34), abi.ACCESS);
    try std.testing.expectEqual(@as(u32, 35), abi.CREATE);
    try std.testing.expectEqual(@as(u32, 36), abi.INTERRUPT);
    try std.testing.expectEqual(@as(u32, 37), abi.BMAP);
    try std.testing.expectEqual(@as(u32, 38), abi.DESTROY);
    try std.testing.expectEqual(@as(u32, 39), abi.IOCTL);
    try std.testing.expectEqual(@as(u32, 40), abi.POLL);
    try std.testing.expectEqual(@as(u32, 42), abi.BATCH_FORGET);
    try std.testing.expectEqual(@as(u32, 43), abi.FALLOCATE);
    try std.testing.expectEqual(@as(u32, 44), abi.READDIRPLUS);
    try std.testing.expectEqual(@as(u32, 45), abi.RENAME2);
    try std.testing.expectEqual(@as(u32, 46), abi.LSEEK);
    try std.testing.expectEqual(@as(u32, 47), abi.COPY_FILE_RANGE);
    try std.testing.expectEqual(@as(u32, 50), abi.SYNCFS);
    try std.testing.expectEqual(@as(u32, 51), abi.TMPFILE);
    try std.testing.expectEqual(@as(u32, 52), abi.STATX);

    try std.testing.expectEqual(@as(u32, 7), abi.KERNEL_MAJOR);
    try std.testing.expectEqual(@as(u32, 45), abi.KERNEL_MINOR);
    try std.testing.expectEqual(@as(u32, 31), abi.PROTOCOL_MINOR);
    try std.testing.expectEqual(@as(u64, 1), abi.ROOT_ID);
    try std.testing.expectEqual(@as(usize, 128 * 1024), abi.MAX_READ);
    try std.testing.expectEqual(@as(usize, 128 * 1024), abi.MAX_WRITE);
    try std.testing.expectEqual(@as(usize, 128 * 1024 + 80), abi.MAX_REQUEST);
    try std.testing.expectEqual(@as(usize, 8192), abi.MIN_READ_BUFFER);

    try std.testing.expectEqual(@as(u32, (1 << 1) | (1 << 4) | (1 << 10)), abi.INIT_FLAGS);
    try std.testing.expectEqual(@as(u32, 1 << 1), abi.FUSE_RELEASE_FLOCK_UNLOCK);
    try std.testing.expectEqual(@as(u32, 1 << 0), abi.FUSE_LK_FLOCK);

    try std.testing.expectEqual(@as(u32, 1 << 0), abi.FATTR_MODE);
    try std.testing.expectEqual(@as(u32, 1 << 1), abi.FATTR_UID);
    try std.testing.expectEqual(@as(u32, 1 << 2), abi.FATTR_GID);
    try std.testing.expectEqual(@as(u32, 1 << 3), abi.FATTR_SIZE);
    try std.testing.expectEqual(@as(u32, 1 << 4), abi.FATTR_ATIME);
    try std.testing.expectEqual(@as(u32, 1 << 5), abi.FATTR_MTIME);
    try std.testing.expectEqual(@as(u32, 1 << 6), abi.FATTR_FH);
    try std.testing.expectEqual(@as(u32, 1 << 7), abi.FATTR_ATIME_NOW);
    try std.testing.expectEqual(@as(u32, 1 << 8), abi.FATTR_MTIME_NOW);
    try std.testing.expectEqual(@as(u32, 1 << 10), abi.FATTR_CTIME);

    try std.testing.expectEqual(@as(u32, 1 << 0), abi.FOPEN_DIRECT_IO);
    try std.testing.expectEqual(@as(u32, 1 << 1), abi.FOPEN_KEEP_CACHE);
    try std.testing.expectEqual(@as(u32, 1 << 2), abi.FOPEN_NONSEEKABLE);

    try std.testing.expectEqual(@as(i32, 0), abi.F_RDLCK);
    try std.testing.expectEqual(@as(i32, 1), abi.F_WRLCK);
    try std.testing.expectEqual(@as(i32, 2), abi.F_UNLCK);

    try std.testing.expectEqual(@as(u32, 1), abi.RENAME_NOREPLACE);
    try std.testing.expectEqual(@as(u32, 2), abi.RENAME_EXCHANGE);
    try std.testing.expectEqual(@as(u32, 4), abi.RENAME_WHITEOUT);

    try std.testing.expectEqual(@as(u32, 0o170000), abi.S_IFMT);
    try std.testing.expectEqual(@as(u32, 0o100000), abi.S_IFREG);
    try std.testing.expectEqual(@as(u32, 0o040000), abi.S_IFDIR);
    try std.testing.expectEqual(@as(u32, 0o120000), abi.S_IFLNK);

    try std.testing.expectEqual(@as(u32, 0), abi.DT_UNKNOWN);
    try std.testing.expectEqual(@as(u32, 1), abi.DT_FIFO);
    try std.testing.expectEqual(@as(u32, 2), abi.DT_CHR);
    try std.testing.expectEqual(@as(u32, 4), abi.DT_DIR);
    try std.testing.expectEqual(@as(u32, 6), abi.DT_BLK);
    try std.testing.expectEqual(@as(u32, 8), abi.DT_REG);
    try std.testing.expectEqual(@as(u32, 10), abi.DT_LNK);
    try std.testing.expectEqual(@as(u32, 12), abi.DT_SOCK);

    try std.testing.expectEqual(@as(u32, 1), abi.O_WRONLY);
    try std.testing.expectEqual(@as(u32, 2), abi.O_RDWR);
    try std.testing.expectEqual(@as(u32, 0o100), abi.O_CREAT);
    try std.testing.expectEqual(@as(u32, 0o200), abi.O_EXCL);
    try std.testing.expectEqual(@as(u32, 0o1000), abi.O_TRUNC);
    try std.testing.expectEqual(@as(u32, 0o2000), abi.O_APPEND);
    try std.testing.expectEqual(@as(u32, 0o200000), abi.O_DIRECTORY);
}
