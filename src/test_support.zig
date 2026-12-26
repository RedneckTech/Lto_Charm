const std = @import("std");

/// Returns an absolute, null-terminated path inside `tmp` named `name`.
/// The caller owns the returned allocation and must free it with `allocator`.
pub fn tmpPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir, name: []const u8) ![:0]u8 {
    var base_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &base_buffer);
    return std.fs.path.joinZ(allocator, &.{ base_buffer[0..base_len], name });
}
