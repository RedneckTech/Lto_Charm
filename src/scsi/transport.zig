const std = @import("std");

pub const Status = struct {
    pub const good: u8 = 0x00;
    pub const check_condition: u8 = 0x02;
    pub const busy: u8 = 0x08;
    pub const reservation_conflict: u8 = 0x18;
    pub const task_set_full: u8 = 0x28;
};

pub const Direction = enum { none, to_device, from_device };

pub const Error = error{ TransportFailed, Timeout };

pub const Command = struct {
    cdb: [16]u8 = @splat(0),
    cdb_len: u8 = 0,
    direction: Direction = .none,
    data: []u8 = &.{},
    timeout_ms: u32 = 0,
};

pub const Result = struct {
    status: u8 = Status.good,
    sense: [32]u8 = @splat(0),
    sense_len: u8 = 0,
    residual: i32 = 0,

    pub fn checkCondition(self: *const Result) bool {
        return self.status == Status.check_condition;
    }

    /// SG_IO convention: residual = requested - actual bytes transferred.
    pub fn transferred(self: *const Result, requested: usize) usize {
        if (self.residual < 0) return 0;
        const residual: usize = @intCast(self.residual);
        if (residual > requested) return 0;
        return requested - residual;
    }
};

pub const Transport = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        execute: *const fn (ctx: *anyopaque, cmd: *const Command, result: *Result) Error!void,
    };

    pub fn execute(self: Transport, cmd: *const Command, result: *Result) Error!void {
        return self.vtable.execute(self.ctx, cmd, result);
    }
};

test "scsi transport: residual transfer accounting" {
    const complete = Result{};
    try std.testing.expectEqual(@as(usize, 512), complete.transferred(512));
    try std.testing.expect(!complete.checkCondition());

    const short = Result{ .residual = 100 };
    try std.testing.expectEqual(@as(usize, 412), short.transferred(512));

    const negative = Result{ .residual = -1 };
    try std.testing.expectEqual(@as(usize, 0), negative.transferred(512));

    const too_large = Result{ .residual = 600 };
    try std.testing.expectEqual(@as(usize, 0), too_large.transferred(512));

    try std.testing.expect((Result{ .status = Status.check_condition }).checkCondition());
    try std.testing.expect(!(Result{ .status = Status.busy }).checkCondition());

    // execute forwards ctx, cmd, and result through the vtable.
    const Mock = struct {
        saw_cmd: bool = false,
        fn execute(ctx: *anyopaque, cmd: *const Command, result: *Result) Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.saw_cmd = cmd.cdb_len == 6;
            result.* = .{ .residual = 0 };
        }
    };
    var mock = Mock{};
    const transport = Transport{
        .ctx = &mock,
        .vtable = &.{ .execute = Mock.execute },
    };
    var cmd = Command{ .cdb_len = 6 };
    var result = Result{ .status = Status.busy };
    try transport.execute(&cmd, &result);
    try std.testing.expect(mock.saw_cmd);
    try std.testing.expectEqual(Status.good, result.status);
}
