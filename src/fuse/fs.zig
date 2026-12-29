const std = @import("std");
const abi = @import("abi.zig");
const errors = @import("errors.zig");
const types = @import("../types.zig");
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
    initialized: bool = false,
    destroyed: bool = false,

    pub fn init(gpa: std.mem.Allocator, core: *Core) Fs {
        return .{ .gpa = gpa, .core = core };
    }

    pub fn deinit(self: *Fs) void {
        _ = self;
    }

    pub fn lockCore(self: *Fs) void {
        std.Io.Threaded.mutexLockUncancelable(&self.core_mutex);
    }

    pub fn unlockCore(self: *Fs) void {
        std.Io.Threaded.mutexUnlock(&self.core_mutex);
    }

    pub fn handleRaw(self: *Fs, allocator: std.mem.Allocator, request: []const u8) !Reply {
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

        if (!self.initialized) {
            return errorReply(allocator, header.unique, errors.EIO);
        }

        return switch (header.opcode) {
            abi.GETATTR => self.handleGetattr(allocator, header, body),
            abi.FORGET, abi.BATCH_FORGET => .{},
            abi.DESTROY => self.handleDestroy(allocator, header),
            else => errorReply(allocator, header.unique, errors.ENOSYS),
        };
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
        self.initialized = true;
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

    fn handleDestroy(self: *Fs, allocator: std.mem.Allocator, header: abi.InHeader) !Reply {
        const reply = try appendReply(allocator, header.unique, 0, &.{});
        self.destroyed = true;
        return reply;
    }
};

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
        try std.testing.expect(fs.destroyed);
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
