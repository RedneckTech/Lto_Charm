const std = @import("std");

pub const SenseKey = struct {
    pub const no_sense: u8 = 0x00;
    pub const recovered_error: u8 = 0x01;
    pub const not_ready: u8 = 0x02;
    pub const medium_error: u8 = 0x03;
    pub const hardware_error: u8 = 0x04;
    pub const illegal_request: u8 = 0x05;
    pub const unit_attention: u8 = 0x06;
    pub const data_protect: u8 = 0x07;
    pub const blank_check: u8 = 0x08;
    pub const aborted_command: u8 = 0x0B;
    pub const volume_overflow: u8 = 0x0D;
};

pub const Sense = struct {
    response_code: u8,
    valid: bool,
    sense_key: u8,
    ili: bool,
    eom: bool,
    filemark: bool,
    information: u32,
    asc: u8,
    ascq: u8,

    pub fn parse(raw: []const u8) ?Sense {
        if (raw.len == 0) return null;
        const response_code = raw[0] & 0x7F;
        switch (response_code) {
            0x70, 0x71 => {
                if (raw.len < 14) return null;
                return .{
                    .response_code = response_code,
                    .valid = (raw[0] & 0x80) != 0,
                    .sense_key = raw[2] & 0x0F,
                    .ili = (raw[2] & 0x20) != 0,
                    .eom = (raw[2] & 0x40) != 0,
                    .filemark = (raw[2] & 0x80) != 0,
                    .information = std.mem.readInt(u32, raw[3..][0..4], .big),
                    .asc = raw[12],
                    .ascq = raw[13],
                };
            },
            0x72, 0x73 => {
                if (raw.len < 4) return null;
                return .{
                    .response_code = response_code,
                    .valid = false,
                    .sense_key = raw[1] & 0x0F,
                    .ili = false,
                    .eom = false,
                    .filemark = false,
                    .information = 0,
                    .asc = raw[2],
                    .ascq = raw[3],
                };
            },
            else => return null,
        }
    }

    pub fn isMediumNotPresent(self: Sense) bool {
        return self.sense_key == SenseKey.not_ready and self.asc == 0x3A;
    }

    pub fn isEod(self: Sense) bool {
        return self.sense_key == SenseKey.blank_check and
            self.asc == 0x00 and
            self.ascq == 0x05;
    }

    pub fn isVolumeOverflow(self: Sense) bool {
        return self.sense_key == SenseKey.volume_overflow and
            self.asc == 0x00 and
            self.ascq == 0x02;
    }
};

test "scsi sense: fixed and descriptor formats parse key, asc, flags, and information" {
    // Fixed format 0x70 with VALID, ILI, medium error, information 0x123.
    var fixed: [18]u8 = @splat(0);
    fixed[0] = 0xF0;
    fixed[2] = 0x20 | 0x03;
    fixed[5] = 0x01;
    fixed[6] = 0x23;
    fixed[12] = 0x11;
    fixed[13] = 0x00;

    const sense = Sense.parse(&fixed) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0x70), sense.response_code);
    try std.testing.expect(sense.valid);
    try std.testing.expectEqual(SenseKey.medium_error, sense.sense_key);
    try std.testing.expect(sense.ili);
    try std.testing.expect(!sense.eom);
    try std.testing.expect(!sense.filemark);
    try std.testing.expectEqual(@as(u32, 0x123), sense.information);
    try std.testing.expectEqual(@as(u8, 0x11), sense.asc);
    try std.testing.expectEqual(@as(u8, 0x00), sense.ascq);
    try std.testing.expect(!sense.isMediumNotPresent());
    try std.testing.expect(!sense.isEod());
    try std.testing.expect(!sense.isVolumeOverflow());

    // Fixed EOD: blank check, ASC 0x00, ASCQ 0x05.
    var eod: [14]u8 = @splat(0);
    eod[0] = 0xF0;
    eod[2] = SenseKey.blank_check;
    eod[12] = 0x00;
    eod[13] = 0x05;
    const eod_sense = Sense.parse(&eod) orelse return error.TestUnexpectedResult;
    try std.testing.expect(eod_sense.isEod());
    try std.testing.expect(!eod_sense.isMediumNotPresent());
    try std.testing.expect(!eod_sense.isVolumeOverflow());

    // Fixed NOT READY / medium not present ASC 0x3A.
    var not_ready: [14]u8 = @splat(0);
    not_ready[0] = 0x70;
    not_ready[2] = SenseKey.not_ready;
    not_ready[12] = 0x3A;
    not_ready[13] = 0x00;
    const nr_sense = Sense.parse(&not_ready) orelse return error.TestUnexpectedResult;
    try std.testing.expect(nr_sense.isMediumNotPresent());
    try std.testing.expect(!nr_sense.valid);

    // Fixed VOLUME OVERFLOW / EOM.
    var overflow: [14]u8 = @splat(0);
    overflow[0] = 0x70;
    overflow[2] = SenseKey.volume_overflow;
    overflow[12] = 0x00;
    overflow[13] = 0x02;
    const ov_sense = Sense.parse(&overflow) orelse return error.TestUnexpectedResult;
    try std.testing.expect(ov_sense.isVolumeOverflow());
    try std.testing.expect(!ov_sense.isEod());

    // Descriptor format 0x72.
    var desc = [_]u8{ 0x72, 0x05, 0x24, 0x00 };
    const desc_sense = Sense.parse(&desc) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0x72), desc_sense.response_code);
    try std.testing.expectEqual(SenseKey.illegal_request, desc_sense.sense_key);
    try std.testing.expectEqual(@as(u8, 0x24), desc_sense.asc);
    try std.testing.expectEqual(@as(u8, 0x00), desc_sense.ascq);
    try std.testing.expect(!desc_sense.valid);
    try std.testing.expect(!desc_sense.ili);
    try std.testing.expect(!desc_sense.eom);
    try std.testing.expect(!desc_sense.filemark);
    try std.testing.expectEqual(@as(u32, 0), desc_sense.information);

    // Zero and unknown response codes return null; short buffers too.
    const zero: [14]u8 = @splat(0);
    try std.testing.expect(Sense.parse(&zero) == null);
    var unknown: [14]u8 = @splat(0);
    unknown[0] = 0x40;
    try std.testing.expect(Sense.parse(&unknown) == null);
    try std.testing.expect(Sense.parse(fixed[0..13]) == null);
    try std.testing.expect(Sense.parse(desc[0..3]) == null);
}
