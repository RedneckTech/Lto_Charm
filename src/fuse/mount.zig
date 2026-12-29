//! FUSE mount helper: direct `/dev/fuse` mount when privileged, otherwise
//! delegate to `fusermount3` via `_FUSE_COMMFD` fd passing.

const std = @import("std");
const linux = std.os.linux;
const test_support = @import("../test_support.zig");

pub const Options = struct {
    allow_other: bool = false,
    default_permissions: bool = true, // must stay true in Phase 1C; false -> error.UnsupportedOption
    max_read: u32 = 128 * 1024,
    fsname: []const u8 = "lto_charm",
    subtype: ?[]const u8 = "lto_charm",
};

pub const Mount = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    file: std.Io.File, // /dev/fuse connection fd (blocking)
    mount_point: []u8, // owned absolute path
    helper_used: bool,

    pub fn mount(io: std.Io, gpa: std.mem.Allocator, mount_point: []const u8, options: Options) !Mount {
        if (!options.default_permissions) return error.UnsupportedOption;

        const resolved = try std.Io.Dir.cwd().realPathFileAlloc(io, mount_point, gpa);
        defer gpa.free(resolved);
        {
            const dir = try std.Io.Dir.openDirAbsolute(io, resolved, .{});
            defer dir.close(io);
            const stat = try dir.stat(io);
            if (stat.kind != .directory) return error.NotDir;
        }

        const owned_path = try gpa.dupe(u8, resolved);
        errdefer gpa.free(owned_path);

        if (linux.geteuid() == 0) {
            return mountDirect(io, gpa, owned_path, options);
        }
        return mountHelper(io, gpa, owned_path, options);
    }

    /// Unmounts the filesystem, closes the FUSE connection, and frees the
    /// stored mount point path. Safe to call more than once.
    pub fn unmount(self: *Mount) void {
        if (self.mount_point.len == 0) return;
        const path = self.mount_point;

        if (self.helper_used) {
            runUnmountHelper(path);
        } else {
            var path_buf: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
            if (copyPathZ(path, &path_buf)) |path_z| {
                _ = linux.umount2(path_z.ptr, linux.MNT.DETACH);
            }
        }

        self.file.close(self.io);
        self.gpa.free(path);
        self.mount_point = path[0..0];
        self.helper_used = false;
        self.file = .{ .handle = -1, .flags = .{ .nonblocking = false } };
    }
};

/// Builds the comma-separated `-o` option string passed to `fusermount3`.
fn buildOptions(gpa: std.mem.Allocator, options: Options) ![]u8 {
    if (!options.default_permissions) return error.UnsupportedOption;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    if (options.subtype) |subtype| {
        try out.appendSlice(gpa, "subtype=");
        try out.appendSlice(gpa, subtype);
        try out.append(gpa, ',');
    }
    try out.appendSlice(gpa, "fsname=");
    try out.appendSlice(gpa, options.fsname);
    try out.appendSlice(gpa, ",default_permissions");
    if (options.allow_other) try out.appendSlice(gpa, ",allow_other");

    var max_read_buf: [16]u8 = undefined;
    const max_read = try std.fmt.bufPrint(&max_read_buf, "{d}", .{options.max_read});
    try out.appendSlice(gpa, ",max_read=");
    try out.appendSlice(gpa, max_read);

    return try out.toOwnedSlice(gpa);
}

fn mountDirect(io: std.Io, gpa: std.mem.Allocator, mount_point: []u8, options: Options) !Mount {
    const open_flags: linux.O = .{ .ACCMODE = .RDWR, .CLOEXEC = true };
    const open_rc = linux.open("/dev/fuse", open_flags, 0);
    switch (linux.errno(open_rc)) {
        .SUCCESS => {},
        .NOENT, .ACCES => return error.MountUnavailable,
        else => return error.MountFailed,
    }
    const fd: linux.fd_t = @intCast(open_rc);
    errdefer _ = linux.close(fd);

    const euid = linux.geteuid();
    const egid = linux.getegid();
    const kernel_data = if (options.allow_other)
        try gpa.printSentinel("fd={d},rootmode=40000,user_id={d},group_id={d},default_permissions,allow_other,max_read={d}", .{ fd, euid, egid, options.max_read }, 0)
    else
        try gpa.printSentinel("fd={d},rootmode=40000,user_id={d},group_id={d},default_permissions,max_read={d}", .{ fd, euid, egid, options.max_read }, 0);
    defer gpa.free(kernel_data);

    const source_z = try gpa.dupeSentinel(u8, options.fsname, 0);
    defer gpa.free(source_z);

    var fstype_z: [:0]const u8 = "fuse";
    var owned_fstype: ?[:0]u8 = null;
    defer {
        if (owned_fstype) |fstype| gpa.free(fstype);
    }
    if (options.subtype) |subtype| {
        const fstype = try gpa.printSentinel("fuse.{s}", .{subtype}, 0);
        owned_fstype = fstype;
        fstype_z = fstype;
    }

    const mount_z = try gpa.dupeSentinel(u8, mount_point, 0);
    defer gpa.free(mount_z);

    const flags: u32 = linux.MS.NOSUID | linux.MS.NODEV;
    const rc = linux.mount(source_z.ptr, mount_z.ptr, fstype_z.ptr, flags, @intFromPtr(kernel_data.ptr));
    if (linux.errno(rc) != .SUCCESS) return error.MountFailed;

    return .{
        .io = io,
        .gpa = gpa,
        .file = .{ .handle = fd, .flags = .{ .nonblocking = false } },
        .mount_point = mount_point,
        .helper_used = false,
    };
}

fn mountHelper(io: std.Io, gpa: std.mem.Allocator, mount_point: []u8, options: Options) !Mount {
    const helper = try findFusermount3();

    const opts = try buildOptions(gpa, options);
    defer gpa.free(opts);
    const opts_z = try gpa.dupeSentinel(u8, opts, 0);
    defer gpa.free(opts_z);
    const mount_z = try gpa.dupeSentinel(u8, mount_point, 0);
    defer gpa.free(mount_z);

    var pair: [2]linux.fd_t = undefined;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &pair)) != .SUCCESS) {
        return error.MountFailed;
    }
    const parent_fd = pair[0];
    const child_fd = pair[1];

    const commfd = gpa.printSentinel("_FUSE_COMMFD={d}", .{child_fd}, 0) catch |err| {
        _ = linux.close(parent_fd);
        _ = linux.close(child_fd);
        return err;
    };
    defer gpa.free(commfd);

    const envp = buildChildEnv(gpa, commfd) catch |err| {
        _ = linux.close(parent_fd);
        _ = linux.close(child_fd);
        return err;
    };
    defer gpa.free(envp);

    const fork_rc = linux.fork();
    if (linux.errno(fork_rc) != .SUCCESS) {
        _ = linux.close(parent_fd);
        _ = linux.close(child_fd);
        return error.MountFailed;
    }
    if (fork_rc == 0) {
        // Child: only syscalls until execve succeeds.
        _ = linux.close(parent_fd);
        var argv = [_:null]?[*:0]const u8{ "fusermount3", "-o", opts_z.ptr, "--", mount_z.ptr };
        _ = linux.execve(helper.ptr, argv[0.. :null].ptr, envp.ptr);
        linux.exit_group(127);
    }

    const pid: linux.pid_t = @intCast(fork_rc);
    _ = linux.close(child_fd);

    var received_fd: ?linux.fd_t = null;
    defer {
        _ = linux.close(parent_fd);
        if (received_fd) |fd| _ = linux.close(fd);
    }

    const fd = receiveFd(parent_fd) catch |err| {
        _ = waitChild(pid);
        return err;
    };
    received_fd = fd;

    if (!waitChild(pid)) return error.MountFailed;
    received_fd = null;

    return .{
        .io = io,
        .gpa = gpa,
        .file = .{ .handle = fd, .flags = .{ .nonblocking = false } },
        .mount_point = mount_point,
        .helper_used = true,
    };
}

fn findFusermount3() error{MountUnavailable}![:0]const u8 {
    const candidates = [_][:0]const u8{ "/usr/bin/fusermount3", "/bin/fusermount3" };
    for (candidates) |candidate| {
        if (linux.errno(linux.access(candidate.ptr, linux.F_OK)) == .SUCCESS) return candidate;
    }
    return error.MountUnavailable;
}

fn buildChildEnv(gpa: std.mem.Allocator, commfd: [:0]const u8) ![:null]?[*:0]const u8 {
    const c_environ = std.c.environ;
    var count: usize = 0;
    while (c_environ[count] != null) : (count += 1) {}

    var envp = try gpa.allocSentinel(?[*:0]const u8, count + 1, null);
    errdefer gpa.free(envp);

    var out_idx: usize = 0;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const entry = c_environ[i].?;
        if (std.mem.startsWith(u8, std.mem.span(entry), "_FUSE_COMMFD=")) continue;
        envp[out_idx] = entry;
        out_idx += 1;
    }
    envp[out_idx] = commfd.ptr;
    out_idx += 1;
    if (out_idx < envp.len) envp[out_idx] = null;
    return envp;
}

fn receiveFd(sock: linux.fd_t) !linux.fd_t {
    var data: [1]u8 = undefined;
    var iov = [1]std.posix.iovec{.{ .base = data[0..].ptr, .len = data.len }};
    var control: [64]u8 align(@alignOf(c_long)) = undefined;
    var msg: linux.msghdr = .{
        .name = null,
        .namelen = 0,
        .iov = iov[0..].ptr,
        .iovlen = iov.len,
        .control = control[0..].ptr,
        .controllen = control.len,
        .flags = 0,
    };

    while (true) {
        msg.controllen = control.len;
        const rc = linux.recvmsg(sock, &msg, linux.MSG.CMSG_CLOEXEC);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.MountFailed;
                break;
            },
            .INTR => continue,
            else => return error.MountFailed,
        }
    }

    if ((msg.flags & linux.MSG.CTRUNC) != 0) return error.MountFailed;
    if (msg.controllen < @sizeOf(linux.cmsghdr)) return error.MountFailed;

    const hdr: *const linux.cmsghdr = @ptrCast(@alignCast(control[0..].ptr));
    if (hdr.level != linux.SOL.SOCKET or hdr.type != linux.SCM.RIGHTS) return error.MountFailed;

    const header_len = std.mem.alignForward(usize, @sizeOf(linux.cmsghdr), linux.cmsg_align);
    if (hdr.len < header_len + @sizeOf(linux.fd_t)) return error.MountFailed;
    if (msg.controllen < header_len + @sizeOf(linux.fd_t)) return error.MountFailed;

    const fd_ptr: *const linux.fd_t = @ptrCast(@alignCast(control[0..].ptr + header_len));
    const fd = fd_ptr.*;
    if (fd < 0) return error.MountFailed;
    return fd;
}

fn waitChild(pid: linux.pid_t) bool {
    var status: i32 = 0;
    while (true) {
        const rc = linux.wait4(pid, &status, 0, null);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc != @as(usize, @intCast(pid))) return false;
                const status_u: u32 = @bitCast(status);
                return linux.W.IFEXITED(status_u) and linux.W.EXITSTATUS(status_u) == 0;
            },
            .INTR => continue,
            else => return false,
        }
    }
}

fn runUnmountHelper(mount_point: []const u8) void {
    const helper = findFusermount3() catch return;
    var path_buf: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    const path_z = copyPathZ(mount_point, &path_buf) orelse return;
    var argv = [_:null]?[*:0]const u8{ "fusermount3", "-u", path_z.ptr };
    const envp: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);

    const fork_rc = linux.fork();
    if (linux.errno(fork_rc) != .SUCCESS) return;
    if (fork_rc == 0) {
        _ = linux.execve(helper.ptr, argv[0.. :null].ptr, envp);
        linux.exit_group(127);
    }

    const pid: linux.pid_t = @intCast(fork_rc);
    _ = waitChild(pid);
}

fn copyPathZ(path: []const u8, buf: *[std.Io.Dir.max_path_bytes + 1]u8) ?[:0]const u8 {
    if (path.len >= buf.len) return null;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return buf[0..path.len :0];
}

test "mount: option string includes defaults and optional flags" {
    const gpa = std.testing.allocator;

    const defaults = try buildOptions(gpa, .{});
    defer gpa.free(defaults);
    try std.testing.expectEqualStrings("subtype=lto_charm,fsname=lto_charm,default_permissions,max_read=131072", defaults);
    try std.testing.expect(std.mem.indexOf(u8, defaults, "subtype=lto_charm") != null);
    try std.testing.expect(std.mem.indexOf(u8, defaults, "fsname=lto_charm") != null);
    try std.testing.expect(std.mem.indexOf(u8, defaults, "default_permissions") != null);
    try std.testing.expect(std.mem.indexOf(u8, defaults, "max_read=131072") != null);
    try std.testing.expect(std.mem.indexOf(u8, defaults, "allow_other") == null);

    const with_other = try buildOptions(gpa, .{ .allow_other = true });
    defer gpa.free(with_other);
    try std.testing.expect(std.mem.indexOf(u8, with_other, "allow_other") != null);

    const no_subtype = try buildOptions(gpa, .{ .subtype = null });
    defer gpa.free(no_subtype);
    try std.testing.expect(std.mem.indexOf(u8, no_subtype, "subtype=") == null);

    try std.testing.expectError(error.UnsupportedOption, buildOptions(gpa, .{ .default_permissions = false }));
    try std.testing.expectError(error.UnsupportedOption, Mount.mount(std.testing.io, gpa, ".", .{ .default_permissions = false }));
}

test "mount: unprivileged mount and unmount cleanup" {
    const tests_enabled = if (std.process.Environ.getPosix(std.testing.environ, "LTO_CHARM_FUSE_TESTS")) |value|
        std.mem.eql(u8, value, "1")
    else
        false;
    if (!tests_enabled) return error.SkipZigTest;

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const mount_path = try test_support.tmpPath(gpa, &tmp, "mountpoint");
    defer gpa.free(mount_path);
    try tmp.dir.createDir(io, "mountpoint", .default_dir);

    var m = Mount.mount(io, gpa, mount_path, .{}) catch |err| switch (err) {
        error.MountUnavailable => return error.SkipZigTest,
        else => return err,
    };
    errdefer m.unmount();

    try std.testing.expect(m.file.handle >= 0);
    try std.testing.expect(try mountInfoContains(io, gpa, mount_path));

    m.unmount();
    try std.testing.expect(!try mountInfoContains(io, gpa, mount_path));
}

fn mountInfoContains(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !bool {
    const buffer = try gpa.alloc(u8, 1024 * 1024);
    defer gpa.free(buffer);
    // /proc files report st_size 0, so readFileAlloc() returns an empty slice;
    // use readFile() with an explicit buffer instead.
    const data = try std.Io.Dir.cwd().readFile(io, "/proc/self/mountinfo", buffer);

    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ' ');
        _ = fields.next(); // mount id
        _ = fields.next(); // parent id
        _ = fields.next(); // major:minor
        _ = fields.next(); // root
        const mount_point = fields.next() orelse continue;
        if (std.mem.eql(u8, mount_point, path)) return true;
    }
    return false;
}
