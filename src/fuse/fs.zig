const std = @import("std");
const abi = @import("abi.zig");
const errors = @import("errors.zig");
const locks = @import("locks.zig");
const types = @import("../types.zig");
const namespace = @import("../namespace.zig");
const Core = @import("../core.zig").Core;
const test_support = @import("../test_support.zig");

pub const PROTOCOL_MAJOR: u32 = abi.KERNEL_MAJOR;

pub const Reply = struct {
    bytes: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Reply, allocator: std.mem.Allocator) void {
        self.bytes.deinit(allocator);
    }

    pub fn slice(self: *const Reply) []const u8 {
        return self.bytes.items;
    }
};

pub const Fs = struct {
    gpa: std.mem.Allocator,
    core: *Core,
    core_mutex: std.Io.Mutex = .init,
    locks: locks.Manager,
    pending_mutex: std.Io.Mutex = .init,
    pending: std.AutoHashMapUnmanaged(u64, *std.atomic.Value(bool)) = .empty,
    lock_waiters_mutex: std.Io.Mutex = .init,
    lock_waiters: std.ArrayList(*LockWaiter) = .empty,
    resolved_replies: std.ArrayList(ResolvedReply) = .empty,
    initialized: std.atomic.Value(bool) = .init(false),
    destroyed: std.atomic.Value(bool) = .init(false),

    pub fn init(gpa: std.mem.Allocator, core: *Core) Fs {
        return .{
            .gpa = gpa,
            .core = core,
            .locks = locks.Manager.init(core.io, gpa),
        };
    }

    pub fn deinit(self: *Fs) void {
        self.locks.deinit();
        self.pending.deinit(self.gpa);
        for (self.lock_waiters.items) |waiter| self.gpa.destroy(waiter);
        self.lock_waiters.deinit(self.gpa);
        self.resolved_replies.deinit(self.gpa);
    }

    pub fn lockCore(self: *Fs) void {
        std.Io.Threaded.mutexLockUncancelable(&self.core_mutex);
    }

    pub fn unlockCore(self: *Fs) void {
        std.Io.Threaded.mutexUnlock(&self.core_mutex);
    }

    pub fn handleRaw(self: *Fs, allocator: std.mem.Allocator, request: []const u8) !Reply {
        return self.handleRawInner(allocator, request, false);
    }

    /// Server path: blocking SETLKW requests register a deferred waiter and
    /// return an empty Reply instead of occupying a worker thread.
    pub fn handleRawDeferred(self: *Fs, allocator: std.mem.Allocator, request: []const u8) !Reply {
        return self.handleRawInner(allocator, request, true);
    }

    fn handleRawInner(self: *Fs, allocator: std.mem.Allocator, request: []const u8, defer_lock_waits: bool) !Reply {
        if (request.len < @sizeOf(abi.InHeader)) return error.BadRequest;

        const header = readStruct(abi.InHeader, request[0..@sizeOf(abi.InHeader)]);
        const header_len: usize = header.len;
        if (header_len < @sizeOf(abi.InHeader) or header_len > request.len) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        const body = request[@sizeOf(abi.InHeader)..header_len];

        if (header.opcode == abi.INIT) {
            return self.handleInit(allocator, header, body);
        }

        if (!self.initialized.load(.acquire)) {
            return errorReply(allocator, header.unique, errors.EIO);
        }

        const reply = switch (header.opcode) {
            abi.LOOKUP => try self.handleLookup(allocator, header, body),
            abi.GETATTR => try self.handleGetattr(allocator, header, body),
            abi.SETATTR => try self.handleSetattr(allocator, header, body),
            abi.ACCESS => try self.handleAccess(allocator, header, body),
            abi.STATFS => try self.handleStatfs(allocator, header, body),
            abi.SETXATTR,
            abi.GETXATTR,
            abi.LISTXATTR,
            abi.REMOVEXATTR,
            => try errorReply(allocator, header.unique, errors.EOPNOTSUPP),
            abi.READLINK => try self.handleReadlink(allocator, header, body),
            abi.SYMLINK => try self.handleSymlink(allocator, header, body),
            abi.MKNOD => try self.handleMknod(allocator, header, body),
            abi.MKDIR => try self.handleMkdir(allocator, header, body),
            abi.UNLINK => try self.handleUnlink(allocator, header, body),
            abi.RMDIR => try self.handleRmdir(allocator, header, body),
            abi.RENAME => try self.handleRename(allocator, header, body),
            abi.LINK => try self.handleLink(allocator, header, body),
            abi.OPENDIR => try self.handleOpendir(allocator, header, body),
            abi.READDIR => try self.handleReaddir(allocator, header, body),
            abi.RELEASEDIR => try self.handleReleasedir(allocator, header),
            abi.FSYNCDIR => try self.handleFsyncdir(allocator, header, body),
            abi.RENAME2 => try self.handleRename2(allocator, header, body),
            abi.OPEN => try self.handleOpen(allocator, header, body),
            abi.CREATE => try self.handleCreate(allocator, header, body),
            abi.READ => try self.handleRead(allocator, header, body),
            abi.WRITE => try self.handleWrite(allocator, header, body),
            abi.FLUSH => try self.handleFlush(allocator, header, body),
            abi.FSYNC => try self.handleFsync(allocator, header, body),
            abi.RELEASE => try self.handleRelease(allocator, header, body),
            abi.GETLK => try self.handleGetlk(allocator, header, body),
            abi.SETLK => try self.handleSetlk(allocator, header, body, false, defer_lock_waits),
            abi.SETLKW => try self.handleSetlk(allocator, header, body, true, defer_lock_waits),
            abi.INTERRUPT => try self.handleInterrupt(allocator, header, body),
            abi.FORGET, abi.BATCH_FORGET => Reply{},
            abi.DESTROY => try self.handleDestroy(allocator, header),
            else => try errorReply(allocator, header.unique, errors.ENOSYS),
        };
        try self.resolveLockWaiters();
        return reply;
    }

    fn handleInit(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        if (body.len < 8) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }

        var in: abi.InitIn = std.mem.zeroes(abi.InitIn);
        const copy_len = @min(body.len, @sizeOf(abi.InitIn));
        @memcpy(std.mem.asBytes(&in)[0..copy_len], body[0..copy_len]);

        if (in.major != abi.KERNEL_MAJOR) {
            return errorReply(allocator, header.unique, errors.EIO);
        }

        var out: abi.InitOut = std.mem.zeroes(abi.InitOut);
        out.major = abi.KERNEL_MAJOR;
        out.minor = @min(in.minor, abi.PROTOCOL_MINOR);
        out.max_readahead = @min(in.max_readahead, @as(u32, @intCast(abi.MAX_READ)));
        out.flags = abi.INIT_FLAGS & in.flags;
        out.max_background = 16;
        out.congestion_threshold = 12;
        out.max_write = @intCast(abi.MAX_WRITE);
        out.time_gran = 1;

        const reply = try appendReply(allocator, header.unique, 0, std.mem.asBytes(&out));
        self.initialized.store(true, .release);
        return reply;
    }

    fn handleGetattr(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        if (body.len != 0 and body.len < @sizeOf(abi.GetattrIn)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }

        self.lockCore();
        const inode_result = self.core.getattr(header.nodeid);
        self.unlockCore();

        const inode = inode_result catch |err| {
            return errorReply(allocator, header.unique, errors.errnoFromError(err));
        };
        const out = attrOut(inode);
        return appendReply(allocator, header.unique, 0, std.mem.asBytes(&out));
    }

    fn handleSetattr(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        if (body.len < @sizeOf(abi.SetattrIn)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        const in = readStruct(abi.SetattrIn, body[0..@sizeOf(abi.SetattrIn)]);
        const now = self.nowNs();

        self.lockCore();
        const result = self.applySetattr(header.nodeid, in, now);
        self.unlockCore();

        const inode = result catch |err| return errorReply(allocator, header.unique, errors.errnoFromError(err));
        const out = attrOut(inode);
        return appendReply(allocator, header.unique, 0, std.mem.asBytes(&out));
    }

    fn applySetattr(self: *Fs, nodeid: u64, in: abi.SetattrIn, now: i64) !types.Inode {
        const current = try self.core.getattr(nodeid);

        if (in.valid & abi.FATTR_MODE != 0) {
            try self.core.chmod(nodeid, @intCast(in.mode & 0o7777), now);
        }
        if (in.valid & (abi.FATTR_UID | abi.FATTR_GID) != 0) {
            try self.core.chown(
                nodeid,
                if (in.valid & abi.FATTR_UID != 0) in.uid else null,
                if (in.valid & abi.FATTR_GID != 0) in.gid else null,
                now,
            );
        }
        if (in.valid & abi.FATTR_SIZE != 0) {
            try self.core.truncate(nodeid, in.size, now);
        }

        const atime_now = in.valid & abi.FATTR_ATIME_NOW != 0;
        const mtime_now = in.valid & abi.FATTR_MTIME_NOW != 0;
        if ((in.valid & (abi.FATTR_ATIME | abi.FATTR_MTIME)) != 0 or atime_now or mtime_now) {
            const atime: i64 = if (atime_now)
                now
            else if (in.valid & abi.FATTR_ATIME != 0)
                setattrTimeNs(in.atime, in.atimensec)
            else
                current.atime_ns;
            const mtime: i64 = if (mtime_now)
                now
            else if (in.valid & abi.FATTR_MTIME != 0)
                setattrTimeNs(in.mtime, in.mtimensec)
            else
                current.mtime_ns;
            try self.core.utimens(nodeid, atime, mtime, now);
        }
        return self.core.getattr(nodeid);
    }

    fn handleAccess(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        if (body.len != 0 and body.len < @sizeOf(abi.AccessIn)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }

        self.lockCore();
        const result = self.core.getattr(header.nodeid);
        self.unlockCore();

        if (result) |_| {} else |err| return errorReply(allocator, header.unique, errors.errnoFromError(err));
        return appendReply(allocator, header.unique, 0, &.{});
    }

    fn handleStatfs(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        _ = body;
        self.lockCore();
        const result = self.core.statfs();
        self.unlockCore();

        const st = result catch |err| return errorReply(allocator, header.unique, errors.errnoFromError(err));
        const out = abi.StatfsOut{ .st = .{
            .blocks = st.blocks,
            .bfree = st.bfree,
            .bavail = st.bavail,
            .files = st.files,
            .ffree = st.ffree,
            .bsize = st.bsize,
            .namelen = 255,
            .frsize = st.frsize,
            .padding = 0,
            .spare = .{ 0, 0, 0, 0, 0, 0 },
        } };
        return appendReply(allocator, header.unique, 0, std.mem.asBytes(&out));
    }

    fn nowNs(self: *Fs) i64 {
        return @intCast(std.Io.Clock.real.now(self.core.io).nanoseconds);
    }

    fn lookupInode(self: *Fs, parent_id: u64, name: []const u8) !types.Inode {
        const child_id = try self.core.lookup(parent_id, name);
        return self.core.getattr(child_id);
    }

    fn linkInode(self: *Fs, parent_id: u64, name: []const u8, target_id: u64, now_ns: i64) !types.Inode {
        try self.core.link(parent_id, name, target_id, now_ns);
        return self.core.getattr(target_id);
    }

    fn renameChecked(
        self: *Fs,
        old_parent: u64,
        old_name: []const u8,
        new_parent: u64,
        new_name: []const u8,
        no_replace: bool,
        now_ns: i64,
    ) !void {
        if (no_replace) {
            if (self.core.lookup(new_parent, new_name)) |_| {
                return error.AlreadyExists;
            } else |err| switch (err) {
                error.NotFound => {},
                else => return err,
            }
        }
        return self.core.rename(old_parent, old_name, new_parent, new_name, now_ns);
    }

    fn handleLookup(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        const name = parseName(body) orelse return errorReply(allocator, header.unique, errors.EINVAL);

        self.lockCore();
        const result = self.lookupInode(header.nodeid, name);
        self.unlockCore();

        const inode = result catch |err| return errorReply(allocator, header.unique, errors.errnoFromError(err));
        const out = entryOut(inode);
        return appendReply(allocator, header.unique, 0, std.mem.asBytes(&out));
    }

    fn handleMknod(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        if (body.len < @sizeOf(abi.MknodIn)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        const mknod = readStruct(abi.MknodIn, body[0..@sizeOf(abi.MknodIn)]);
        const name = parseName(body[@sizeOf(abi.MknodIn)..]) orelse
            return errorReply(allocator, header.unique, errors.EINVAL);

        const file_type = mknod.mode & abi.S_IFMT;
        if (file_type != 0 and file_type != abi.S_IFREG) {
            return errorReply(allocator, header.unique, errors.EOPNOTSUPP);
        }

        const perms: u16 = @as(u16, @intCast(mknod.mode & 0o7777)) & ~@as(u16, @truncate(mknod.umask));
        const now = self.nowNs();
        self.lockCore();
        const result = self.core.createFile(header.nodeid, name, perms, header.uid, header.gid, now);
        self.unlockCore();

        const inode = result catch |err| return errorReply(allocator, header.unique, errors.errnoFromError(err));
        const out = entryOut(inode);
        return appendReply(allocator, header.unique, 0, std.mem.asBytes(&out));
    }

    fn handleMkdir(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        if (body.len < @sizeOf(abi.MkdirIn)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        const mkdir = readStruct(abi.MkdirIn, body[0..@sizeOf(abi.MkdirIn)]);
        const name = parseName(body[@sizeOf(abi.MkdirIn)..]) orelse
            return errorReply(allocator, header.unique, errors.EINVAL);

        const perms: u16 = @as(u16, @intCast(mkdir.mode & 0o7777)) & ~@as(u16, @truncate(mkdir.umask));
        const now = self.nowNs();
        self.lockCore();
        const result = self.core.mkdir(header.nodeid, name, perms, header.uid, header.gid, now);
        self.unlockCore();

        const inode = result catch |err| return errorReply(allocator, header.unique, errors.errnoFromError(err));
        const out = entryOut(inode);
        return appendReply(allocator, header.unique, 0, std.mem.asBytes(&out));
    }

    fn handleUnlink(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        const name = parseName(body) orelse return errorReply(allocator, header.unique, errors.EINVAL);
        const now = self.nowNs();
        self.lockCore();
        const result = self.core.unlink(header.nodeid, name, now);
        self.unlockCore();

        result catch |err| return errorReply(allocator, header.unique, errors.errnoFromError(err));
        return appendReply(allocator, header.unique, 0, &.{});
    }

    fn handleRmdir(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        const name = parseName(body) orelse return errorReply(allocator, header.unique, errors.EINVAL);
        const now = self.nowNs();
        self.lockCore();
        const result = self.core.rmdir(header.nodeid, name, now);
        self.unlockCore();

        result catch |err| return errorReply(allocator, header.unique, errors.errnoFromError(err));
        return appendReply(allocator, header.unique, 0, &.{});
    }

    fn handleRename(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        if (body.len < @sizeOf(abi.RenameIn)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        const rename_in = readStruct(abi.RenameIn, body[0..@sizeOf(abi.RenameIn)]);
        const old_split = splitNul(body[@sizeOf(abi.RenameIn)..]) orelse
            return errorReply(allocator, header.unique, errors.EINVAL);
        const new_split = splitNul(old_split.rest) orelse
            return errorReply(allocator, header.unique, errors.EINVAL);

        const now = self.nowNs();
        self.lockCore();
        const result = self.core.rename(header.nodeid, old_split.text, rename_in.newdir, new_split.text, now);
        self.unlockCore();

        result catch |err| return errorReply(allocator, header.unique, errors.errnoFromError(err));
        return appendReply(allocator, header.unique, 0, &.{});
    }

    fn handleRename2(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        if (body.len < @sizeOf(abi.Rename2In)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        const rename_in = readStruct(abi.Rename2In, body[0..@sizeOf(abi.Rename2In)]);
        if (rename_in.flags != 0 and rename_in.flags != abi.RENAME_NOREPLACE) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        const old_split = splitNul(body[@sizeOf(abi.Rename2In)..]) orelse
            return errorReply(allocator, header.unique, errors.EINVAL);
        const new_split = splitNul(old_split.rest) orelse
            return errorReply(allocator, header.unique, errors.EINVAL);

        const now = self.nowNs();
        self.lockCore();
        const result = self.renameChecked(
            header.nodeid,
            old_split.text,
            rename_in.newdir,
            new_split.text,
            rename_in.flags == abi.RENAME_NOREPLACE,
            now,
        );
        self.unlockCore();

        result catch |err| return errorReply(allocator, header.unique, errors.errnoFromError(err));
        return appendReply(allocator, header.unique, 0, &.{});
    }

    fn handleLink(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        if (body.len < @sizeOf(abi.LinkIn)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        const link_in = readStruct(abi.LinkIn, body[0..@sizeOf(abi.LinkIn)]);
        const new_name = parseName(body[@sizeOf(abi.LinkIn)..]) orelse
            return errorReply(allocator, header.unique, errors.EINVAL);

        const now = self.nowNs();
        self.lockCore();
        const result = self.linkInode(header.nodeid, new_name, link_in.oldnodeid, now);
        self.unlockCore();

        const inode = result catch |err| return errorReply(allocator, header.unique, errors.errnoFromError(err));
        const out = entryOut(inode);
        return appendReply(allocator, header.unique, 0, std.mem.asBytes(&out));
    }

    fn handleSymlink(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        const name_split = splitNul(body) orelse
            return errorReply(allocator, header.unique, errors.EINVAL);
        const target_split = splitNul(name_split.rest) orelse
            return errorReply(allocator, header.unique, errors.EINVAL);

        const now = self.nowNs();
        self.lockCore();
        const result = self.core.symlink(
            header.nodeid,
            name_split.text,
            target_split.text,
            header.uid,
            header.gid,
            now,
        );
        self.unlockCore();

        const inode = result catch |err| return errorReply(allocator, header.unique, errors.errnoFromError(err));
        const out = entryOut(inode);
        return appendReply(allocator, header.unique, 0, std.mem.asBytes(&out));
    }

    fn handleReadlink(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        _ = body;
        self.lockCore();
        const result = self.core.readlink(allocator, header.nodeid);
        self.unlockCore();

        const target = result catch |err| return errorReply(allocator, header.unique, errors.errnoFromError(err));
        defer allocator.free(target);
        return appendReply(allocator, header.unique, 0, target);
    }

    fn handleOpen(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        if (body.len < @sizeOf(abi.OpenIn)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        const open_in = readStruct(abi.OpenIn, body[0..@sizeOf(abi.OpenIn)]);
        const now = self.nowNs();

        self.lockCore();
        const result = self.openChecked(header.nodeid, open_in.flags, now);
        self.unlockCore();

        const handle_id = result catch |err| return errorReply(
            allocator,
            header.unique,
            errors.errnoFromError(err),
        );
        const out = abi.OpenOut{ .fh = handle_id, .open_flags = 0, .backing_id = 0 };
        return appendReply(allocator, header.unique, 0, std.mem.asBytes(&out));
    }

    fn openChecked(self: *Fs, nodeid: u64, flags: u32, now_ns: i64) !u64 {
        // O_TRUNC is applied before opening the handle so a failed truncate
        // (for example EISDIR on a directory) leaves no open handle behind.
        if (flags & abi.O_TRUNC != 0) {
            try self.core.truncate(nodeid, 0, now_ns);
        }
        return self.core.openHandle(nodeid, flags);
    }

    fn handleCreate(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        if (body.len < @sizeOf(abi.CreateIn)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        const create_in = readStruct(abi.CreateIn, body[0..@sizeOf(abi.CreateIn)]);
        const name = parseName(body[@sizeOf(abi.CreateIn)..]) orelse
            return errorReply(allocator, header.unique, errors.EINVAL);
        const perms: u16 = @as(u16, @intCast(create_in.mode & 0o7777)) &
            ~@as(u16, @truncate(create_in.umask));
        const now = self.nowNs();

        self.lockCore();
        const result = self.createWithHandle(header, name, perms, create_in, now);
        self.unlockCore();

        const created = result catch |err| return errorReply(
            allocator,
            header.unique,
            errors.errnoFromError(err),
        );
        var payload: [@sizeOf(abi.EntryOut) + @sizeOf(abi.OpenOut)]u8 = undefined;
        const entry = entryOut(created.inode);
        const open_out = abi.OpenOut{ .fh = created.handle, .open_flags = 0, .backing_id = 0 };
        @memcpy(payload[0..@sizeOf(abi.EntryOut)], std.mem.asBytes(&entry));
        @memcpy(payload[@sizeOf(abi.EntryOut)..], std.mem.asBytes(&open_out));
        return appendReply(allocator, header.unique, 0, &payload);
    }

    const CreateResult = struct {
        inode: types.Inode,
        handle: u64,
    };

    fn createWithHandle(
        self: *Fs,
        header: abi.InHeader,
        name: []const u8,
        perms: u16,
        create_in: abi.CreateIn,
        now_ns: i64,
    ) !CreateResult {
        const created = self.core.createFile(
            header.nodeid,
            name,
            perms,
            header.uid,
            header.gid,
            now_ns,
        ) catch |err| switch (err) {
            error.AlreadyExists => {
                if (create_in.flags & abi.O_EXCL != 0) return error.AlreadyExists;
                const inode_id = try self.core.lookup(header.nodeid, name);
                if (create_in.flags & abi.O_TRUNC != 0) {
                    try self.core.truncate(inode_id, 0, now_ns);
                }
                const handle = try self.core.openHandle(inode_id, create_in.flags);
                const inode = try self.core.getattr(inode_id);
                return .{ .inode = inode, .handle = handle };
            },
            else => return err,
        };
        const handle = try self.core.openHandle(created.id, create_in.flags);
        return .{ .inode = created, .handle = handle };
    }

    fn handleRead(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        if (body.len < @sizeOf(abi.ReadIn)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        const read_in = readStruct(abi.ReadIn, body[0..@sizeOf(abi.ReadIn)]);

        self.lockCore();
        const handle_result = self.core.getHandle(read_in.fh);
        self.unlockCore();
        const handle = handle_result catch |err| return errorReply(
            allocator,
            header.unique,
            errors.errnoFromError(err),
        );

        const requested: usize = @min(@as(usize, read_in.size), abi.MAX_READ);
        if (requested == 0) {
            return appendReply(allocator, header.unique, 0, &.{});
        }
        const buf = try allocator.alloc(u8, requested);
        defer allocator.free(buf);

        const now = self.nowNs();
        self.lockCore();
        const read_result = self.core.readFile(handle.inode_id, read_in.offset, buf, now);
        self.unlockCore();
        const n = read_result catch |err| return errorReply(
            allocator,
            header.unique,
            errors.errnoFromError(err),
        );

        return appendReply(allocator, header.unique, 0, buf[0..n]);
    }

    fn handleWrite(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        if (body.len < @sizeOf(abi.WriteIn)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        const write_in = readStruct(abi.WriteIn, body[0..@sizeOf(abi.WriteIn)]);
        const size: usize = write_in.size;
        if (size > body.len - @sizeOf(abi.WriteIn) or size > abi.MAX_WRITE) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        const data = body[@sizeOf(abi.WriteIn)..][0..size];
        const now = self.nowNs();

        self.lockCore();
        const result = self.writeThroughHandle(write_in, data, now);
        self.unlockCore();

        const n = result catch |err| return errorReply(
            allocator,
            header.unique,
            errors.errnoFromError(err),
        );
        const out = abi.WriteOut{ .size = @intCast(n), .padding = 0 };
        return appendReply(allocator, header.unique, 0, std.mem.asBytes(&out));
    }

    fn writeThroughHandle(self: *Fs, write_in: abi.WriteIn, data: []const u8, now_ns: i64) !usize {
        const handle = try self.core.getHandle(write_in.fh);
        const offset: u64 = if (handle.flags & abi.O_APPEND != 0)
            (try self.core.getattr(handle.inode_id)).size
        else
            write_in.offset;
        return self.core.writeFile(handle.inode_id, offset, data, now_ns);
    }

    fn handleFlush(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        if (body.len < @sizeOf(abi.FlushIn)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        const flush_in = readStruct(abi.FlushIn, body[0..@sizeOf(abi.FlushIn)]);

        self.lockCore();
        const result = self.core.getHandle(flush_in.fh);
        self.unlockCore();

        const handle = result catch |err| return errorReply(
            allocator,
            header.unique,
            errors.errnoFromError(err),
        );
        self.locks.releaseOwner(handle.inode_id, flush_in.lock_owner, false) catch |err| return errorReply(
            allocator,
            header.unique,
            errors.errnoFromError(err),
        );
        return appendReply(allocator, header.unique, 0, &.{});
    }

    fn handleFsync(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        if (body.len < @sizeOf(abi.FsyncIn)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        const fsync_in = readStruct(abi.FsyncIn, body[0..@sizeOf(abi.FsyncIn)]);

        self.lockCore();
        const result = self.fsyncThroughHandle(fsync_in.fh);
        self.unlockCore();

        result catch |err| return errorReply(allocator, header.unique, errors.errnoFromError(err));
        return appendReply(allocator, header.unique, 0, &.{});
    }

    fn fsyncThroughHandle(self: *Fs, fh: u64) !void {
        const handle = try self.core.getHandle(fh);
        return self.core.fsyncFile(handle.inode_id);
    }

    fn handleRelease(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        if (body.len < @sizeOf(abi.ReleaseIn)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        const release_in = readStruct(abi.ReleaseIn, body[0..@sizeOf(abi.ReleaseIn)]);
        const now = self.nowNs();

        self.lockCore();
        const result = self.releaseHandle(release_in, now);
        self.unlockCore();

        result catch |err| return errorReply(allocator, header.unique, errors.errnoFromError(err));
        return appendReply(allocator, header.unique, 0, &.{});
    }

    fn releaseHandle(self: *Fs, release_in: abi.ReleaseIn, now_ns: i64) !void {
        const handle = try self.core.getHandle(release_in.fh);
        if (release_in.release_flags & abi.FUSE_RELEASE_FLOCK_UNLOCK != 0) {
            try self.locks.releaseOwner(handle.inode_id, release_in.lock_owner, true);
        }
        try self.core.closeHandle(release_in.fh, now_ns);
    }

    fn handleGetlk(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        if (body.len < @sizeOf(abi.LkIn)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        const in = readStruct(abi.LkIn, body[0..@sizeOf(abi.LkIn)]);
        const kind = lockKindFromWire(in.lk.type) orelse
            return errorReply(allocator, header.unique, errors.EINVAL);
        const inode_id = self.handleInode(in.fh) catch |err| return errorReply(
            allocator,
            header.unique,
            errors.errnoFromError(err),
        );
        const flock = (in.lk_flags & abi.FUSE_LK_FLOCK) != 0;
        const query = locks.LockRange{
            .start = in.lk.start,
            .end = in.lk.end,
            .kind = kind,
            .pid = in.lk.pid,
            .owner = in.owner,
        };
        const conflict = self.locks.get(inode_id, in.owner, flock, query) catch |err| return errorReply(
            allocator,
            header.unique,
            errors.errnoFromError(err),
        );
        const out = abi.LkOut{ .lk = if (conflict) |c| .{
            .start = c.start,
            .end = c.end,
            .type = @backingInt(c.kind),
            .pid = c.pid,
        } else .{
            .start = 0,
            .end = 0,
            .type = @backingInt(locks.LockType.unlock),
            .pid = 0,
        } };
        return appendReply(allocator, header.unique, 0, std.mem.asBytes(&out));
    }

    fn handleSetlk(
        self: *Fs,
        allocator: std.mem.Allocator,
        header: abi.InHeader,
        body: []const u8,
        wait: bool,
        defer_waits: bool,
    ) !Reply {
        if (body.len < @sizeOf(abi.LkIn)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        const in = readStruct(abi.LkIn, body[0..@sizeOf(abi.LkIn)]);
        const kind = lockKindFromWire(in.lk.type) orelse
            return errorReply(allocator, header.unique, errors.EINVAL);
        const inode_id = self.handleInode(in.fh) catch |err| return errorReply(
            allocator,
            header.unique,
            errors.errnoFromError(err),
        );
        const flock = (in.lk_flags & abi.FUSE_LK_FLOCK) != 0;
        const want = locks.LockRange{
            .start = in.lk.start,
            .end = in.lk.end,
            .kind = kind,
            .pid = in.lk.pid,
            .owner = in.owner,
        };
        const blocking = wait and kind != .unlock;

        if (!blocking or !defer_waits) {
            var token = std.atomic.Value(bool).init(false);
            var token_registered = false;
            if (blocking) {
                self.pending_mutex.lockUncancelable(self.core.io);
                self.pending.put(self.gpa, header.unique, &token) catch |err| {
                    self.pending_mutex.unlock(self.core.io);
                    return errorReply(allocator, header.unique, errors.errnoFromError(err));
                };
                self.pending_mutex.unlock(self.core.io);
                token_registered = true;
            }
            defer {
                if (token_registered) {
                    self.pending_mutex.lockUncancelable(self.core.io);
                    if (self.pending.get(header.unique)) |registered| {
                        if (registered == &token) _ = self.pending.remove(header.unique);
                    }
                    self.pending_mutex.unlock(self.core.io);
                }
            }
            self.locks.set(inode_id, flock, want, blocking, if (blocking) &token else null) catch |err| {
                return errorReply(allocator, header.unique, errors.errnoFromError(err));
            };
            return appendReply(allocator, header.unique, 0, &.{});
        }

        // Deferred blocking SETLKW: serialize try/register against waiter
        // resolution, then return no reply until the waiter gets the lock,
        // is interrupted, or shutdown cancels it.
        self.lock_waiters_mutex.lockUncancelable(self.core.io);
        self.locks.set(inode_id, flock, want, false, null) catch |err| switch (err) {
            error.WouldBlock => {
                const waiter = self.gpa.create(LockWaiter) catch {
                    self.lock_waiters_mutex.unlock(self.core.io);
                    return errorReply(allocator, header.unique, errors.ENOMEM);
                };
                waiter.* = .{
                    .unique = header.unique,
                    .inode_id = inode_id,
                    .flock = flock,
                    .want = want,
                };
                self.pending_mutex.lockUncancelable(self.core.io);
                self.pending.put(self.gpa, header.unique, &waiter.token) catch |put_err| {
                    self.pending_mutex.unlock(self.core.io);
                    self.gpa.destroy(waiter);
                    self.lock_waiters_mutex.unlock(self.core.io);
                    return errorReply(allocator, header.unique, errors.errnoFromError(put_err));
                };
                self.pending_mutex.unlock(self.core.io);
                self.lock_waiters.append(self.gpa, waiter) catch |put_err| {
                    self.pending_mutex.lockUncancelable(self.core.io);
                    _ = self.pending.remove(header.unique);
                    self.pending_mutex.unlock(self.core.io);
                    self.gpa.destroy(waiter);
                    self.lock_waiters_mutex.unlock(self.core.io);
                    return errorReply(allocator, header.unique, errors.errnoFromError(put_err));
                };
                self.lock_waiters_mutex.unlock(self.core.io);
                return .{};
            },
            else => |other| {
                self.lock_waiters_mutex.unlock(self.core.io);
                return errorReply(allocator, header.unique, errors.errnoFromError(other));
            },
        };
        self.lock_waiters_mutex.unlock(self.core.io);
        return appendReply(allocator, header.unique, 0, &.{});
    }

    fn handleInterrupt(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        if (body.len < @sizeOf(abi.InterruptIn)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        const in = readStruct(abi.InterruptIn, body[0..@sizeOf(abi.InterruptIn)]);
        var found = false;
        self.pending_mutex.lockUncancelable(self.core.io);
        if (self.pending.get(in.unique)) |token| {
            token.store(true, .release);
            found = true;
        }
        self.pending_mutex.unlock(self.core.io);
        if (found) {
            self.locks.wakeAll();
            self.resolveLockWaiters() catch {};
            return .{};
        }
        return errorReply(allocator, header.unique, errors.EAGAIN);
    }

    fn handleInode(self: *Fs, fh: u64) !u64 {
        self.lockCore();
        defer self.unlockCore();
        const handle = try self.core.getHandle(fh);
        return handle.inode_id;
    }

    fn handleOpendir(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        if (body.len != 0 and body.len < @sizeOf(abi.OpenIn)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }

        self.lockCore();
        const result = self.core.getattr(header.nodeid);
        self.unlockCore();

        const inode = result catch |err| return errorReply(allocator, header.unique, errors.errnoFromError(err));
        if (inode.kind != .dir) {
            return errorReply(allocator, header.unique, errors.ENOTDIR);
        }
        const out = abi.OpenOut{ .fh = 0, .open_flags = 0, .backing_id = 0 };
        return appendReply(allocator, header.unique, 0, std.mem.asBytes(&out));
    }

    fn handleReaddir(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        if (body.len < @sizeOf(abi.ReadIn)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        const read_in = readStruct(abi.ReadIn, body[0..@sizeOf(abi.ReadIn)]);

        self.lockCore();
        const result = self.core.readdir(allocator, header.nodeid);
        self.unlockCore();

        const entries = result catch |err| return errorReply(allocator, header.unique, errors.errnoFromError(err));
        defer self.core.freeDirEntries(allocator, entries);

        const start: usize = if (read_in.offset <= @as(u64, entries.len))
            @intCast(read_in.offset)
        else
            entries.len;

        const max_size: usize = @min(@as(usize, read_in.size), abi.MAX_READ);
        const payload_buf = try allocator.alloc(u8, max_size);
        defer allocator.free(payload_buf);
        @memset(payload_buf, 0);

        var used: usize = 0;
        var index: usize = start;
        while (index < entries.len) : (index += 1) {
            const entry = entries[index];
            const rec_len = std.mem.alignForward(
                usize,
                @sizeOf(abi.DirentHeader) + entry.name.len,
                8,
            );
            if (used + rec_len > max_size) break;

            const dirent_header = abi.DirentHeader{
                .ino = entry.inode_id,
                .off = @intCast(index + 1),
                .namelen = @intCast(entry.name.len),
                .type = dtType(entry.kind),
            };
            @memcpy(
                payload_buf[used .. used + @sizeOf(abi.DirentHeader)],
                std.mem.asBytes(&dirent_header),
            );
            @memcpy(
                payload_buf[used + @sizeOf(abi.DirentHeader) .. used + @sizeOf(abi.DirentHeader) + entry.name.len],
                entry.name,
            );
            used += rec_len;
        }

        if (used == 0 and start < entries.len) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        return appendReply(allocator, header.unique, 0, payload_buf[0..used]);
    }

    fn handleReleasedir(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader) !Reply {
        _ = self;
        return appendReply(allocator, header.unique, 0, &.{});
    }

    fn handleFsyncdir(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader, body: []const u8) !Reply {
        _ = self;
        if (body.len != 0 and body.len < @sizeOf(abi.FsyncIn)) {
            return errorReply(allocator, header.unique, errors.EINVAL);
        }
        return appendReply(allocator, header.unique, 0, &.{});
    }

    fn handleDestroy(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader) !Reply {
        const reply = try appendReply(allocator, header.unique, 0, &.{});
        self.destroyed.store(true, .release);
        return reply;
    }

    fn resolveLockWaiters(self: *Fs) !void {
        self.lock_waiters_mutex.lockUncancelable(self.core.io);
        defer self.lock_waiters_mutex.unlock(self.core.io);
        if (self.lock_waiters.items.len == 0) return;
        try self.resolved_replies.ensureUnusedCapacity(self.gpa, self.lock_waiters.items.len);

        var i: usize = 0;
        while (i < self.lock_waiters.items.len) {
            const waiter = self.lock_waiters.items[i];
            var status: ?i32 = null;
            if (waiter.token.load(.acquire)) {
                status = -errors.EINTR;
            } else {
                self.locks.set(waiter.inode_id, waiter.flock, waiter.want, false, null) catch |err| switch (err) {
                    error.WouldBlock => {
                        i += 1;
                        continue;
                    },
                    else => status = -errors.errnoFromError(err),
                };
                if (status == null) status = 0;
            }
            if (status) |resolved_status| {
                self.resolved_replies.appendAssumeCapacity(.{
                    .unique = waiter.unique,
                    .status = resolved_status,
                });
                self.pending_mutex.lockUncancelable(self.core.io);
                if (self.pending.get(waiter.unique)) |registered| {
                    if (registered == &waiter.token) _ = self.pending.remove(waiter.unique);
                }
                self.pending_mutex.unlock(self.core.io);
                self.gpa.destroy(waiter);
                _ = self.lock_waiters.orderedRemove(i);
            } else {
                i += 1;
            }
        }
    }

    /// Takes all ready replies for deferred SETLKW requests. Caller owns the
    /// returned slice when non-empty.
    pub fn drainResolvedReplies(self: *Fs, allocator: std.mem.Allocator) ![]ResolvedReply {
        self.lock_waiters_mutex.lockUncancelable(self.core.io);
        defer self.lock_waiters_mutex.unlock(self.core.io);
        if (self.resolved_replies.items.len == 0) return &.{};
        const out = try allocator.dupe(ResolvedReply, self.resolved_replies.items);
        self.resolved_replies.clearRetainingCapacity();
        return out;
    }

    /// Cancels all deferred lock waiters on shutdown, queuing one EINTR reply
    /// per waiter so the server can flush replies before teardown.
    pub fn cancelAllLockWaiters(self: *Fs) void {
        self.lock_waiters_mutex.lockUncancelable(self.core.io);
        for (self.lock_waiters.items) |waiter| waiter.token.store(true, .release);
        self.lock_waiters_mutex.unlock(self.core.io);
        self.resolveLockWaiters() catch {};
        self.locks.wakeAll();
    }

    pub fn pendingLockWaiterCount(self: *Fs) usize {
        self.lock_waiters_mutex.lockUncancelable(self.core.io);
        defer self.lock_waiters_mutex.unlock(self.core.io);
        return self.lock_waiters.items.len;
    }
};

pub const ResolvedReply = struct { unique: u64, status: i32 };
const LockWaiter = struct {
    unique: u64,
    inode_id: u64,
    flock: bool,
    want: locks.LockRange,
    token: std.atomic.Value(bool) = .init(false),
};

const NulSplit = struct {
    text: []const u8,
    rest: []const u8,
};

fn splitNul(bytes: []const u8) ?NulSplit {
    const index = std.mem.indexOfScalar(u8, bytes, 0) orelse return null;
    return .{ .text = bytes[0..index], .rest = bytes[index + 1 ..] };
}

fn parseName(body: []const u8) ?[]const u8 {
    return (splitNul(body) orelse return null).text;
}

fn dtType(kind: types.Kind) u32 {
    return switch (kind) {
        .file => abi.DT_REG,
        .dir => abi.DT_DIR,
        .symlink => abi.DT_LNK,
    };
}

fn lockKindFromWire(raw: u32) ?locks.LockType {
    return switch (raw) {
        @backingInt(locks.LockType.read) => .read,
        @backingInt(locks.LockType.write) => .write,
        @backingInt(locks.LockType.unlock) => .unlock,
        else => null,
    };
}

fn appendReply(allocator: std.mem.Allocator, unique: u64, err_code: i32, payload: []const u8) !Reply {
    var reply: Reply = .{};
    errdefer reply.deinit(allocator);

    const out_header = abi.OutHeader{
        .len = @intCast(@sizeOf(abi.OutHeader) + payload.len),
        .@"error" = err_code,
        .unique = unique,
    };
    try reply.bytes.appendSlice(allocator, std.mem.asBytes(&out_header));
    try reply.bytes.appendSlice(allocator, payload);
    return reply;
}

fn errorReply(allocator: std.mem.Allocator, unique: u64, errno: i32) !Reply {
    return appendReply(allocator, unique, -errno, &.{});
}

pub fn typeBits(kind: types.Kind) u32 {
    return switch (kind) {
        .file => abi.S_IFREG,
        .dir => abi.S_IFDIR,
        .symlink => abi.S_IFLNK,
    };
}

fn setattrTimeNs(sec: u64, nsec: u32) i64 {
    const total: u128 = @as(u128, sec) * 1_000_000_000 + nsec;
    return if (total > @as(u128, std.math.maxInt(i64))) std.math.maxInt(i64) else @intCast(total);
}

fn nsToSec(ns: i64) u64 {
    const sec = @divFloor(ns, 1_000_000_000);
    return if (sec < 0) 0 else @intCast(sec);
}

fn nsToNsec(ns: i64) u32 {
    return @intCast(@mod(ns, 1_000_000_000));
}

pub fn attrFromInode(inode: types.Inode) abi.Attr {
    return .{
        .ino = inode.id,
        .size = inode.size,
        .blocks = (inode.size + 511) / 512,
        .atime = nsToSec(inode.atime_ns),
        .mtime = nsToSec(inode.mtime_ns),
        .ctime = nsToSec(inode.ctime_ns),
        .atimensec = nsToNsec(inode.atime_ns),
        .mtimensec = nsToNsec(inode.mtime_ns),
        .ctimensec = nsToNsec(inode.ctime_ns),
        .mode = typeBits(inode.kind) | @as(u32, inode.mode),
        .nlink = inode.nlink,
        .uid = inode.uid,
        .gid = inode.gid,
        .rdev = 0,
        .blksize = 4096,
        .flags = 0,
    };
}

pub fn attrOut(inode: types.Inode) abi.AttrOut {
    return .{
        .attr_valid = 0,
        .attr_valid_nsec = 0,
        .dummy = 0,
        .attr = attrFromInode(inode),
    };
}

pub fn entryOut(inode: types.Inode) abi.EntryOut {
    return .{
        .nodeid = inode.id,
        .generation = @intCast(inode.generation),
        .entry_valid = 0,
        .attr_valid = 0,
        .entry_valid_nsec = 0,
        .attr_valid_nsec = 0,
        .attr = attrFromInode(inode),
    };
}

fn readStruct(comptime T: type, bytes: []const u8) T {
    var value: T = undefined;
    @memcpy(std.mem.asBytes(&value), bytes[0..@sizeOf(T)]);
    return value;
}

fn makeHeader(opcode: u32, unique: u64, nodeid: u64) abi.InHeader {
    return .{
        .len = 0,
        .opcode = opcode,
        .unique = unique,
        .nodeid = nodeid,
        .uid = 0,
        .gid = 0,
        .pid = 0,
        .total_extlen = 0,
        .padding = 0,
    };
}

fn buildRequest(buf: []u8, header: abi.InHeader, body: []const u8) []const u8 {
    const total = @sizeOf(abi.InHeader) + body.len;
    std.debug.assert(buf.len >= total);
    var h = header;
    h.len = @intCast(total);
    @memcpy(buf[0..@sizeOf(abi.InHeader)], std.mem.asBytes(&h));
    if (body.len > 0) {
        @memcpy(buf[@sizeOf(abi.InHeader)..total], body);
    }
    return buf[0..total];
}

fn sendInit(fs: *Fs, allocator: std.mem.Allocator, unique: u64, minor: u32) !void {
    var in: abi.InitIn = std.mem.zeroes(abi.InitIn);
    in.major = 7;
    in.minor = minor;
    in.max_readahead = 1 << 20;
    in.flags = 0xffffffff;
    var buf: [@sizeOf(abi.InHeader) + @sizeOf(abi.InitIn)]u8 = undefined;
    const req = buildRequest(&buf, makeHeader(abi.INIT, unique, 0), std.mem.asBytes(&in));
    var reply = try fs.handleRaw(allocator, req);
    defer reply.deinit(allocator);
}

test "fuse fs: INIT negotiation and flags" {
    const allocator = std.testing.allocator;
    var env = try test_support.TestEnv.init(1000);
    defer env.deinit();
    var fs = Fs.init(allocator, &env.core);
    defer fs.deinit();

    var in: abi.InitIn = std.mem.zeroes(abi.InitIn);
    in.major = 7;
    in.minor = 45;
    in.max_readahead = 1 << 20;
    in.flags = 0xffffffff;

    var buf: [@sizeOf(abi.InHeader) + @sizeOf(abi.InitIn)]u8 = undefined;
    const req = buildRequest(&buf, makeHeader(abi.INIT, 42, 0), std.mem.asBytes(&in));
    var reply = try fs.handleRaw(allocator, req);
    defer reply.deinit(allocator);

    try std.testing.expectEqual(@as(usize, @sizeOf(abi.OutHeader) + @sizeOf(abi.InitOut)), reply.slice().len);
    const out_hdr = readStruct(abi.OutHeader, reply.slice()[0..@sizeOf(abi.OutHeader)]);
    try std.testing.expectEqual(@as(u32, @intCast(reply.slice().len)), out_hdr.len);
    try std.testing.expectEqual(@as(i32, 0), out_hdr.@"error");
    try std.testing.expectEqual(@as(u64, 42), out_hdr.unique);

    const out = readStruct(abi.InitOut, reply.slice()[@sizeOf(abi.OutHeader)..]);
    try std.testing.expectEqual(@as(u32, 7), out.major);
    try std.testing.expectEqual(@as(u32, 31), out.minor);
    try std.testing.expectEqual(@as(u32, 131072), out.max_readahead);
    try std.testing.expectEqual(abi.INIT_FLAGS, out.flags);
    try std.testing.expectEqual(@as(u16, 16), out.max_background);
    try std.testing.expectEqual(@as(u16, 12), out.congestion_threshold);
    try std.testing.expectEqual(@as(u32, 131072), out.max_write);
    try std.testing.expectEqual(@as(u32, 1), out.time_gran);
    try std.testing.expectEqual(@as(u16, 0), out.max_pages);
    try std.testing.expectEqual(@as(u16, 0), out.map_alignment);
    try std.testing.expectEqual(@as(u32, 0), out.flags2);

    // A second INIT negotiates the lower minor version from the request.
    in.minor = 20;
    const req2 = buildRequest(&buf, makeHeader(abi.INIT, 43, 0), std.mem.asBytes(&in));
    var reply2 = try fs.handleRaw(allocator, req2);
    defer reply2.deinit(allocator);
    const out2_hdr = readStruct(abi.OutHeader, reply2.slice()[0..@sizeOf(abi.OutHeader)]);
    try std.testing.expectEqual(@as(u64, 43), out2_hdr.unique);
    try std.testing.expectEqual(@as(i32, 0), out2_hdr.@"error");
    const out2 = readStruct(abi.InitOut, reply2.slice()[@sizeOf(abi.OutHeader)..]);
    try std.testing.expectEqual(@as(u32, 20), out2.minor);
}

test "fuse fs: ops before INIT return EIO; unknown opcode ENOSYS; forget has no reply" {
    const allocator = std.testing.allocator;
    var env = try test_support.TestEnv.init(1000);
    defer env.deinit();
    var fs = Fs.init(allocator, &env.core);
    defer fs.deinit();

    var buf: [256]u8 = undefined;

    // GETATTR before INIT -> -EIO.
    {
        const req = buildRequest(&buf, makeHeader(abi.GETATTR, 7, abi.ROOT_ID), &.{});
        var reply = try fs.handleRaw(allocator, req);
        defer reply.deinit(allocator);
        try std.testing.expectEqual(@as(usize, @sizeOf(abi.OutHeader)), reply.slice().len);
        const out_hdr = readStruct(abi.OutHeader, reply.slice());
        try std.testing.expectEqual(@as(u64, 7), out_hdr.unique);
        try std.testing.expectEqual(@as(i32, -5), out_hdr.@"error");
    }

    try sendInit(&fs, allocator, 1, 45);

    // IOCTL (39) is not implemented yet -> -ENOSYS.
    {
        const req = buildRequest(&buf, makeHeader(abi.IOCTL, 8, abi.ROOT_ID), &.{});
        var reply = try fs.handleRaw(allocator, req);
        defer reply.deinit(allocator);
        try std.testing.expectEqual(@as(usize, @sizeOf(abi.OutHeader)), reply.slice().len);
        const out_hdr = readStruct(abi.OutHeader, reply.slice());
        try std.testing.expectEqual(@as(u64, 8), out_hdr.unique);
        try std.testing.expectEqual(@as(i32, -38), out_hdr.@"error");
    }

    // FORGET and BATCH_FORGET produce no reply bytes.
    {
        var forget: abi.ForgetIn = .{ .nlookup = 1 };
        const req = buildRequest(&buf, makeHeader(abi.FORGET, 9, abi.ROOT_ID), std.mem.asBytes(&forget));
        var reply = try fs.handleRaw(allocator, req);
        defer reply.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), reply.slice().len);
    }
    {
        var batch: abi.BatchForgetIn = .{ .count = 0, .dummy = 0 };
        const req = buildRequest(&buf, makeHeader(abi.BATCH_FORGET, 10, abi.ROOT_ID), std.mem.asBytes(&batch));
        var reply = try fs.handleRaw(allocator, req);
        defer reply.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), reply.slice().len);
    }

    // DESTROY replies with an empty success payload and marks the fs destroyed.
    {
        const req = buildRequest(&buf, makeHeader(abi.DESTROY, 11, 0), &.{});
        var reply = try fs.handleRaw(allocator, req);
        defer reply.deinit(allocator);
        try std.testing.expectEqual(@as(usize, @sizeOf(abi.OutHeader)), reply.slice().len);
        const out_hdr = readStruct(abi.OutHeader, reply.slice());
        try std.testing.expectEqual(@as(u64, 11), out_hdr.unique);
        try std.testing.expectEqual(@as(i32, 0), out_hdr.@"error");
        try std.testing.expect(fs.destroyed.load(.acquire));
    }
}

test "fuse fs: GETATTR encodes attr, times, mode, missing inode" {
    const allocator = std.testing.allocator;
    const now: i64 = 2_500_000_000;
    var env = try test_support.TestEnv.init(now);
    defer env.deinit();
    var fs = Fs.init(allocator, &env.core);
    defer fs.deinit();
    try sendInit(&fs, allocator, 1, 45);

    var buf: [256]u8 = undefined;

    // Root GETATTR with an empty body.
    {
        const req = buildRequest(&buf, makeHeader(abi.GETATTR, 100, abi.ROOT_ID), &.{});
        var reply = try fs.handleRaw(allocator, req);
        defer reply.deinit(allocator);
        try std.testing.expectEqual(@as(usize, @sizeOf(abi.OutHeader) + @sizeOf(abi.AttrOut)), reply.slice().len);
        const out_hdr = readStruct(abi.OutHeader, reply.slice()[0..@sizeOf(abi.OutHeader)]);
        try std.testing.expectEqual(@as(u64, 100), out_hdr.unique);
        try std.testing.expectEqual(@as(i32, 0), out_hdr.@"error");
        const attr_out = readStruct(abi.AttrOut, reply.slice()[@sizeOf(abi.OutHeader)..]);
        try std.testing.expectEqual(@as(u64, 0), attr_out.attr_valid);
        try std.testing.expectEqual(@as(u32, 0), attr_out.attr_valid_nsec);
        try std.testing.expectEqual(@as(u32, 0), attr_out.dummy);
        const attr = attr_out.attr;
        try std.testing.expectEqual(@as(u64, 1), attr.ino);
        try std.testing.expectEqual(@as(u64, 0), attr.size);
        try std.testing.expectEqual(@as(u64, 0), attr.blocks);
        try std.testing.expectEqual(@as(u64, 2), attr.atime);
        try std.testing.expectEqual(@as(u64, 2), attr.mtime);
        try std.testing.expectEqual(@as(u64, 2), attr.ctime);
        try std.testing.expectEqual(@as(u32, 500_000_000), attr.atimensec);
        try std.testing.expectEqual(@as(u32, 500_000_000), attr.mtimensec);
        try std.testing.expectEqual(@as(u32, 500_000_000), attr.ctimensec);
        try std.testing.expectEqual(@as(u32, 0o040755), attr.mode);
        try std.testing.expectEqual(@as(u32, 2), attr.nlink);
        try std.testing.expectEqual(@as(u32, 0), attr.uid);
        try std.testing.expectEqual(@as(u32, 0), attr.gid);
        try std.testing.expectEqual(@as(u32, 0), attr.rdev);
        try std.testing.expectEqual(@as(u32, 4096), attr.blksize);
        try std.testing.expectEqual(@as(u32, 0), attr.flags);
    }

    // GETATTR accepts a GetattrIn body too.
    {
        var getattr_in: abi.GetattrIn = .{ .getattr_flags = 0, .dummy = 0, .fh = 0 };
        const req = buildRequest(&buf, makeHeader(abi.GETATTR, 101, abi.ROOT_ID), std.mem.asBytes(&getattr_in));
        var reply = try fs.handleRaw(allocator, req);
        defer reply.deinit(allocator);
        try std.testing.expectEqual(@as(usize, @sizeOf(abi.OutHeader) + @sizeOf(abi.AttrOut)), reply.slice().len);
    }

    // Regular file created at time `now`.
    const file = try env.core.createFile(abi.ROOT_ID, "f", 0o644, 1000, 1001, now);
    {
        const req = buildRequest(&buf, makeHeader(abi.GETATTR, 102, file.id), &.{});
        var reply = try fs.handleRaw(allocator, req);
        defer reply.deinit(allocator);
        const out_hdr = readStruct(abi.OutHeader, reply.slice()[0..@sizeOf(abi.OutHeader)]);
        try std.testing.expectEqual(@as(i32, 0), out_hdr.@"error");
        const attr = readStruct(abi.AttrOut, reply.slice()[@sizeOf(abi.OutHeader)..]).attr;
        try std.testing.expectEqual(file.id, attr.ino);
        try std.testing.expectEqual(@as(u32, 0o100644), attr.mode);
        try std.testing.expectEqual(@as(u32, 1), attr.nlink);
        try std.testing.expectEqual(@as(u32, 1000), attr.uid);
        try std.testing.expectEqual(@as(u32, 1001), attr.gid);
        try std.testing.expectEqual(@as(u32, 4096), attr.blksize);
    }

    // Symlink.
    const sym = try env.core.symlink(abi.ROOT_ID, "s", "target", 0, 0, now);
    {
        const req = buildRequest(&buf, makeHeader(abi.GETATTR, 103, sym.id), &.{});
        var reply = try fs.handleRaw(allocator, req);
        defer reply.deinit(allocator);
        const out_hdr = readStruct(abi.OutHeader, reply.slice()[0..@sizeOf(abi.OutHeader)]);
        try std.testing.expectEqual(@as(i32, 0), out_hdr.@"error");
        const attr = readStruct(abi.AttrOut, reply.slice()[@sizeOf(abi.OutHeader)..]).attr;
        try std.testing.expectEqual(@as(u32, 0o120777), attr.mode);
        try std.testing.expectEqual(@as(u64, 6), attr.size);
    }

    // Missing inode -> -ENOENT with empty payload.
    {
        const req = buildRequest(&buf, makeHeader(abi.GETATTR, 104, 999), &.{});
        var reply = try fs.handleRaw(allocator, req);
        defer reply.deinit(allocator);
        try std.testing.expectEqual(@as(usize, @sizeOf(abi.OutHeader)), reply.slice().len);
        const out_hdr = readStruct(abi.OutHeader, reply.slice());
        try std.testing.expectEqual(@as(u64, 104), out_hdr.unique);
        try std.testing.expectEqual(@as(i32, -2), out_hdr.@"error");
    }
}

test "fuse fs: malformed request validation" {
    const allocator = std.testing.allocator;
    var env = try test_support.TestEnv.init(1000);
    defer env.deinit();
    var fs = Fs.init(allocator, &env.core);
    defer fs.deinit();

    // Fewer bytes than the request header -> error.BadRequest.
    try std.testing.expectError(error.BadRequest, fs.handleRaw(allocator, &.{ 1, 2, 3 }));

    var buf: [128]u8 = undefined;

    // Header len smaller than InHeader -> -EINVAL, unique preserved.
    {
        var h = makeHeader(abi.GETATTR, 55, abi.ROOT_ID);
        h.len = 8;
        @memcpy(buf[0..@sizeOf(abi.InHeader)], std.mem.asBytes(&h));
        var reply = try fs.handleRaw(allocator, buf[0..@sizeOf(abi.InHeader)]);
        defer reply.deinit(allocator);
        try std.testing.expectEqual(@as(usize, @sizeOf(abi.OutHeader)), reply.slice().len);
        const out_hdr = readStruct(abi.OutHeader, reply.slice());
        try std.testing.expectEqual(@as(u64, 55), out_hdr.unique);
        try std.testing.expectEqual(@as(i32, -22), out_hdr.@"error");
    }

    // Header len larger than supplied bytes -> -EINVAL, unique preserved.
    {
        var h = makeHeader(abi.GETATTR, 56, abi.ROOT_ID);
        h.len = @sizeOf(abi.InHeader) + 20;
        @memcpy(buf[0..@sizeOf(abi.InHeader)], std.mem.asBytes(&h));
        var reply = try fs.handleRaw(allocator, buf[0..@sizeOf(abi.InHeader)]);
        defer reply.deinit(allocator);
        try std.testing.expectEqual(@as(usize, @sizeOf(abi.OutHeader)), reply.slice().len);
        const out_hdr = readStruct(abi.OutHeader, reply.slice());
        try std.testing.expectEqual(@as(u64, 56), out_hdr.unique);
        try std.testing.expectEqual(@as(i32, -22), out_hdr.@"error");
    }

    // INIT body too short -> -EINVAL.
    {
        const req = buildRequest(&buf, makeHeader(abi.INIT, 57, 0), &.{0});
        var reply = try fs.handleRaw(allocator, req);
        defer reply.deinit(allocator);
        const out_hdr = readStruct(abi.OutHeader, reply.slice());
        try std.testing.expectEqual(@as(u64, 57), out_hdr.unique);
        try std.testing.expectEqual(@as(i32, -22), out_hdr.@"error");
    }

    // Wrong INIT major -> -EIO.
    {
        var in: abi.InitIn = std.mem.zeroes(abi.InitIn);
        in.major = 6;
        in.minor = 45;
        const req = buildRequest(&buf, makeHeader(abi.INIT, 58, 0), std.mem.asBytes(&in));
        var reply = try fs.handleRaw(allocator, req);
        defer reply.deinit(allocator);
        const out_hdr = readStruct(abi.OutHeader, reply.slice());
        try std.testing.expectEqual(@as(u64, 58), out_hdr.unique);
        try std.testing.expectEqual(@as(i32, -5), out_hdr.@"error");
    }
}

fn makeBodyWithNames(buf: []u8, fixed: ?[]const u8, names: []const []const u8) []const u8 {
    var len: usize = 0;
    if (fixed) |bytes| {
        @memcpy(buf[len .. len + bytes.len], bytes);
        len += bytes.len;
    }
    for (names) |name| {
        @memcpy(buf[len .. len + name.len], name);
        len += name.len;
        buf[len] = 0;
        len += 1;
    }
    return buf[0..len];
}

fn sendOp(
    fs: *Fs,
    allocator: std.mem.Allocator,
    header: abi.InHeader,
    fixed: ?[]const u8,
    names: []const []const u8,
) !Reply {
    var body_buf: [1024]u8 = undefined;
    const body = makeBodyWithNames(&body_buf, fixed, names);
    var req_buf: [2048]u8 = undefined;
    const req = buildRequest(&req_buf, header, body);
    return fs.handleRaw(allocator, req);
}

fn replyHeader(reply: *const Reply) abi.OutHeader {
    return readStruct(abi.OutHeader, reply.slice()[0..@sizeOf(abi.OutHeader)]);
}

fn replyBody(reply: *const Reply) []const u8 {
    return reply.slice()[@sizeOf(abi.OutHeader)..];
}

fn expectReplyError(reply: *const Reply, unique: u64, errno: i32) !void {
    try std.testing.expectEqual(@as(usize, @sizeOf(abi.OutHeader)), reply.slice().len);
    const hdr = replyHeader(reply);
    try std.testing.expectEqual(unique, hdr.unique);
    try std.testing.expectEqual(-errno, hdr.@"error");
}

fn expectReplyOkEmpty(reply: *const Reply, unique: u64) !void {
    try std.testing.expectEqual(@as(usize, @sizeOf(abi.OutHeader)), reply.slice().len);
    const hdr = replyHeader(reply);
    try std.testing.expectEqual(unique, hdr.unique);
    try std.testing.expectEqual(@as(i32, 0), hdr.@"error");
}

fn expectReplyOkPayload(reply: *const Reply, unique: u64, payload_len: usize) !void {
    try std.testing.expectEqual(@as(usize, @sizeOf(abi.OutHeader) + payload_len), reply.slice().len);
    const hdr = replyHeader(reply);
    try std.testing.expectEqual(unique, hdr.unique);
    try std.testing.expectEqual(@as(i32, 0), hdr.@"error");
}

fn expectEntryOut(reply: *const Reply, unique: u64) !abi.EntryOut {
    try std.testing.expectEqual(@as(usize, @sizeOf(abi.OutHeader) + @sizeOf(abi.EntryOut)), reply.slice().len);
    const hdr = replyHeader(reply);
    try std.testing.expectEqual(unique, hdr.unique);
    try std.testing.expectEqual(@as(i32, 0), hdr.@"error");
    return readStruct(abi.EntryOut, replyBody(reply));
}

fn expectReplyEntryOk(reply: *const Reply) !void {
    try std.testing.expectEqual(@as(usize, @sizeOf(abi.OutHeader) + @sizeOf(abi.EntryOut)), reply.slice().len);
    try std.testing.expectEqual(@as(i32, 0), replyHeader(reply).@"error");
}

fn expectDirentAt(
    body: []const u8,
    pos: usize,
    expected_ino: u64,
    expected_off: u64,
    expected_type: u32,
    expected_name: []const u8,
) !usize {
    const hdr = readStruct(abi.DirentHeader, body[pos .. pos + @sizeOf(abi.DirentHeader)]);
    try std.testing.expectEqual(expected_ino, hdr.ino);
    try std.testing.expectEqual(expected_off, hdr.off);
    try std.testing.expectEqual(@as(u32, @intCast(expected_name.len)), hdr.namelen);
    try std.testing.expectEqual(expected_type, hdr.type);
    const name_start = pos + @sizeOf(abi.DirentHeader);
    const name_end = name_start + @as(usize, hdr.namelen);
    try std.testing.expectEqualStrings(expected_name, body[name_start..name_end]);
    const rec_len = std.mem.alignForward(usize, @sizeOf(abi.DirentHeader) + @as(usize, hdr.namelen), 8);
    for (body[name_end .. pos + rec_len]) |b| {
        try std.testing.expectEqual(@as(u8, 0), b);
    }
    return pos + rec_len;
}

fn setupMkdir(fs: *Fs, allocator: std.mem.Allocator, parent: u64, name: []const u8, mode: u32) !u64 {
    const mkdir_in = abi.MkdirIn{ .mode = mode, .umask = 0 };
    var reply = try sendOp(fs, allocator, makeHeader(abi.MKDIR, 999, parent), std.mem.asBytes(&mkdir_in), &[_][]const u8{name});
    defer reply.deinit(allocator);
    try expectReplyEntryOk(&reply);
    return readStruct(abi.EntryOut, replyBody(&reply)).nodeid;
}

fn setupMknod(
    fs: *Fs,
    allocator: std.mem.Allocator,
    parent: u64,
    name: []const u8,
    mode: u32,
    umask: u32,
) !u64 {
    const mknod_in = abi.MknodIn{ .mode = mode, .rdev = 0, .umask = umask, .padding = 0 };
    var reply = try sendOp(fs, allocator, makeHeader(abi.MKNOD, 999, parent), std.mem.asBytes(&mknod_in), &[_][]const u8{name});
    defer reply.deinit(allocator);
    try expectReplyEntryOk(&reply);
    return readStruct(abi.EntryOut, replyBody(&reply)).nodeid;
}

fn setupSymlink(
    fs: *Fs,
    allocator: std.mem.Allocator,
    parent: u64,
    name: []const u8,
    target: []const u8,
) !u64 {
    var reply = try sendOp(fs, allocator, makeHeader(abi.SYMLINK, 999, parent), null, &[_][]const u8{ name, target });
    defer reply.deinit(allocator);
    try expectReplyEntryOk(&reply);
    return readStruct(abi.EntryOut, replyBody(&reply)).nodeid;
}

test "fuse export: lookup dot and dotdot return directory entries" {
    const allocator = std.testing.allocator;
    var env = try test_support.TestEnv.init(1000);
    defer env.deinit();
    var fs = Fs.init(allocator, &env.core);
    defer fs.deinit();
    try sendInit(&fs, allocator, 1, 45);

    const docs_id = try setupMkdir(&fs, allocator, abi.ROOT_ID, "docs", 0o755);

    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.LOOKUP, 601, abi.ROOT_ID), null, &[_][]const u8{"."});
        defer reply.deinit(allocator);
        const out = try expectEntryOut(&reply, 601);
        try std.testing.expectEqual(abi.ROOT_ID, out.nodeid);
        try std.testing.expectEqual(abi.S_IFDIR, out.attr.mode & abi.S_IFMT);
    }

    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.LOOKUP, 602, docs_id), null, &[_][]const u8{".."});
        defer reply.deinit(allocator);
        const out = try expectEntryOut(&reply, 602);
        try std.testing.expectEqual(abi.ROOT_ID, out.nodeid);
        try std.testing.expectEqual(abi.S_IFDIR, out.attr.mode & abi.S_IFMT);
    }

    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.LOOKUP, 603, abi.ROOT_ID), null, &[_][]const u8{".."});
        defer reply.deinit(allocator);
        const out = try expectEntryOut(&reply, 603);
        try std.testing.expectEqual(abi.ROOT_ID, out.nodeid);
        try std.testing.expectEqual(abi.S_IFDIR, out.attr.mode & abi.S_IFMT);
    }
}

test "fuse namespace: mkdir, lookup, readdir cookies, rmdir" {
    const allocator = std.testing.allocator;
    var env = try test_support.TestEnv.init(1000);
    defer env.deinit();
    var fs = Fs.init(allocator, &env.core);
    defer fs.deinit();
    try sendInit(&fs, allocator, 1, 45);

    var docs_id: u64 = undefined;
    {
        const mkdir_in = abi.MkdirIn{ .mode = 0o750, .umask = 0 };
        var header = makeHeader(abi.MKDIR, 200, abi.ROOT_ID);
        header.uid = 1000;
        header.gid = 1001;
        var reply = try sendOp(&fs, allocator, header, std.mem.asBytes(&mkdir_in), &[_][]const u8{"docs"});
        defer reply.deinit(allocator);
        const out = try expectEntryOut(&reply, 200);
        try std.testing.expect(out.nodeid != abi.ROOT_ID);
        try std.testing.expectEqual(@as(u32, 0o040750), out.attr.mode);
        try std.testing.expectEqual(@as(u32, 1000), out.attr.uid);
        try std.testing.expectEqual(@as(u32, 1001), out.attr.gid);
        try std.testing.expectEqual(@as(u32, 2), out.attr.nlink);
        docs_id = out.nodeid;
    }

    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.LOOKUP, 201, abi.ROOT_ID), null, &[_][]const u8{"docs"});
        defer reply.deinit(allocator);
        const out = try expectEntryOut(&reply, 201);
        try std.testing.expectEqual(docs_id, out.nodeid);
        try std.testing.expectEqual(@as(u32, 0o040750), out.attr.mode);
    }

    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.LOOKUP, 202, abi.ROOT_ID), null, &[_][]const u8{"nope"});
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 202, errors.ENOENT);
    }

    // Missing NUL terminator -> EINVAL.
    {
        var buf: [256]u8 = undefined;
        const req = buildRequest(&buf, makeHeader(abi.LOOKUP, 203, abi.ROOT_ID), "docs");
        var reply = try fs.handleRaw(allocator, req);
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 203, errors.EINVAL);
    }

    const a_id = try setupMkdir(&fs, allocator, docs_id, "a", 0o755);
    _ = a_id;
    const b_id = try setupMkdir(&fs, allocator, abi.ROOT_ID, "b", 0o700);

    // READDIR root offset 0 returns sorted "b", "docs" with cookies 1, 2.
    {
        const read_in = abi.ReadIn{
            .fh = 0,
            .offset = 0,
            .size = 4096,
            .read_flags = 0,
            .lock_owner = 0,
            .flags = 0,
            .padding = 0,
        };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.READDIR, 207, abi.ROOT_ID), std.mem.asBytes(&read_in), &[_][]const u8{});
        defer reply.deinit(allocator);
        try expectReplyOkPayload(&reply, 207, 64);
        const body = replyBody(&reply);
        const pos1 = try expectDirentAt(body, 0, b_id, 1, abi.DT_DIR, "b");
        const pos2 = try expectDirentAt(body, pos1, docs_id, 2, abi.DT_DIR, "docs");
        try std.testing.expectEqual(body.len, pos2);
    }

    // Offset 1 resumes with only "docs".
    {
        const read_in = abi.ReadIn{
            .fh = 0,
            .offset = 1,
            .size = 4096,
            .read_flags = 0,
            .lock_owner = 0,
            .flags = 0,
            .padding = 0,
        };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.READDIR, 208, abi.ROOT_ID), std.mem.asBytes(&read_in), &[_][]const u8{});
        defer reply.deinit(allocator);
        try expectReplyOkPayload(&reply, 208, 32);
        const body = replyBody(&reply);
        const pos = try expectDirentAt(body, 0, docs_id, 2, abi.DT_DIR, "docs");
        try std.testing.expectEqual(body.len, pos);
    }

    // Offset past the end -> empty success (EOF).
    {
        const read_in = abi.ReadIn{
            .fh = 0,
            .offset = 99,
            .size = 4096,
            .read_flags = 0,
            .lock_owner = 0,
            .flags = 0,
            .padding = 0,
        };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.READDIR, 209, abi.ROOT_ID), std.mem.asBytes(&read_in), &[_][]const u8{});
        defer reply.deinit(allocator);
        try expectReplyOkPayload(&reply, 209, 0);
    }

    // Buffer too small for the first entry -> EINVAL.
    {
        const read_in = abi.ReadIn{
            .fh = 0,
            .offset = 0,
            .size = 16,
            .read_flags = 0,
            .lock_owner = 0,
            .flags = 0,
            .padding = 0,
        };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.READDIR, 210, abi.ROOT_ID), std.mem.asBytes(&read_in), &[_][]const u8{});
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 210, errors.EINVAL);
    }

    // RMDIR non-empty docs -> ENOTEMPTY.
    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.RMDIR, 211, abi.ROOT_ID), null, &[_][]const u8{"docs"});
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 211, errors.ENOTEMPTY);
    }
    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.RMDIR, 212, abi.ROOT_ID), null, &[_][]const u8{"b"});
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 212);
    }
    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.LOOKUP, 213, abi.ROOT_ID), null, &[_][]const u8{"b"});
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 213, errors.ENOENT);
    }
}

test "fuse namespace: mknod regular only, symlink/readlink, link" {
    const allocator = std.testing.allocator;
    var env = try test_support.TestEnv.init(1000);
    defer env.deinit();
    var fs = Fs.init(allocator, &env.core);
    defer fs.deinit();
    try sendInit(&fs, allocator, 1, 45);

    var file_id: u64 = undefined;
    {
        const mknod_in = abi.MknodIn{ .mode = abi.S_IFREG | 0o644, .rdev = 0, .umask = 0o022, .padding = 0 };
        var header = makeHeader(abi.MKNOD, 300, abi.ROOT_ID);
        header.uid = 1000;
        header.gid = 1001;
        var reply = try sendOp(&fs, allocator, header, std.mem.asBytes(&mknod_in), &[_][]const u8{"f"});
        defer reply.deinit(allocator);
        const out = try expectEntryOut(&reply, 300);
        try std.testing.expectEqual(@as(u32, 0o100644), out.attr.mode);
        try std.testing.expectEqual(@as(u32, 1), out.attr.nlink);
        try std.testing.expectEqual(@as(u32, 1000), out.attr.uid);
        try std.testing.expectEqual(@as(u32, 1001), out.attr.gid);
        file_id = out.nodeid;
    }

    // Non-regular special file type -> EOPNOTSUPP.
    {
        const mknod_in = abi.MknodIn{ .mode = 0o010000 | 0o644, .rdev = 0, .umask = 0o022, .padding = 0 };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.MKNOD, 301, abi.ROOT_ID), std.mem.asBytes(&mknod_in), &[_][]const u8{"fifo"});
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 301, errors.EOPNOTSUPP);
    }

    // Existing name -> EEXIST.
    {
        const mknod_in = abi.MknodIn{ .mode = abi.S_IFREG | 0o600, .rdev = 0, .umask = 0, .padding = 0 };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.MKNOD, 302, abi.ROOT_ID), std.mem.asBytes(&mknod_in), &[_][]const u8{"f"});
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 302, errors.EEXIST);
    }

    // Truncated MKNOD body -> EINVAL.
    {
        var buf: [256]u8 = undefined;
        const req = buildRequest(&buf, makeHeader(abi.MKNOD, 303, abi.ROOT_ID), "abc");
        var reply = try fs.handleRaw(allocator, req);
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 303, errors.EINVAL);
    }

    // Lookup under a regular file -> ENOTDIR.
    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.LOOKUP, 304, file_id), null, &[_][]const u8{"x"});
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 304, errors.ENOTDIR);
    }

    var sym_id: u64 = undefined;
    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.SYMLINK, 305, abi.ROOT_ID), null, &[_][]const u8{ "s", "f" });
        defer reply.deinit(allocator);
        const out = try expectEntryOut(&reply, 305);
        try std.testing.expectEqual(@as(u32, 0o120777), out.attr.mode);
        try std.testing.expectEqual(@as(u64, 1), out.attr.size);
        sym_id = out.nodeid;
    }

    // SYMLINK without the target NUL -> EINVAL.
    {
        var buf: [256]u8 = undefined;
        const req = buildRequest(&buf, makeHeader(abi.SYMLINK, 306, abi.ROOT_ID), "s\x00f");
        var reply = try fs.handleRaw(allocator, req);
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 306, errors.EINVAL);
    }

    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.READLINK, 307, sym_id), null, &[_][]const u8{});
        defer reply.deinit(allocator);
        try expectReplyOkPayload(&reply, 307, 1);
        try std.testing.expectEqualStrings("f", replyBody(&reply));
    }
    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.READLINK, 308, file_id), null, &[_][]const u8{});
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 308, errors.EINVAL);
    }

    {
        const link_in = abi.LinkIn{ .oldnodeid = file_id };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.LINK, 309, abi.ROOT_ID), std.mem.asBytes(&link_in), &[_][]const u8{"l"});
        defer reply.deinit(allocator);
        const out = try expectEntryOut(&reply, 309);
        try std.testing.expectEqual(file_id, out.nodeid);
        try std.testing.expectEqual(@as(u32, 0o100644), out.attr.mode);
        try std.testing.expectEqual(@as(u32, 2), out.attr.nlink);
    }

    // OPENDIR on a regular file -> ENOTDIR.
    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.OPENDIR, 310, file_id), null, &[_][]const u8{});
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 310, errors.ENOTDIR);
    }

    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.UNLINK, 311, abi.ROOT_ID), null, &[_][]const u8{"l"});
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 311);
    }
    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.UNLINK, 312, abi.ROOT_ID), null, &[_][]const u8{"missing"});
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 312, errors.ENOENT);
    }

    // UNLINK on a directory -> EISDIR.
    _ = try setupMkdir(&fs, allocator, abi.ROOT_ID, "d", 0o755);
    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.UNLINK, 313, abi.ROOT_ID), null, &[_][]const u8{"d"});
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 313, errors.EISDIR);
    }
}

test "fuse namespace: rename and rename2 semantics" {
    const allocator = std.testing.allocator;
    var env = try test_support.TestEnv.init(1000);
    defer env.deinit();
    var fs = Fs.init(allocator, &env.core);
    defer fs.deinit();
    try sendInit(&fs, allocator, 1, 45);

    const a_id = try setupMkdir(&fs, allocator, abi.ROOT_ID, "a", 0o755);
    const b_id = try setupMkdir(&fs, allocator, abi.ROOT_ID, "b", 0o755);
    const x_id = try setupMknod(&fs, allocator, a_id, "x", abi.S_IFREG | 0o644, 0);

    // RENAME a/x -> b/y.
    {
        const rename_in = abi.RenameIn{ .newdir = b_id };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.RENAME, 400, a_id), std.mem.asBytes(&rename_in), &[_][]const u8{ "x", "y" });
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 400);
    }
    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.LOOKUP, 401, b_id), null, &[_][]const u8{"y"});
        defer reply.deinit(allocator);
        const out = try expectEntryOut(&reply, 401);
        try std.testing.expectEqual(x_id, out.nodeid);
    }
    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.LOOKUP, 402, a_id), null, &[_][]const u8{"x"});
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 402, errors.ENOENT);
    }

    // RENAME2 with flags 0.
    const m_id = try setupMknod(&fs, allocator, a_id, "m", abi.S_IFREG | 0o644, 0);
    {
        const rename2_in = abi.Rename2In{ .newdir = b_id, .flags = 0, .padding = 0 };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.RENAME2, 403, a_id), std.mem.asBytes(&rename2_in), &[_][]const u8{ "m", "n" });
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 403);
    }
    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.LOOKUP, 404, b_id), null, &[_][]const u8{"n"});
        defer reply.deinit(allocator);
        const out = try expectEntryOut(&reply, 404);
        try std.testing.expectEqual(m_id, out.nodeid);
    }

    // RENAME2 | RENAME_NOREPLACE onto an existing target -> EEXIST.
    const p_id = try setupMknod(&fs, allocator, a_id, "p", abi.S_IFREG | 0o644, 0);
    {
        const rename2_in = abi.Rename2In{ .newdir = b_id, .flags = abi.RENAME_NOREPLACE, .padding = 0 };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.RENAME2, 405, a_id), std.mem.asBytes(&rename2_in), &[_][]const u8{ "p", "n" });
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 405, errors.EEXIST);
    }
    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.LOOKUP, 406, a_id), null, &[_][]const u8{"p"});
        defer reply.deinit(allocator);
        const out = try expectEntryOut(&reply, 406);
        try std.testing.expectEqual(p_id, out.nodeid);
    }

    // RENAME2 | RENAME_NOREPLACE to a missing target succeeds.
    {
        const rename2_in = abi.Rename2In{ .newdir = b_id, .flags = abi.RENAME_NOREPLACE, .padding = 0 };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.RENAME2, 407, a_id), std.mem.asBytes(&rename2_in), &[_][]const u8{ "p", "q" });
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 407);
    }
    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.LOOKUP, 408, b_id), null, &[_][]const u8{"q"});
        defer reply.deinit(allocator);
        const out = try expectEntryOut(&reply, 408);
        try std.testing.expectEqual(p_id, out.nodeid);
    }

    // Unsupported RENAME2 flags -> EINVAL.
    inline for (.{ abi.RENAME_EXCHANGE, abi.RENAME_WHITEOUT, abi.RENAME_EXCHANGE | abi.RENAME_NOREPLACE, 1 << 7 }) |flags| {
        const rename2_in = abi.Rename2In{ .newdir = b_id, .flags = flags, .padding = 0 };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.RENAME2, 409, b_id), std.mem.asBytes(&rename2_in), &[_][]const u8{ "y", "z" });
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 409, errors.EINVAL);
    }

    // Missing source -> ENOENT.
    {
        const rename_in = abi.RenameIn{ .newdir = b_id };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.RENAME, 410, a_id), std.mem.asBytes(&rename_in), &[_][]const u8{ "nope", "whatever" });
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 410, errors.ENOENT);
    }
}

test "fuse namespace: readdir alignment, dirent types, and small-buffer pages" {
    const allocator = std.testing.allocator;
    var env = try test_support.TestEnv.init(1000);
    defer env.deinit();
    var fs = Fs.init(allocator, &env.core);
    defer fs.deinit();
    try sendInit(&fs, allocator, 1, 45);

    const file_id = try setupMknod(&fs, allocator, abi.ROOT_ID, "a", abi.S_IFREG | 0o644, 0);
    const dir_id = try setupMkdir(&fs, allocator, abi.ROOT_ID, "b", 0o755);
    const sym_id = try setupSymlink(&fs, allocator, abi.ROOT_ID, "c", "a");

    // OPENDIR on a directory with OpenIn -> zeroed OpenOut.
    {
        const open_in = abi.OpenIn{ .flags = 0, .open_flags = 0 };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.OPENDIR, 500, abi.ROOT_ID), std.mem.asBytes(&open_in), &[_][]const u8{});
        defer reply.deinit(allocator);
        try expectReplyOkPayload(&reply, 500, @sizeOf(abi.OpenOut));
        const out = readStruct(abi.OpenOut, replyBody(&reply));
        try std.testing.expectEqual(@as(u64, 0), out.fh);
        try std.testing.expectEqual(@as(u32, 0), out.open_flags);
        try std.testing.expectEqual(@as(i32, 0), out.backing_id);
    }

    // Large buffer: aligned records, sorted names, types 8/4/10.
    {
        const read_in = abi.ReadIn{
            .fh = 0,
            .offset = 0,
            .size = 4096,
            .read_flags = 0,
            .lock_owner = 0,
            .flags = 0,
            .padding = 0,
        };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.READDIR, 501, abi.ROOT_ID), std.mem.asBytes(&read_in), &[_][]const u8{});
        defer reply.deinit(allocator);
        const hdr = replyHeader(&reply);
        try std.testing.expectEqual(@as(i32, 0), hdr.@"error");
        try std.testing.expectEqual(@as(u64, 501), hdr.unique);
        const body = replyBody(&reply);
        try std.testing.expectEqual(@as(usize, 0), body.len % 8);
        var pos: usize = 0;
        pos = try expectDirentAt(body, pos, file_id, 1, abi.DT_REG, "a");
        pos = try expectDirentAt(body, pos, dir_id, 2, abi.DT_DIR, "b");
        pos = try expectDirentAt(body, pos, sym_id, 3, abi.DT_LNK, "c");
        try std.testing.expectEqual(body.len, pos);
    }

    // Small buffer (40 bytes) returns exactly the first entry.
    {
        const read_in = abi.ReadIn{
            .fh = 0,
            .offset = 0,
            .size = 40,
            .read_flags = 0,
            .lock_owner = 0,
            .flags = 0,
            .padding = 0,
        };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.READDIR, 502, abi.ROOT_ID), std.mem.asBytes(&read_in), &[_][]const u8{});
        defer reply.deinit(allocator);
        try expectReplyOkPayload(&reply, 502, 32);
        const body = replyBody(&reply);
        const pos = try expectDirentAt(body, 0, file_id, 1, abi.DT_REG, "a");
        try std.testing.expectEqual(body.len, pos);
    }

    // Continuing with offset=1 returns the second entry.
    {
        const read_in = abi.ReadIn{
            .fh = 0,
            .offset = 1,
            .size = 40,
            .read_flags = 0,
            .lock_owner = 0,
            .flags = 0,
            .padding = 0,
        };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.READDIR, 503, abi.ROOT_ID), std.mem.asBytes(&read_in), &[_][]const u8{});
        defer reply.deinit(allocator);
        try expectReplyOkPayload(&reply, 503, 32);
        const body = replyBody(&reply);
        const pos = try expectDirentAt(body, 0, dir_id, 2, abi.DT_DIR, "b");
        try std.testing.expectEqual(body.len, pos);
    }

    // Tiny buffer cannot fit the first record -> EINVAL.
    {
        const read_in = abi.ReadIn{
            .fh = 0,
            .offset = 0,
            .size = 8,
            .read_flags = 0,
            .lock_owner = 0,
            .flags = 0,
            .padding = 0,
        };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.READDIR, 504, abi.ROOT_ID), std.mem.asBytes(&read_in), &[_][]const u8{});
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 504, errors.EINVAL);
    }

    // READDIR on a regular file -> ENOTDIR.
    {
        const read_in = abi.ReadIn{
            .fh = 0,
            .offset = 0,
            .size = 4096,
            .read_flags = 0,
            .lock_owner = 0,
            .flags = 0,
            .padding = 0,
        };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.READDIR, 505, file_id), std.mem.asBytes(&read_in), &[_][]const u8{});
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 505, errors.ENOTDIR);
    }

    // RELEASEDIR and FSYNCDIR are empty successes.
    {
        const release_in = abi.ReleaseIn{ .fh = 0, .flags = 0, .release_flags = 0, .lock_owner = 0 };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.RELEASEDIR, 506, abi.ROOT_ID), std.mem.asBytes(&release_in), &[_][]const u8{});
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 506);
    }
    {
        const fsync_in = abi.FsyncIn{ .fh = 0, .fsync_flags = 0, .padding = 0 };
        var reply = try sendOp(&fs, allocator, makeHeader(abi.FSYNCDIR, 507, abi.ROOT_ID), std.mem.asBytes(&fsync_in), &[_][]const u8{});
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 507);
    }
    {
        var buf: [128]u8 = undefined;
        const req = buildRequest(&buf, makeHeader(abi.FSYNCDIR, 508, abi.ROOT_ID), &.{ 0, 0, 0, 0 });
        var reply = try fs.handleRaw(allocator, req);
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 508, errors.EINVAL);
    }
}

fn expectAttrOut(reply: *const Reply, unique: u64) !abi.AttrOut {
    try std.testing.expectEqual(@as(usize, @sizeOf(abi.OutHeader) + @sizeOf(abi.AttrOut)), reply.slice().len);
    const hdr = replyHeader(reply);
    try std.testing.expectEqual(unique, hdr.unique);
    try std.testing.expectEqual(@as(i32, 0), hdr.@"error");
    return readStruct(abi.AttrOut, replyBody(reply));
}

fn setattrOnce(
    fs: *Fs,
    allocator: std.mem.Allocator,
    unique: u64,
    nodeid: u64,
    in: abi.SetattrIn,
) !Reply {
    return sendOp(fs, allocator, makeHeader(abi.SETATTR, unique, nodeid), std.mem.asBytes(&in), &[_][]const u8{});
}

test "fuse attrs: SETATTR mode, owner, size, times preserves unspecified" {
    const allocator = std.testing.allocator;
    const base_now: i64 = 5_000_000_000;
    var env = try test_support.TestEnv.init(base_now);
    defer env.deinit();
    var fs = Fs.init(allocator, &env.core);
    defer fs.deinit();
    try sendInit(&fs, allocator, 1, 45);

    const f = try env.core.createFile(abi.ROOT_ID, "f", 0o644, 1000, 1001, 6_000_000_000);
    _ = try env.core.writeFile(f.id, 0, "hello", 6_000_000_000);

    // Combined mode, owner, size, and explicit times.
    {
        var in: abi.SetattrIn = std.mem.zeroes(abi.SetattrIn);
        in.valid = abi.FATTR_MODE | abi.FATTR_UID | abi.FATTR_GID | abi.FATTR_SIZE |
            abi.FATTR_ATIME | abi.FATTR_MTIME;
        in.mode = 0o600;
        in.uid = 2000;
        in.gid = 2001;
        in.size = 3;
        in.atime = 10;
        in.atimensec = 500_000_000;
        in.mtime = 12;
        in.mtimensec = 250_000_000;

        var reply = try setattrOnce(&fs, allocator, 600, f.id, in);
        defer reply.deinit(allocator);
        const out = try expectAttrOut(&reply, 600);
        const attr = out.attr;
        try std.testing.expectEqual(@as(u32, 0o100600), attr.mode);
        try std.testing.expectEqual(@as(u32, 2000), attr.uid);
        try std.testing.expectEqual(@as(u32, 2001), attr.gid);
        try std.testing.expectEqual(@as(u64, 3), attr.size);
        try std.testing.expectEqual(@as(u64, 10), attr.atime);
        try std.testing.expectEqual(@as(u32, 500_000_000), attr.atimensec);
        try std.testing.expectEqual(@as(u64, 12), attr.mtime);
        try std.testing.expectEqual(@as(u32, 250_000_000), attr.mtimensec);
    }

    // ATIME only preserves the prior mtime.
    {
        var in: abi.SetattrIn = std.mem.zeroes(abi.SetattrIn);
        in.valid = abi.FATTR_ATIME;
        in.atime = 7;
        in.atimensec = 0;

        var reply = try setattrOnce(&fs, allocator, 601, f.id, in);
        defer reply.deinit(allocator);
        const out = try expectAttrOut(&reply, 601);
        try std.testing.expectEqual(@as(u64, 7), out.attr.atime);
        try std.testing.expectEqual(@as(u32, 0), out.attr.atimensec);
        try std.testing.expectEqual(@as(u64, 12), out.attr.mtime);
        try std.testing.expectEqual(@as(u32, 250_000_000), out.attr.mtimensec);
    }

    // ATIME_NOW | MTIME_NOW sets both to the current real time.
    {
        var in: abi.SetattrIn = std.mem.zeroes(abi.SetattrIn);
        in.valid = abi.FATTR_ATIME_NOW | abi.FATTR_MTIME_NOW;

        var reply = try setattrOnce(&fs, allocator, 602, f.id, in);
        defer reply.deinit(allocator);
        const out = try expectAttrOut(&reply, 602);
        const attr = out.attr;
        try std.testing.expect(attr.atime >= 5);
        try std.testing.expect(attr.mtime >= 5);
        try std.testing.expectEqual(@as(u64, 3), attr.size);
        try std.testing.expectEqual(@as(u32, 0o100600), attr.mode);
        try std.testing.expectEqual(@as(u32, 2000), attr.uid);
        try std.testing.expectEqual(@as(u32, 2001), attr.gid);
    }

    // Missing inode -> ENOENT.
    {
        var in: abi.SetattrIn = std.mem.zeroes(abi.SetattrIn);
        in.valid = abi.FATTR_MODE;
        in.mode = 0o600;
        var reply = try setattrOnce(&fs, allocator, 603, 999, in);
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 603, errors.ENOENT);
    }

    // Size above maxInt(i64) -> EFBIG.
    {
        var in: abi.SetattrIn = std.mem.zeroes(abi.SetattrIn);
        in.valid = abi.FATTR_SIZE;
        in.size = @as(u64, std.math.maxInt(i64)) + 1;
        var reply = try setattrOnce(&fs, allocator, 604, f.id, in);
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 604, errors.EFBIG);
    }
}

test "fuse attrs: ACCESS and STATFS; xattrs EOPNOTSUPP, unsupported ENOSYS" {
    const allocator = std.testing.allocator;
    var env = try test_support.TestEnv.init(1000);
    defer env.deinit();
    var fs = Fs.init(allocator, &env.core);
    defer fs.deinit();
    try sendInit(&fs, allocator, 1, 45);

    // ACCESS on root with R_OK | X_OK succeeds with an empty payload.
    {
        const access_in = abi.AccessIn{ .mask = 0o5, .padding = 0 };
        var reply = try sendOp(
            &fs,
            allocator,
            makeHeader(abi.ACCESS, 700, abi.ROOT_ID),
            std.mem.asBytes(&access_in),
            &[_][]const u8{},
        );
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 700);
    }

    // ACCESS on a missing inode -> ENOENT.
    {
        const access_in = abi.AccessIn{ .mask = 0o5, .padding = 0 };
        var reply = try sendOp(
            &fs,
            allocator,
            makeHeader(abi.ACCESS, 701, 999),
            std.mem.asBytes(&access_in),
            &[_][]const u8{},
        );
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 701, errors.ENOENT);
    }

    // STATFS returns a StatfsOut of 80 bytes.
    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.STATFS, 702, abi.ROOT_ID), null, &[_][]const u8{});
        defer reply.deinit(allocator);
        try expectReplyOkPayload(&reply, 702, 80);
        const out = readStruct(abi.StatfsOut, replyBody(&reply));
        try std.testing.expect(out.st.blocks > 0);
        try std.testing.expect(out.st.bsize >= 512);
        try std.testing.expect(out.st.frsize >= 512);
        try std.testing.expectEqual(@as(u32, 255), out.st.namelen);
        try std.testing.expect(out.st.bavail <= out.st.blocks);
    }

    // Extended attributes are not supported -> EOPNOTSUPP.
    const xattr_ops = [_]u32{ abi.SETXATTR, abi.GETXATTR, abi.LISTXATTR, abi.REMOVEXATTR };
    for (xattr_ops, 0..) |opcode, index| {
        const unique: u64 = 710 + index;
        var reply = try sendOp(&fs, allocator, makeHeader(opcode, unique, abi.ROOT_ID), null, &[_][]const u8{});
        defer reply.deinit(allocator);
        try expectReplyError(&reply, unique, errors.EOPNOTSUPP);
    }

    // Other unsupported operations stay ENOSYS.
    const unsupported_ops = [_]u32{ abi.IOCTL, abi.FALLOCATE, abi.READDIRPLUS };
    for (unsupported_ops, 0..) |opcode, index| {
        const unique: u64 = 720 + index;
        var reply = try sendOp(&fs, allocator, makeHeader(opcode, unique, abi.ROOT_ID), null, &[_][]const u8{});
        defer reply.deinit(allocator);
        try expectReplyError(&reply, unique, errors.ENOSYS);
    }
}

fn expectOpenOut(reply: *const Reply, unique: u64) !abi.OpenOut {
    try std.testing.expectEqual(
        @as(usize, @sizeOf(abi.OutHeader) + @sizeOf(abi.OpenOut)),
        reply.slice().len,
    );
    const hdr = replyHeader(reply);
    try std.testing.expectEqual(unique, hdr.unique);
    try std.testing.expectEqual(@as(i32, 0), hdr.@"error");
    return readStruct(abi.OpenOut, replyBody(reply));
}

const EntryOpenOut = struct {
    entry: abi.EntryOut,
    open: abi.OpenOut,
};

fn expectEntryOpenOut(reply: *const Reply, unique: u64) !EntryOpenOut {
    try std.testing.expectEqual(
        @as(usize, @sizeOf(abi.OutHeader) + @sizeOf(abi.EntryOut) + @sizeOf(abi.OpenOut)),
        reply.slice().len,
    );
    const hdr = replyHeader(reply);
    try std.testing.expectEqual(unique, hdr.unique);
    try std.testing.expectEqual(@as(i32, 0), hdr.@"error");
    const body = replyBody(reply);
    return .{
        .entry = readStruct(abi.EntryOut, body[0..@sizeOf(abi.EntryOut)]),
        .open = readStruct(
            abi.OpenOut,
            body[@sizeOf(abi.EntryOut)..][0..@sizeOf(abi.OpenOut)],
        ),
    };
}

fn expectWriteOut(reply: *const Reply, unique: u64, size: u32) !void {
    try std.testing.expectEqual(
        @as(usize, @sizeOf(abi.OutHeader) + @sizeOf(abi.WriteOut)),
        reply.slice().len,
    );
    const hdr = replyHeader(reply);
    try std.testing.expectEqual(unique, hdr.unique);
    try std.testing.expectEqual(@as(i32, 0), hdr.@"error");
    const out = readStruct(abi.WriteOut, replyBody(reply));
    try std.testing.expectEqual(size, out.size);
    try std.testing.expectEqual(@as(u32, 0), out.padding);
}

fn sendOpen(
    fs: *Fs,
    allocator: std.mem.Allocator,
    unique: u64,
    nodeid: u64,
    flags: u32,
) !Reply {
    const open_in = abi.OpenIn{ .flags = flags, .open_flags = 0 };
    return sendOp(
        fs,
        allocator,
        makeHeader(abi.OPEN, unique, nodeid),
        std.mem.asBytes(&open_in),
        &[_][]const u8{},
    );
}

fn sendCreate(
    fs: *Fs,
    allocator: std.mem.Allocator,
    unique: u64,
    parent: u64,
    name: []const u8,
    flags: u32,
    mode: u32,
    umask: u32,
) !Reply {
    const create_in = abi.CreateIn{
        .flags = flags,
        .mode = mode,
        .umask = umask,
        .open_flags = 0,
    };
    return sendOp(
        fs,
        allocator,
        makeHeader(abi.CREATE, unique, parent),
        std.mem.asBytes(&create_in),
        &[_][]const u8{name},
    );
}

fn sendRead(
    fs: *Fs,
    allocator: std.mem.Allocator,
    unique: u64,
    nodeid: u64,
    fh: u64,
    offset: u64,
    size: u32,
) !Reply {
    const read_in = abi.ReadIn{
        .fh = fh,
        .offset = offset,
        .size = size,
        .read_flags = 0,
        .lock_owner = 0,
        .flags = 0,
        .padding = 0,
    };
    return sendOp(
        fs,
        allocator,
        makeHeader(abi.READ, unique, nodeid),
        std.mem.asBytes(&read_in),
        &[_][]const u8{},
    );
}

fn sendWriteRaw(
    fs: *Fs,
    allocator: std.mem.Allocator,
    unique: u64,
    nodeid: u64,
    fh: u64,
    offset: u64,
    declared_size: u32,
    data: []const u8,
) !Reply {
    const write_in = abi.WriteIn{
        .fh = fh,
        .offset = offset,
        .size = declared_size,
        .write_flags = 0,
        .lock_owner = 0,
        .flags = 0,
        .padding = 0,
    };
    const req = try allocator.alloc(
        u8,
        @sizeOf(abi.InHeader) + @sizeOf(abi.WriteIn) + data.len,
    );
    defer allocator.free(req);
    var header = makeHeader(abi.WRITE, unique, nodeid);
    header.len = @intCast(req.len);
    @memcpy(req[0..@sizeOf(abi.InHeader)], std.mem.asBytes(&header));
    @memcpy(
        req[@sizeOf(abi.InHeader)..][0..@sizeOf(abi.WriteIn)],
        std.mem.asBytes(&write_in),
    );
    @memcpy(req[@sizeOf(abi.InHeader) + @sizeOf(abi.WriteIn) ..], data);
    return fs.handleRaw(allocator, req);
}

fn sendWrite(
    fs: *Fs,
    allocator: std.mem.Allocator,
    unique: u64,
    nodeid: u64,
    fh: u64,
    offset: u64,
    data: []const u8,
) !Reply {
    return sendWriteRaw(fs, allocator, unique, nodeid, fh, offset, @intCast(data.len), data);
}

fn sendFlush(
    fs: *Fs,
    allocator: std.mem.Allocator,
    unique: u64,
    nodeid: u64,
    fh: u64,
) !Reply {
    const flush_in = abi.FlushIn{ .fh = fh, .unused = 0, .padding = 0, .lock_owner = 0 };
    return sendOp(
        fs,
        allocator,
        makeHeader(abi.FLUSH, unique, nodeid),
        std.mem.asBytes(&flush_in),
        &[_][]const u8{},
    );
}

fn sendFsync(
    fs: *Fs,
    allocator: std.mem.Allocator,
    unique: u64,
    nodeid: u64,
    fh: u64,
) !Reply {
    const fsync_in = abi.FsyncIn{ .fh = fh, .fsync_flags = 0, .padding = 0 };
    return sendOp(
        fs,
        allocator,
        makeHeader(abi.FSYNC, unique, nodeid),
        std.mem.asBytes(&fsync_in),
        &[_][]const u8{},
    );
}

fn sendRelease(
    fs: *Fs,
    allocator: std.mem.Allocator,
    unique: u64,
    nodeid: u64,
    fh: u64,
) !Reply {
    const release_in = abi.ReleaseIn{ .fh = fh, .flags = 0, .release_flags = 0, .lock_owner = 0 };
    return sendOp(
        fs,
        allocator,
        makeHeader(abi.RELEASE, unique, nodeid),
        std.mem.asBytes(&release_in),
        &[_][]const u8{},
    );
}

test "fuse file ops: OPEN flags, O_APPEND, O_TRUNC, READ/WRITE offsets" {
    const allocator = std.testing.allocator;
    var env = try test_support.TestEnv.init(1_000);
    defer env.deinit();
    var fs = Fs.init(allocator, &env.core);
    defer fs.deinit();
    try sendInit(&fs, allocator, 1, 45);

    const f = try env.core.createFile(abi.ROOT_ID, "f", 0o644, 1000, 1001, 1_000);
    _ = try env.core.writeFile(f.id, 0, "hello", 1_000);

    var fh: u64 = undefined;
    {
        var reply = try sendOpen(&fs, allocator, 100, f.id, abi.O_WRONLY | abi.O_APPEND);
        defer reply.deinit(allocator);
        const out = try expectOpenOut(&reply, 100);
        try std.testing.expectEqual(@as(u32, 0), out.open_flags);
        try std.testing.expectEqual(@as(i32, 0), out.backing_id);
        try std.testing.expect(out.fh != 0);
        fh = out.fh;
    }
    {
        var reply = try sendWrite(&fs, allocator, 101, f.id, fh, 0, " world");
        defer reply.deinit(allocator);
        try expectWriteOut(&reply, 101, 6);
    }
    {
        var buf: [16]u8 = undefined;
        const n = try env.core.readFile(f.id, 0, &buf, 1_100);
        try std.testing.expectEqualStrings("hello world", buf[0..n]);
    }
    {
        var reply = try sendWrite(&fs, allocator, 102, f.id, fh, 0, "!");
        defer reply.deinit(allocator);
        try expectWriteOut(&reply, 102, 1);
    }
    {
        var buf: [16]u8 = undefined;
        const n = try env.core.readFile(f.id, 0, &buf, 1_200);
        try std.testing.expectEqualStrings("hello world!", buf[0..n]);
    }

    var fh_ro: u64 = undefined;
    {
        var reply = try sendOpen(&fs, allocator, 103, f.id, 0);
        defer reply.deinit(allocator);
        fh_ro = (try expectOpenOut(&reply, 103)).fh;
    }
    {
        var reply = try sendRead(&fs, allocator, 104, f.id, fh_ro, 0, 5);
        defer reply.deinit(allocator);
        try expectReplyOkPayload(&reply, 104, 5);
        try std.testing.expectEqualStrings("hello", replyBody(&reply));
    }
    {
        // "hello world!" is 12 bytes, so the final '!' is at offset 11.
        var reply = try sendRead(&fs, allocator, 105, f.id, fh_ro, 11, 5);
        defer reply.deinit(allocator);
        try expectReplyOkPayload(&reply, 105, 1);
        try std.testing.expectEqualStrings("!", replyBody(&reply));
    }
    {
        var reply = try sendRead(&fs, allocator, 106, f.id, fh_ro, 99, 5);
        defer reply.deinit(allocator);
        try expectReplyOkPayload(&reply, 106, 0);
    }
    // Invalid handles map to ENOENT.
    {
        var reply = try sendRead(&fs, allocator, 107, f.id, 99999, 0, 5);
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 107, errors.ENOENT);
    }
    {
        var reply = try sendWrite(&fs, allocator, 108, f.id, 99999, 0, "x");
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 108, errors.ENOENT);
    }
    // OPEN with O_TRUNC empties the file.
    {
        var reply = try sendOpen(&fs, allocator, 109, f.id, abi.O_RDWR | abi.O_TRUNC);
        defer reply.deinit(allocator);
        _ = try expectOpenOut(&reply, 109);
    }
    {
        const attr = try env.core.getattr(f.id);
        try std.testing.expectEqual(@as(u64, 0), attr.size);
    }
    {
        var reply = try sendOp(&fs, allocator, makeHeader(abi.GETATTR, 110, f.id), null, &[_][]const u8{});
        defer reply.deinit(allocator);
        const out = try expectAttrOut(&reply, 110);
        try std.testing.expectEqual(@as(u64, 0), out.attr.size);
    }
    // O_TRUNC on a directory fails with EISDIR.
    {
        var reply = try sendOpen(&fs, allocator, 111, abi.ROOT_ID, abi.O_TRUNC);
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 111, errors.EISDIR);
    }
}

test "fuse file ops: CREATE semantics and umask" {
    const allocator = std.testing.allocator;
    var env = try test_support.TestEnv.init(1_000);
    defer env.deinit();
    var fs = Fs.init(allocator, &env.core);
    defer fs.deinit();
    try sendInit(&fs, allocator, 1, 45);

    var new_id: u64 = undefined;
    var fh1: u64 = undefined;
    {
        const create_in = abi.CreateIn{
            .flags = abi.O_RDWR | abi.O_CREAT,
            .mode = 0o666,
            .umask = 0o022,
            .open_flags = 0,
        };
        var header = makeHeader(abi.CREATE, 200, abi.ROOT_ID);
        header.uid = 1000;
        header.gid = 1001;
        var reply = try sendOp(
            &fs,
            allocator,
            header,
            std.mem.asBytes(&create_in),
            &[_][]const u8{"new"},
        );
        defer reply.deinit(allocator);
        const out = try expectEntryOpenOut(&reply, 200);
        try std.testing.expect(out.entry.nodeid != abi.ROOT_ID);
        try std.testing.expectEqual(@as(u32, 0o100644), out.entry.attr.mode);
        try std.testing.expectEqual(@as(u32, 1000), out.entry.attr.uid);
        try std.testing.expectEqual(@as(u32, 1001), out.entry.attr.gid);
        try std.testing.expectEqual(@as(u64, 0), out.entry.attr.size);
        try std.testing.expectEqual(@as(u32, 0), out.open.open_flags);
        try std.testing.expectEqual(@as(i32, 0), out.open.backing_id);
        try std.testing.expect(out.open.fh != 0);
        new_id = out.entry.nodeid;
        fh1 = out.open.fh;
    }
    {
        var reply = try sendWrite(&fs, allocator, 201, new_id, fh1, 0, "keep");
        defer reply.deinit(allocator);
        try expectWriteOut(&reply, 201, 4);
    }
    // CREATE existing without O_EXCL opens existing and preserves content/mode.
    var fh2: u64 = undefined;
    {
        const create_in = abi.CreateIn{
            .flags = abi.O_RDWR | abi.O_CREAT,
            .mode = 0o600,
            .umask = 0o077,
            .open_flags = 0,
        };
        var reply = try sendOp(
            &fs,
            allocator,
            makeHeader(abi.CREATE, 202, abi.ROOT_ID),
            std.mem.asBytes(&create_in),
            &[_][]const u8{"new"},
        );
        defer reply.deinit(allocator);
        const out = try expectEntryOpenOut(&reply, 202);
        try std.testing.expectEqual(new_id, out.entry.nodeid);
        try std.testing.expectEqual(@as(u32, 0o100644), out.entry.attr.mode);
        try std.testing.expectEqual(@as(u64, 4), out.entry.attr.size);
        try std.testing.expect(out.open.fh != fh1);
        fh2 = out.open.fh;
    }
    {
        var reply = try sendRead(&fs, allocator, 203, new_id, fh2, 0, 8);
        defer reply.deinit(allocator);
        try expectReplyOkPayload(&reply, 203, 4);
        try std.testing.expectEqualStrings("keep", replyBody(&reply));
    }
    // Existing with O_EXCL -> EEXIST.
    {
        const create_in = abi.CreateIn{
            .flags = abi.O_RDWR | abi.O_CREAT | abi.O_EXCL,
            .mode = 0o666,
            .umask = 0,
            .open_flags = 0,
        };
        var reply = try sendOp(
            &fs,
            allocator,
            makeHeader(abi.CREATE, 204, abi.ROOT_ID),
            std.mem.asBytes(&create_in),
            &[_][]const u8{"new"},
        );
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 204, errors.EEXIST);
    }
    // Missing parent -> ENOENT.
    {
        const create_in = abi.CreateIn{
            .flags = abi.O_RDWR | abi.O_CREAT,
            .mode = 0o666,
            .umask = 0,
            .open_flags = 0,
        };
        var reply = try sendOp(
            &fs,
            allocator,
            makeHeader(abi.CREATE, 205, 999),
            std.mem.asBytes(&create_in),
            &[_][]const u8{"child"},
        );
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 205, errors.ENOENT);
    }
    // CREATE existing with O_TRUNC empties it.
    {
        const create_in = abi.CreateIn{
            .flags = abi.O_RDWR | abi.O_CREAT | abi.O_TRUNC,
            .mode = 0o666,
            .umask = 0,
            .open_flags = 0,
        };
        var reply = try sendOp(
            &fs,
            allocator,
            makeHeader(abi.CREATE, 206, abi.ROOT_ID),
            std.mem.asBytes(&create_in),
            &[_][]const u8{"new"},
        );
        defer reply.deinit(allocator);
        const out = try expectEntryOpenOut(&reply, 206);
        try std.testing.expectEqual(new_id, out.entry.nodeid);
        try std.testing.expectEqual(@as(u64, 0), out.entry.attr.size);
    }
    // Missing NUL terminator -> EINVAL.
    {
        const create_in = abi.CreateIn{
            .flags = abi.O_RDWR | abi.O_CREAT,
            .mode = 0o666,
            .umask = 0,
            .open_flags = 0,
        };
        var body_buf: [32]u8 = undefined;
        @memcpy(body_buf[0..@sizeOf(abi.CreateIn)], std.mem.asBytes(&create_in));
        @memcpy(body_buf[@sizeOf(abi.CreateIn)..][0..3], "raw");
        var req_buf: [128]u8 = undefined;
        const req = buildRequest(
            &req_buf,
            makeHeader(abi.CREATE, 207, abi.ROOT_ID),
            body_buf[0 .. @sizeOf(abi.CreateIn) + 3],
        );
        var reply = try fs.handleRaw(allocator, req);
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 207, errors.EINVAL);
    }
}

test "fuse file ops: large writes/reads across many requests and MAX_WRITE cap" {
    const allocator = std.testing.allocator;
    var env = try test_support.TestEnv.init(1_000);
    defer env.deinit();
    var fs = Fs.init(allocator, &env.core);
    defer fs.deinit();
    try sendInit(&fs, allocator, 1, 45);

    var file_id: u64 = undefined;
    var fh: u64 = undefined;
    {
        var reply = try sendCreate(
            &fs,
            allocator,
            300,
            abi.ROOT_ID,
            "big",
            abi.O_RDWR | abi.O_CREAT,
            0o644,
            0,
        );
        defer reply.deinit(allocator);
        const out = try expectEntryOpenOut(&reply, 300);
        file_id = out.entry.nodeid;
        fh = out.open.fh;
    }

    const total: usize = 3 * 102400;
    const expected = try allocator.alloc(u8, total);
    defer allocator.free(expected);
    for (0..total) |i| expected[i] = @intCast((i * 31 + 7) % 251);

    const offsets = [_]u64{ 0, 102400, 204800 };
    for (offsets, 0..) |off, index| {
        const chunk = expected[@intCast(off)..@intCast(off + 102400)];
        var reply = try sendWrite(&fs, allocator, 310 + index, file_id, fh, off, chunk);
        defer reply.deinit(allocator);
        try expectWriteOut(&reply, 310 + index, 102400);
    }

    var pos: usize = 0;
    var unique: u64 = 320;
    while (pos < total) {
        var reply = try sendRead(
            &fs,
            allocator,
            unique,
            file_id,
            fh,
            @intCast(pos),
            @intCast(abi.MAX_READ),
        );
        defer reply.deinit(allocator);
        const hdr = replyHeader(&reply);
        try std.testing.expectEqual(unique, hdr.unique);
        try std.testing.expectEqual(@as(i32, 0), hdr.@"error");
        const chunk = replyBody(&reply);
        try std.testing.expect(chunk.len > 0);
        try std.testing.expect(chunk.len <= abi.MAX_READ);
        try std.testing.expectEqualSlices(u8, expected[pos .. pos + chunk.len], chunk);
        pos += chunk.len;
        unique += 1;
    }
    try std.testing.expectEqual(total, pos);
    // EOF read returns empty success.
    {
        var reply = try sendRead(&fs, allocator, unique, file_id, fh, @intCast(total), 64);
        defer reply.deinit(allocator);
        try expectReplyOkPayload(&reply, unique, 0);
    }
    const attr = try env.core.getattr(file_id);
    try std.testing.expectEqual(@as(u64, total), attr.size);

    // Oversized WriteIn size (> MAX_WRITE) -> EINVAL.
    {
        const too_big = try allocator.alloc(u8, abi.MAX_WRITE + 1);
        defer allocator.free(too_big);
        @memset(too_big, 'A');
        var reply = try sendWriteRaw(
            &fs,
            allocator,
            350,
            file_id,
            fh,
            0,
            @intCast(abi.MAX_WRITE + 1),
            too_big,
        );
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 350, errors.EINVAL);
    }
    // Declared size longer than supplied body -> EINVAL.
    {
        var reply = try sendWriteRaw(&fs, allocator, 351, file_id, fh, 0, 10, "abc");
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 351, errors.EINVAL);
    }
    // READ caps the requested size at MAX_READ.
    {
        var reply = try sendRead(
            &fs,
            allocator,
            352,
            file_id,
            fh,
            0,
            @intCast(abi.MAX_READ + 512),
        );
        defer reply.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 0), replyHeader(&reply).@"error");
        try std.testing.expectEqual(abi.MAX_READ, replyBody(&reply).len);
    }
}

test "fuse file ops: unlink-while-open, rename-over-open, release finalization" {
    const allocator = std.testing.allocator;
    var env = try test_support.TestEnv.init(1_000);
    defer env.deinit();
    var fs = Fs.init(allocator, &env.core);
    defer fs.deinit();
    try sendInit(&fs, allocator, 1, 45);

    // Unlink a file while it is open.
    const x = try env.core.createFile(abi.ROOT_ID, "x", 0o644, 1000, 1001, 1_000);
    _ = try env.core.writeFile(x.id, 0, "abc", 1_000);
    const x_vid = x.current_version_id.?;
    var fh: u64 = undefined;
    {
        var reply = try sendOpen(&fs, allocator, 400, x.id, abi.O_RDWR);
        defer reply.deinit(allocator);
        fh = (try expectOpenOut(&reply, 400)).fh;
    }
    {
        var reply = try sendFlush(&fs, allocator, 401, x.id, fh);
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 401);
    }
    {
        var reply = try sendFsync(&fs, allocator, 402, x.id, fh);
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 402);
    }
    {
        var reply = try sendOp(
            &fs,
            allocator,
            makeHeader(abi.UNLINK, 403, abi.ROOT_ID),
            null,
            &[_][]const u8{"x"},
        );
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 403);
    }
    {
        var reply = try sendOp(
            &fs,
            allocator,
            makeHeader(abi.LOOKUP, 404, abi.ROOT_ID),
            null,
            &[_][]const u8{"x"},
        );
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 404, errors.ENOENT);
    }
    {
        var reply = try sendRead(&fs, allocator, 405, x.id, fh, 0, 16);
        defer reply.deinit(allocator);
        try expectReplyOkPayload(&reply, 405, 3);
        try std.testing.expectEqualStrings("abc", replyBody(&reply));
    }
    {
        var reply = try sendWrite(&fs, allocator, 406, x.id, fh, 3, "def");
        defer reply.deinit(allocator);
        try expectWriteOut(&reply, 406, 3);
    }
    {
        var reply = try sendRead(&fs, allocator, 407, x.id, fh, 0, 16);
        defer reply.deinit(allocator);
        try expectReplyOkPayload(&reply, 407, 6);
        try std.testing.expectEqualStrings("abcdef", replyBody(&reply));
    }
    var fh2: u64 = undefined;
    {
        var reply = try sendOpen(&fs, allocator, 408, x.id, 0);
        defer reply.deinit(allocator);
        fh2 = (try expectOpenOut(&reply, 408)).fh;
    }
    {
        var reply = try sendRead(&fs, allocator, 409, x.id, fh2, 0, 16);
        defer reply.deinit(allocator);
        try expectReplyOkPayload(&reply, 409, 6);
        try std.testing.expectEqualStrings("abcdef", replyBody(&reply));
    }
    // First release leaves the inode alive for the second handle.
    {
        var reply = try sendRelease(&fs, allocator, 410, x.id, fh);
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 410);
    }
    {
        const attr = try env.core.getattr(x.id);
        try std.testing.expectEqual(@as(u32, 0), attr.nlink);
    }
    // Second release finalizes the inode and deadens its version.
    {
        var reply = try sendRelease(&fs, allocator, 411, x.id, fh2);
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 411);
    }
    try std.testing.expectError(error.NotFound, env.core.getattr(x.id));
    {
        const vinfo = try namespace.getVersionInfo(&env.core.index, x_vid);
        try std.testing.expectEqual(types.VersionState.dead, vinfo.state);
        try std.testing.expect(!vinfo.staged_copy);
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());

    // FLUSH/FSYNC/RELEASE with an unknown handle map to ENOENT.
    {
        var reply = try sendFlush(&fs, allocator, 412, x.id, 77777);
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 412, errors.ENOENT);
    }
    {
        var reply = try sendFsync(&fs, allocator, 413, x.id, 77777);
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 413, errors.ENOENT);
    }
    {
        var reply = try sendRelease(&fs, allocator, 414, x.id, 77777);
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 414, errors.ENOENT);
    }

    // Rename over an open target keeps old data until the last close.
    const src = try env.core.createFile(abi.ROOT_ID, "new", 0o644, 1000, 1001, 2_000);
    _ = try env.core.writeFile(src.id, 0, "new", 2_000);
    const dst = try env.core.createFile(abi.ROOT_ID, "old", 0o644, 1000, 1001, 2_000);
    _ = try env.core.writeFile(dst.id, 0, "old", 2_000);
    const dst_vid = dst.current_version_id.?;
    var old_fh: u64 = undefined;
    {
        var reply = try sendOpen(&fs, allocator, 415, dst.id, abi.O_RDWR);
        defer reply.deinit(allocator);
        old_fh = (try expectOpenOut(&reply, 415)).fh;
    }
    {
        const rename_in = abi.RenameIn{ .newdir = abi.ROOT_ID };
        var reply = try sendOp(
            &fs,
            allocator,
            makeHeader(abi.RENAME, 416, abi.ROOT_ID),
            std.mem.asBytes(&rename_in),
            &[_][]const u8{ "new", "old" },
        );
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 416);
    }
    {
        var reply = try sendOp(
            &fs,
            allocator,
            makeHeader(abi.LOOKUP, 417, abi.ROOT_ID),
            null,
            &[_][]const u8{"old"},
        );
        defer reply.deinit(allocator);
        const out = try expectEntryOut(&reply, 417);
        try std.testing.expectEqual(src.id, out.nodeid);
    }
    {
        var reply = try sendRead(&fs, allocator, 418, dst.id, old_fh, 0, 8);
        defer reply.deinit(allocator);
        try expectReplyOkPayload(&reply, 418, 3);
        try std.testing.expectEqualStrings("old", replyBody(&reply));
    }
    {
        var reply = try sendRelease(&fs, allocator, 419, dst.id, old_fh);
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 419);
    }
    try std.testing.expectError(error.NotFound, env.core.getattr(dst.id));
    {
        const vinfo = try namespace.getVersionInfo(&env.core.index, dst_vid);
        try std.testing.expectEqual(types.VersionState.dead, vinfo.state);
    }
    // The renamed source remains readable.
    {
        var open_reply = try sendOpen(&fs, allocator, 420, src.id, 0);
        defer open_reply.deinit(allocator);
        const out = try expectOpenOut(&open_reply, 420);
        var read_reply = try sendRead(&fs, allocator, 421, src.id, out.fh, 0, 8);
        defer read_reply.deinit(allocator);
        try expectReplyOkPayload(&read_reply, 421, 3);
        try std.testing.expectEqualStrings("new", replyBody(&read_reply));
    }
}

test "fuse file ops: archived read recall and clean-copy eviction on RELEASE" {
    const allocator = std.testing.allocator;
    const slots = [_]?[]const u8{"T1"};
    var env = try test_support.TapeEnv.init(1_000, &slots, 100_000, .{});
    defer env.deinit();
    try env.core.initializeTape("T1", 1_000);

    const f = try env.core.createFile(abi.ROOT_ID, "a", 0o644, 1000, 1001, 1_100);
    _ = try env.core.writeFile(f.id, 0, "hello", 1_100);
    const vid = f.current_version_id.?;

    _ = try env.core.requestJob(.seal_pressure, null, 2_000);
    try std.testing.expectEqual(@as(usize, 1), try env.core.runPendingJobs(2_000, 16));
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());
    {
        const sealed = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expectEqual(types.VersionState.archived, sealed.state);
        try std.testing.expect(!sealed.staged_copy);
    }

    var fs = Fs.init(allocator, &env.core);
    defer fs.deinit();
    try sendInit(&fs, allocator, 1, 45);

    var fh: u64 = undefined;
    {
        var reply = try sendOpen(&fs, allocator, 500, f.id, 0);
        defer reply.deinit(allocator);
        fh = (try expectOpenOut(&reply, 500)).fh;
    }
    {
        var reply = try sendRead(&fs, allocator, 501, f.id, fh, 0, 16);
        defer reply.deinit(allocator);
        try expectReplyOkPayload(&reply, 501, 5);
        try std.testing.expectEqualStrings("hello", replyBody(&reply));
    }
    {
        const recalled = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expectEqual(types.VersionState.archived, recalled.state);
        try std.testing.expect(recalled.staged_copy);
    }
    try std.testing.expect((try env.core.stagingUsageBytes()) > 0);
    {
        var reply = try sendRelease(&fs, allocator, 502, f.id, fh);
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 502);
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());
    {
        const evicted = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expectEqual(types.VersionState.archived, evicted.state);
        try std.testing.expect(!evicted.staged_copy);
    }

    // Reopen and read again: recall happens again and is evicted on release.
    var fh2: u64 = undefined;
    {
        var reply = try sendOpen(&fs, allocator, 503, f.id, 0);
        defer reply.deinit(allocator);
        fh2 = (try expectOpenOut(&reply, 503)).fh;
    }
    {
        var reply = try sendRead(&fs, allocator, 504, f.id, fh2, 0, 16);
        defer reply.deinit(allocator);
        try expectReplyOkPayload(&reply, 504, 5);
        try std.testing.expectEqualStrings("hello", replyBody(&reply));
    }
    {
        const recalled = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expect(recalled.staged_copy);
    }
    try std.testing.expect((try env.core.stagingUsageBytes()) > 0);
    {
        var reply = try sendRelease(&fs, allocator, 505, f.id, fh2);
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 505);
    }
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());
    {
        const evicted = try namespace.getVersionInfo(&env.core.index, vid);
        try std.testing.expect(!evicted.staged_copy);
    }
}

fn makeLkIn(
    fh: u64,
    owner: u64,
    lock_type: u32,
    start: u64,
    end: u64,
    pid: u32,
    lk_flags: u32,
) abi.LkIn {
    return .{
        .fh = fh,
        .owner = owner,
        .lk = .{ .start = start, .end = end, .type = lock_type, .pid = pid },
        .lk_flags = lk_flags,
        .padding = 0,
    };
}

fn sendLk(
    fs: *Fs,
    allocator: std.mem.Allocator,
    opcode: u32,
    unique: u64,
    nodeid: u64,
    lk_in: abi.LkIn,
) !Reply {
    return sendOp(
        fs,
        allocator,
        makeHeader(opcode, unique, nodeid),
        std.mem.asBytes(&lk_in),
        &[_][]const u8{},
    );
}

fn expectLkOut(reply: *const Reply, unique: u64) !abi.FileLock {
    try expectReplyOkPayload(reply, unique, @sizeOf(abi.LkOut));
    return readStruct(abi.LkOut, replyBody(reply)).lk;
}

const RawLkRequest = struct {
    opcode: u32,
    unique: u64,
    nodeid: u64,
    lk_in: abi.LkIn,
};

const RawResult = struct {
    done: std.atomic.Value(bool) = .init(false),
    ok: bool = false,
    unique: u64 = 0,
    status: i32 = 0,
    err: ?anyerror = null,
};

fn rawLkThread(fs: *Fs, spec: RawLkRequest, result: *RawResult) void {
    const allocator = std.heap.page_allocator;
    var req_buf: [@sizeOf(abi.InHeader) + @sizeOf(abi.LkIn)]u8 = undefined;
    const req = buildRequest(
        &req_buf,
        makeHeader(spec.opcode, spec.unique, spec.nodeid),
        std.mem.asBytes(&spec.lk_in),
    );
    var reply = fs.handleRaw(allocator, req) catch |err| {
        result.err = err;
        result.done.store(true, .release);
        return;
    };
    defer reply.deinit(allocator);
    if (reply.slice().len < @sizeOf(abi.OutHeader)) {
        result.err = error.UnexpectedReplyLength;
    } else {
        const hdr = readStruct(abi.OutHeader, reply.slice()[0..@sizeOf(abi.OutHeader)]);
        result.ok = true;
        result.unique = hdr.unique;
        result.status = hdr.@"error";
    }
    result.done.store(true, .release);
}

fn waitForPending(fs: *Fs, unique: u64) !void {
    var attempts: usize = 0;
    while (attempts < 200) : (attempts += 1) {
        fs.pending_mutex.lockUncancelable(fs.core.io);
        const found = fs.pending.get(unique) != null;
        fs.pending_mutex.unlock(fs.core.io);
        if (found) return;
        try std.Io.sleep(fs.core.io, std.Io.Duration.fromMilliseconds(5), .awake);
    }
    return error.PendingTimeout;
}

test "fuse locks: GETLK/SETLK/SETLKW through handles and FLUSH/RELEASE cleanup" {
    const allocator = std.testing.allocator;
    var env = try test_support.TestEnv.init(1_000);
    defer env.deinit();
    var fs = Fs.init(allocator, &env.core);
    defer fs.deinit();
    try sendInit(&fs, allocator, 1, 45);

    const file = try env.core.createFile(abi.ROOT_ID, "f", 0o644, 1000, 1001, 1_000);

    var fh1: u64 = undefined;
    {
        var reply = try sendOpen(&fs, allocator, 2, file.id, abi.O_RDWR);
        defer reply.deinit(allocator);
        fh1 = (try expectOpenOut(&reply, 2)).fh;
    }
    var fh2: u64 = undefined;
    {
        var reply = try sendOpen(&fs, allocator, 3, file.id, abi.O_RDWR);
        defer reply.deinit(allocator);
        fh2 = (try expectOpenOut(&reply, 3)).fh;
    }

    // SETLK fh1 owner 100 write [0,9].
    {
        const lk = makeLkIn(fh1, 100, @intCast(abi.F_WRLCK), 0, 9, 1234, 0);
        var reply = try sendLk(&fs, allocator, abi.SETLK, 10, file.id, lk);
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 10);
    }

    // GETLK fh2 owner 200 write [0,9] sees the conflicting write lock.
    {
        const lk = makeLkIn(fh2, 200, @intCast(abi.F_WRLCK), 0, 9, 5678, 0);
        var reply = try sendLk(&fs, allocator, abi.GETLK, 11, file.id, lk);
        defer reply.deinit(allocator);
        const conflict = try expectLkOut(&reply, 11);
        try std.testing.expectEqual(@as(u64, 0), conflict.start);
        try std.testing.expectEqual(@as(u64, 9), conflict.end);
        try std.testing.expectEqual(@as(u32, 1), conflict.type);
        try std.testing.expectEqual(@as(u32, 1234), conflict.pid);
    }

    // GETLK with a read query also conflicts with a write lock.
    {
        const lk = makeLkIn(fh2, 200, @intCast(abi.F_RDLCK), 0, 9, 5678, 0);
        var reply = try sendLk(&fs, allocator, abi.GETLK, 12, file.id, lk);
        defer reply.deinit(allocator);
        const conflict = try expectLkOut(&reply, 12);
        try std.testing.expectEqual(@as(u32, 1), conflict.type);
    }

    // SETLK fh2 owner 200 write [0,9] non-blocking -> EAGAIN.
    {
        const lk = makeLkIn(fh2, 200, @intCast(abi.F_WRLCK), 0, 9, 5678, 0);
        var reply = try sendLk(&fs, allocator, abi.SETLK, 13, file.id, lk);
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 13, errors.EAGAIN);
    }

    // Unlock fh1 owner 100; GETLK now reports F_UNLCK with zero range.
    {
        const lk = makeLkIn(fh1, 100, @intCast(abi.F_UNLCK), 0, 9, 1234, 0);
        var reply = try sendLk(&fs, allocator, abi.SETLK, 14, file.id, lk);
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 14);
    }
    {
        const lk = makeLkIn(fh2, 200, @intCast(abi.F_WRLCK), 0, 9, 5678, 0);
        var reply = try sendLk(&fs, allocator, abi.GETLK, 15, file.id, lk);
        defer reply.deinit(allocator);
        const conflict = try expectLkOut(&reply, 15);
        try std.testing.expectEqual(@as(u64, 0), conflict.start);
        try std.testing.expectEqual(@as(u64, 0), conflict.end);
        try std.testing.expectEqual(@as(u32, 2), conflict.type);
        try std.testing.expectEqual(@as(u32, 0), conflict.pid);
    }

    // Re-lock with a POSIX lock, then FLUSH fh1 lock_owner=100 releases it.
    {
        const lk = makeLkIn(fh1, 100, @intCast(abi.F_WRLCK), 0, 9, 1234, 0);
        var reply = try sendLk(&fs, allocator, abi.SETLK, 16, file.id, lk);
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 16);
    }
    {
        const flush_in = abi.FlushIn{ .fh = fh1, .unused = 0, .padding = 0, .lock_owner = 100 };
        var reply = try sendOp(
            &fs,
            allocator,
            makeHeader(abi.FLUSH, 17, file.id),
            std.mem.asBytes(&flush_in),
            &[_][]const u8{},
        );
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 17);
    }
    {
        const lk = makeLkIn(fh2, 200, @intCast(abi.F_WRLCK), 0, 9, 5678, 0);
        var reply = try sendLk(&fs, allocator, abi.GETLK, 18, file.id, lk);
        defer reply.deinit(allocator);
        const conflict = try expectLkOut(&reply, 18);
        try std.testing.expectEqual(@as(u32, 2), conflict.type);
    }

    // BSD flock namespace: fh1 owner 100 whole-file write; fh2 flock write
    // conflicts; RELEASE with FLOCK_UNLOCK releases it so fh2 succeeds.
    const max = std.math.maxInt(u64);
    {
        const lk = makeLkIn(fh1, 100, @intCast(abi.F_WRLCK), 0, max, 1234, abi.FUSE_LK_FLOCK);
        var reply = try sendLk(&fs, allocator, abi.SETLK, 19, file.id, lk);
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 19);
    }
    {
        const lk = makeLkIn(fh2, 200, @intCast(abi.F_WRLCK), 0, max, 5678, abi.FUSE_LK_FLOCK);
        var reply = try sendLk(&fs, allocator, abi.SETLK, 20, file.id, lk);
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 20, errors.EAGAIN);
    }
    {
        const release_in = abi.ReleaseIn{
            .fh = fh1,
            .flags = 0,
            .release_flags = abi.FUSE_RELEASE_FLOCK_UNLOCK,
            .lock_owner = 100,
        };
        var reply = try sendOp(
            &fs,
            allocator,
            makeHeader(abi.RELEASE, 21, file.id),
            std.mem.asBytes(&release_in),
            &[_][]const u8{},
        );
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 21);
    }
    {
        const lk = makeLkIn(fh2, 200, @intCast(abi.F_WRLCK), 0, max, 5678, abi.FUSE_LK_FLOCK);
        var reply = try sendLk(&fs, allocator, abi.SETLK, 22, file.id, lk);
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 22);
    }
}

test "fuse locks: blocking SETLKW wakes when another handle unlocks and INTERRUPT cancels" {
    const allocator = std.testing.allocator;
    var env = try test_support.TestEnv.init(1_000);
    defer env.deinit();
    var fs = Fs.init(allocator, &env.core);
    defer fs.deinit();
    try sendInit(&fs, allocator, 1, 45);

    const file = try env.core.createFile(abi.ROOT_ID, "f", 0o644, 1000, 1001, 1_000);

    var fh1: u64 = undefined;
    {
        var reply = try sendOpen(&fs, allocator, 2, file.id, abi.O_RDWR);
        defer reply.deinit(allocator);
        fh1 = (try expectOpenOut(&reply, 2)).fh;
    }
    var fh2: u64 = undefined;
    {
        var reply = try sendOpen(&fs, allocator, 3, file.id, abi.O_RDWR);
        defer reply.deinit(allocator);
        fh2 = (try expectOpenOut(&reply, 3)).fh;
    }

    // fh1 owner 100 holds write [0,9].
    {
        const lk = makeLkIn(fh1, 100, @intCast(abi.F_WRLCK), 0, 9, 1234, 0);
        var reply = try sendLk(&fs, allocator, abi.SETLK, 10, file.id, lk);
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 10);
    }

    // Blocking SETLKW on fh2 unique 77 should stay blocked while fh1 holds.
    var wake_result: RawResult = .{};
    const wake_spec = RawLkRequest{
        .opcode = abi.SETLKW,
        .unique = 77,
        .nodeid = file.id,
        .lk_in = makeLkIn(fh2, 200, @intCast(abi.F_WRLCK), 0, 9, 5678, 0),
    };
    const t1 = try std.Thread.spawn(.{}, rawLkThread, .{ &fs, wake_spec, &wake_result });
    try waitForPending(&fs, 77);
    try std.Io.sleep(fs.core.io, std.Io.Duration.fromMilliseconds(20), .awake);
    try std.testing.expect(!wake_result.done.load(.acquire));

    // Unlock via fh1 -> blocked SETLKW completes with error 0.
    {
        const lk = makeLkIn(fh1, 100, @intCast(abi.F_UNLCK), 0, 9, 1234, 0);
        var reply = try sendLk(&fs, allocator, abi.SETLK, 11, file.id, lk);
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 11);
    }
    t1.join();
    try std.testing.expect(wake_result.done.load(.acquire));
    try std.testing.expect(wake_result.err == null);
    try std.testing.expect(wake_result.ok);
    try std.testing.expectEqual(@as(u64, 77), wake_result.unique);
    try std.testing.expectEqual(@as(i32, 0), wake_result.status);

    // Unlock owner 200's newly acquired lock.
    {
        const lk = makeLkIn(fh2, 200, @intCast(abi.F_UNLCK), 0, 9, 5678, 0);
        var reply = try sendLk(&fs, allocator, abi.SETLK, 12, file.id, lk);
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 12);
    }

    // Hold write again, spawn blocking SETLKW unique 78, then INTERRUPT it.
    {
        const lk = makeLkIn(fh1, 100, @intCast(abi.F_WRLCK), 0, 9, 1234, 0);
        var reply = try sendLk(&fs, allocator, abi.SETLK, 13, file.id, lk);
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 13);
    }
    var cancel_result: RawResult = .{};
    const cancel_spec = RawLkRequest{
        .opcode = abi.SETLKW,
        .unique = 78,
        .nodeid = file.id,
        .lk_in = makeLkIn(fh2, 200, @intCast(abi.F_WRLCK), 0, 9, 5678, 0),
    };
    const t2 = try std.Thread.spawn(.{}, rawLkThread, .{ &fs, cancel_spec, &cancel_result });
    try waitForPending(&fs, 78);
    try std.Io.sleep(fs.core.io, std.Io.Duration.fromMilliseconds(20), .awake);
    try std.testing.expect(!cancel_result.done.load(.acquire));

    // INTERRUPT targeting unique 78 succeeds with no reply bytes.
    {
        const interrupt_in = abi.InterruptIn{ .unique = 78 };
        var reply = try sendOp(
            &fs,
            allocator,
            makeHeader(abi.INTERRUPT, 90, 0),
            std.mem.asBytes(&interrupt_in),
            &[_][]const u8{},
        );
        defer reply.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), reply.slice().len);
    }
    t2.join();
    try std.testing.expect(cancel_result.done.load(.acquire));
    try std.testing.expect(cancel_result.err == null);
    try std.testing.expect(cancel_result.ok);
    try std.testing.expectEqual(@as(u64, 78), cancel_result.unique);
    try std.testing.expectEqual(@as(i32, -errors.EINTR), cancel_result.status);

    // INTERRUPT for an unknown unique returns -EAGAIN.
    {
        const interrupt_in = abi.InterruptIn{ .unique = 999_999 };
        var reply = try sendOp(
            &fs,
            allocator,
            makeHeader(abi.INTERRUPT, 91, 0),
            std.mem.asBytes(&interrupt_in),
            &[_][]const u8{},
        );
        defer reply.deinit(allocator);
        try expectReplyError(&reply, 91, errors.EAGAIN);
    }

    // Unlock fh1's remaining lock.
    {
        const lk = makeLkIn(fh1, 100, @intCast(abi.F_UNLCK), 0, 9, 1234, 0);
        var reply = try sendLk(&fs, allocator, abi.SETLK, 14, file.id, lk);
        defer reply.deinit(allocator);
        try expectReplyOkEmpty(&reply, 14);
    }
}
