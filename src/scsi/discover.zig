const std = @import("std");
const cdb = @import("cdb.zig");
const test_support = @import("../test_support.zig");

pub const DeviceSelector = union(enum) {
    path: []const u8,
    serial: []const u8,
};

pub const ResolveOptions = struct {
    sysfs_root: []const u8 = "/sys",
    dev_root: []const u8 = "/dev",
};

fn readVpdPage80(io: std.Io, path: []const u8, buffer: *[1024]u8) !usize {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only });
    defer file.close(io);
    return try file.readPositionalAll(io, buffer, 0);
}

pub fn resolve(
    io: std.Io,
    allocator: std.mem.Allocator,
    selector: DeviceSelector,
    options: ResolveOptions,
) error{ DeviceNotFound, SysfsUnavailable, OutOfMemory }![]u8 {
    switch (selector) {
        .path => |path| return allocator.dupe(u8, path),
        .serial => |wanted_serial| {
            const class_path = try std.fs.path.join(allocator, &.{
                options.sysfs_root,
                "class",
                "scsi_generic",
            });
            defer allocator.free(class_path);

            var dir = std.Io.Dir.cwd().openDir(io, class_path, .{ .iterate = true }) catch
                return error.SysfsUnavailable;
            defer dir.close(io);

            var it = dir.iterate();
            while (true) {
                const entry = it.next(io) catch return error.SysfsUnavailable;
                const e = entry orelse break;
                if (!std.mem.startsWith(u8, e.name, "sg")) continue;

                const page_path = try std.fs.path.join(allocator, &.{
                    class_path,
                    e.name,
                    "device",
                    "vpd_pg80",
                });
                defer allocator.free(page_path);

                var buffer: [1024]u8 = undefined;
                const n = readVpdPage80(io, page_path, &buffer) catch continue;
                const serial = cdb.parseUnitSerialPage(buffer[0..n]) catch continue;
                if (std.mem.eql(u8, serial, wanted_serial)) {
                    return std.fs.path.join(allocator, &.{ options.dev_root, e.name });
                }
            }

            return error.DeviceNotFound;
        },
    }
}

fn lessThanPath(_: void, a: []u8, b: []u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

pub fn listGenericDevices(
    io: std.Io,
    allocator: std.mem.Allocator,
    options: ResolveOptions,
) error{ SysfsUnavailable, OutOfMemory }![][]u8 {
    const class_path = try std.fs.path.join(allocator, &.{
        options.sysfs_root,
        "class",
        "scsi_generic",
    });
    defer allocator.free(class_path);

    var dir = std.Io.Dir.cwd().openDir(io, class_path, .{ .iterate = true }) catch
        return error.SysfsUnavailable;
    defer dir.close(io);

    var paths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (paths.items) |path| allocator.free(path);
        paths.deinit(allocator);
    }

    var it = dir.iterate();
    while (true) {
        const entry = it.next(io) catch return error.SysfsUnavailable;
        const e = entry orelse break;
        if (!std.mem.startsWith(u8, e.name, "sg")) continue;

        const path = try std.fs.path.join(allocator, &.{ options.dev_root, e.name });
        paths.append(allocator, path) catch |err| {
            allocator.free(path);
            return err;
        };
    }

    const owned = try paths.toOwnedSlice(allocator);
    std.mem.sort([]u8, owned, {}, lessThanPath);
    return owned;
}

pub fn freeDevicePaths(allocator: std.mem.Allocator, paths: [][]u8) void {
    for (paths) |path| allocator.free(path);
    allocator.free(paths);
}

fn makeDir(io: std.Io, path: []const u8) !void {
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, path, .{});
    dir.close(io);
}

fn writePage(
    io: std.Io,
    allocator: std.mem.Allocator,
    device_dir: []const u8,
    bytes: []const u8,
) !void {
    try makeDir(io, device_dir);
    const page_path = try std.fs.path.join(allocator, &.{ device_dir, "vpd_pg80" });
    defer allocator.free(page_path);
    var file = try std.Io.Dir.createFileAbsolute(io, page_path, .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, bytes, 0);
}

test "scsi discover: resolves serial through sysfs vpd page 80 and handles paths" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_support.tmpPath(allocator, &tmp, "sys");
    defer allocator.free(root);

    const sg0 = try std.fs.path.join(allocator, &.{ root, "class", "scsi_generic", "sg0", "device" });
    defer allocator.free(sg0);
    try writePage(io, allocator, sg0, &[_]u8{ 0, 0x80, 0, 4, 'S', 'E', 'R', '0' });

    const sg1 = try std.fs.path.join(allocator, &.{ root, "class", "scsi_generic", "sg1", "device" });
    defer allocator.free(sg1);
    try writePage(io, allocator, sg1, &[_]u8{ 0, 0x80, 0, 4, 'S', 'E', 'R', '1' });

    const sg2 = try std.fs.path.join(allocator, &.{ root, "class", "scsi_generic", "sg2" });
    defer allocator.free(sg2);
    try makeDir(io, sg2);

    const notsg = try std.fs.path.join(allocator, &.{ root, "class", "scsi_generic", "notsg", "device" });
    defer allocator.free(notsg);
    try writePage(io, allocator, notsg, &[_]u8{ 0, 0x80, 0, 4, 'S', 'E', 'R', '9' });

    const options = ResolveOptions{ .sysfs_root = root, .dev_root = "/dev" };

    const found = try resolve(io, allocator, .{ .serial = "SER1" }, options);
    defer allocator.free(found);
    try std.testing.expectEqualStrings("/dev/sg1", found);

    try std.testing.expectError(
        error.DeviceNotFound,
        resolve(io, allocator, .{ .serial = "MISSING" }, options),
    );

    // The non-"sg" directory carries a valid serial page and must still be ignored.
    try std.testing.expectError(
        error.DeviceNotFound,
        resolve(io, allocator, .{ .serial = "SER9" }, options),
    );

    const path_selector = "/dev/disk/by-path/pci-0000:00:1f.2-scsi-0:0:0:0";
    const resolved_path = try resolve(io, allocator, .{ .path = path_selector }, options);
    defer allocator.free(resolved_path);
    try std.testing.expectEqualStrings(path_selector, resolved_path);
}

test "scsi discover: lists generic devices sorted and reports missing sysfs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_support.tmpPath(allocator, &tmp, "sys");
    defer allocator.free(root);

    const sg0 = try std.fs.path.join(allocator, &.{ root, "class", "scsi_generic", "sg0", "device" });
    defer allocator.free(sg0);
    try writePage(io, allocator, sg0, &[_]u8{ 0, 0x80, 0, 4, 'S', 'E', 'R', '0' });

    const sg1 = try std.fs.path.join(allocator, &.{ root, "class", "scsi_generic", "sg1", "device" });
    defer allocator.free(sg1);
    try writePage(io, allocator, sg1, &[_]u8{ 0, 0x80, 0, 4, 'S', 'E', 'R', '1' });

    const sg2 = try std.fs.path.join(allocator, &.{ root, "class", "scsi_generic", "sg2" });
    defer allocator.free(sg2);
    try makeDir(io, sg2);

    const notsg = try std.fs.path.join(allocator, &.{ root, "class", "scsi_generic", "notsg" });
    defer allocator.free(notsg);
    try makeDir(io, notsg);

    const options = ResolveOptions{ .sysfs_root = root, .dev_root = "/dev" };

    const paths = try listGenericDevices(io, allocator, options);
    defer freeDevicePaths(allocator, paths);
    try std.testing.expectEqual(@as(usize, 3), paths.len);
    try std.testing.expectEqualStrings("/dev/sg0", paths[0]);
    try std.testing.expectEqualStrings("/dev/sg1", paths[1]);
    try std.testing.expectEqualStrings("/dev/sg2", paths[2]);

    const missing = ResolveOptions{ .sysfs_root = "/nonexistent/lto-charm-sysfs", .dev_root = "/dev" };
    try std.testing.expectError(
        error.SysfsUnavailable,
        resolve(io, allocator, .{ .serial = "X" }, missing),
    );
    try std.testing.expectError(
        error.SysfsUnavailable,
        listGenericDevices(io, allocator, missing),
    );

    // Relative nonexistent roots must map to SysfsUnavailable, not panic.
    const missing_relative = ResolveOptions{
        .sysfs_root = "relative/nonexistent-lto-charm-sysfs",
        .dev_root = "/dev",
    };
    try std.testing.expectError(
        error.SysfsUnavailable,
        resolve(io, allocator, .{ .serial = "X" }, missing_relative),
    );
    try std.testing.expectError(
        error.SysfsUnavailable,
        listGenericDevices(io, allocator, missing_relative),
    );
}
