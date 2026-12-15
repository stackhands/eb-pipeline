const std = @import("std");
const zon = @import("build.zig.zon");

/// Build the Zig binaries of `eb-pipeline` as static musl executables on top
/// of `zig-common`, coexisting with Cargo during the staged migration
/// (`stackhands-w054`).
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .default_target = .{ .abi = .musl, .cpu_model = .baseline } });
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const commit = b.option([]const u8, "commit", "Commit the binary is built from") orelse "unknown";
    const strip = b.option(bool, "strip", "Leave out debug info (default: on for release builds)") orelse (optimize != .debug);

    const options = b.addOptions();
    options.addOption([]const u8, "version", zon.version);
    options.addOption([]const u8, "commit", commit);
    const build_options_mod = options.createModule();

    const common = b.dependency("zig_common", .{ .target = target, .optimize = optimize });
    const zig_common_mod = common.module("zig_common");

    const shared_mod = b.createModule(.{
        .root_source_file = b.path("zig/common.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "build_options", .module = build_options_mod },
        },
    });

    // Phase 1: `eb-cvmfs` (+ `cvmfs_archive`).
    const cvmfs_archive_mod = b.createModule(.{
        .root_source_file = b.path("zig/cvmfs_archive.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "eb_common", .module = shared_mod },
        },
    });

    const cvmfs_mod = b.createModule(.{
        .root_source_file = b.path("zig/eb_cvmfs.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "eb_common", .module = shared_mod },
            .{ .name = "cvmfs_archive", .module = cvmfs_archive_mod },
        },
    });
    cvmfs_mod.addAnonymousImport("eb_cvmfs_help", .{
        .root_source_file = b.path("src/bin/eb-cvmfs-help.txt"),
    });
    const cvmfs_exe = b.addExecutable(.{
        .name = "eb-cvmfs",
        .root_module = cvmfs_mod,
        .linkage = .static,
    });
    b.installArtifact(cvmfs_exe);

    const test_step = b.step("test", "Run Zig unit tests for eb-pipeline modules");
    for ([_]*std.Build.Module{ shared_mod, cvmfs_archive_mod, cvmfs_mod }) |m| {
        const unit = b.addTest(.{ .root_module = m });
        test_step.dependOn(&b.addRunArtifact(unit).step);
    }
}
