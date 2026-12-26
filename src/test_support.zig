const std = @import("std");
const Core = @import("core.zig").Core;
const Emulator = @import("tape/emulator.zig").Emulator;
const TapePolicy = @import("tape/engine.zig").TapePolicy;

/// Returns an absolute, null-terminated path inside `tmp` named `name`.
/// The caller owns the returned allocation and must free it with `allocator`.
pub fn tmpPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir, name: []const u8) ![:0]u8 {
    var base_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &base_buffer);
    return std.fs.path.joinZ(allocator, &.{ base_buffer[0..base_len], name });
}

/// A temporary directory with a freshly opened `Core` rooted inside it.
pub const TestEnv = struct {
    tmp: std.testing.TmpDir,
    core: Core,

    pub fn init(now_ns: i64) !TestEnv {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        const alloc = std.testing.allocator;
        const index_path = try tmpPath(alloc, &tmp, "index.db");
        defer alloc.free(index_path);
        const staging_root = try tmpPath(alloc, &tmp, "staging");
        defer alloc.free(staging_root);

        const core = try Core.open(std.testing.io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = now_ns,
        });
        return .{ .tmp = tmp, .core = core };
    }

    pub fn deinit(self: *TestEnv) void {
        self.core.close();
        self.tmp.cleanup();
    }
};

/// A temporary directory with an emulated tape library and a `Core` wired to it.
/// The emulator is heap-allocated so its address stays stable for `backend.ctx`.
pub const TapeEnv = struct {
    tmp: std.testing.TmpDir,
    emulator: *Emulator,
    core: Core,

    pub fn init(
        now_ns: i64,
        slots: []const ?[]const u8,
        capacity_bytes: u64,
        policy: TapePolicy,
    ) !TapeEnv {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        const alloc = std.testing.allocator;
        const index_path = try tmpPath(alloc, &tmp, "index.db");
        defer alloc.free(index_path);
        const staging_root = try tmpPath(alloc, &tmp, "staging");
        defer alloc.free(staging_root);
        const library_root = try tmpPath(alloc, &tmp, "library");
        defer alloc.free(library_root);

        const emulator = try alloc.create(Emulator);
        errdefer alloc.destroy(emulator);
        emulator.* = try Emulator.init(std.testing.io, alloc, library_root, .{
            .slots = slots,
            .tape_capacity_bytes = capacity_bytes,
        });
        errdefer emulator.deinit();

        const core = try Core.open(std.testing.io, alloc, .{
            .index_path = index_path,
            .staging_root = staging_root,
            .now_ns = now_ns,
            .tape_backend = emulator.backend(),
            .tape_policy = policy,
        });
        return .{ .tmp = tmp, .emulator = emulator, .core = core };
    }

    pub fn deinit(self: *TapeEnv) void {
        self.core.close();
        self.emulator.deinit();
        std.testing.allocator.destroy(self.emulator);
        self.tmp.cleanup();
    }
};
