const std = @import("std");

pub const LibraryModel = enum { tl2000, ts3100, storeever_1_8_g2 };

pub const IoElementKind = enum { io_station, mailslot };

pub const LibraryProfile = struct {
    model: LibraryModel,
    display_name: []const u8,
    max_storage_slots: u16,
    has_io_element: bool,
    io_element_kind: IoElementKind,
};

pub const tl2000: LibraryProfile = .{
    .model = .tl2000,
    .display_name = "Dell PowerVault TL2000",
    .max_storage_slots = 23,
    .has_io_element = true,
    .io_element_kind = .io_station,
};

pub const ts3100: LibraryProfile = .{
    .model = .ts3100,
    .display_name = "IBM TS3100",
    .max_storage_slots = 22,
    .has_io_element = true,
    .io_element_kind = .io_station,
};

pub const storeever_1_8_g2: LibraryProfile = .{
    .model = .storeever_1_8_g2,
    .display_name = "HPE StoreEver 1/8 G2",
    .max_storage_slots = 8,
    .has_io_element = true,
    .io_element_kind = .mailslot,
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn detectLibrary(vendor: []const u8, product: []const u8) error{UnsupportedLibrary}!LibraryProfile {
    if (containsIgnoreCase(product, "TL2000") or containsIgnoreCase(product, "PV-TL2000")) {
        return tl2000;
    }
    if (containsIgnoreCase(product, "3573-TL")) {
        if (containsIgnoreCase(vendor, "DELL")) return tl2000;
        return ts3100;
    }
    if ((containsIgnoreCase(vendor, "HP") or containsIgnoreCase(vendor, "HPE")) and
        (containsIgnoreCase(product, "1X8 G2") or containsIgnoreCase(product, "1/8 G2")))
    {
        return storeever_1_8_g2;
    }
    return error.UnsupportedLibrary;
}

pub const DriveGeneration = enum { lto3, lto4 };

pub const DriveProfile = struct {
    generation: DriveGeneration,
    native_capacity_bytes: u64,
};

pub fn nativeCapacity(generation: DriveGeneration) u64 {
    return switch (generation) {
        .lto3 => 400_000_000_000,
        .lto4 => 800_000_000_000,
    };
}

pub fn detectDrive(vendor: []const u8, product: []const u8) error{UnsupportedDrive}!DriveProfile {
    _ = vendor;
    const lto4_markers = [_][]const u8{
        "TD4",
        "LTO-4",
        "LTO4",
        "ULTRIUM 4",
        "ULTRIUM-4",
        "1760",
    };
    for (lto4_markers) |marker| {
        if (containsIgnoreCase(product, marker)) {
            return .{ .generation = .lto4, .native_capacity_bytes = nativeCapacity(.lto4) };
        }
    }

    const lto3_markers = [_][]const u8{
        "TD3",
        "LTO-3",
        "LTO3",
        "ULTRIUM 3",
        "ULTRIUM-3",
        "920",
    };
    for (lto3_markers) |marker| {
        if (containsIgnoreCase(product, marker)) {
            return .{ .generation = .lto3, .native_capacity_bytes = nativeCapacity(.lto3) };
        }
    }

    return error.UnsupportedDrive;
}

test "scsi profile: detects supported libraries and drive generations" {
    const ts = try detectLibrary("IBM", "3573-TL");
    try std.testing.expectEqual(LibraryModel.ts3100, ts.model);
    try std.testing.expectEqual(@as(u16, 22), ts.max_storage_slots);
    try std.testing.expectEqual(IoElementKind.io_station, ts.io_element_kind);
    try std.testing.expect(ts.has_io_element);

    const tl = try detectLibrary("DELL", "PV-TL2000");
    try std.testing.expectEqual(LibraryModel.tl2000, tl.model);
    try std.testing.expectEqual(@as(u16, 23), tl.max_storage_slots);

    const dell_ts = try detectLibrary("DELL", "3573-TL");
    try std.testing.expectEqual(LibraryModel.tl2000, dell_ts.model);

    const hp = try detectLibrary("HP", "1x8 G2 AUTOLDR");
    try std.testing.expectEqual(LibraryModel.storeever_1_8_g2, hp.model);
    try std.testing.expectEqual(@as(u16, 8), hp.max_storage_slots);
    try std.testing.expectEqual(IoElementKind.mailslot, hp.io_element_kind);

    const hpe = try detectLibrary("HPE", "1/8 G2");
    try std.testing.expectEqual(LibraryModel.storeever_1_8_g2, hpe.model);

    const ibm3 = try detectDrive("IBM", "ULTRIUM-TD3");
    try std.testing.expectEqual(DriveGeneration.lto3, ibm3.generation);
    try std.testing.expectEqual(@as(u64, 400_000_000_000), ibm3.native_capacity_bytes);

    const ibm4 = try detectDrive("IBM", "ULTRIUM-TD4");
    try std.testing.expectEqual(DriveGeneration.lto4, ibm4.generation);
    try std.testing.expectEqual(@as(u64, 800_000_000_000), ibm4.native_capacity_bytes);

    const hp920 = try detectDrive("HP", "Ultrium 920");
    try std.testing.expectEqual(DriveGeneration.lto3, hp920.generation);

    const hp1760 = try detectDrive("HP", "Ultrium 1760");
    try std.testing.expectEqual(DriveGeneration.lto4, hp1760.generation);
}

test "scsi profile: rejects unsupported library and drive models" {
    try std.testing.expectError(error.UnsupportedLibrary, detectLibrary("ACME", "BOX"));
    try std.testing.expectError(error.UnsupportedLibrary, detectLibrary("HPE", "MSL G3 Series"));
    try std.testing.expectError(error.UnsupportedDrive, detectDrive("IBM", "ULTRIUM-TD2"));
    try std.testing.expectError(error.UnsupportedDrive, detectDrive("ACME", "DRIVE"));
}
