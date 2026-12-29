const std = @import("std");

const hex_digits = "0123456789abcdef";

/// Appends `input` escaped for use inside a JSON string, without surrounding quotes.
pub fn appendEscaped(list: *std.ArrayList(u8), allocator: std.mem.Allocator, input: []const u8) !void {
    for (input) |byte| {
        switch (byte) {
            '"' => try list.appendSlice(allocator, "\\\""),
            '\\' => try list.appendSlice(allocator, "\\\\"),
            '\n' => try list.appendSlice(allocator, "\\n"),
            '\r' => try list.appendSlice(allocator, "\\r"),
            '\t' => try list.appendSlice(allocator, "\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => {
                try list.appendSlice(allocator, "\\u00");
                try list.append(allocator, hex_digits[byte >> 4]);
                try list.append(allocator, hex_digits[byte & 0x0f]);
            },
            else => try list.append(allocator, byte),
        }
    }
}

/// Appends `input` as a JSON string literal (`"..."`) with escapes.
pub fn appendQuoted(list: *std.ArrayList(u8), allocator: std.mem.Allocator, input: []const u8) !void {
    try list.append(allocator, '"');
    try appendEscaped(list, allocator, input);
    try list.append(allocator, '"');
}

/// Returns `input` escaped for use inside a JSON string, without surrounding quotes.
pub fn escape(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(allocator);
    try appendEscaped(&list, allocator, input);
    return try list.toOwnedSlice(allocator);
}

test "appliance json: escapes quotes backslashes and control bytes" {
    const alloc = std.testing.allocator;
    const input = "a\"b\\c\nd\te\x01f";

    const escaped = try escape(alloc, input);
    defer alloc.free(escaped);
    try std.testing.expectEqualStrings("a\\\"b\\\\c\\nd\\te\\u0001f", escaped);

    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(alloc);
    try appendQuoted(&list, alloc, input);
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\\te\\u0001f\"", list.items);

    const utf8 = "é";
    const escaped_utf8 = try escape(alloc, utf8);
    defer alloc.free(escaped_utf8);
    try std.testing.expectEqualStrings("é", escaped_utf8);
}
