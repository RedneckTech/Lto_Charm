const std = @import("std");
const c = @import("sqlite_c");

test "sqlite: vendored library version is 3.46.1" {
    try std.testing.expectEqualStrings("3.46.1", std.mem.span(c.sqlite3_libversion()));
}
