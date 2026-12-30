const std = @import("std");
const Core = @import("../core.zig").Core;
const Fs = @import("../fuse/fs.zig").Fs;
const TapeBackend = @import("../tape/backend.zig").TapeBackend;
const tape_types = @import("../tape/types.zig");
const jobs = @import("../tape/jobs.zig");
const status_mod = @import("status.zig");
const json = @import("json.zig");
const test_support = @import("../test_support.zig");
const namespace = @import("../namespace.zig");
const types = @import("../types.zig");

pub const Logger = @import("log.zig").Logger;

pub const AdminOps = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        importToSlot: *const fn (ctx: *anyopaque, slot: u32) anyerror!void,
        exportFromSlot: *const fn (ctx: *anyopaque, slot: u32) anyerror!void,
    };

    pub fn importToSlot(self: AdminOps, slot: u32) anyerror!void {
        return self.vtable.importToSlot(self.ctx, slot);
    }

    pub fn exportFromSlot(self: AdminOps, slot: u32) anyerror!void {
        return self.vtable.exportFromSlot(self.ctx, slot);
    }
};

pub const RuntimeState = struct {
    paused: std.atomic.Value(bool) = .init(false),
    started_ns: i64,
};

const Format = enum { text, json };

pub fn errorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.TapeNotFound => "tape not found",
        error.TapeMissing => "tape missing",
        error.TapeUnavailable => "tape unavailable",
        error.TapeHasLiveData => "tape still contains live data",
        error.TapeIdentityMismatch => "tape identity mismatch",
        error.TapeUnknownMedia => "tape contains unknown prewritten media",
        error.ReclaimDeferred => "reclaim deferred: no independent destination tape",
        error.StagingDataMissing => "staged data missing or truncated",
        error.SyncFailed => "tape sync failed",
        error.TapeTooSmall => "tape capacity too small for record",
        error.NoUsableTape => "no usable tape",
        error.NoTapeBackend => "no tape backend",
        error.JobFailed => "job failed",
        error.SlotEmpty => "slot is empty",
        error.SlotOccupied => "slot is occupied",
        error.MailSlotEmpty => "mail slot is empty",
        error.MailSlotFull => "mail slot is full",
        error.NoMailSlot => "no mail slot",
        error.InvalidSlot => "invalid slot",
        error.MoveFailed => "move medium failed",
        error.Unsupported => "operation not supported by this backend",
        else => @errorName(err),
    };
}

pub const Api = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    core: *Core,
    fs: *Fs,
    backend: TapeBackend,
    admin: ?AdminOps,
    state: *RuntimeState,
    logger: ?*Logger = null,
    maintenance_interval_ms: u32 = 5000,

    pub fn handleLine(self: *Api, allocator: std.mem.Allocator, line: []const u8, now_ns: i64) ![]u8 {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) {
            return self.errorResponse(allocator, .text, "", "invalid arguments", now_ns);
        }
        if (trimmed.len > 1024) {
            return self.errorResponse(allocator, .text, "", "request too long", now_ns);
        }

        var tokens: std.ArrayList([]const u8) = .empty;
        defer tokens.deinit(allocator);
        var token_iter = std.mem.tokenizeAny(u8, trimmed, " \t");
        while (token_iter.next()) |token| {
            try tokens.append(allocator, token);
        }
        if (tokens.items.len == 0) {
            return self.errorResponse(allocator, .text, "", "invalid arguments", now_ns);
        }

        var format: Format = .text;
        const last_token = tokens.items[tokens.items.len - 1];
        if (std.mem.eql(u8, last_token, "json")) {
            format = .json;
            tokens.items.len -= 1;
        } else if (std.mem.eql(u8, last_token, "text")) {
            format = .text;
            tokens.items.len -= 1;
        }
        if (tokens.items.len == 0) {
            return self.errorResponse(allocator, format, "", "invalid arguments", now_ns);
        }

        const command = tokens.items[0];
        const args = tokens.items[1..];

        if (std.mem.eql(u8, command, "ping")) {
            if (args.len != 0) {
                return self.errorResponse(allocator, format, command, "invalid arguments", now_ns);
            }
            return switch (format) {
                .text => try allocator.dupe(u8, "pong"),
                .json => try allocator.dupe(u8, "{\"ok\":true}"),
            };
        }

        if (std.mem.eql(u8, command, "status") or
            std.mem.eql(u8, command, "inventory") or
            std.mem.eql(u8, command, "tapes"))
        {
            if (args.len != 0) {
                return self.errorResponse(allocator, format, command, "invalid arguments", now_ns);
            }
            return self.handleStatus(allocator, format, command, now_ns);
        }

        if (std.mem.eql(u8, command, "tape-init")) {
            if (args.len != 1 or args[0].len == 0) {
                return self.errorResponse(allocator, format, command, "invalid arguments", now_ns);
            }
            return self.handleTapeInit(allocator, format, command, args[0], now_ns);
        }

        if (std.mem.eql(u8, command, "import") or std.mem.eql(u8, command, "export")) {
            if (args.len != 1) {
                return self.errorResponse(allocator, format, command, "invalid arguments", now_ns);
            }
            const is_import = std.mem.eql(u8, command, "import");
            return self.handleImportExport(allocator, format, command, is_import, args[0], now_ns);
        }

        if (std.mem.eql(u8, command, "seal")) {
            if (args.len > 1) {
                return self.errorResponse(allocator, format, command, "invalid arguments", now_ns);
            }
            var mode: []const u8 = "pressure";
            var kind: tape_types.JobKind = .seal_pressure;
            if (args.len == 1) {
                if (std.mem.eql(u8, args[0], "pressure")) {
                    mode = "pressure";
                    kind = .seal_pressure;
                } else if (std.mem.eql(u8, args[0], "idle")) {
                    mode = "idle";
                    kind = .seal_idle;
                } else {
                    return self.errorResponse(allocator, format, command, "invalid arguments", now_ns);
                }
            }
            return self.handleSeal(allocator, format, command, mode, kind, now_ns);
        }

        if (std.mem.eql(u8, command, "reclaim")) {
            if (args.len > 1) {
                return self.errorResponse(allocator, format, command, "invalid arguments", now_ns);
            }
            var single_id: ?u64 = null;
            if (args.len == 1) {
                const parsed = std.fmt.parseInt(u64, args[0], 10) catch {
                    return self.errorResponse(allocator, format, command, "invalid arguments", now_ns);
                };
                if (parsed == 0) {
                    return self.errorResponse(allocator, format, command, "invalid arguments", now_ns);
                }
                single_id = parsed;
            }
            return self.handleReclaim(allocator, format, command, single_id, now_ns);
        }

        if (std.mem.eql(u8, command, "pause") or std.mem.eql(u8, command, "resume")) {
            if (args.len != 0) {
                return self.errorResponse(allocator, format, command, "invalid arguments", now_ns);
            }
            const paused = std.mem.eql(u8, command, "pause");
            self.state.paused.store(paused, .release);
            if (self.logger) |logger| logger.write(command, "", now_ns);
            return switch (format) {
                .text => try allocator.dupe(u8, if (paused) "background jobs paused" else "background jobs resumed"),
                .json => try std.fmt.allocPrint(allocator, "{{\"ok\":true,\"paused\":{s}}}", .{
                    if (paused) "true" else "false",
                }),
            };
        }

        return self.errorResponse(allocator, format, command, "unknown command", now_ns);
    }

    fn handleStatus(
        self: *Api,
        allocator: std.mem.Allocator,
        format: Format,
        command: []const u8,
        now_ns: i64,
    ) ![]u8 {
        self.fs.lockCore();
        const result: anyerror![]u8 = blk: {
            var snapshot = status_mod.build(
                allocator,
                self.core,
                self.backend,
                self.state.paused.load(.acquire),
                self.state.started_ns,
                now_ns,
                self.maintenance_interval_ms,
                10,
            ) catch |err| break :blk err;
            defer snapshot.deinit(allocator);

            const rendered = if (std.mem.eql(u8, command, "status"))
                (switch (format) {
                    .text => status_mod.renderText(allocator, &snapshot),
                    .json => status_mod.renderJson(allocator, &snapshot),
                })
            else if (std.mem.eql(u8, command, "inventory"))
                (switch (format) {
                    .text => status_mod.renderInventoryText(allocator, &snapshot),
                    .json => status_mod.renderInventoryJson(allocator, &snapshot),
                })
            else
                (switch (format) {
                    .text => status_mod.renderTapesText(allocator, &snapshot),
                    .json => status_mod.renderTapesJson(allocator, &snapshot),
                });
            break :blk rendered catch |err| break :blk err;
        };
        self.fs.unlockCore();

        return result catch |err| self.errorResponse(
            allocator,
            format,
            command,
            errorMessage(err),
            now_ns,
        );
    }

    fn handleTapeInit(
        self: *Api,
        allocator: std.mem.Allocator,
        format: Format,
        command: []const u8,
        barcode: []const u8,
        now_ns: i64,
    ) ![]u8 {
        self.fs.lockCore();
        const result: anyerror!void = self.core.initializeTape(barcode, now_ns);
        self.fs.unlockCore();

        result catch |err| return self.errorResponse(
            allocator,
            format,
            command,
            errorMessage(err),
            now_ns,
        );

        if (self.logger) |logger| logger.write("tape_init", barcode, now_ns);

        return switch (format) {
            .text => try std.fmt.allocPrint(allocator, "initialized {s}", .{barcode}),
            .json => blk: {
                var out: std.ArrayList(u8) = .empty;
                errdefer out.deinit(allocator);
                try out.appendSlice(allocator, "{\"ok\":true,\"barcode\":");
                try json.appendQuoted(&out, allocator, barcode);
                try out.append(allocator, '}');
                break :blk try out.toOwnedSlice(allocator);
            },
        };
    }

    fn handleImportExport(
        self: *Api,
        allocator: std.mem.Allocator,
        format: Format,
        command: []const u8,
        is_import: bool,
        slot_arg: []const u8,
        now_ns: i64,
    ) ![]u8 {
        const parsed_slot = std.fmt.parseInt(u32, slot_arg, 10) catch {
            return self.errorResponse(
                allocator,
                format,
                command,
                errorMessage(error.InvalidSlot),
                now_ns,
            );
        };
        if (parsed_slot < 1) {
            return self.errorResponse(
                allocator,
                format,
                command,
                errorMessage(error.InvalidSlot),
                now_ns,
            );
        }
        const admin = self.admin orelse return self.errorResponse(
            allocator,
            format,
            command,
            errorMessage(error.Unsupported),
            now_ns,
        );

        self.fs.lockCore();
        const result: anyerror!void = blk: {
            if (is_import) {
                admin.importToSlot(parsed_slot) catch |err| break :blk err;
            } else {
                admin.exportFromSlot(parsed_slot) catch |err| break :blk err;
            }
            self.core.refreshInventory(now_ns) catch |err| break :blk err;
            break :blk {};
        };
        self.fs.unlockCore();

        result catch |err| return self.errorResponse(
            allocator,
            format,
            command,
            errorMessage(err),
            now_ns,
        );

        const event = if (is_import) "import" else "export";
        if (self.logger) |logger| {
            var slot_buf: [16]u8 = undefined;
            const slot_text = std.fmt.bufPrint(&slot_buf, "{d}", .{parsed_slot}) catch "";
            logger.write(event, slot_text, now_ns);
        }

        return switch (format) {
            .text => if (is_import)
                try std.fmt.allocPrint(allocator, "imported cartridge into slot {d}", .{parsed_slot})
            else
                try std.fmt.allocPrint(allocator, "exported cartridge from slot {d}", .{parsed_slot}),
            .json => try std.fmt.allocPrint(
                allocator,
                "{{\"ok\":true,\"slot\":{d},\"action\":\"{s}\"}}",
                .{ parsed_slot, if (is_import) "import" else "export" },
            ),
        };
    }

    fn handleSeal(
        self: *Api,
        allocator: std.mem.Allocator,
        format: Format,
        command: []const u8,
        mode: []const u8,
        kind: tape_types.JobKind,
        now_ns: i64,
    ) ![]u8 {
        self.fs.lockCore();
        const result: anyerror!u64 = blk: {
            const job_id = self.core.requestJob(kind, null, now_ns) catch |err| break :blk err;
            self.runJob(job_id, now_ns) catch |err| break :blk err;
            break :blk job_id;
        };
        self.fs.unlockCore();

        const job_id = result catch |err| return self.errorResponse(
            allocator,
            format,
            command,
            errorMessage(err),
            now_ns,
        );

        if (self.logger) |logger| logger.write("seal", mode, now_ns);

        return switch (format) {
            .text => try std.fmt.allocPrint(allocator, "seal {s} job {d} done", .{ mode, job_id }),
            .json => try std.fmt.allocPrint(
                allocator,
                "{{\"ok\":true,\"job_id\":{d},\"mode\":\"{s}\"}}",
                .{ job_id, mode },
            ),
        };
    }

    fn handleReclaim(
        self: *Api,
        allocator: std.mem.Allocator,
        format: Format,
        command: []const u8,
        single_id: ?u64,
        now_ns: i64,
    ) ![]u8 {
        self.fs.lockCore();
        var ids: std.ArrayList(u64) = .empty;
        var failure: ?anyerror = null;
        reclaim: {
            if (single_id) |tape_id| {
                const job_id = self.core.requestJob(.reclaim, tape_id, now_ns) catch |err| {
                    failure = err;
                    break :reclaim;
                };
                self.runJob(job_id, now_ns) catch |err| {
                    failure = err;
                    break :reclaim;
                };
                ids.append(allocator, tape_id) catch |err| {
                    failure = err;
                    break :reclaim;
                };
            } else {
                const engine = if (self.core.tape) |*e| e else {
                    failure = error.NoTapeBackend;
                    break :reclaim;
                };
                const candidates = engine.reclaimCandidates(
                    &self.core.index,
                    self.gpa,
                    now_ns,
                ) catch |err| {
                    failure = err;
                    break :reclaim;
                };
                defer self.gpa.free(candidates);
                for (candidates) |tape_id| {
                    const job_id = self.core.requestJob(.reclaim, tape_id, now_ns) catch |err| {
                        failure = err;
                        break :reclaim;
                    };
                    self.runJob(job_id, now_ns) catch |err| {
                        failure = err;
                        break :reclaim;
                    };
                    ids.append(allocator, tape_id) catch |err| {
                        failure = err;
                        break :reclaim;
                    };
                }
            }
        }
        self.fs.unlockCore();

        if (failure) |err| {
            ids.deinit(allocator);
            return self.errorResponse(allocator, format, command, errorMessage(err), now_ns);
        }
        defer ids.deinit(allocator);

        if (self.logger) |logger| {
            var detail_buf: [512]u8 = undefined;
            var detail_len: usize = 0;
            for (ids.items, 0..) |id, index| {
                const part = if (index == 0)
                    std.fmt.bufPrint(detail_buf[detail_len..], "{d}", .{id})
                else
                    std.fmt.bufPrint(detail_buf[detail_len..], " {d}", .{id});
                const written = part catch break;
                detail_len += written.len;
            }
            logger.write("reclaim", detail_buf[0..detail_len], now_ns);
        }

        return switch (format) {
            .text => blk: {
                if (ids.items.len == 0) {
                    break :blk try allocator.dupe(u8, "no reclaim candidates");
                }
                var out: std.ArrayList(u8) = .empty;
                errdefer out.deinit(allocator);
                try out.appendSlice(allocator, "reclaimed tapes: ");
                for (ids.items, 0..) |id, index| {
                    if (index > 0) try out.append(allocator, ' ');
                    try out.print(allocator, "{d}", .{id});
                }
                break :blk try out.toOwnedSlice(allocator);
            },
            .json => blk: {
                var out: std.ArrayList(u8) = .empty;
                errdefer out.deinit(allocator);
                try out.appendSlice(allocator, "{\"ok\":true,\"reclaimed\":[");
                for (ids.items, 0..) |id, index| {
                    if (index > 0) try out.append(allocator, ',');
                    try out.print(allocator, "{d}", .{id});
                }
                try out.appendSlice(allocator, "]}");
                break :blk try out.toOwnedSlice(allocator);
            },
        };
    }

    /// Runs `job_id` to completion. The caller must hold the Fs core lock.
    fn runJob(self: *Api, job_id: u64, now_ns: i64) !void {
        var iterations: usize = 0;
        while (iterations < 4096) : (iterations += 1) {
            const state = try jobs.getState(&self.core.index, job_id);
            switch (state) {
                .done => return,
                .failed => {
                    var last_error_buf: [256]u8 = undefined;
                    var last_error: []const u8 = "";
                    {
                        if (self.core.index.db.prepare(
                            "SELECT last_error FROM jobs WHERE id = ?1",
                        )) |stmt_value| {
                            var stmt = stmt_value;
                            defer stmt.finalize();
                            stmt.bindInt64(1, @intCast(job_id)) catch {};
                            if (stmt.step() catch false) {
                                if (!stmt.columnIsNull(0)) {
                                    const text = stmt.columnText(0);
                                    const n = @min(text.len, last_error_buf.len);
                                    @memcpy(last_error_buf[0..n], text[0..n]);
                                    last_error = last_error_buf[0..n];
                                }
                            }
                        } else |_| {}
                    }
                    if (self.logger) |logger| {
                        var detail_buf: [512]u8 = undefined;
                        const detail = std.fmt.bufPrint(
                            &detail_buf,
                            "{d}: {s}",
                            .{ job_id, last_error },
                        ) catch last_error;
                        logger.write("job_failed", detail, now_ns);
                    }
                    if (last_error.len > 0) {
                        const mapped = @import("../core.zig").jobErrorFromName(last_error);
                        return mapped;
                    }
                    return error.JobFailed;
                },
                .pending, .running => {
                    _ = self.core.runPendingJobs(now_ns, 1) catch |err| {
                        if (self.logger) |logger| {
                            var detail_buf: [256]u8 = undefined;
                            const detail = std.fmt.bufPrint(
                                &detail_buf,
                                "{d}: {s}",
                                .{ job_id, @errorName(err) },
                            ) catch @errorName(err);
                            logger.write("job_failed", detail, now_ns);
                        }
                    };
                },
            }
        }
        return error.JobFailed;
    }

    fn errorResponse(
        self: *Api,
        allocator: std.mem.Allocator,
        format: Format,
        command: []const u8,
        message: []const u8,
        now_ns: i64,
    ) ![]u8 {
        if (self.logger) |logger| {
            var detail_buf: [1200]u8 = undefined;
            const detail = std.fmt.bufPrint(
                &detail_buf,
                "{s}: {s}",
                .{ command, message },
            ) catch message;
            logger.write("api_error", detail, now_ns);
        }
        return switch (format) {
            .text => try std.fmt.allocPrint(allocator, "error: {s}", .{message}),
            .json => blk: {
                var out: std.ArrayList(u8) = .empty;
                errdefer out.deinit(allocator);
                try out.appendSlice(allocator, "{\"ok\":false,\"error\":");
                try json.appendQuoted(&out, allocator, message);
                try out.append(allocator, '}');
                break :blk try out.toOwnedSlice(allocator);
            },
        };
    }
};

fn expectExact(api: *Api, allocator: std.mem.Allocator, line: []const u8, now_ns: i64, expected: []const u8) !void {
    const reply = try api.handleLine(allocator, line, now_ns);
    defer allocator.free(reply);
    try std.testing.expectEqualStrings(expected, reply);
}

fn expectContains(api: *Api, allocator: std.mem.Allocator, line: []const u8, now_ns: i64, needle: []const u8) !void {
    const reply = try api.handleLine(allocator, line, now_ns);
    defer allocator.free(reply);
    try std.testing.expect(std.mem.indexOf(u8, reply, needle) != null);
}

test "appliance api: commands dispatch status, tape init, seal, reclaim, pause/resume, and errors" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const slots = [_]?[]const u8{"T1"};
    var env = try test_support.TapeEnv.init(1_000, &slots, 8 * 1024 * 1024, .{});
    defer env.deinit();

    var fs = Fs.init(alloc, &env.core);
    defer fs.deinit();

    var state = RuntimeState{ .started_ns = 1_000 };
    const log_path = try test_support.tmpPath(alloc, &env.tmp, "api.log");
    defer alloc.free(log_path);
    var logger = try Logger.init(io, alloc, log_path, 4096);
    defer logger.deinit();

    var api = Api{
        .gpa = alloc,
        .io = io,
        .core = &env.core,
        .fs = &fs,
        .backend = env.emulator.backend(),
        .admin = null,
        .state = &state,
        .logger = &logger,
    };

    try expectExact(&api, alloc, "ping", 2_000, "pong");
    try expectExact(&api, alloc, "ping json", 2_000, "{\"ok\":true}");
    try expectExact(&api, alloc, "  ping   text \r\n", 2_000, "pong");

    try expectContains(&api, alloc, "status", 2_000, "daemon: ok paused=false");
    try expectContains(&api, alloc, "status json", 2_000, "\"ok\":true");

    try expectExact(&api, alloc, "tape-init T1 json", 2_000, "{\"ok\":true,\"barcode\":\"T1\"}");
    try expectContains(&api, alloc, "tapes text", 2_000, "barcode=T1");
    try expectContains(&api, alloc, "tapes text", 2_000, "state=blank");
    try expectExact(&api, alloc, "tape-init NOPE json", 2_500, "{\"ok\":false,\"error\":\"tape not found\"}");
    try expectExact(&api, alloc, "tape-init NOPE", 2_500, "error: tape not found");

    {
        const log_data = try std.Io.Dir.cwd().readFileAlloc(
            io,
            log_path,
            alloc,
            std.Io.Limit.limited(8192),
        );
        defer alloc.free(log_data);
        try std.testing.expect(std.mem.indexOf(u8, log_data, "\"event\":\"tape_init\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, log_data, "\"detail\":\"T1\"") != null);
    }

    const f = try env.core.createFile(types.ROOT_ID, "staged.txt", 0o644, 1000, 1000, 3_000);
    _ = try env.core.writeFile(f.id, 0, "hello staged content", 3_000);
    try std.testing.expect(try env.core.stagingUsageBytes() > 0);

    try expectContains(&api, alloc, "seal", 3_100, "seal pressure job ");
    try expectContains(&api, alloc, "seal", 3_100, " done");
    try std.testing.expectEqual(@as(u64, 0), try env.core.stagingUsageBytes());
    {
        const info = try namespace.getVersionInfo(&env.core.index, f.current_version_id.?);
        try std.testing.expectEqual(types.VersionState.archived, info.state);
    }

    try expectExact(&api, alloc, "pause json", 3_200, "{\"ok\":true,\"paused\":true}");
    try expectContains(&api, alloc, "status", 3_200, "daemon: ok paused=true");
    try expectExact(&api, alloc, "resume", 3_300, "background jobs resumed");
    try expectExact(&api, alloc, "resume json", 3_300, "{\"ok\":true,\"paused\":false}");
    try expectContains(&api, alloc, "status", 3_300, "daemon: ok paused=false");

    try expectExact(&api, alloc, "import 1", 3_400, "error: operation not supported by this backend");
    try expectExact(&api, alloc, "export 1", 3_400, "error: operation not supported by this backend");
    try expectExact(&api, alloc, "import 1 json", 3_400, "{\"ok\":false,\"error\":\"operation not supported by this backend\"}");

    try expectExact(&api, alloc, "reclaim", 3_500, "no reclaim candidates");
    try expectExact(&api, alloc, "bogus", 3_600, "error: unknown command");
    try expectExact(&api, alloc, "bogus json", 3_600, "{\"ok\":false,\"error\":\"unknown command\"}");
    try expectExact(&api, alloc, "ping extra", 3_600, "error: invalid arguments");
    try expectExact(&api, alloc, "tape-init", 3_600, "error: invalid arguments");
    try expectExact(&api, alloc, "import 0", 3_600, "error: invalid slot");
    try expectExact(&api, alloc, "seal bogus", 3_600, "error: invalid arguments");
    try expectExact(&api, alloc, "reclaim 0", 3_600, "error: invalid arguments");

    {
        const empty = try api.handleLine(alloc, "   \r\n", 3_600);
        defer alloc.free(empty);
        try std.testing.expect(std.mem.indexOf(u8, empty, "error: ") != null);
        var big: [1100]u8 = undefined;
        @memset(&big, 'x');
        const too_long = try api.handleLine(alloc, big[0..], 3_600);
        defer alloc.free(too_long);
        try std.testing.expect(std.mem.indexOf(u8, too_long, "error: ") != null);
    }

    {
        const log_data = try std.Io.Dir.cwd().readFileAlloc(
            io,
            log_path,
            alloc,
            std.Io.Limit.limited(16384),
        );
        defer alloc.free(log_data);
        try std.testing.expect(std.mem.indexOf(u8, log_data, "\"event\":\"api_error\"") != null);
    }

    fs.lockCore();
    fs.unlockCore();
}
