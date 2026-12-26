const std = @import("std");

pub const types = @import("types.zig");
pub const Index = @import("index.zig").Index;
pub const Staging = @import("staging.zig").Staging;

test "scaffold: root module compiles" {
    try std.testing.expect(true);
}

test {
    _ = @import("sqlite.zig");
    _ = @import("index.zig");
    _ = @import("staging.zig");
}
