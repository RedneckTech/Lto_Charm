const std = @import("std");

fn configureSqlite(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) void {
    mod.addIncludePath(b.path("vendor/sqlite"));
    mod.addCSourceFile(.{
        .file = b.path("vendor/sqlite/sqlite3.c"),
        .flags = &.{
            "-DSQLITE_THREADSAFE=1",
            "-DSQLITE_OMIT_LOAD_EXTENSION=1",
            "-DSQLITE_DQS=0",
        },
    });

    const sqlite_c = b.addTranslateC(.{
        .root_source_file = b.path("vendor/sqlite/sqlite3.h"),
        .target = target,
        .optimize = optimize,
    });
    sqlite_c.addIncludePath(b.path("vendor/sqlite"));
    sqlite_c.defineCMacroRaw("SQLITE_THREADSAFE=1");
    sqlite_c.defineCMacroRaw("SQLITE_OMIT_LOAD_EXTENSION=1");
    sqlite_c.defineCMacroRaw("SQLITE_DQS=0");
    mod.addImport("sqlite_c", sqlite_c.createModule());
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("lto_charm", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    configureSqlite(b, mod, target, optimize);

    const mod_tests = b.addTest(.{ .root_module = mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);

    const install_test_bin = b.addInstallFileWithDir(mod_tests.getEmittedBin(), .bin, "ltocharm-tests");
    const test_bin_step = b.step("test-bin", "Build the test binary at zig-out/bin/ltocharm-tests");
    test_bin_step.dependOn(&install_test_bin.step);

    const FilteredTest = struct {
        name: []const u8,
        description: []const u8,
        filters: []const []const u8,
    };
    const filtered_tests = [_]FilteredTest{
        .{
            .name = "test-integrity",
            .description = "Run storage integrity and recovery tests",
            .filters = &.{
                "seal ",
                "seal:",
                "recall:",
                "reclaimCandidates",
                "reclaim with",
                "same-tape reclaim",
                "reclaim errors",
                "reclaim packing",
                "recoverReclaiming",
                "reclaims dead",
                "engine:",
                "format:",
                "jobs:",
                "core: Phase 1B",
                "core: reopen",
                "core: namespace",
                "core: runMaintenance",
                "core: read archived",
                "core: write and truncate",
                "staging:",
                "unlink:",
                "promoteArchivedForEdit",
                "open handles",
                "hard links",
                "rename:",
                "truncate:",
                "file I/O:",
                "emulator: persistence",
                "emulator: records round-trip",
                "emulator: capacity",
                "fuse file ops: archived read recall",
                "scsi backend: Core seal",
            },
        },
        .{
            .name = "test-fault",
            .description = "Run simulated tape and drive failure tests",
            .filters = &.{
                "fail",
                "fails",
                "failure",
                "corrupt",
                "missing",
                "missing tape",
                "no usable tape",
                "TapeMissing",
                "ChecksumMismatch",
                "injected",
                "drive-empty",
                "barcode mismatch",
                "errors restore",
                "error mapping",
                "capacity counts payload",
                "load, unload",
                "recover",
                "restore",
            },
        },
        .{
            .name = "test-migration",
            .description = "Run database migration and compatibility tests",
            .filters = &.{
                "migrates",
                "migrat",
                "schema v2",
                "schema v3",
                "index:",
                "sqlite:",
                "reopen preserves",
                "rejects newer schema",
            },
        },
    };
    for (filtered_tests) |ft| {
        const filtered = b.addTest(.{
            .name = ft.name,
            .root_module = mod,
            .filters = ft.filters,
        });
        const run_filtered = b.addRunArtifact(filtered);
        const step = b.step(ft.name, ft.description);
        step.dependOn(&run_filtered.step);
    }

    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/perf.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    configureSqlite(b, bench_mod, target, optimize);
    const bench_exe = b.addExecutable(.{
        .name = "ltocharm-bench",
        .root_module = bench_mod,
    });
    const install_bench = b.addInstallArtifact(bench_exe, .{});
    const bench_step = b.step("bench", "Build the performance benchmark binary at zig-out/bin/ltocharm-bench");
    bench_step.dependOn(&install_bench.step);

    const daemon_mod = b.createModule(.{
        .root_source_file = b.path("src/ltocharmd.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    configureSqlite(b, daemon_mod, target, optimize);
    const daemon_exe = b.addExecutable(.{
        .name = "ltocharmd",
        .root_module = daemon_mod,
    });
    b.installArtifact(daemon_exe);

    const cli_mod = b.createModule(.{
        .root_source_file = b.path("src/ltocharm.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    configureSqlite(b, cli_mod, target, optimize);
    const cli_exe = b.addExecutable(.{
        .name = "ltocharm",
        .root_module = cli_mod,
    });
    b.installArtifact(cli_exe);
}
