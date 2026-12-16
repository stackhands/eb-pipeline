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

    // Phase 2: `classify`, `eb-admin-report`, `eb-junit`, `eb-shard-weights`.
    const classify_mod = b.createModule(.{
        .root_source_file = b.path("zig/classify.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "eb_common", .module = shared_mod },
        },
    });

    const admin_report_mod = b.createModule(.{
        .root_source_file = b.path("zig/eb_admin_report.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "eb_common", .module = shared_mod },
            .{ .name = "classify", .module = classify_mod },
        },
    });
    admin_report_mod.addAnonymousImport("eb_admin_report_help", .{
        .root_source_file = b.path("src/bin/eb-admin-report-help.txt"),
    });
    b.installArtifact(b.addExecutable(.{
        .name = "eb-admin-report",
        .root_module = admin_report_mod,
        .linkage = .static,
    }));

    const junit_mod = b.createModule(.{
        .root_source_file = b.path("zig/eb_junit.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "eb_common", .module = shared_mod },
        },
    });
    junit_mod.addAnonymousImport("eb_junit_help", .{
        .root_source_file = b.path("src/bin/eb-junit-help.txt"),
    });
    b.installArtifact(b.addExecutable(.{
        .name = "eb-junit",
        .root_module = junit_mod,
        .linkage = .static,
    }));

    const shard_weights_mod = b.createModule(.{
        .root_source_file = b.path("zig/eb_shard_weights.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "eb_common", .module = shared_mod },
        },
    });
    shard_weights_mod.addAnonymousImport("eb_shard_weights_help", .{
        .root_source_file = b.path("src/bin/eb-shard-weights-help.txt"),
    });
    b.installArtifact(b.addExecutable(.{
        .name = "eb-shard-weights",
        .root_module = shard_weights_mod,
        .linkage = .static,
    }));

    // Phase 3B: `list`, `easystack`, `eb-test-map`, `eb-retry-list`.
    const list_mod = b.createModule(.{
        .root_source_file = b.path("zig/list.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });

    const easystack_mod = b.createModule(.{
        .root_source_file = b.path("zig/easystack.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "eb_common", .module = shared_mod },
            .{ .name = "list", .module = list_mod },
        },
    });

    const test_map_mod = b.createModule(.{
        .root_source_file = b.path("zig/eb_test_map.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "eb_common", .module = shared_mod },
            .{ .name = "list", .module = list_mod },
            .{ .name = "easystack", .module = easystack_mod },
        },
    });
    test_map_mod.addAnonymousImport("eb_test_map_help", .{
        .root_source_file = b.path("src/bin/eb-test-map-help.txt"),
    });
    b.installArtifact(b.addExecutable(.{
        .name = "eb-test-map",
        .root_module = test_map_mod,
        .linkage = .static,
    }));

    const retry_list_mod = b.createModule(.{
        .root_source_file = b.path("zig/eb_retry_list.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "eb_common", .module = shared_mod },
            .{ .name = "list", .module = list_mod },
            .{ .name = "easystack", .module = easystack_mod },
            .{ .name = "classify", .module = classify_mod },
        },
    });
    retry_list_mod.addAnonymousImport("eb_retry_list_help", .{
        .root_source_file = b.path("src/bin/eb-retry-list-help.txt"),
    });
    b.installArtifact(b.addExecutable(.{
        .name = "eb-retry-list",
        .root_module = retry_list_mod,
        .linkage = .static,
    }));

    // Phase 4A: `eb-pipeline` core driver with native Zig library wrappers
    // (`__rebuild-dispatch`, `__job-dir`, `__module-exec`, `__env0`, `__inventory-emit`).
    const pipeline_mod = b.createModule(.{
        .root_source_file = b.path("zig/eb_pipeline.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "eb_common", .module = shared_mod },
            .{ .name = "list", .module = list_mod },
            .{ .name = "easystack", .module = easystack_mod },
            .{ .name = "classify", .module = classify_mod },
        },
    });
    pipeline_mod.addAnonymousImport("template_workstation", .{
        .root_source_file = b.path("templates/workstation.toml"),
    });
    pipeline_mod.addAnonymousImport("template_small_cluster", .{
        .root_source_file = b.path("templates/small-cluster.toml"),
    });
    pipeline_mod.addAnonymousImport("template_eessi_site", .{
        .root_source_file = b.path("templates/eessi-site.toml"),
    });
    b.installArtifact(b.addExecutable(.{
        .name = "eb-pipeline",
        .root_module = pipeline_mod,
        .linkage = .static,
    }));

    const test_step = b.step("test", "Run Zig unit tests for eb-pipeline modules");
    for ([_]*std.Build.Module{
        shared_mod,
        cvmfs_archive_mod,
        cvmfs_mod,
        classify_mod,
        admin_report_mod,
        junit_mod,
        shard_weights_mod,
        list_mod,
        easystack_mod,
        test_map_mod,
        retry_list_mod,
        pipeline_mod,
    }) |m| {
        const unit = b.addTest(.{ .root_module = m });
        test_step.dependOn(&b.addRunArtifact(unit).step);
    }
}
