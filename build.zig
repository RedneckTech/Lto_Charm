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
