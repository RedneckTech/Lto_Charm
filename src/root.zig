const std = @import("std");

test "scaffold: root module compiles" {
    try std.testing.expect(true);
}

test {
    _ = @import("sqlite.zig");
}
