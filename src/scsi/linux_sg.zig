const std = @import("std");
const scsi = @import("transport.zig");
const cdb = @import("cdb.zig");

pub const sg_io: u32 = 0x2285;
pub const interface_id: i32 = 'S'; // 0x53

pub const SgIoHdr = extern struct {
    interface_id: i32,
    dxfer_direction: i32,
    cmd_len: u8,
    mx_sb_len: u8,
    iovec_count: u16,
    dxfer_len: u32,
    dxferp: ?*anyopaque,
    cmdp: ?[*]u8,
    sbp: ?[*]u8,
    timeout: u32,
    flags: u32,
    pack_id: i32,
    usr_ptr: ?*anyopaque,
    status: u8,
    masked_status: u8,
    msg_status: u8,
    sb_len_wr: u8,
    host_status: u16,
    driver_status: u16,
    resid: i32,
    duration: u32,
    info: u32,
};

pub const SgDevice = struct {
    io: std.Io,
    file: std.Io.File,
    default_timeout_ms: u32,

    pub fn open(io: std.Io, path: []const u8, default_timeout_ms: u32) !SgDevice {
        const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
        return .{
            .io = io,
            .file = file,
            .default_timeout_ms = default_timeout_ms,
        };
    }

    pub fn close(self: *SgDevice) void {
        self.file.close(self.io);
    }

    fn executeVtable(ctx: *anyopaque, cmd: *const scsi.Command, result: *scsi.Result) scsi.Error!void {
        const self: *SgDevice = @ptrCast(@alignCast(ctx));
        return self.execute(cmd, result);
    }

    pub fn transport(self: *SgDevice) scsi.Transport {
        return .{
            .ctx = self,
            .vtable = &.{ .execute = executeVtable },
        };
    }

    pub fn execute(self: *SgDevice, cmd: *const scsi.Command, result: *scsi.Result) scsi.Error!void {
        if (cmd.cdb_len < 1 or cmd.cdb_len > 16) return error.TransportFailed;
        if (cmd.data.len > std.math.maxInt(u32)) return error.TransportFailed;

        var hdr = std.mem.zeroes(SgIoHdr);
        hdr.interface_id = interface_id;
        hdr.dxfer_direction = switch (cmd.direction) {
            .none => -1,
            .to_device => -2,
            .from_device => -3,
        };
        hdr.cmd_len = cmd.cdb_len;
        hdr.mx_sb_len = 32;
        hdr.dxfer_len = @intCast(cmd.data.len);
        if (cmd.data.len != 0) {
            hdr.dxferp = @ptrCast(cmd.data.ptr);
        }
        var cdb_buf = cmd.cdb;
        var sense_buf: [32]u8 = @splat(0);
        hdr.cmdp = @ptrCast(&cdb_buf);
        hdr.sbp = @ptrCast(&sense_buf);
        hdr.timeout = if (cmd.timeout_ms != 0) cmd.timeout_ms else self.default_timeout_ms;
        hdr.flags = 0;

        const rc = std.os.linux.ioctl(self.file.handle, sg_io, @intFromPtr(&hdr));
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => result.* = try mapResult(&hdr, &sense_buf),
            .TIMEDOUT => return error.Timeout,
            else => return error.TransportFailed,
        }
    }
};

pub fn mapResult(hdr: *const SgIoHdr, sense_buf: *const [32]u8) scsi.Error!scsi.Result {
    if (hdr.host_status != 0) {
        if (hdr.host_status == 3) return error.Timeout;
        return error.TransportFailed;
    }
    if (hdr.status == 0 and hdr.driver_status != 0) return error.TransportFailed;

    const sense_len: u8 = @intCast(@min(hdr.sb_len_wr, 32));
    var sense: [32]u8 = @splat(0);
    @memcpy(sense[0..sense_len], sense_buf[0..sense_len]);
    return .{
        .status = hdr.status,
        .residual = hdr.resid,
        .sense_len = sense_len,
        .sense = sense,
    };
}

test "linux sg: SG_IO header layout and constants match Linux x86-64" {
    try std.testing.expectEqual(@as(usize, 88), @sizeOf(SgIoHdr));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(SgIoHdr, "interface_id"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(SgIoHdr, "dxfer_direction"));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(SgIoHdr, "dxfer_len"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(SgIoHdr, "dxferp"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(SgIoHdr, "cmdp"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(SgIoHdr, "sbp"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(SgIoHdr, "timeout"));
    try std.testing.expectEqual(@as(usize, 44), @offsetOf(SgIoHdr, "flags"));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(SgIoHdr, "status"));
    try std.testing.expectEqual(@as(usize, 68), @offsetOf(SgIoHdr, "host_status"));
    try std.testing.expectEqual(@as(usize, 70), @offsetOf(SgIoHdr, "driver_status"));
    try std.testing.expectEqual(@as(usize, 72), @offsetOf(SgIoHdr, "resid"));
    try std.testing.expectEqual(@as(usize, 80), @offsetOf(SgIoHdr, "info"));
    try std.testing.expectEqual(@as(u32, 0x2285), sg_io);
    try std.testing.expectEqual(@as(i32, 'S'), interface_id);
    try std.testing.expectEqual(@as(i32, 0x53), interface_id);
}

test "linux sg: mapResult maps status, sense, residual, and transport errors" {
    const zero_sense: [32]u8 = @splat(0);

    const ok_hdr = std.mem.zeroes(SgIoHdr);
    var ok = ok_hdr;
    ok.resid = 5;
    const ok_result = try mapResult(&ok, &zero_sense);
    try std.testing.expectEqual(@as(u8, 0), ok_result.status);
    try std.testing.expectEqual(@as(i32, 5), ok_result.residual);
    try std.testing.expectEqual(@as(u8, 0), ok_result.sense_len);
    try std.testing.expect(!ok_result.checkCondition());

    var check = std.mem.zeroes(SgIoHdr);
    check.status = 2;
    check.driver_status = 8;
    check.sb_len_wr = 18;
    var sense_buf: [32]u8 = @splat(0);
    for (0..18) |i| sense_buf[i] = @intCast(i + 1);
    const check_result = try mapResult(&check, &sense_buf);
    try std.testing.expect(check_result.checkCondition());
    try std.testing.expectEqual(@as(u8, 18), check_result.sense_len);
    try std.testing.expectEqualSlices(u8, sense_buf[0..18], check_result.sense[0..18]);
    for (check_result.sense[18..]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);

    var clamped = std.mem.zeroes(SgIoHdr);
    clamped.status = 2;
    clamped.driver_status = 8;
    clamped.sb_len_wr = 40;
    const clamped_result = try mapResult(&clamped, &sense_buf);
    try std.testing.expectEqual(@as(u8, 32), clamped_result.sense_len);

    var host_timeout = std.mem.zeroes(SgIoHdr);
    host_timeout.host_status = 3;
    try std.testing.expectError(error.Timeout, mapResult(&host_timeout, &zero_sense));

    var host_failed = std.mem.zeroes(SgIoHdr);
    host_failed.host_status = 4;
    try std.testing.expectError(error.TransportFailed, mapResult(&host_failed, &zero_sense));

    var driver_failed = std.mem.zeroes(SgIoHdr);
    driver_failed.status = 0;
    driver_failed.driver_status = 8;
    try std.testing.expectError(error.TransportFailed, mapResult(&driver_failed, &zero_sense));
}

test "linux sg: opening a non-SCSI device fails cleanly and rejects invalid commands" {
    const io = std.testing.io;
    var dev = try SgDevice.open(io, "/dev/null", 1000);
    defer dev.close();

    const tur = cdb.testUnitReady();
    const tur_cmd = scsi.Command{ .cdb = tur.bytes, .cdb_len = tur.len };
    var result = scsi.Result{};
    try std.testing.expectError(error.TransportFailed, dev.execute(&tur_cmd, &result));

    var invalid = scsi.Command{ .cdb_len = 0 };
    try std.testing.expectError(error.TransportFailed, dev.execute(&invalid, &result));

    try std.testing.expectError(error.FileNotFound, SgDevice.open(io, "/nonexistent/lto-charm-sg", 1000));
}
