const std = @import("std");
const zon = @import("build.zig.zon");

fn addListingTlc(
    b: *std.Build,
    step: *std.Build.Step,
    jar: []const u8,
    model: []const u8,
    config: []const u8,
    metadir: []const u8,
    exit_code: u8,
    violation: []const u8,
) void {
    const run = b.addSystemCommand(&.{
        "java",
        "-XX:+UseParallelGC",
        "-cp",
        jar,
        "tlc2.TLC",
        "-workers",
        "1",
        "-nowarning",
        "-noGenerateSpecTE",
        "-metadir",
        metadir,
        "-config",
        config,
        model,
    });
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    if (exit_code != 0) run.expectExitCode(exit_code);
    if (violation.len != 0) run.expectStdOutMatch(violation);
    step.dependOn(&run.step);
}

fn addListingLean(b: *std.Build, step: *std.Build.Step, install: *std.Build.Step, file: []const u8, broken: bool) void {
    const run = b.addSystemCommand(&.{ "lean", file });
    run.setCwd(b.path("formal"));
    run.has_side_effects = true;
    run.step.dependOn(install);
    if (broken) {
        run.expectExitCode(1);
        run.expectStdOutMatch("Tactic `rfl` failed");
    }
    step.dependOn(&run.step);
}

/// Build the seven executables of `eb-pipeline` on top of `zig-common`
/// (static musl by default, or dynamic glibc when targeting `*-gnu*` for
/// NSS user/group lookup), install shell completions and the section 1 man
/// page, and expose `zig build test` and `zig build docs`.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .default_target = .{ .abi = .musl, .cpu_model = .baseline } });
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const commit = b.option([]const u8, "commit", "Commit the binary is built from") orelse "unknown";
    const strip = b.option(bool, "strip", "Leave out debug info (default: on for release builds)") orelse (optimize != .debug);
    const is_gnu = target.result.abi.isGnu();
    const linkage: std.builtin.LinkMode = if (is_gnu) .dynamic else .static;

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

    // `eb-cvmfs` (+ `cvmfs_archive`).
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
        .root_source_file = b.path("zig/help/eb-cvmfs-help.txt"),
    });
    const cvmfs_exe = b.addExecutable(.{
        .name = "eb-cvmfs",
        .root_module = cvmfs_mod,
        .linkage = linkage,
    });
    if (is_gnu) cvmfs_exe.root_module.link_libc = true;
    b.installArtifact(cvmfs_exe);

    // `classify`, `eb-admin-report`, `eb-junit`, `eb-shard-weights`.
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
        .root_source_file = b.path("zig/help/eb-admin-report-help.txt"),
    });
    const admin_report_exe = b.addExecutable(.{
        .name = "eb-admin-report",
        .root_module = admin_report_mod,
        .linkage = linkage,
    });
    if (is_gnu) admin_report_exe.root_module.link_libc = true;
    b.installArtifact(admin_report_exe);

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
        .root_source_file = b.path("zig/help/eb-junit-help.txt"),
    });
    const junit_exe = b.addExecutable(.{
        .name = "eb-junit",
        .root_module = junit_mod,
        .linkage = linkage,
    });
    if (is_gnu) junit_exe.root_module.link_libc = true;
    b.installArtifact(junit_exe);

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
        .root_source_file = b.path("zig/help/eb-shard-weights-help.txt"),
    });
    const shard_weights_exe = b.addExecutable(.{
        .name = "eb-shard-weights",
        .root_module = shard_weights_mod,
        .linkage = linkage,
    });
    if (is_gnu) shard_weights_exe.root_module.link_libc = true;
    b.installArtifact(shard_weights_exe);

    // `list`, `easystack`, `eb-test-map`, `eb-retry-list`.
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
        .root_source_file = b.path("zig/help/eb-test-map-help.txt"),
    });
    const test_map_exe = b.addExecutable(.{
        .name = "eb-test-map",
        .root_module = test_map_mod,
        .linkage = linkage,
    });
    if (is_gnu) test_map_exe.root_module.link_libc = true;
    b.installArtifact(test_map_exe);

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
        .root_source_file = b.path("zig/help/eb-retry-list-help.txt"),
    });
    const retry_list_exe = b.addExecutable(.{
        .name = "eb-retry-list",
        .root_module = retry_list_mod,
        .linkage = linkage,
    });
    if (is_gnu) retry_list_exe.root_module.link_libc = true;
    b.installArtifact(retry_list_exe);

    // `eb-pipeline` driver with native zig-common wrappers.
    const pipeline_mod = b.createModule(.{
        .root_source_file = b.path("zig/eb_pipeline.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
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
    const pipeline_exe = b.addExecutable(.{
        .name = "eb-pipeline",
        .root_module = pipeline_mod,
        .linkage = linkage,
    });
    b.installArtifact(pipeline_exe);

    b.installFile("share/completions/eb-pipeline.bash", "share/completions/eb-pipeline.bash");
    b.installFile("share/completions/_eb-pipeline", "share/completions/_eb-pipeline");
    b.installFile("share/completions/eb-pipeline.fish", "share/completions/eb-pipeline.fish");
    b.installFile("share/man/eb-pipeline.1", "share/man/man1/eb-pipeline.1");

    const doc_exe = b.addExecutable(.{
        .name = "eb-pipeline",
        .root_module = pipeline_mod,
    });
    const docs = b.addInstallDirectory(.{
        .source_dir = doc_exe.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    b.step("docs", "Generate the API reference").dependOn(&docs.step);

    const formal = b.step("formal", "Check the Lean 4 proofs and the Temporal Logic of Actions models in formal/");
    // elan installs the toolchain pinned in formal/lean-toolchain on the first lean call.
    // Every Lean run waits for that call, so no two Lean runs install that toolchain at once.
    const lean_install = b.addSystemCommand(&.{ "lean", "--version" });
    lean_install.setCwd(b.path("formal"));
    lean_install.has_side_effects = true;
    formal.dependOn(&lean_install.step);
    // Run inside formal/ so elan reads formal/lean-toolchain.
    const lean_run = b.addSystemCommand(&.{ "lean", "SummaryRange.lean" });
    lean_run.setCwd(b.path("formal"));
    lean_run.has_side_effects = true;
    lean_run.step.dependOn(&lean_install.step);
    formal.dependOn(&lean_run.step);
    addListingLean(b, formal, &lean_install.step, "StampType.lean", false);
    addListingLean(b, formal, &lean_install.step, "LeanInstall.lean", false);
    for ([_][]const u8{
        "broken/DirStays.lean",
        "broken/FileLeaves.lean",
        "broken/LinkLeaves.lean",
        "broken/StatFails.lean",
        "broken/UnknownStat.lean",
        "broken/LeanInstallPending.lean",
        "broken/LeanInstallRunning.lean",
        "broken/LeanInstallFailed.lean",
        "broken/LeanInstallOk.lean",
    }) |file| addListingLean(b, formal, &lean_install.step, file, true);
    const tla_jar = b.option([]const u8, "tla2tools", "Path to tla2tools.jar") orelse "tla2tools.jar";
    const tla_run = b.addSystemCommand(&.{
        "java",     "-cp",                    tla_jar,                  "tlc2.TLC",
        "-workers", "1",                      "-metadir",               ".zig-cache/tlc-summary",
        "-config",  "formal/SummaryLink.cfg", "formal/SummaryLink.tla",
    });
    tla_run.setCwd(b.path("."));
    tla_run.has_side_effects = true;
    formal.dependOn(&tla_run.step);
    addListingTlc(b, formal, tla_jar, "formal/StampType.tla", "formal/StampType.cfg", ".zig-cache/tlc-listing", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/StampType.tla", "formal/StampType-broken-dir.cfg", ".zig-cache/tlc-listing-dir", 12, "Invariant ListedDirectoryStays is violated");
    addListingTlc(b, formal, tla_jar, "formal/StampType.tla", "formal/StampType-broken-other.cfg", ".zig-cache/tlc-listing-other", 12, "Invariant ListedOtherLeaves is violated");
    addListingTlc(b, formal, tla_jar, "formal/StampType.tla", "formal/StampType-broken-stat.cfg", ".zig-cache/tlc-listing-stat", 12, "Invariant KnownTypeIsNotStated is violated");
    addListingTlc(b, formal, tla_jar, "formal/StampType.tla", "formal/StampType-broken-unknown.cfg", ".zig-cache/tlc-listing-unknown", 12, "Invariant UnknownUsesStat is violated");
    addListingTlc(b, formal, tla_jar, "formal/StampType.tla", "formal/StampType-broken-fail.cfg", ".zig-cache/tlc-listing-fail", 12, "Invariant UnknownUsesStat is violated");
    addListingTlc(b, formal, tla_jar, "formal/LeanInstall.tla", "formal/LeanInstall.cfg", ".zig-cache/tlc-lean-install", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/LeanInstall.tla", "formal/LeanInstall-broken-parallel.cfg", ".zig-cache/tlc-lean-install-parallel", 12, "Invariant ProofsWaitForInstall is violated");
    addListingTlc(b, formal, tla_jar, "formal/LeanInstall.tla", "formal/LeanInstall-broken-failed.cfg", ".zig-cache/tlc-lean-install-failed", 12, "Invariant FailedInstallHoldsProofs is violated");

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
