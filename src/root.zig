const std = @import("std");

pub const types = @import("types.zig");
pub const Index = @import("index.zig").Index;
pub const Staging = @import("staging.zig").Staging;
pub const Core = @import("core.zig").Core;
pub const Inode = types.Inode;
pub const DirEntry = types.DirEntry;
pub const Kind = types.Kind;
pub const VersionState = types.VersionState;

test "scaffold: root module compiles" {
    try std.testing.expect(true);
}

test {
    _ = @import("sqlite.zig");
    _ = @import("index.zig");
    _ = @import("staging.zig");
    _ = @import("core.zig");
    _ = @import("namespace.zig");
    _ = @import("tape/types.zig");
    _ = @import("tape/emulator.zig");
    _ = @import("tape/format.zig");
    _ = @import("tape/jobs.zig");
    _ = @import("tape/engine.zig");
    _ = @import("fuse/abi.zig");
    _ = @import("fuse/errors.zig");
    _ = @import("fuse/mount.zig");
    _ = @import("fuse/fs.zig");
    _ = @import("fuse/locks.zig");
    _ = @import("fuse/server.zig");
    _ = @import("fuse/integration_test.zig");
    _ = @import("scsi/transport.zig");
    _ = @import("scsi/sense.zig");
    _ = @import("scsi/cdb.zig");
    _ = @import("scsi/linux_sg.zig");
    _ = @import("scsi/profile.zig");
    _ = @import("scsi/library.zig");
    _ = @import("scsi/fake.zig");
    _ = @import("scsi/drive.zig");
    _ = @import("scsi/backend.zig");
    _ = @import("scsi/discover.zig");
    _ = @import("appliance/config.zig");
    _ = @import("appliance/shares.zig");
    _ = @import("appliance/json.zig");
    _ = @import("appliance/status.zig");
    _ = @import("appliance/log.zig");
    _ = @import("appliance/api.zig");
    _ = @import("appliance/control.zig");
    _ = @import("appliance/daemon.zig");
    _ = @import("appliance/cli.zig");
    _ = @import("appliance/acceptance_test.zig");
}
