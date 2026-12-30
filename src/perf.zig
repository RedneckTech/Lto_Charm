const std = @import("std");
const Core = @import("core.zig").Core;
const Emulator = @import("tape/emulator.zig").Emulator;
const types = @import("types.zig");

const ROOT_ID = types.ROOT_ID;

fn nowNs(io: std.Io) i64 {
    return @intCast(std.Io.Clock.real.now(io).nanoseconds);
}

fn elapsedNs(start: i64, end: i64) u64 {
    const delta = end - start;
    if (delta <= 0) return 0;
    return @intCast(delta);
}

fn toMs(ns: u64) u64 {
    return ns / 1_000_000;
}

fn usage(io: std.Io) void {
    std.Io.File.stderr().writeStreamingAll(io, "usage: ltocharm-bench [--files N] [--size BYTES] [--json]\n") catch {};
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();

    var files: usize = 200;
    var file_size: usize = 4096;
    var json_mode = false;

    const args = try init.minimal.args.toSlice(arena);
    var arg_i: usize = 1;
    while (arg_i < args.len) : (arg_i += 1) {
        const arg = args[arg_i];
        if (std.mem.eql(u8, arg, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, arg, "--files") or std.mem.eql(u8, arg, "--size")) {
            if (arg_i + 1 >= args.len) {
                usage(io);
                std.process.exit(2);
            }
            arg_i += 1;
            const value = std.fmt.parseInt(usize, args[arg_i], 10) catch {
                usage(io);
                std.process.exit(2);
            };
            if (std.mem.eql(u8, arg, "--files")) files = value else file_size = value;
        } else {
            usage(io);
            std.process.exit(2);
        }
    }
    if (files == 0 or file_size == 0) {
        usage(io);
        std.process.exit(2);
    }

    const root = try std.fmt.allocPrint(arena, "/tmp/lto-charm-bench-{d}", .{std.os.linux.getpid()});
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    {
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, root, .{});
        dir.close(io);
    }
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const index_path = try std.fmt.allocPrint(arena, "{s}/index.db", .{root});
    const staging_root = try std.fmt.allocPrint(arena, "{s}/staging", .{root});
    const emulator_root = try std.fmt.allocPrint(arena, "{s}/library", .{root});

    const emulator = try gpa.create(Emulator);
    defer gpa.destroy(emulator);
    const slots = [_]?[]const u8{ "T1", "T2" };
    emulator.* = try Emulator.init(io, gpa, emulator_root, .{
        .slots = &slots,
        .tape_capacity_bytes = 800 * 1024 * 1024 * 1024,
    });
    defer emulator.deinit();

    const start_ns = nowNs(io);
    var core = try Core.open(io, gpa, .{
        .index_path = index_path,
        .staging_root = staging_root,
        .now_ns = start_ns,
        .tape_backend = emulator.backend(),
        .tape_policy = .{
            .chunk_target_bytes = 1024 * 1024,
            .seal_idle_ns = 0,
            .staging_high_watermark_bytes = std.math.maxInt(u64),
            .staging_low_watermark_bytes = 0,
            .reclaim_dead_percent = 25,
        },
    });
    defer core.close();
    try core.initializeTape("T1", start_ns);

    const names = try arena.alloc([]const u8, files);
    const ids = try arena.alloc(u64, files);
    const payload = try arena.alloc(u8, file_size);
    for (payload, 0..) |*byte, idx| byte.* = @intCast(idx % 251 + 1);

    const t_create = nowNs(io);
    for (0..files) |idx| {
        const name = try std.fmt.allocPrint(arena, "f{d}", .{idx});
        const file = try core.createFile(ROOT_ID, name, 0o644, 0, 0, nowNs(io));
        _ = try core.writeFile(file.id, 0, payload, nowNs(io));
        names[idx] = name;
        ids[idx] = file.id;
    }
    const create_write_ns = elapsedNs(t_create, nowNs(io));

    const t_seal = nowNs(io);
    _ = try core.requestJob(.seal_pressure, null, nowNs(io));
    _ = try core.runPendingJobs(nowNs(io), 1000);
    const seal_ns = elapsedNs(t_seal, nowNs(io));

    const t_recall = nowNs(io);
    const read_buf = try arena.alloc(u8, file_size);
    for (ids) |id| {
        const got = try core.readFile(id, 0, read_buf, nowNs(io));
        if (got != file_size) return error.BenchmarkFailed;
        try core.evictCleanRecall(id);
    }
    const recall_ns = elapsedNs(t_recall, nowNs(io));

    const t_delete = nowNs(io);
    for (names) |name| {
        try core.unlink(ROOT_ID, name, nowNs(io));
    }
    const delete_ns = elapsedNs(t_delete, nowNs(io));

    const total_ns = create_write_ns + seal_ns + recall_ns + delete_ns;
    const total_ms = toMs(total_ns);
    const files_per_sec: u64 = if (total_ns == 0)
        0
    else
        @intCast(@as(u128, files) * 1_000_000_000 / total_ns);

    if (json_mode) {
        const line = try std.fmt.allocPrint(
            arena,
            "{{\"files\":{d},\"file_size_bytes\":{d},\"create_write_ms\":{d},\"seal_ms\":{d},\"recall_ms\":{d},\"delete_ms\":{d},\"total_ms\":{d},\"files_per_sec\":{d}}}\n",
            .{
                files,
                file_size,
                toMs(create_write_ns),
                toMs(seal_ns),
                toMs(recall_ns),
                toMs(delete_ns),
                total_ms,
                files_per_sec,
            },
        );
        try std.Io.File.stdout().writeStreamingAll(io, line);
    } else {
        const line = try std.fmt.allocPrint(
            arena,
            "files={d} file_size_bytes={d} create_write_ms={d} seal_ms={d} recall_ms={d} delete_ms={d} total_ms={d} files_per_sec={d}\n",
            .{
                files,
                file_size,
                toMs(create_write_ns),
                toMs(seal_ns),
                toMs(recall_ns),
                toMs(delete_ns),
                total_ms,
                files_per_sec,
            },
        );
        try std.Io.File.stdout().writeStreamingAll(io, line);
    }
}
