const std = @import("std");
const json = @import("json.zig");
const test_support = @import("../test_support.zig");

pub const Logger = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    path: []u8,
    max_bytes: usize,
    mutex: std.Io.Mutex = .init,

    pub fn init(io: std.Io, gpa: std.mem.Allocator, path: []const u8, max_bytes: usize) !Logger {
        if (max_bytes < 64) return error.InvalidMaxBytes;
        const owned_path = try gpa.dupe(u8, path);
        return .{
            .io = io,
            .gpa = gpa,
            .path = owned_path,
            .max_bytes = max_bytes,
        };
    }

    pub fn deinit(self: *Logger) void {
        self.gpa.free(self.path);
    }

    /// Best-effort append of one JSON line; never fails the caller.
    pub fn write(self: *Logger, event: []const u8, detail: []const u8, now_ns: i64) void {
        std.Io.Threaded.mutexLockUncancelable(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        self.writeLocked(event, detail, now_ns) catch {};
    }

    fn writeLocked(self: *Logger, event: []const u8, detail: []const u8, now_ns: i64) !void {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(self.gpa);

        try line.print(self.gpa, "{{\"ts_ns\":{d},\"event\":", .{now_ns});
        // Reserve `,"detail":""}\n` (14 bytes) plus the event quotes (2 bytes).
        const fixed_after_event: usize = 14;
        if (line.items.len + fixed_after_event + 2 > self.max_bytes) return;
        const event_budget = self.max_bytes - line.items.len - fixed_after_event;
        try appendQuotedTruncated(&line, self.gpa, event, event_budget);

        try line.appendSlice(self.gpa, ",\"detail\":");
        // Reserve the closing brace and newline.
        if (line.items.len + 4 > self.max_bytes) return;
        const detail_budget = self.max_bytes - line.items.len - 2;
        try appendQuotedTruncated(&line, self.gpa, detail, detail_budget);
        try line.appendSlice(self.gpa, "}\n");

        const cwd = std.Io.Dir.cwd();
        var size: u64 = 0;
        if (cwd.openFile(self.io, self.path, .{ .mode = .read_only })) |opened| {
            var file = opened;
            defer file.close(self.io);
            if (file.stat(self.io)) |st| {
                size = st.size;
            } else |_| {}
        } else |_| {}

        const max_u64: u64 = @intCast(self.max_bytes);
        const line_len: u64 = @intCast(line.items.len);
        const overflow: bool = size > 0 and (size > max_u64 or line_len > max_u64 - size);

        if (overflow) {
            const rotated_path = try std.fmt.allocPrint(self.gpa, "{s}.1", .{self.path});
            defer self.gpa.free(rotated_path);
            std.Io.Dir.renameAbsolute(self.path, rotated_path, self.io) catch {};

            var file = try cwd.createFile(self.io, self.path, .{ .truncate = true });
            defer file.close(self.io);
            try file.writePositionalAll(self.io, line.items, 0);
        } else {
            var file = cwd.openFile(self.io, self.path, .{ .mode = .read_write }) catch |err| switch (err) {
                error.FileNotFound => try cwd.createFile(self.io, self.path, .{ .truncate = false, .read = true }),
                else => return err,
            };
            defer file.close(self.io);
            try file.writePositionalAll(self.io, line.items, size);
        }
    }
};

fn escapedByteLen(byte: u8) usize {
    return switch (byte) {
        '"', '\\', '\n', '\r', '\t' => 2,
        0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => 6,
        else => 1,
    };
}

/// Appends `input` as a JSON string, truncating leading input bytes so the
/// quoted result fits in `budget` bytes (including both surrounding quotes).
fn appendQuotedTruncated(
    list: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    input: []const u8,
    budget: usize,
) !void {
    const max_escaped = if (budget < 2) 0 else budget - 2;
    var used: usize = 0;
    var len: usize = 0;
    for (input) |byte| {
        const n = escapedByteLen(byte);
        if (used + n > max_escaped) break;
        used += n;
        len += 1;
    }
    try json.appendQuoted(list, allocator, input[0..len]);
}

fn readLogFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        path,
        allocator,
        std.Io.Limit.limited(4096),
    );
}

test "appliance log: rotates at size bound and keeps recent entries" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const log_path = try test_support.tmpPath(alloc, &tmp, "appliance.log");
    defer alloc.free(log_path);

    try std.testing.expectError(error.InvalidMaxBytes, Logger.init(io, alloc, log_path, 63));

    var detail_buf: [240]u8 = undefined;
    @memset(&detail_buf, 'x');

    {
        var logger = try Logger.init(io, alloc, log_path, 160);
        var i: usize = 0;
        while (i < 5) : (i += 1) {
            var event_buf: [32]u8 = undefined;
            const event = try std.fmt.bufPrint(&event_buf, "event{d}", .{i});
            detail_buf[0] = @intCast(@as(usize, '0') + i);
            logger.write(event, detail_buf[0..200], 1_000 + @as(i64, @intCast(i)));
        }
        logger.deinit();
    }

    const rotated_path = try std.fmt.allocPrint(alloc, "{s}.1", .{log_path});
    defer alloc.free(rotated_path);

    {
        const current = try readLogFile(alloc, log_path);
        defer alloc.free(current);
        const rotated = try readLogFile(alloc, rotated_path);
        defer alloc.free(rotated);

        try std.testing.expect(current.len <= 160);
        try std.testing.expect(rotated.len <= 160);
        try std.testing.expect(current.len > 0);
        try std.testing.expect(rotated.len > 0);
        try std.testing.expect(std.mem.indexOf(u8, current, "event4") != null);
        try std.testing.expect(std.mem.indexOf(u8, rotated, "event3") != null);
        try std.testing.expect(std.mem.indexOf(u8, current, "\"ts_ns\":") != null);
    }

    {
        var logger = try Logger.init(io, alloc, log_path, 160);
        detail_buf[0] = '5';
        logger.write("event5", detail_buf[0..200], 2_000);
        logger.deinit();
    }

    {
        const current = try readLogFile(alloc, log_path);
        defer alloc.free(current);
        const rotated = try readLogFile(alloc, rotated_path);
        defer alloc.free(rotated);

        try std.testing.expect(current.len <= 160);
        try std.testing.expect(rotated.len <= 160);
        try std.testing.expect(std.mem.indexOf(u8, current, "event5") != null);
        try std.testing.expect(std.mem.indexOf(u8, rotated, "event4") != null);
    }
}
