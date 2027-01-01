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

fn addDecideLean(b: *std.Build, step: *std.Build.Step, install: *std.Build.Step, file: []const u8) void {
    const run = b.addSystemCommand(&.{ "lean", file });
    run.setCwd(b.path("formal"));
    run.has_side_effects = true;
    run.step.dependOn(install);
    run.expectExitCode(1);
    run.expectStdOutMatch("Tactic `decide` proved");
    step.dependOn(&run.step);
}

fn fuzzModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, build_options_mod: *std.Build.Module) *std.Build.Module {
    const common = b.dependency("zig_common", .{ .target = target, .optimize = optimize });
    const zig_common_mod = common.module("zig_common");
    const shared_mod = b.createModule(.{
        .root_source_file = b.path("zig/common.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "build_options", .module = build_options_mod },
        },
    });
    const list_mod = b.createModule(.{
        .root_source_file = b.path("zig/list.zig"),
        .target = target,
        .optimize = optimize,
    });
    const easystack_mod = b.createModule(.{
        .root_source_file = b.path("zig/easystack.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "eb_common", .module = shared_mod },
            .{ .name = "list", .module = list_mod },
        },
    });
    const archive_mod = b.createModule(.{
        .root_source_file = b.path("zig/cvmfs_archive.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "eb_common", .module = shared_mod },
        },
    });
    return b.createModule(.{
        .root_source_file = b.path("zig/fuzz_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "eb_common", .module = shared_mod },
            .{ .name = "list", .module = list_mod },
            .{ .name = "easystack", .module = easystack_mod },
            .{ .name = "cvmfs_archive", .module = archive_mod },
        },
    });
}

fn lockedFuzzModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, build_options_mod: *std.Build.Module) *std.Build.Module {
    const common = b.dependency("zig_common", .{ .target = target, .optimize = optimize });
    const zig_common_mod = common.module("zig_common");
    const shared_mod = b.createModule(.{
        .root_source_file = b.path("zig/common.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "build_options", .module = build_options_mod },
        },
    });
    const list_mod = b.createModule(.{
        .root_source_file = b.path("zig/list.zig"),
        .target = target,
        .optimize = optimize,
    });
    const easystack_mod = b.createModule(.{
        .root_source_file = b.path("zig/easystack.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "eb_common", .module = shared_mod },
            .{ .name = "list", .module = list_mod },
        },
    });
    return b.createModule(.{
        .root_source_file = b.path("zig/fuzz_locked.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "eb_common", .module = shared_mod },
            .{ .name = "list", .module = list_mod },
            .{ .name = "easystack", .module = easystack_mod },
        },
    });
}

fn durationsFuzzModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, build_options_mod: *std.Build.Module) *std.Build.Module {
    const common = b.dependency("zig_common", .{ .target = target, .optimize = optimize });
    const zig_common_mod = common.module("zig_common");
    const shared_mod = b.createModule(.{
        .root_source_file = b.path("zig/common.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "build_options", .module = build_options_mod },
        },
    });
    const list_mod = b.createModule(.{
        .root_source_file = b.path("zig/list.zig"),
        .target = target,
        .optimize = optimize,
    });
    const easystack_mod = b.createModule(.{
        .root_source_file = b.path("zig/easystack.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "eb_common", .module = shared_mod },
            .{ .name = "list", .module = list_mod },
        },
    });
    return b.createModule(.{
        .root_source_file = b.path("zig/fuzz_durations.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "eb_common", .module = shared_mod },
            .{ .name = "list", .module = list_mod },
            .{ .name = "easystack", .module = easystack_mod },
        },
    });
}

fn envDiffFuzzModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, build_options_mod: *std.Build.Module) *std.Build.Module {
    const common = b.dependency("zig_common", .{ .target = target, .optimize = optimize });
    const zig_common_mod = common.module("zig_common");
    const shared_mod = b.createModule(.{
        .root_source_file = b.path("zig/common.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "build_options", .module = build_options_mod },
        },
    });
    const list_mod = b.createModule(.{
        .root_source_file = b.path("zig/list.zig"),
        .target = target,
        .optimize = optimize,
    });
    const easystack_mod = b.createModule(.{
        .root_source_file = b.path("zig/easystack.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "eb_common", .module = shared_mod },
            .{ .name = "list", .module = list_mod },
        },
    });
    return b.createModule(.{
        .root_source_file = b.path("zig/fuzz_env_diff.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "eb_common", .module = shared_mod },
            .{ .name = "list", .module = list_mod },
            .{ .name = "easystack", .module = easystack_mod },
        },
    });
}

fn elfFuzzModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, build_options_mod: *std.Build.Module) *std.Build.Module {
    const common = b.dependency("zig_common", .{ .target = target, .optimize = optimize });
    const zig_common_mod = common.module("zig_common");
    const shared_mod = b.createModule(.{
        .root_source_file = b.path("zig/common.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "build_options", .module = build_options_mod },
        },
    });
    return b.createModule(.{
        .root_source_file = b.path("zig/fuzz_elf.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zig_common", .module = zig_common_mod },
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "eb_common", .module = shared_mod },
        },
    });
}

fn siteApprovalFuzzModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("zig/fuzz_site_approval.zig"),
        .target = target,
        .optimize = optimize,
    });
}

// FuzzInputs imports ComparatorChallenges.Model.
// `lake lean` builds that import. Plain `lean` does not search the package.
fn addLakeLean(b: *std.Build, step: *std.Build.Step, install: *std.Build.Step, file: []const u8) void {
    const run = b.addSystemCommand(&.{ "lake", "lean", file });
    run.setCwd(b.path("formal"));
    run.has_side_effects = true;
    run.step.dependOn(install);
    run.expectExitCode(0);
    step.dependOn(&run.step);
}

/// Make every run that `step` starts, directly or through another named
/// step, wait for `gate`.
fn gateRuns(step: *std.Build.Step, gate: *std.Build.Step) void {
    for (step.dependencies.items) |dep| {
        if (dep == gate) continue;
        switch (dep.tag) {
            .top_level => gateRuns(dep, gate),
            .run => dep.dependOn(gate),
            else => {},
        }
    }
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
    pipeline_mod.addAnonymousImport("lock_owner_hook", .{
        .root_source_file = b.path("share/hooks/eb_lock_owner.py"),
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

    const smoke_name = "integration-smoke";
    const smoke_mod = b.createModule(.{
        .root_source_file = b.path("examples/integration-smoke.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    const smoke_exe = b.addExecutable(.{
        .name = smoke_name,
        .root_module = smoke_mod,
        .linkage = linkage,
    });
    const smoke_install = b.addInstallArtifact(smoke_exe, .{});
    b.step("smoke", "Build the integration smoke of the published stackhands tools").dependOn(&smoke_install.step);
    const smoke_assets_mod = b.createModule(.{
        .root_source_file = b.path("zig/integration_smoke_assets.zig"),
        .target = target,
        .optimize = optimize,
    });
    const smoke_reexec_mod = b.createModule(.{
        .root_source_file = b.path("zig/integration_smoke_reexec.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "smoke", .module = smoke_mod },
        },
    });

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
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/SummaryRangeModel.lean");
    addLakeLean(b, formal, &lean_install.step, "SummaryRange.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/SummaryRange.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/StampTypeModel.lean");
    addLakeLean(b, formal, &lean_install.step, "StampType.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/StampType.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/LeanInstallModel.lean");
    addLakeLean(b, formal, &lean_install.step, "LeanInstall.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/LeanInstall.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/CheckOrderModel.lean");
    addLakeLean(b, formal, &lean_install.step, "CheckOrder.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/CheckOrder.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/ResultDurationModel.lean");
    addLakeLean(b, formal, &lean_install.step, "ResultDuration.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/ResultDuration.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/LockOpenModel.lean");
    addLakeLean(b, formal, &lean_install.step, "LockOpen.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/LockOpen.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/RunPullModel.lean");
    addLakeLean(b, formal, &lean_install.step, "RunPull.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/RunPull.lean");
    for ([_][]const u8{
        "RunPull-broken-needs-plan.lean",
        "RunPull-broken-cpu.lean",
        "RunPull-broken-agent.lean",
        "RunPull-broken-plain.lean",
        "RunPull-broken-reported.lean",
        "RunPull-broken-elsewhere.lean",
        "RunPull-broken-failed.lean",
        "RunPull-broken-cores.lean",
        "RunPull-broken-slurm-cores.lean",
        "RunPull-broken-slurm-mem.lean",
        "RunPull-broken-mem.lean",
        "RunPull-broken-floor.lean",
        "RunPull-broken-limit.lean",
        "RunPull-broken-zero-mem.lean",
        "RunPull-broken-worker.lean",
        "RunPull-broken-footprint.lean",
        "RunPull-broken-mask.lean",
    }) |file| {
        const lean_pull = b.addSystemCommand(&.{ "lean", file });
        lean_pull.setCwd(b.path("formal"));
        lean_pull.has_side_effects = true;
        lean_pull.step.dependOn(&lean_install.step);
        lean_pull.expectExitCode(1);
        lean_pull.expectStdOutMatch("Tactic `decide` proved");
        formal.dependOn(&lean_pull.step);
    }
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/RunDefaultPullModel.lean");
    addLakeLean(b, formal, &lean_install.step, "RunDefaultPull.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/RunDefaultPull.lean");
    addDecideLean(b, formal, &lean_install.step, "RunDefaultPull-broken-static.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/ResumePreviewModel.lean");
    addLakeLean(b, formal, &lean_install.step, "ResumePreview.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/ResumePreviewSetup.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/ResumePreviewOutcome.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/WorkerStatusModel.lean");
    addLakeLean(b, formal, &lean_install.step, "WorkerStatus.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/WorkerStatus.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/WorkerLinesModel.lean");
    addLakeLean(b, formal, &lean_install.step, "WorkerLines.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/WorkerLines.lean");
    for ([_][]const u8{
        "WorkerStatus-broken-launch.lean",
        "WorkerStatus-broken-repeat.lean",
        "WorkerStatus-broken-early.lean",
        "WorkerStatus-broken-started.lean",
        "WorkerStatus-broken-unqueued.lean",
        "WorkerStatus-broken-queued.lean",
        "WorkerStatus-broken-worker.lean",
        "WorkerStatus-broken-local.lean",
        "WorkerStatus-broken-interval.lean",
        "WorkerStatus-broken-first.lean",
        "WorkerStatus-broken-quiet.lean",
        "WorkerStatus-broken-second.lean",
        "WorkerStatus-broken-scan.lean",
        "WorkerStatus-broken-keep.lean",
        "WorkerLines-broken-clock.lean",
        "WorkerLines-broken-anchor.lean",
        "WorkerLines-broken-wraps.lean",
        "WorkerLines-broken-scan.lean",
        "WorkerLines-broken-queued.lean",
        "WorkerLines-broken-slice.lean",
        "WorkerLines-broken-job.lean",
        "WorkerLines-broken-bare.lean",
        "WorkerLines-broken-id.lean",
    }) |file| {
        const lean_worker = b.addSystemCommand(&.{ "lean", file });
        lean_worker.setCwd(b.path("formal"));
        lean_worker.has_side_effects = true;
        lean_worker.step.dependOn(&lean_install.step);
        lean_worker.expectExitCode(1);
        lean_worker.expectStdOutMatch("Tactic `decide` proved");
        formal.dependOn(&lean_worker.step);
    }
    const lean_order_signal = b.addSystemCommand(&.{ "lean", "CheckOrder-broken-signal.lean" });
    lean_order_signal.setCwd(b.path("formal"));
    lean_order_signal.has_side_effects = true;
    lean_order_signal.step.dependOn(&lean_install.step);
    lean_order_signal.expectExitCode(1);
    lean_order_signal.expectStdOutMatch("Tactic `decide` proved");
    formal.dependOn(&lean_order_signal.step);
    const lean_order_usage = b.addSystemCommand(&.{ "lean", "CheckOrder-broken-usage.lean" });
    lean_order_usage.setCwd(b.path("formal"));
    lean_order_usage.has_side_effects = true;
    lean_order_usage.step.dependOn(&lean_install.step);
    lean_order_usage.expectExitCode(1);
    lean_order_usage.expectStdOutMatch("Tactic `decide` proved");
    formal.dependOn(&lean_order_usage.step);
    const lean_order_term = b.addSystemCommand(&.{ "lean", "CheckOrder-broken-term.lean" });
    lean_order_term.setCwd(b.path("formal"));
    lean_order_term.has_side_effects = true;
    lean_order_term.step.dependOn(&lean_install.step);
    lean_order_term.expectExitCode(1);
    lean_order_term.expectStdOutMatch("Tactic `decide` proved");
    formal.dependOn(&lean_order_term.step);
    const lean_order_failure = b.addSystemCommand(&.{ "lean", "CheckOrder-broken-failure.lean" });
    lean_order_failure.setCwd(b.path("formal"));
    lean_order_failure.has_side_effects = true;
    lean_order_failure.step.dependOn(&lean_install.step);
    lean_order_failure.expectExitCode(1);
    lean_order_failure.expectStdOutMatch("Tactic `decide` proved");
    formal.dependOn(&lean_order_failure.step);
    const lean_order_refusal = b.addSystemCommand(&.{ "lean", "CheckOrder-broken-refusal.lean" });
    lean_order_refusal.setCwd(b.path("formal"));
    lean_order_refusal.has_side_effects = true;
    lean_order_refusal.step.dependOn(&lean_install.step);
    lean_order_refusal.expectExitCode(1);
    lean_order_refusal.expectStdOutMatch("Tactic `decide` proved");
    formal.dependOn(&lean_order_refusal.step);
    const lean_order_examples = b.addSystemCommand(&.{ "lean", "CheckOrder-broken-examples.lean" });
    lean_order_examples.setCwd(b.path("formal"));
    lean_order_examples.has_side_effects = true;
    lean_order_examples.step.dependOn(&lean_install.step);
    lean_order_examples.expectExitCode(1);
    lean_order_examples.expectStdOutMatch("Tactic `decide` proved");
    formal.dependOn(&lean_order_examples.step);
    const lean_duration_limit = b.addSystemCommand(&.{ "lean", "ResultDuration-broken-limit.lean" });
    lean_duration_limit.setCwd(b.path("formal"));
    lean_duration_limit.has_side_effects = true;
    lean_duration_limit.step.dependOn(&lean_install.step);
    lean_duration_limit.expectExitCode(1);
    lean_duration_limit.expectStdOutMatch("Tactic `decide` proved");
    formal.dependOn(&lean_duration_limit.step);
    const lean_duration_finite = b.addSystemCommand(&.{ "lean", "ResultDuration-broken-finite.lean" });
    lean_duration_finite.setCwd(b.path("formal"));
    lean_duration_finite.has_side_effects = true;
    lean_duration_finite.step.dependOn(&lean_install.step);
    lean_duration_finite.expectExitCode(1);
    lean_duration_finite.expectStdOutMatch("Tactic `decide` proved");
    formal.dependOn(&lean_duration_finite.step);
    const lean_duration_sign = b.addSystemCommand(&.{ "lean", "ResultDuration-broken-sign.lean" });
    lean_duration_sign.setCwd(b.path("formal"));
    lean_duration_sign.has_side_effects = true;
    lean_duration_sign.step.dependOn(&lean_install.step);
    lean_duration_sign.expectExitCode(1);
    lean_duration_sign.expectStdOutMatch("Tactic `decide` proved");
    formal.dependOn(&lean_duration_sign.step);
    const lean_duration_refuse = b.addSystemCommand(&.{ "lean", "ResultDuration-broken-refuse.lean" });
    lean_duration_refuse.setCwd(b.path("formal"));
    lean_duration_refuse.has_side_effects = true;
    lean_duration_refuse.step.dependOn(&lean_install.step);
    lean_duration_refuse.expectExitCode(1);
    lean_duration_refuse.expectStdOutMatch("Tactic `decide` proved");
    formal.dependOn(&lean_duration_refuse.step);
    const lean_duration_above = b.addSystemCommand(&.{ "lean", "ResultDuration-broken-above.lean" });
    lean_duration_above.setCwd(b.path("formal"));
    lean_duration_above.has_side_effects = true;
    lean_duration_above.step.dependOn(&lean_install.step);
    lean_duration_above.expectExitCode(1);
    lean_duration_above.expectStdOutMatch("Tactic `decide` proved");
    formal.dependOn(&lean_duration_above.step);
    const lean_duration_exact = b.addSystemCommand(&.{ "lean", "ResultDuration-broken-exact.lean" });
    lean_duration_exact.setCwd(b.path("formal"));
    lean_duration_exact.has_side_effects = true;
    lean_duration_exact.step.dependOn(&lean_install.step);
    lean_duration_exact.expectExitCode(1);
    lean_duration_exact.expectStdOutMatch("Tactic `decide` proved");
    formal.dependOn(&lean_duration_exact.step);
    const lean_duration_below = b.addSystemCommand(&.{ "lean", "ResultDuration-broken-below.lean" });
    lean_duration_below.setCwd(b.path("formal"));
    lean_duration_below.has_side_effects = true;
    lean_duration_below.step.dependOn(&lean_install.step);
    lean_duration_below.expectExitCode(1);
    lean_duration_below.expectStdOutMatch("Tactic `decide` proved");
    formal.dependOn(&lean_duration_below.step);
    const lean_lock_wait = b.addSystemCommand(&.{ "lean", "LockOpen-broken-wait.lean" });
    lean_lock_wait.setCwd(b.path("formal"));
    lean_lock_wait.has_side_effects = true;
    lean_lock_wait.step.dependOn(&lean_install.step);
    lean_lock_wait.expectExitCode(1);
    lean_lock_wait.expectStdOutMatch("Tactic `decide` proved");
    formal.dependOn(&lean_lock_wait.step);
    const lean_lock_fifo = b.addSystemCommand(&.{ "lean", "LockOpen-broken-fifo.lean" });
    lean_lock_fifo.setCwd(b.path("formal"));
    lean_lock_fifo.has_side_effects = true;
    lean_lock_fifo.step.dependOn(&lean_install.step);
    lean_lock_fifo.expectExitCode(1);
    lean_lock_fifo.expectStdOutMatch("Tactic `decide` proved");
    formal.dependOn(&lean_lock_fifo.step);
    const lean_lock_other = b.addSystemCommand(&.{ "lean", "LockOpen-broken-other.lean" });
    lean_lock_other.setCwd(b.path("formal"));
    lean_lock_other.has_side_effects = true;
    lean_lock_other.step.dependOn(&lean_install.step);
    lean_lock_other.expectExitCode(1);
    lean_lock_other.expectStdOutMatch("Tactic `decide` proved");
    formal.dependOn(&lean_lock_other.step);
    const lean_lock_regular = b.addSystemCommand(&.{ "lean", "LockOpen-broken-regular.lean" });
    lean_lock_regular.setCwd(b.path("formal"));
    lean_lock_regular.has_side_effects = true;
    lean_lock_regular.step.dependOn(&lean_install.step);
    lean_lock_regular.expectExitCode(1);
    lean_lock_regular.expectStdOutMatch("Tactic `decide` proved");
    formal.dependOn(&lean_lock_regular.step);
    const lean_lock_absent = b.addSystemCommand(&.{ "lean", "LockOpen-broken-absent.lean" });
    lean_lock_absent.setCwd(b.path("formal"));
    lean_lock_absent.has_side_effects = true;
    lean_lock_absent.step.dependOn(&lean_install.step);
    lean_lock_absent.expectExitCode(1);
    lean_lock_absent.expectStdOutMatch("Tactic `decide` proved");
    formal.dependOn(&lean_lock_absent.step);
    for ([_][]const u8{
        "LockOpen-broken-enxio.lean",
        "LockOpen-broken-opened.lean",
        "LockOpen-broken-opened-wait.lean",
        "LockOpen-broken-symlink.lean",
        "LockOpen-broken-dir.lean",
        "LockOpen-broken-socket.lean",
        "LockOpen-broken-socket-open.lean",
        "LockOpen-broken-device.lean",
        "LockOpen-broken-path.lean",
        "LockOpen-broken-nocreat.lean",
        "LockOpen-broken-nonblock.lean",
        "LockOpen-broken-nofollow.lean",
        "LockOpen-broken-cloexec.lean",
        "LockOpen-broken-numbers.lean",
        "LockOpen-broken-join.lean",
    }) |file| {
        const lean_lock = b.addSystemCommand(&.{ "lean", file });
        lean_lock.setCwd(b.path("formal"));
        lean_lock.has_side_effects = true;
        lean_lock.step.dependOn(&lean_install.step);
        lean_lock.expectExitCode(1);
        lean_lock.expectStdOutMatch("Tactic `decide` proved");
        formal.dependOn(&lean_lock.step);
    }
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
        "ResumePreview-broken-mode.lean",
        "ResumePreview-broken-fresh.lean",
        "ResumePreview-broken-prior.lean",
        "ResumePreview-broken-build.lean",
        "ResumePreview-broken-skip.lean",
        "ResumePreview-broken-rebuild.lean",
        "ResumePreview-broken-stamp.lean",
        "ResumePreview-broken-live-stamp.lean",
        "ResumePreview-broken-scope-preview.lean",
        "ResumePreview-broken-scope-live.lean",
        "ResumePreview-broken-shard-preview.lean",
        "ResumePreview-broken-shard-live.lean",
        "ResumePreview-broken-oom.lean",
        "ResumePreview-broken-job.lean",
    }) |file| addListingLean(b, formal, &lean_install.step, file, true);
    for ([_][]const u8{
        "ResumePreview-broken-exit-codes.lean",
        "ResumePreview-broken-no-fetch.lean",
        "ResumePreview-broken-no-build.lean",
        "ResumePreview-broken-no-write.lean",
        "ResumePreview-broken-enabled.lean",
        "ResumePreview-broken-digest.lean",
        "ResumePreview-broken-word-skip.lean",
        "ResumePreview-broken-word-rebuild.lean",
        "ResumePreview-broken-versions.lean",
        "ResumePreview-broken-attest.lean",
        "ResumePreview-broken-fresh-run.lean",
        "ResumePreview-broken-live-digest.lean",
        "ResumePreview-broken-live-build.lean",
        "ResumePreview-broken-run-summary.lean",
        "ResumePreview-broken-live-summary.lean",
        "ResumePreview-broken-plain-summary.lean",
        "ResumePreview-broken-suffixed-run.lean",
        "ResumePreview-broken-count.lean",
    }) |file| addDecideLean(b, formal, &lean_install.step, file);
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/StatusLinesModel.lean");
    addLakeLean(b, formal, &lean_install.step, "StatusLines.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/StatusLines.lean");
    for ([_][]const u8{
        "StatusLines-broken-success.lean",
        "StatusLines-broken-other.lean",
        "StatusLines-broken-order.lean",
        "StatusLines-broken-plain.lean",
        "StatusLines-broken-unreadable.lean",
        "StatusLines-broken-json-doc.lean",
        "StatusLines-broken-json-lines.lean",
        "StatusLines-broken-json-keep.lean",
        "StatusLines-broken-problem.lean",
        "StatusLines-broken-selection.lean",
        "StatusLines-broken-target.lean",
    }) |file| addDecideLean(b, formal, &lean_install.step, file);
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/StatusLineCountModel.lean");
    addLakeLean(b, formal, &lean_install.step, "StatusLineCount.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/StatusLineCount.lean");
    for ([_][]const u8{
        "StatusLineCount-broken-lines.lean",
        "StatusLineCount-broken-flag.lean",
        "StatusLineCount-broken-unreadable.lean",
        "StatusLineCount-broken-success.lean",
        "StatusLineCount-broken-other.lean",
        "StatusLineCount-broken-partition.lean",
        "StatusLineCount-broken-bound.lean",
    }) |file| addDecideLean(b, formal, &lean_install.step, file);
    addListingLean(b, formal, &lean_install.step, "StatusLineCount-broken-json.lean", true);
    // StatusLineCount-broken-all.lean fails in omega, so this step does not use addListingLean.
    const lean_count_all = b.addSystemCommand(&.{ "lean", "StatusLineCount-broken-all.lean" });
    lean_count_all.setCwd(b.path("formal"));
    lean_count_all.has_side_effects = true;
    lean_count_all.step.dependOn(&lean_install.step);
    lean_count_all.expectExitCode(1);
    lean_count_all.expectStdOutMatch("omega could not prove the goal");
    formal.dependOn(&lean_count_all.step);
    const tla_jar = b.option([]const u8, "tla2tools", "Path to tla2tools.jar") orelse "tla2tools.jar";
    addListingTlc(b, formal, tla_jar, "formal/VerifiedSourceCache.tla", "formal/VerifiedSourceCache.cfg", ".zig-cache/tlc-source-cache", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/VerifiedSourceCache.tla", "formal/VerifiedSourceCache-broken-verify.cfg", ".zig-cache/tlc-source-cache-broken", 12, "Invariant SafeConsume is violated");
    const tla_run = b.addSystemCommand(&.{
        "java",                   "-cp",     tla_jar,                  "tlc2.TLC",
        "-workers",               "1",       "-noGenerateSpecTE",      "-metadir",
        ".zig-cache/tlc-summary", "-config", "formal/SummaryLink.cfg", "formal/SummaryLink.tla",
    });
    tla_run.setCwd(b.path("."));
    tla_run.has_side_effects = true;
    formal.dependOn(&tla_run.step);
    addListingTlc(b, formal, tla_jar, "formal/RunPull.tla", "formal/RunPull.cfg", ".zig-cache/tlc-run-pull", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/RunPull.tla", "formal/RunPull-broken-needs-plan.cfg", ".zig-cache/tlc-run-pull-needs-plan", 12, "Invariant PullNeedsShardPlan is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunPull.tla", "formal/RunPull-broken-cpu.cfg", ".zig-cache/tlc-run-pull-cpu", 12, "Invariant CpuPrerequisitesRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunPull.tla", "formal/RunPull-broken-agent.cfg", ".zig-cache/tlc-run-pull-agent", 12, "Invariant OneKindOfNodeIsPulled is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunPull.tla", "formal/RunPull-broken-plain.cfg", ".zig-cache/tlc-run-pull-plain", 12, "Invariant WithoutPullUnitsStay is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunPull.tla", "formal/RunPull-broken-reported.cfg", ".zig-cache/tlc-run-pull-reported", 12, "Invariant ReportedLineIsFinalized is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunPull.tla", "formal/RunPull-broken-elsewhere.cfg", ".zig-cache/tlc-run-pull-elsewhere", 12, "Invariant UnreportedCleanAgentIsElsewhere is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunPull.tla", "formal/RunPull-broken-failed.cfg", ".zig-cache/tlc-run-pull-failed", 12, "Invariant UnreportedFailedAgentNamesAgent is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunPull.tla", "formal/RunPull-broken-cores.cfg", ".zig-cache/tlc-run-pull-cores", 12, "Invariant GivenCoresAreKept is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunPull.tla", "formal/RunPull-broken-slurm-cores.cfg", ".zig-cache/tlc-run-pull-slurm-cores", 12, "Invariant SlurmCoresFillAbsentCores is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunPull.tla", "formal/RunPull-broken-slurm-mem.cfg", ".zig-cache/tlc-run-pull-slurm-mem", 12, "Invariant SlurmMemoryFillsAbsentMemory is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunPull.tla", "formal/RunPull-broken-mem.cfg", ".zig-cache/tlc-run-pull-mem", 12, "Invariant GivenMemoryIsKept is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunPull.tla", "formal/RunPull-broken-floor.cfg", ".zig-cache/tlc-run-pull-floor", 12, "Invariant AbsentCoresAtLeastOne is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunPull.tla", "formal/RunPull-broken-limit.cfg", ".zig-cache/tlc-run-pull-limit", 12, "Invariant AbsentCoresFitLimit is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunPull.tla", "formal/RunPull-broken-zero-mem.cfg", ".zig-cache/tlc-run-pull-zero-mem", 12, "Invariant ExplicitZeroMemoryIsKept is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunPull.tla", "formal/RunPull-broken-worker.cfg", ".zig-cache/tlc-run-pull-worker", 12, "Invariant RewrittenRunIdIsRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunPull.tla", "formal/RunPull-broken-footprint.cfg", ".zig-cache/tlc-run-pull-footprint", 12, "Invariant PulledFootprintIsTheSum is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunPull.tla", "formal/RunPull-broken-mask.cfg", ".zig-cache/tlc-run-pull-mask", 12, "Invariant FullAffinityMaskIsCounted is violated");
    addListingTlc(b, formal, tla_jar, "formal/WorkerStatus.tla", "formal/WorkerStatus.cfg", ".zig-cache/tlc-worker-status", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/WorkerStatus.tla", "formal/WorkerStatus-broken-launch.cfg", ".zig-cache/tlc-worker-status-launch", 12, "Invariant LaunchLineOnlyForLiveSlurm is violated");
    addListingTlc(b, formal, tla_jar, "formal/WorkerStatus.tla", "formal/WorkerStatus-broken-repeat.cfg", ".zig-cache/tlc-worker-status-repeat", 12, "Invariant ReminderRepeatsQueuedAllocation is violated");
    addListingTlc(b, formal, tla_jar, "formal/WorkerStatus.tla", "formal/WorkerStatus-broken-early.cfg", ".zig-cache/tlc-worker-status-early", 12, "Invariant ReminderWaitsFifteenMinutes is violated");
    addListingTlc(b, formal, tla_jar, "formal/WorkerStatus.tla", "formal/WorkerStatus-broken-started.cfg", ".zig-cache/tlc-worker-status-started", 13, "Action property StartedWorkerEndsReminders is violated");
    addListingTlc(b, formal, tla_jar, "formal/WorkerStatus.tla", "formal/WorkerStatus-broken-unqueued.cfg", ".zig-cache/tlc-worker-status-unqueued", 12, "Invariant UnqueuedAllocationHasNoReminder is violated");
    addListingTlc(b, formal, tla_jar, "formal/WorkerStatus.tla", "formal/WorkerStatus-broken-queued.cfg", ".zig-cache/tlc-worker-status-queued", 12, "Invariant QueuedAllocationIsReported is violated");
    addListingTlc(b, formal, tla_jar, "formal/WorkerStatus.tla", "formal/WorkerStatus-broken-worker.cfg", ".zig-cache/tlc-worker-status-worker", 12, "Invariant StartedWorkerIsReported is violated");
    addListingTlc(b, formal, tla_jar, "formal/WorkerStatus.tla", "formal/WorkerStatus-broken-local.cfg", ".zig-cache/tlc-worker-status-local", 12, "Invariant LocalRunKeepsItsConsole is violated");
    addListingTlc(b, formal, tla_jar, "formal/WorkerStatus.tla", "formal/WorkerStatus-broken-scan.cfg", ".zig-cache/tlc-worker-status-scan", 13, "Action property ScanBeforeReminder is violated");
    addListingTlc(b, formal, tla_jar, "formal/WorkerScan.tla", "formal/WorkerScan.cfg", ".zig-cache/tlc-worker-scan", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/WorkerScan.tla", "formal/WorkerScan-broken-before.cfg", ".zig-cache/tlc-worker-scan-before", 12, "Invariant StartLineSuppressesReminder is violated");
    addListingTlc(b, formal, tla_jar, "formal/WorkerScan.tla", "formal/WorkerScan-broken-never.cfg", ".zig-cache/tlc-worker-scan-never", 12, "Invariant DueQueuedLineIsReminded is violated");
    addListingTlc(b, formal, tla_jar, "formal/WorkerQueued.tla", "formal/WorkerQueued.cfg", ".zig-cache/tlc-worker-queued", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/WorkerQueued.tla", "formal/WorkerQueued-broken-unguarded.cfg", ".zig-cache/tlc-worker-queued-unguarded", 12, "Invariant QueuedLineIsSafe is violated");
    addListingTlc(b, formal, tla_jar, "formal/WorkerQueued.tla", "formal/WorkerQueued-broken-drop.cfg", ".zig-cache/tlc-worker-queued-drop", 12, "Invariant QueuedJobIsKept is violated");
    addListingTlc(b, formal, tla_jar, "formal/WorkerQueued.tla", "formal/WorkerQueued-broken-empty.cfg", ".zig-cache/tlc-worker-queued-empty", 12, "Invariant EmptyQueuedLineIsIgnored is violated");
    addListingTlc(b, formal, tla_jar, "formal/WorkerQueuedId.tla", "formal/WorkerQueuedId.cfg", ".zig-cache/tlc-worker-queued-id", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/WorkerQueuedId.tla", "formal/WorkerQueuedId-broken-unguarded.cfg", ".zig-cache/tlc-worker-queued-id-unguarded", 12, "Invariant QueuedSliceIsSafe is violated");
    addListingTlc(b, formal, tla_jar, "formal/WorkerQueuedId.tla", "formal/WorkerQueuedId-broken-drop.cfg", ".zig-cache/tlc-worker-queued-id-drop", 12, "Invariant ValidJobIsKept is violated");
    addListingTlc(b, formal, tla_jar, "formal/WorkerQueuedId.tla", "formal/WorkerQueuedId-broken-accept.cfg", ".zig-cache/tlc-worker-queued-id-accept", 12, "Invariant InvalidJobIsDropped is violated");
    addListingTlc(b, formal, tla_jar, "formal/StampType.tla", "formal/StampType.cfg", ".zig-cache/tlc-listing", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/StampType.tla", "formal/StampType-broken-dir.cfg", ".zig-cache/tlc-listing-dir", 12, "Invariant ListedDirectoryStays is violated");
    addListingTlc(b, formal, tla_jar, "formal/StampType.tla", "formal/StampType-broken-other.cfg", ".zig-cache/tlc-listing-other", 12, "Invariant ListedOtherLeaves is violated");
    addListingTlc(b, formal, tla_jar, "formal/StampType.tla", "formal/StampType-broken-stat.cfg", ".zig-cache/tlc-listing-stat", 12, "Invariant KnownTypeIsNotStated is violated");
    addListingTlc(b, formal, tla_jar, "formal/StampType.tla", "formal/StampType-broken-unknown.cfg", ".zig-cache/tlc-listing-unknown", 12, "Invariant UnknownUsesStat is violated");
    addListingTlc(b, formal, tla_jar, "formal/StampType.tla", "formal/StampType-broken-fail.cfg", ".zig-cache/tlc-listing-fail", 12, "Invariant UnknownUsesStat is violated");
    addListingTlc(b, formal, tla_jar, "formal/LeanInstall.tla", "formal/LeanInstall.cfg", ".zig-cache/tlc-lean-install", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/LeanInstall.tla", "formal/LeanInstall-broken-parallel.cfg", ".zig-cache/tlc-lean-install-parallel", 12, "Invariant ProofsWaitForInstall is violated");
    addListingTlc(b, formal, tla_jar, "formal/LeanInstall.tla", "formal/LeanInstall-broken-failed.cfg", ".zig-cache/tlc-lean-install-failed", 12, "Invariant FailedInstallHoldsProofs is violated");
    addListingTlc(b, formal, tla_jar, "formal/CheckOrder.tla", "formal/CheckOrder.cfg", ".zig-cache/tlc-check-order", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/CheckOrder.tla", "formal/CheckOrder-ranks.cfg", ".zig-cache/tlc-check-order-ranks", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/CheckOrder.tla", "formal/CheckOrder-usage.cfg", ".zig-cache/tlc-check-order-usage", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/CheckOrder.tla", "formal/CheckOrder-broken-signal.cfg", ".zig-cache/tlc-check-order-broken-signal", 12, "Invariant ResultIsExpected is violated");
    addListingTlc(b, formal, tla_jar, "formal/CheckOrder.tla", "formal/CheckOrder-broken-usage.cfg", ".zig-cache/tlc-check-order-broken-usage", 12, "Invariant ResultIsExpected is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResultDuration.tla", "formal/ResultDuration.cfg", ".zig-cache/tlc-result-duration", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/ResultDuration.tla", "formal/ResultDuration-broken-limit.cfg", ".zig-cache/tlc-result-duration-limit", 12, "Invariant SummaryKeeps is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResultDuration.tla", "formal/ResultDuration-broken-finite.cfg", ".zig-cache/tlc-result-duration-finite", 12, "Invariant SummaryKeeps is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResultDuration.tla", "formal/ResultDuration-broken-sign.cfg", ".zig-cache/tlc-result-duration-sign", 12, "Invariant SummaryKeeps is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResultDuration.tla", "formal/ResultDuration-broken-refuse.cfg", ".zig-cache/tlc-result-duration-refuse", 12, "Invariant SummaryKeeps is violated");
    addListingTlc(b, formal, tla_jar, "formal/LockOpen.tla", "formal/LockOpen.cfg", ".zig-cache/tlc-lock-open", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/LockOpen.tla", "formal/LockOpen-enxio.cfg", ".zig-cache/tlc-lock-open-enxio", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/LockOpen.tla", "formal/LockOpen-path.cfg", ".zig-cache/tlc-lock-open-path", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/LockOpen.tla", "formal/LockOpen-nocreat.cfg", ".zig-cache/tlc-lock-open-nocreat", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/LockOpen.tla", "formal/LockOpen-broken-wait.cfg", ".zig-cache/tlc-lock-open-wait", 12, "Invariant FifoLockReturns is violated");
    addListingTlc(b, formal, tla_jar, "formal/LockOpen.tla", "formal/LockOpen-broken-other.cfg", ".zig-cache/tlc-lock-open-other", 12, "Invariant OtherLockIsRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/LockOpen.tla", "formal/LockOpen-broken-regular.cfg", ".zig-cache/tlc-lock-open-regular", 12, "Invariant RegularLockIsTaken is violated");
    addListingTlc(b, formal, tla_jar, "formal/LockOpen.tla", "formal/LockOpen-broken-symlink.cfg", ".zig-cache/tlc-lock-open-symlink", 12, "Invariant SymlinkIsNotFollowed is violated");
    addListingTlc(b, formal, tla_jar, "formal/LockOpen.tla", "formal/LockOpen-broken-nofollow.cfg", ".zig-cache/tlc-lock-open-nofollow", 12, "Invariant NofollowIsForced is violated");
    addListingTlc(b, formal, tla_jar, "formal/LockOpen.tla", "formal/LockOpen-broken-nonblock.cfg", ".zig-cache/tlc-lock-open-nonblock", 12, "Invariant NonblockIsForced is violated");
    addListingTlc(b, formal, tla_jar, "formal/LockOpen.tla", "formal/LockOpen-broken-cloexec.cfg", ".zig-cache/tlc-lock-open-cloexec", 12, "Invariant CloexecIsForced is violated");
    addListingTlc(b, formal, tla_jar, "formal/LockOpen.tla", "formal/LockOpen-broken-dir.cfg", ".zig-cache/tlc-lock-open-dir", 12, "Invariant DirectoryIsDir is violated");
    addListingTlc(b, formal, tla_jar, "formal/LockOpen.tla", "formal/LockOpen-broken-socket.cfg", ".zig-cache/tlc-lock-open-socket", 12, "Invariant SocketIsRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/LockOpen.tla", "formal/LockOpen-broken-device.cfg", ".zig-cache/tlc-lock-open-device", 12, "Invariant DeviceIsRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/LockOpen.tla", "formal/LockOpen-broken-opened.cfg", ".zig-cache/tlc-lock-open-opened", 12, "Invariant OpenedFifoIsRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/LockOpen.tla", "formal/LockOpen-broken-opened-wait.cfg", ".zig-cache/tlc-lock-open-opened-wait", 12, "Invariant OpenedFifoDoesNotWait is violated");
    addListingTlc(b, formal, tla_jar, "formal/LockOpen.tla", "formal/LockOpen-broken-replace.cfg", ".zig-cache/tlc-lock-open-replace", 12, "Invariant IdleFifoIsRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/LockOpen.tla", "formal/LockOpen-broken-path.cfg", ".zig-cache/tlc-lock-open-path-taken", 12, "Invariant PathOpenIsNotALock is violated");
    addListingTlc(b, formal, tla_jar, "formal/LockOpen.tla", "formal/LockOpen-broken-nocreat.cfg", ".zig-cache/tlc-lock-open-nocreat-taken", 12, "Invariant AbsentWithoutCreate is violated");
    addListingTlc(b, formal, tla_jar, "formal/LockOpen.tla", "formal/LockOpen-broken-join.cfg", ".zig-cache/tlc-lock-open-join", 12, "Invariant FifoPeerStays is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreview.tla", "formal/ResumePreview.cfg", ".zig-cache/tlc-resume-preview", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreview.tla", "formal/ResumePreview-broken-build.cfg", ".zig-cache/tlc-resume-preview-build", 12, "Invariant PreviewStartsNoBuild is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreview.tla", "formal/ResumePreview-broken-identity.cfg", ".zig-cache/tlc-resume-preview-identity", 12, "Invariant PreviewRunsIdentity is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreview.tla", "formal/ResumePreview-broken-log.cfg", ".zig-cache/tlc-resume-preview-log", 12, "Invariant PreviewLogIsSeparate is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreview.tla", "formal/ResumePreview-broken-live-log.cfg", ".zig-cache/tlc-resume-preview-live-log", 12, "Invariant LiveLogStays is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreview.tla", "formal/ResumePreview-broken-fresh.cfg", ".zig-cache/tlc-resume-preview-fresh", 12, "Invariant FreshDryStartsNothing is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreview.tla", "formal/ResumePreview-broken-fetch.cfg", ".zig-cache/tlc-resume-preview-fetch", 12, "Invariant PreviewStartsNoFetch is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreview.tla", "formal/ResumePreview-broken-write.cfg", ".zig-cache/tlc-resume-preview-write", 12, "Invariant PreviewWritesNothing is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreview.tla", "formal/ResumePreview-broken-shard.cfg", ".zig-cache/tlc-resume-preview-shard", 12, "Invariant PreviewShardIsSeparate is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreview.tla", "formal/ResumePreview-broken-live-shard.cfg", ".zig-cache/tlc-resume-preview-live-shard", 12, "Invariant LiveShardStays is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreview.tla", "formal/ResumePreview-broken-mismatch.cfg", ".zig-cache/tlc-resume-preview-mismatch", 12, "Invariant MismatchStops is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreview.tla", "formal/ResumePreview-broken-words.cfg", ".zig-cache/tlc-resume-preview-words", 12, "Invariant PreviewMatchPrints is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreview.tla", "formal/ResumePreview-broken-planner.cfg", ".zig-cache/tlc-resume-preview-planner", 12, "Invariant PreviewMatchRunsPlanner is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreview.tla", "formal/ResumePreview-broken-blocked.cfg", ".zig-cache/tlc-resume-preview-blocked", 12, "Invariant ResumeDisabledStops is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreview.tla", "formal/ResumePreview-broken-prior.cfg", ".zig-cache/tlc-resume-preview-prior", 12, "Invariant ResumeReadsPrior is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreview.tla", "formal/ResumePreview-broken-oom.cfg", ".zig-cache/tlc-resume-preview-oom", 12, "Invariant PreviewStartsNoOom is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreview.tla", "formal/ResumePreview-broken-job.cfg", ".zig-cache/tlc-resume-preview-job", 12, "Invariant PreviewSkipsJobGate is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreview.tla", "formal/ResumePreview-broken-collide.cfg", ".zig-cache/tlc-resume-preview-collide", 12, "Invariant PreviewShardAvoidsSuffixedRun is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreviewCount.tla", "formal/ResumePreviewCount.cfg", ".zig-cache/tlc-resume-preview-count", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreviewCount.tla", "formal/ResumePreviewCount-broken-sum.cfg", ".zig-cache/tlc-resume-preview-count-sum", 12, "Invariant LinesMatchUnits is violated");
    addListingTlc(b, formal, tla_jar, "formal/ResumePreviewCount.tla", "formal/ResumePreviewCount-broken-agree.cfg", ".zig-cache/tlc-resume-preview-count-agree", 12, "Invariant FinishedAgrees is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLines.tla", "formal/StatusLines.cfg", ".zig-cache/tlc-status-lines", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/StatusLines.tla", "formal/StatusLines-broken-success.cfg", ".zig-cache/tlc-status-lines-success", 12, "Invariant SuccessIsOmitted is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLines.tla", "formal/StatusLines-broken-unfinished.cfg", ".zig-cache/tlc-status-lines-unfinished", 12, "Invariant UnfinishedIsListed is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLines.tla", "formal/StatusLines-broken-unreadable.cfg", ".zig-cache/tlc-status-lines-unreadable", 12, "Invariant UnreadableHasNoLines is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLines.tla", "formal/StatusLines-broken-run.cfg", ".zig-cache/tlc-status-lines-run", 12, "Invariant RunBeforeTarget is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLines.tla", "formal/StatusLines-broken-order.cfg", ".zig-cache/tlc-status-lines-order", 12, "Invariant TargetBeforeLines is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLines.tla", "formal/StatusLines-broken-plain.cfg", ".zig-cache/tlc-status-lines-plain", 12, "Invariant PlainOmitsLines is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLines.tla", "formal/StatusLines-broken-json.cfg", ".zig-cache/tlc-status-lines-json", 12, "Invariant JsonStaysDocument is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLineCount.tla", "formal/StatusLineCount.cfg", ".zig-cache/tlc-status-line-count", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/StatusLineCount.tla", "formal/StatusLineCount-broken-success.cfg", ".zig-cache/tlc-status-line-count-success", 12, "Invariant LinesMatchUnfinished is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLineCount.tla", "formal/StatusLineCount-broken-other.cfg", ".zig-cache/tlc-status-line-count-other", 12, "Invariant LinesMatchUnfinished is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLineCount.tla", "formal/StatusLineCount-broken-lie.cfg", ".zig-cache/tlc-status-line-count-lie", 12, "Invariant LinesMatchUnfinished is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLineCount.tla", "formal/StatusLineCount-broken-hidden.cfg", ".zig-cache/tlc-status-line-count-hidden", 12, "Invariant NoLinesWithoutFlag is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLineCount.tla", "formal/StatusLineCount-broken-unreadable.cfg", ".zig-cache/tlc-status-line-count-unreadable", 12, "Invariant NoLinesWhenUnreadable is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLineCount.tla", "formal/StatusLineCount-broken-json.cfg", ".zig-cache/tlc-status-line-count-json", 12, "Invariant TextMatchesJson is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLineCount.tla", "formal/StatusLineCount-broken-partition.cfg", ".zig-cache/tlc-status-line-count-partition", 12, "Invariant Partition is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLineOrder.tla", "formal/StatusLineOrder.cfg", ".zig-cache/tlc-status-line-order", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/StatusLineOrder.tla", "formal/StatusLineOrder-broken-success.cfg", ".zig-cache/tlc-status-line-order-success", 12, "Invariant SuccessStaysOut is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLineOrder.tla", "formal/StatusLineOrder-broken-failed.cfg", ".zig-cache/tlc-status-line-order-failed", 12, "Invariant UnfinishedPresent is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLineOrder.tla", "formal/StatusLineOrder-broken-order.cfg", ".zig-cache/tlc-status-line-order-order", 12, "Invariant SummaryOrder is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLineOrder.tla", "formal/StatusLineOrder-broken-off.cfg", ".zig-cache/tlc-status-line-order-off", 12, "Invariant QuietWithoutLines is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLineOrder.tla", "formal/StatusLineOrder-broken-error.cfg", ".zig-cache/tlc-status-line-order-error", 12, "Invariant ErrorOmitsPackages is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLineOrder.tla", "formal/StatusLineOrder-broken-target.cfg", ".zig-cache/tlc-status-line-order-target", 12, "Invariant TargetPrecedesPackage is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLineOrder.tla", "formal/StatusLineOrder-broken-run.cfg", ".zig-cache/tlc-status-line-order-run", 12, "Invariant RunLineStays is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusLineOrder.tla", "formal/StatusLineOrder-broken-errline.cfg", ".zig-cache/tlc-status-line-order-errline", 12, "Invariant ErrorLineStays is violated");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/StatusCompareModel.lean");
    addLakeLean(b, formal, &lean_install.step, "StatusCompare.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/StatusCompare.lean");
    addDecideLean(b, formal, &lean_install.step, "StatusCompare-broken-self.lean");
    addDecideLean(b, formal, &lean_install.step, "StatusCompare-broken-newest.lean");
    addDecideLean(b, formal, &lean_install.step, "StatusCompare-broken-flags.lean");
    addDecideLean(b, formal, &lean_install.step, "StatusCompare-broken-target-stamp.lean");
    addDecideLean(b, formal, &lean_install.step, "StatusCompare-broken-target-dir.lean");
    addDecideLean(b, formal, &lean_install.step, "StatusCompare-broken-target-entry.lean");
    addDecideLean(b, formal, &lean_install.step, "StatusCompare-broken-missing.lean");
    addListingTlc(b, formal, tla_jar, "formal/StatusCompare.tla", "formal/StatusCompare.cfg", ".zig-cache/tlc-status-compare", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/StatusCompare.tla", "formal/StatusCompare-broken-write.cfg", ".zig-cache/tlc-status-compare-write", 12, "Invariant WritesNoResultFile is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusCompare.tla", "formal/StatusCompare-broken-self.cfg", ".zig-cache/tlc-status-compare-self", 12, "Invariant SelfReportsNoDifference is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusCompare.tla", "formal/StatusCompare-broken-newest.cfg", ".zig-cache/tlc-status-compare-newest", 12, "Invariant NewestIsNewestStamp is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusCompare.tla", "formal/StatusCompare-broken-flags.cfg", ".zig-cache/tlc-status-compare-flags", 12, "Invariant FlagsKeepComparedRuns is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusCompareTarget.tla", "formal/StatusCompareTarget.cfg", ".zig-cache/tlc-status-compare-target", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/StatusCompareTarget.tla", "formal/StatusCompareTarget-broken-stamp.cfg", ".zig-cache/tlc-status-compare-target-stamp", 12, "Invariant TargetKeepsNewestStamp is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusCompareTarget.tla", "formal/StatusCompareTarget-broken-dir.cfg", ".zig-cache/tlc-status-compare-target-dir", 12, "Invariant MissingDirectoryExits is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusCompareTarget.tla", "formal/StatusCompareTarget-broken-entry.cfg", ".zig-cache/tlc-status-compare-target-entry", 12, "Invariant MissingEntryExits is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusCompareMissing.tla", "formal/StatusCompareMissing.cfg", ".zig-cache/tlc-status-compare-missing", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/StatusCompareMissing.tla", "formal/StatusCompareMissing-broken-stamp.cfg", ".zig-cache/tlc-status-compare-missing-stamp", 12, "Invariant MissingSummaryNamesRun is violated");

    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/IntegrationSmokeModel.lean");
    addLakeLean(b, formal, &lean_install.step, "IntegrationSmoke.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/IntegrationSmokeSetup.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/IntegrationSmokeChecks.lean");
    for ([_][]const u8{
        "IntegrationSmoke-broken-order.lean",
        "IntegrationSmoke-broken-checksum.lean",
        "IntegrationSmoke-broken-shard.lean",
        "IntegrationSmoke-broken-stub.lean",
        "IntegrationSmoke-broken-star.lean",
        "IntegrationSmoke-broken-trace.lean",
        "IntegrationSmoke-broken-machine.lean",
        "IntegrationSmoke-broken-uname.lean",
        "IntegrationSmoke-broken-work.lean",
        "IntegrationSmoke-broken-reexec.lean",
        "IntegrationSmoke-broken-reuse.lean",
    }) |file| addDecideLean(b, formal, &lean_install.step, file);
    addListingTlc(b, formal, tla_jar, "formal/IntegrationSmoke.tla", "formal/IntegrationSmoke.cfg", ".zig-cache/tlc-integration-smoke", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/IntegrationSmoke.tla", "formal/IntegrationSmoke-broken-order.cfg", ".zig-cache/tlc-integration-smoke-order", 13, "Action property StepsInOrder is violated");
    addListingTlc(b, formal, tla_jar, "formal/IntegrationSmoke.tla", "formal/IntegrationSmoke-broken-checksum.cfg", ".zig-cache/tlc-integration-smoke-checksum", 12, "Invariant InstallNeedsChecksum is violated");
    addListingTlc(b, formal, tla_jar, "formal/IntegrationSmoke.tla", "formal/IntegrationSmoke-broken-stub.cfg", ".zig-cache/tlc-integration-smoke-stub", 12, "Invariant StubPublishes is violated");
    addListingTlc(b, formal, tla_jar, "formal/IntegrationSmoke.tla", "formal/IntegrationSmoke-broken-shard.cfg", ".zig-cache/tlc-integration-smoke-shard", 12, "Invariant ShardAccepted is violated");
    addListingTlc(b, formal, tla_jar, "formal/IntegrationSmoke.tla", "formal/IntegrationSmoke-reexec.cfg", ".zig-cache/tlc-integration-smoke-reexec", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/IntegrationSmoke.tla", "formal/IntegrationSmoke-broken-reuse.cfg", ".zig-cache/tlc-integration-smoke-reuse", 12, "Invariant InstallNeedsChecksum is violated");
    addListingTlc(b, formal, tla_jar, "formal/IntegrationSmokeInputs.tla", "formal/IntegrationSmokeInputs.cfg", ".zig-cache/tlc-integration-smoke-inputs", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/IntegrationSmokeInputs.tla", "formal/IntegrationSmokeInputs-broken-machine.cfg", ".zig-cache/tlc-integration-smoke-inputs-machine", 12, "Invariant MachineIsAccepted is violated");
    addListingTlc(b, formal, tla_jar, "formal/IntegrationSmokeInputs.tla", "formal/IntegrationSmokeInputs-broken-uname.cfg", ".zig-cache/tlc-integration-smoke-inputs-uname", 12, "Invariant FailedUnameFails is violated");
    addListingTlc(b, formal, tla_jar, "formal/IntegrationSmokeInputs.tla", "formal/IntegrationSmokeInputs-broken-work.cfg", ".zig-cache/tlc-integration-smoke-inputs-work", 12, "Invariant WorkIsAbsolute is violated");

    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/ModuleExecModel.lean");
    addLakeLean(b, formal, &lean_install.step, "ModuleExec.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/ModuleExecLocate.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/ModuleExecRun.lean");
    for ([_][]const u8{
        "ModuleExec-broken-shell.lean",
        "ModuleExec-broken-setup.lean",
        "ModuleExec-broken-exec.lean",
        "ModuleExec-broken-ambient.lean",
        "ModuleExec-broken-sourced.lean",
        "ModuleExec-broken-eessi.lean",
        "ModuleExec-broken-comment.lean",
        "ModuleExec-broken-first.lean",
        "ModuleExec-broken-leftover.lean",
        "ModuleExec-broken-choose.lean",
        "ModuleExec-broken-locate.lean",
        "ModuleExec-broken-none.lean",
        "ModuleExec-broken-phase.lean",
        "ModuleExec-broken-stop.lean",
        "ModuleExec-broken-miss.lean",
        "ModuleExec-broken-runner.lean",
    }) |file| addDecideLean(b, formal, &lean_install.step, file);
    addListingTlc(b, formal, tla_jar, "formal/ModuleExec.tla", "formal/ModuleExec.cfg", ".zig-cache/tlc-module-exec", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/ModuleExec.tla", "formal/ModuleExec-broken-shell.cfg", ".zig-cache/tlc-module-exec-shell", 12, "Invariant NoShell is violated");
    addListingTlc(b, formal, tla_jar, "formal/ModuleExec.tla", "formal/ModuleExec-broken-setup.cfg", ".zig-cache/tlc-module-exec-setup", 12, "Invariant SetupFirst is violated");
    addListingTlc(b, formal, tla_jar, "formal/ModuleExec.tla", "formal/ModuleExec-broken-exec.cfg", ".zig-cache/tlc-module-exec-exec", 12, "Invariant ExecNeedsLoad is violated");
    addListingTlc(b, formal, tla_jar, "formal/ModuleExec.tla", "formal/ModuleExec-broken-order.cfg", ".zig-cache/tlc-module-exec-order", 13, "Action property OpsInOrder is violated");
    addListingTlc(b, formal, tla_jar, "formal/ModuleExec.tla", "formal/ModuleExec-broken-applier.cfg", ".zig-cache/tlc-module-exec-applier", 12, "Invariant PythonApplier is violated");
    addListingTlc(b, formal, tla_jar, "formal/ModuleExec.tla", "formal/ModuleExec-broken-command.cfg", ".zig-cache/tlc-module-exec-command", 12, "Invariant CommandAfterLoad is violated");
    addListingTlc(b, formal, tla_jar, "formal/ModuleExec.tla", "formal/ModuleExec-broken-refused.cfg", ".zig-cache/tlc-module-exec-refused", 12, "Invariant RefusedStays is violated");
    addListingTlc(b, formal, tla_jar, "formal/SetupFile.tla", "formal/SetupFile.cfg", ".zig-cache/tlc-setup-file", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/SetupFile.tla", "formal/SetupFile-broken-ambient.cfg", ".zig-cache/tlc-setup-file-ambient", 12, "Invariant NoAmbient is violated");
    addListingTlc(b, formal, tla_jar, "formal/SetupFile.tla", "formal/SetupFile-broken-sourced.cfg", ".zig-cache/tlc-setup-file-sourced", 12, "Invariant SourcedBeforeAssigned is violated");
    addListingTlc(b, formal, tla_jar, "formal/SetupFile.tla", "formal/SetupFile-broken-unnamed.cfg", ".zig-cache/tlc-setup-file-unnamed", 12, "Invariant UnnamedSetupRefuses is violated");
    addListingTlc(b, formal, tla_jar, "formal/SetupFile.tla", "formal/SetupFile-broken-leftover.cfg", ".zig-cache/tlc-setup-file-leftover", 12, "Invariant AssignedSurvivesSource is violated");
    addListingTlc(b, formal, tla_jar, "formal/EessiRepo.tla", "formal/EessiRepo.cfg", ".zig-cache/tlc-eessi-repo", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/EessiRepo.tla", "formal/EessiRepo-broken-same.cfg", ".zig-cache/tlc-eessi-repo-same", 12, "Invariant SameRepository is violated");
    addListingTlc(b, formal, tla_jar, "formal/EessiRepo.tla", "formal/EessiRepo-broken-root.cfg", ".zig-cache/tlc-eessi-repo-root", 12, "Invariant LmodFromRoot is violated");
    addListingTlc(b, formal, tla_jar, "formal/ModulesCmd.tla", "formal/ModulesCmd.cfg", ".zig-cache/tlc-modules-cmd", 0, "");
    addListingTlc(b, formal, tla_jar, "formal/ModulesCmd.tla", "formal/ModulesCmd-broken-comment.cfg", ".zig-cache/tlc-modules-cmd-comment", 12, "Invariant CommentNamesNothing is violated");
    addListingTlc(b, formal, tla_jar, "formal/ModulesCmd.tla", "formal/ModulesCmd-broken-first.cfg", ".zig-cache/tlc-modules-cmd-first", 12, "Invariant LaterCandidateTried is violated");
    addListingTlc(b, formal, tla_jar, "formal/ModuleExec.tla", "formal/ModuleExec-broken-type.cfg", ".zig-cache/tlc-module-exec-type", 12, "Invariant TypeOK is violated");
    addListingTlc(b, formal, tla_jar, "formal/SetupFile.tla", "formal/SetupFile-broken-type.cfg", ".zig-cache/tlc-setup-file-type", 12, "Invariant TypeOK is violated");
    addListingTlc(b, formal, tla_jar, "formal/EessiRepo.tla", "formal/EessiRepo-broken-type.cfg", ".zig-cache/tlc-eessi-repo-type", 12, "Invariant TypeOK is violated");
    addListingTlc(b, formal, tla_jar, "formal/ModulesCmd.tla", "formal/ModulesCmd-broken-type.cfg", ".zig-cache/tlc-modules-cmd-type", 12, "Invariant TypeOK is violated");
    addLakeLean(b, formal, &lean_install.step, "FuzzInputs.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/Model.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/Scratch.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/Codecs.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/FuzzStep.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/Trim.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/Leaks.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/Archive.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/Words.lean");
    for ([_][]const u8{
        "FuzzInputs-broken-gate.lean",
        "FuzzInputs-broken-link.lean",
        "FuzzInputs-broken-json.lean",
        "FuzzInputs-broken-hex.lean",
        "FuzzInputs-broken-exit.lean",
        "FuzzInputs-broken-safe.lean",
        "FuzzInputs-broken-bound.lean",
        "FuzzInputs-broken-corpus.lean",
        "FuzzInputs-broken-tail.lean",
        "FuzzInputs-broken-space.lean",
        "FuzzInputs-broken-argv.lean",
        "FuzzInputs-broken-env.lean",
        "FuzzInputs-broken-hand.lean",
        "FuzzInputs-broken-log.lean",
        "FuzzInputs-broken-hash.lean",
        "FuzzInputs-broken-os.lean",
        "FuzzInputs-broken-result.lean",
        "FuzzInputs-broken-dupkey.lean",
        "FuzzInputs-broken-dupval.lean",
        "FuzzInputs-broken-latest.lean",
        "FuzzInputs-broken-gzip.lean",
        "FuzzInputs-broken-notgzip.lean",
        "FuzzInputs-broken-trailing.lean",
        "FuzzInputs-broken-split.lean",
        "FuzzInputs-broken-shell.lean",
        "FuzzInputs-broken-lmod.lean",
        "FuzzInputs-broken-manifest.lean",
    }) |file| addDecideLean(b, formal, &lean_install.step, file);
    addListingTlc(b, formal, tla_jar, "formal/FuzzInputs.tla", "formal/FuzzInputs.cfg", ".zig-cache/tlc-fuzz-inputs", 0, "Model checking completed. No error has been found.");
    addListingTlc(b, formal, tla_jar, "formal/FuzzInputs.tla", "formal/FuzzInputs-broken-type.cfg", ".zig-cache/tlc-fuzz-inputs-type", 12, "Invariant TypeOK is violated");
    addListingTlc(b, formal, tla_jar, "formal/FuzzInputs.tla", "formal/FuzzInputs-broken-safe.cfg", ".zig-cache/tlc-fuzz-inputs-safe", 12, "Invariant FuzzUsesSafe is violated");
    addListingTlc(b, formal, tla_jar, "formal/FuzzInputs.tla", "formal/FuzzInputs-broken-bound.cfg", ".zig-cache/tlc-fuzz-inputs-bound", 12, "Invariant FuzzBounded is violated");
    addListingTlc(b, formal, tla_jar, "formal/FuzzInputs.tla", "formal/FuzzInputs-broken-corpus.cfg", ".zig-cache/tlc-fuzz-inputs-corpus", 12, "Invariant CorpusReplayed is violated");
    addListingTlc(b, formal, tla_jar, "formal/FuzzInputs.tla", "formal/FuzzInputs-broken-exit.cfg", ".zig-cache/tlc-fuzz-inputs-exit", 12, "Invariant ReportExitFits is violated");
    addListingTlc(b, formal, tla_jar, "formal/FuzzInputs.tla", "formal/FuzzInputs-broken-json.cfg", ".zig-cache/tlc-fuzz-inputs-json", 12, "Invariant JsonRoundTrip is violated");
    addListingTlc(b, formal, tla_jar, "formal/ScratchGate.tla", "formal/ScratchGate.cfg", ".zig-cache/tlc-scratch-gate", 0, "Model checking completed. No error has been found.");
    addListingTlc(b, formal, tla_jar, "formal/ScratchGate.tla", "formal/ScratchGate-broken-type.cfg", ".zig-cache/tlc-scratch-gate-type", 12, "Invariant TypeOK is violated");
    addListingTlc(b, formal, tla_jar, "formal/ScratchGate.tla", "formal/ScratchGate-broken-open.cfg", ".zig-cache/tlc-scratch-gate-open", 12, "Invariant ScratchStaysInside is violated");
    addListingTlc(b, formal, tla_jar, "formal/ScratchGate.tla", "formal/ScratchGate-broken-link.cfg", ".zig-cache/tlc-scratch-gate-link", 12, "Invariant LinkRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/ScratchGate.tla", "formal/ScratchGate-broken-absolute.cfg", ".zig-cache/tlc-scratch-gate-absolute", 12, "Invariant AbsoluteManifestRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/TrimUnicode.tla", "formal/TrimUnicode.cfg", ".zig-cache/tlc-trim-unicode", 0, "Model checking completed. No error has been found.");
    addListingTlc(b, formal, tla_jar, "formal/TrimUnicode.tla", "formal/TrimUnicode-broken-type.cfg", ".zig-cache/tlc-trim-unicode-type", 12, "Invariant TypeOK is violated");
    addListingTlc(b, formal, tla_jar, "formal/TrimUnicode.tla", "formal/TrimUnicode-broken-abort.cfg", ".zig-cache/tlc-trim-unicode-abort", 12, "Invariant TrimNoAbort is violated");
    addListingTlc(b, formal, tla_jar, "formal/TrimUnicode.tla", "formal/TrimUnicode-broken-tail.cfg", ".zig-cache/tlc-trim-unicode-tail", 12, "Invariant InvalidTailKept is violated");
    addListingTlc(b, formal, tla_jar, "formal/TrimUnicode.tla", "formal/TrimUnicode-broken-space.cfg", ".zig-cache/tlc-trim-unicode-space", 12, "Invariant TrailingSpaceTrimmed is violated");
    addListingTlc(b, formal, tla_jar, "formal/LeakRelease.tla", "formal/LeakRelease.cfg", ".zig-cache/tlc-leak-release", 0, "Model checking completed. No error has been found.");
    addListingTlc(b, formal, tla_jar, "formal/LeakRelease.tla", "formal/LeakRelease-broken-type.cfg", ".zig-cache/tlc-leak-release-type", 12, "Invariant TypeOK is violated");
    addListingTlc(b, formal, tla_jar, "formal/LeakRelease.tla", "formal/LeakRelease-broken-argv.cfg", ".zig-cache/tlc-leak-release-argv", 12, "Invariant RejectedItemReleasesArgv is violated");
    addListingTlc(b, formal, tla_jar, "formal/LeakRelease.tla", "formal/LeakRelease-broken-env.cfg", ".zig-cache/tlc-leak-release-env", 12, "Invariant RejectedItemReleasesEnv is violated");
    addListingTlc(b, formal, tla_jar, "formal/LeakRelease.tla", "formal/LeakRelease-broken-hand.cfg", ".zig-cache/tlc-leak-release-hand", 12, "Invariant AcceptedItemHandsOver is violated");
    addListingTlc(b, formal, tla_jar, "formal/LeakRelease.tla", "formal/LeakRelease-broken-log.cfg", ".zig-cache/tlc-leak-release-log", 12, "Invariant DigestReleasesLog is violated");
    addListingTlc(b, formal, tla_jar, "formal/LeakRelease.tla", "formal/LeakRelease-broken-hash.cfg", ".zig-cache/tlc-leak-release-hash", 12, "Invariant DigestReleasesHash is violated");
    addListingTlc(b, formal, tla_jar, "formal/LeakRelease.tla", "formal/LeakRelease-broken-os.cfg", ".zig-cache/tlc-leak-release-os", 12, "Invariant DigestReleasesOsError is violated");
    addListingTlc(b, formal, tla_jar, "formal/LeakRelease.tla", "formal/LeakRelease-broken-result.cfg", ".zig-cache/tlc-leak-release-result", 12, "Invariant DigestHandsResult is violated");
    addListingTlc(b, formal, tla_jar, "formal/EnvPut.tla", "formal/EnvPut.cfg", ".zig-cache/tlc-env-put", 0, "Model checking completed. No error has been found.");
    addListingTlc(b, formal, tla_jar, "formal/EnvPut.tla", "formal/EnvPut-broken-type.cfg", ".zig-cache/tlc-env-put-type", 12, "Invariant TypeOK is violated");
    addListingTlc(b, formal, tla_jar, "formal/EnvPut.tla", "formal/EnvPut-broken-key.cfg", ".zig-cache/tlc-env-put-key", 12, "Invariant DuplicateReleasesSpareKey is violated");
    addListingTlc(b, formal, tla_jar, "formal/EnvPut.tla", "formal/EnvPut-broken-value.cfg", ".zig-cache/tlc-env-put-value", 12, "Invariant DuplicateReleasesReplacedValue is violated");
    addListingTlc(b, formal, tla_jar, "formal/EnvPut.tla", "formal/EnvPut-broken-latest.cfg", ".zig-cache/tlc-env-put-latest", 12, "Invariant DuplicateKeepsLatest is violated");
    addListingTlc(b, formal, tla_jar, "formal/ArchiveGzip.tla", "formal/ArchiveGzip.cfg", ".zig-cache/tlc-archive-gzip", 0, "Model checking completed. No error has been found.");
    addListingTlc(b, formal, tla_jar, "formal/ArchiveGzip.tla", "formal/ArchiveGzip-broken-type.cfg", ".zig-cache/tlc-archive-gzip-type", 12, "Invariant TypeOK is violated");
    addListingTlc(b, formal, tla_jar, "formal/ArchiveGzip.tla", "formal/ArchiveGzip-broken-gzip.cfg", ".zig-cache/tlc-archive-gzip-gzip", 12, "Invariant GzipRoundTrip is violated");
    addListingTlc(b, formal, tla_jar, "formal/ArchiveGzip.tla", "formal/ArchiveGzip-broken-notgzip.cfg", ".zig-cache/tlc-archive-gzip-notgzip", 12, "Invariant NotGzipRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/ArchiveGzip.tla", "formal/ArchiveGzip-broken-trailing.cfg", ".zig-cache/tlc-archive-gzip-trailing", 12, "Invariant TrailingRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/Words.tla", "formal/Words.cfg", ".zig-cache/tlc-words", 0, "Model checking completed. No error has been found.");
    addListingTlc(b, formal, tla_jar, "formal/Words.tla", "formal/Words-broken-type.cfg", ".zig-cache/tlc-words-type", 12, "Invariant TypeOK is violated");
    addListingTlc(b, formal, tla_jar, "formal/Words.tla", "formal/Words-broken-split.cfg", ".zig-cache/tlc-words-split", 12, "Invariant PlainTokenKept is violated");
    addListingTlc(b, formal, tla_jar, "formal/Words.tla", "formal/Words-broken-shell.cfg", ".zig-cache/tlc-words-shell", 12, "Invariant ShellNamed is violated");
    addListingTlc(b, formal, tla_jar, "formal/Words.tla", "formal/Words-broken-lmod.cfg", ".zig-cache/tlc-words-lmod", 12, "Invariant LmodStatusRead is violated");

    addLakeLean(b, formal, &lean_install.step, "RunLocked.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/RunLocked.lean");
    for ([_][]const u8{
        "RunLocked-broken-accept.lean",
        "RunLocked-broken-differ.lean",
        "RunLocked-broken-record.lean",
        "RunLocked-broken-unlocked.lean",
        "RunLocked-broken-runid.lean",
        "RunLocked-broken-givenid.lean",
        "RunLocked-broken-stamp.lean",
        "RunLocked-broken-givenstamp.lean",
        "RunLocked-broken-clock.lean",
        "RunLocked-broken-attest.lean",
        "RunLocked-broken-render.lean",
    }) |file| addDecideLean(b, formal, &lean_install.step, file);
    addListingTlc(b, formal, tla_jar, "formal/RunLocked.tla", "formal/RunLocked.cfg", ".zig-cache/tlc-run-locked", 0, "Model checking completed. No error has been found.");
    addListingTlc(b, formal, tla_jar, "formal/RunLocked.tla", "formal/RunLocked-broken-type.cfg", ".zig-cache/tlc-run-locked-type", 12, "Invariant TypeOK is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunLocked.tla", "formal/RunLocked-broken-early.cfg", ".zig-cache/tlc-run-locked-early", 12, "Invariant ExecutedOnlyWhenAccepted is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunLocked.tla", "formal/RunLocked-broken-differ.cfg", ".zig-cache/tlc-run-locked-differ", 12, "Invariant DifferenceIsRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunLocked.tla", "formal/RunLocked-broken-record.cfg", ".zig-cache/tlc-run-locked-record", 12, "Invariant InputChangeIsRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunLocked.tla", "formal/RunLocked-broken-write.cfg", ".zig-cache/tlc-run-locked-write", 12, "Invariant RefusalWritesNothing is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunLocked.tla", "formal/RunLocked-broken-unlocked.cfg", ".zig-cache/tlc-run-locked-unlocked", 12, "Invariant UnlockedIsNotRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunLocked.tla", "formal/RunLocked-broken-clock.cfg", ".zig-cache/tlc-run-locked-clock", 12, "Invariant AbsentIdentityIsSaved is violated");
    addListingTlc(b, formal, tla_jar, "formal/RunLocked.tla", "formal/RunLocked-broken-given.cfg", ".zig-cache/tlc-run-locked-given", 12, "Invariant GivenIdentityIsKept is violated");

    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/ElfCheckModel.lean");
    addLakeLean(b, formal, &lean_install.step, "ElfCheck.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/ElfCheck.lean");
    for ([_][]const u8{
        "ElfCheck-broken-plain.lean",
        "ElfCheck-broken-malformed.lean",
        "ElfCheck-broken-foreign-interp.lean",
        "ElfCheck-broken-eessi-interp.lean",
        "ElfCheck-broken-foreign-lib.lean",
        "ElfCheck-broken-origin.lean",
    }) |file| addListingLean(b, formal, &lean_install.step, file, true);
    addDecideLean(b, formal, &lean_install.step, "ElfCheck-broken-sibling.lean");
    for ([_][]const u8{
        "ElfCheck-broken-hyphen.lean",
        "ElfCheck-broken-plus.lean",
        "ElfCheck-broken-dot.lean",
        "ElfCheck-broken-software.lean",
    }) |file| addDecideLean(b, formal, &lean_install.step, file);
    addListingTlc(b, formal, tla_jar, "formal/ElfCheck.tla", "formal/ElfCheck.cfg", ".zig-cache/tlc-elf-check", 0, "Model checking completed. No error has been found.");
    addListingTlc(b, formal, tla_jar, "formal/ElfCheck.tla", "formal/ElfCheck-broken-type.cfg", ".zig-cache/tlc-elf-check-type", 12, "Invariant TypeOK is violated");
    addListingTlc(b, formal, tla_jar, "formal/ElfCheck.tla", "formal/ElfCheck-broken-plain.cfg", ".zig-cache/tlc-elf-check-plain", 12, "Invariant PlainFileIsIgnored is violated");
    addListingTlc(b, formal, tla_jar, "formal/ElfCheck.tla", "formal/ElfCheck-broken-malformed.cfg", ".zig-cache/tlc-elf-check-malformed", 12, "Invariant MalformedElfIsRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/ElfCheck.tla", "formal/ElfCheck-broken-foreign-interp.cfg", ".zig-cache/tlc-elf-check-foreign-interp", 12, "Invariant ForeignInterpreterIsRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/ElfCheck.tla", "formal/ElfCheck-broken-eessi-interp.cfg", ".zig-cache/tlc-elf-check-eessi-interp", 12, "Invariant EessiInterpreterIsAccepted is violated");
    addListingTlc(b, formal, tla_jar, "formal/ElfCheck.tla", "formal/ElfCheck-broken-foreign-lib.cfg", ".zig-cache/tlc-elf-check-foreign-lib", 12, "Invariant ForeignLibraryIsRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/ElfCheck.tla", "formal/ElfCheck-broken-origin.cfg", ".zig-cache/tlc-elf-check-origin", 12, "Invariant OriginLibraryIsAccepted is violated");
    addListingTlc(b, formal, tla_jar, "formal/ElfCheck.tla", "formal/ElfCheck-broken-sibling.cfg", ".zig-cache/tlc-elf-check-sibling", 12, "Invariant SiblingPrefixIsRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/ElfRoots.tla", "formal/ElfRoots.cfg", ".zig-cache/tlc-elf-roots", 0, "Model checking completed. No error has been found.");
    addListingTlc(b, formal, tla_jar, "formal/ElfRoots.tla", "formal/ElfRoots-broken-type.cfg", ".zig-cache/tlc-elf-roots-type", 12, "Invariant TypeOK is violated");
    addListingTlc(b, formal, tla_jar, "formal/ElfRoots.tla", "formal/ElfRoots-broken-hyphen.cfg", ".zig-cache/tlc-elf-roots-hyphen", 12, "Invariant HyphenBecomesMin is violated");
    addListingTlc(b, formal, tla_jar, "formal/ElfRoots.tla", "formal/ElfRoots-broken-plus.cfg", ".zig-cache/tlc-elf-roots-plus", 12, "Invariant PlusBecomesPlus is violated");
    addListingTlc(b, formal, tla_jar, "formal/ElfRoots.tla", "formal/ElfRoots-broken-dot.cfg", ".zig-cache/tlc-elf-roots-dot", 12, "Invariant DotIsDropped is violated");
    addListingTlc(b, formal, tla_jar, "formal/ElfRoots.tla", "formal/ElfRoots-broken-software.cfg", ".zig-cache/tlc-elf-roots-software", 12, "Invariant SoftwareFlagIsKept is violated");

    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/ElfMapModel.lean");
    addLakeLean(b, formal, &lean_install.step, "ElfMap.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/ElfMap.lean");
    for ([_][]const u8{
        "ElfMap-broken-mapping.lean",
        "ElfMap-broken-interp.lean",
        "ElfMap-broken-dynamic.lean",
        "ElfMap-broken-single.lean",
    }) |file| addDecideLean(b, formal, &lean_install.step, file);
    addListingTlc(b, formal, tla_jar, "formal/ElfMap.tla", "formal/ElfMap.cfg", ".zig-cache/tlc-elf-map", 0, "Model checking completed. No error has been found.");
    addListingTlc(b, formal, tla_jar, "formal/ElfMap.tla", "formal/ElfMap-broken-type.cfg", ".zig-cache/tlc-elf-map-type", 12, "Invariant TypeOK is violated");
    addListingTlc(b, formal, tla_jar, "formal/ElfMap.tla", "formal/ElfMap-broken-mapping.cfg", ".zig-cache/tlc-elf-map-mapping", 12, "Invariant InspectedFilesLeaveNoMapping is violated");
    addListingTlc(b, formal, tla_jar, "formal/ElfMap.tla", "formal/ElfMap-broken-interp.cfg", ".zig-cache/tlc-elf-map-interp", 12, "Invariant SecondInterpreterIsRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/ElfMap.tla", "formal/ElfMap-broken-dynamic.cfg", ".zig-cache/tlc-elf-map-dynamic", 12, "Invariant SecondDynamicIsRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/ElfMap.tla", "formal/ElfMap-broken-single.cfg", ".zig-cache/tlc-elf-map-single", 12, "Invariant OneOfEachHeaderIsAccepted is violated");

    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/StatusDurationsModel.lean");
    addLakeLean(b, formal, &lean_install.step, "StatusDurations.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/StatusDurations.lean");
    for ([_][]const u8{
        "StatusDurations-broken-missing.lean",
        "StatusDurations-broken-invalid.lean",
        "StatusDurations-broken-known.lean",
        "StatusDurations-broken-plain.lean",
        "StatusDurations-broken-steps.lean",
        "StatusDurations-broken-lines.lean",
        "StatusDurations-broken-compare.lean",
    }) |file| addDecideLean(b, formal, &lean_install.step, file);
    addListingTlc(b, formal, tla_jar, "formal/StatusDurations.tla", "formal/StatusDurations.cfg", ".zig-cache/tlc-status-durations", 0, "Model checking completed. No error has been found.");
    addListingTlc(b, formal, tla_jar, "formal/StatusDurations.tla", "formal/StatusDurations-broken-type.cfg", ".zig-cache/tlc-status-durations-type", 12, "Invariant TypeOK is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusDurations.tla", "formal/StatusDurations-broken-missing.cfg", ".zig-cache/tlc-status-durations-missing", 12, "Invariant MissingIsDash is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusDurations.tla", "formal/StatusDurations-broken-invalid.cfg", ".zig-cache/tlc-status-durations-invalid", 12, "Invariant InvalidIsNamed is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusDurations.tla", "formal/StatusDurations-broken-known.cfg", ".zig-cache/tlc-status-durations-known", 12, "Invariant KnownKeepsValue is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusDurations.tla", "formal/StatusDurations-broken-plain.cfg", ".zig-cache/tlc-status-durations-plain", 12, "Invariant PlainHasNoSteps is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusDurations.tla", "formal/StatusDurations-broken-steps.cfg", ".zig-cache/tlc-status-durations-steps", 12, "Invariant EveryStepIsListed is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusDurations.tla", "formal/StatusDurations-broken-lines.cfg", ".zig-cache/tlc-status-durations-lines", 12, "Invariant LinesCarryDurations is violated");
    addListingTlc(b, formal, tla_jar, "formal/StatusDurations.tla", "formal/StatusDurations-broken-compare.cfg", ".zig-cache/tlc-status-durations-compare", 12, "Invariant CompareRefusesDurations is violated");

    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/EnvDiffModel.lean");
    addLakeLean(b, formal, &lean_install.step, "EnvDiff.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/EnvDiff.lean");
    for ([_][]const u8{
        "EnvDiff-broken-changed.lean",
        "EnvDiff-broken-unchanged.lean",
        "EnvDiff-broken-values.lean",
        "EnvDiff-broken-secret.lean",
        "EnvDiff-broken-plain.lean",
        "EnvDiff-broken-accepts.lean",
        "EnvDiff-broken-segments.lean",
        "EnvDiff-broken-longer.lean",
        "EnvDiff-broken-userinfo.lean",
    }) |file| addDecideLean(b, formal, &lean_install.step, file);
    addListingTlc(b, formal, tla_jar, "formal/EnvDiff.tla", "formal/EnvDiff.cfg", ".zig-cache/tlc-env-diff", 0, "Model checking completed. No error has been found.");
    addListingTlc(b, formal, tla_jar, "formal/EnvDiff.tla", "formal/EnvDiff-broken-type.cfg", ".zig-cache/tlc-env-diff-type", 12, "Invariant TypeOK is violated");
    addListingTlc(b, formal, tla_jar, "formal/EnvDiff.tla", "formal/EnvDiff-broken-changed.cfg", ".zig-cache/tlc-env-diff-changed", 12, "Invariant ChangedNamesAreListed is violated");
    addListingTlc(b, formal, tla_jar, "formal/EnvDiff.tla", "formal/EnvDiff-broken-unchanged.cfg", ".zig-cache/tlc-env-diff-unchanged", 12, "Invariant UnchangedNamesAreAbsent is violated");
    addListingTlc(b, formal, tla_jar, "formal/EnvDiff.tla", "formal/EnvDiff-broken-values.cfg", ".zig-cache/tlc-env-diff-values", 12, "Invariant PlainValuesKept is violated");
    addListingTlc(b, formal, tla_jar, "formal/EnvDiff.tla", "formal/EnvDiff-broken-secret.cfg", ".zig-cache/tlc-env-diff-secret", 12, "Invariant SecretsWithheld is violated");
    addListingTlc(b, formal, tla_jar, "formal/EnvDiff.tla", "formal/EnvDiff-broken-plain.cfg", ".zig-cache/tlc-env-diff-plain", 12, "Invariant PlainResultHasNoDiff is violated");
    addListingTlc(b, formal, tla_jar, "formal/EnvDiff.tla", "formal/EnvDiff-broken-accepts.cfg", ".zig-cache/tlc-env-diff-accepts", 12, "Invariant NeedsLiveResult is violated");
    addListingTlc(b, formal, tla_jar, "formal/EnvDiff.tla", "formal/EnvDiff-broken-segments.cfg", ".zig-cache/tlc-env-diff-segments", 12, "Invariant SecretSegmentsWithhold is violated");
    addListingTlc(b, formal, tla_jar, "formal/EnvDiff.tla", "formal/EnvDiff-broken-longer.cfg", ".zig-cache/tlc-env-diff-longer", 12, "Invariant LongerSegmentsKeep is violated");
    addListingTlc(b, formal, tla_jar, "formal/EnvDiff.tla", "formal/EnvDiff-broken-userinfo.cfg", ".zig-cache/tlc-env-diff-userinfo", 12, "Invariant UserinfoWithheld is violated");
    addListingTlc(b, formal, tla_jar, "formal/EnvDiff.tla", "formal/EnvDiff-broken-urlentry.cfg", ".zig-cache/tlc-env-diff-urlentry", 12, "Invariant UserinfoWithheld is violated");

    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/FuzzSeedsModel.lean");
    addLakeLean(b, formal, &lean_install.step, "FuzzSeeds.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/FuzzSeeds.lean");
    for ([_][]const u8{
        "FuzzSeeds-broken-bytes.lean",
        "FuzzSeeds-broken-source.lean",
        "FuzzSeeds-broken-order.lean",
        "FuzzSeeds-broken-name.lean",
        "FuzzSeeds-broken-content.lean",
        "FuzzSeeds-broken-other.lean",
        "FuzzSeeds-broken-plain.lean",
        "FuzzSeeds-broken-gate.lean",
    }) |file| addDecideLean(b, formal, &lean_install.step, file);
    addListingTlc(b, formal, tla_jar, "formal/FuzzSeeds.tla", "formal/FuzzSeeds.cfg", ".zig-cache/tlc-fuzz-seeds", 0, "Model checking completed. No error has been found.");
    addListingTlc(b, formal, tla_jar, "formal/FuzzSeeds.tla", "formal/FuzzSeeds-broken-type.cfg", ".zig-cache/tlc-fuzz-seeds-type", 12, "Invariant TypeOK is violated");
    addListingTlc(b, formal, tla_jar, "formal/FuzzSeeds.tla", "formal/FuzzSeeds-broken-bytes.cfg", ".zig-cache/tlc-fuzz-seeds-bytes", 12, "Invariant SeedsKept is violated");
    addListingTlc(b, formal, tla_jar, "formal/FuzzSeeds.tla", "formal/FuzzSeeds-broken-order.cfg", ".zig-cache/tlc-fuzz-seeds-order", 12, "Invariant OrderKept is violated");
    addListingTlc(b, formal, tla_jar, "formal/FuzzSeeds.tla", "formal/FuzzSeeds-broken-name.cfg", ".zig-cache/tlc-fuzz-seeds-name", 12, "Invariant BinaryNameRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/FuzzSeeds.tla", "formal/FuzzSeeds-broken-content.cfg", ".zig-cache/tlc-fuzz-seeds-content", 12, "Invariant BinaryContentRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/FuzzSeeds.tla", "formal/FuzzSeeds-broken-other.cfg", ".zig-cache/tlc-fuzz-seeds-other", 12, "Invariant OtherEntryRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/FuzzSeeds.tla", "formal/FuzzSeeds-broken-gate.cfg", ".zig-cache/tlc-fuzz-seeds-gate", 12, "Invariant EveryRunGated is violated");

    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/DroppedEnvModel.lean");
    addLakeLean(b, formal, &lean_install.step, "DroppedEnv.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/DroppedEnv.lean");
    for ([_][]const u8{
        "DroppedEnv-broken-secret.lean",
        "DroppedEnv-broken-plain.lean",
        "DroppedEnv-broken-echo.lean",
        "DroppedEnv-broken-agree.lean",
        "DroppedEnv-broken-github.lean",
        "DroppedEnv-broken-mysql.lean",
        "DroppedEnv-broken-pwd.lean",
    }) |file| addDecideLean(b, formal, &lean_install.step, file);
    addListingTlc(b, formal, tla_jar, "formal/DroppedEnv.tla", "formal/DroppedEnv.cfg", ".zig-cache/tlc-dropped-env", 0, "Model checking completed. No error has been found.");
    addListingTlc(b, formal, tla_jar, "formal/DroppedEnv.tla", "formal/DroppedEnv-broken-type.cfg", ".zig-cache/tlc-dropped-env-type", 12, "Invariant TypeOK is violated");
    addListingTlc(b, formal, tla_jar, "formal/DroppedEnv.tla", "formal/DroppedEnv-broken-secret.cfg", ".zig-cache/tlc-dropped-env-secret", 12, "Invariant SecretDroppedWithheld is violated");
    addListingTlc(b, formal, tla_jar, "formal/DroppedEnv.tla", "formal/DroppedEnv-broken-plain.cfg", ".zig-cache/tlc-dropped-env-plain", 12, "Invariant PlainDroppedPrinted is violated");
    addListingTlc(b, formal, tla_jar, "formal/DroppedEnv.tla", "formal/DroppedEnv-broken-echo.cfg", ".zig-cache/tlc-dropped-env-echo", 12, "Invariant CopyOfSecretWithheld is violated");
    addListingTlc(b, formal, tla_jar, "formal/DroppedEnv.tla", "formal/DroppedEnv-broken-github.cfg", ".zig-cache/tlc-dropped-env-github", 12, "Invariant GithubPrefixWithheld is violated");
    addListingTlc(b, formal, tla_jar, "formal/DroppedEnv.tla", "formal/DroppedEnv-broken-mysql.cfg", ".zig-cache/tlc-dropped-env-mysql", 12, "Invariant MysqlPwdWithheld is violated");
    addListingTlc(b, formal, tla_jar, "formal/DroppedEnv.tla", "formal/DroppedEnv-broken-pwd.cfg", ".zig-cache/tlc-dropped-env-pwd", 12, "Invariant PwdStaysPlain is violated");
    addListingTlc(b, formal, tla_jar, "formal/DroppedEnv.tla", "formal/DroppedEnv-broken-once.cfg", ".zig-cache/tlc-dropped-env-once", 12, "Invariant OneWarningPerDrop is violated");

    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/SiteApprovalModel.lean");
    addLakeLean(b, formal, &lean_install.step, "SiteApproval.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/SiteApproval.lean");
    for ([_][]const u8{
        "SiteApproval-broken-unapproved.lean",
        "SiteApproval-broken-refuse-all.lean",
        "SiteApproval-broken-no-refusal.lean",
        "SiteApproval-broken-skip-bad.lean",
        "SiteApproval-broken-reread.lean",
        "SiteApproval-broken-gate-reread.lean",
        "SiteApproval-broken-always-on.lean",
    }) |file| addDecideLean(b, formal, &lean_install.step, file);
    addListingTlc(b, formal, tla_jar, "formal/SiteApproval.tla", "formal/SiteApproval.cfg", ".zig-cache/tlc-site-approval", 0, "Model checking completed. No error has been found.");
    addListingTlc(b, formal, tla_jar, "formal/SiteApproval.tla", "formal/SiteApproval-broken-type.cfg", ".zig-cache/tlc-site-approval-type", 12, "Invariant TypeOK is violated");
    addListingTlc(b, formal, tla_jar, "formal/SiteApproval.tla", "formal/SiteApproval-broken-unapproved.cfg", ".zig-cache/tlc-site-approval-unapproved", 12, "Invariant OnlyApprovedRuns is violated");
    addListingTlc(b, formal, tla_jar, "formal/SiteApproval.tla", "formal/SiteApproval-broken-refuse-all.cfg", ".zig-cache/tlc-site-approval-refuse-all", 12, "Invariant ApprovedRuns is violated");
    addListingTlc(b, formal, tla_jar, "formal/SiteApproval.tla", "formal/SiteApproval-broken-no-refusal.cfg", ".zig-cache/tlc-site-approval-no-refusal", 12, "Invariant UnlistedRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/SiteApproval.tla", "formal/SiteApproval-broken-skip-bad.cfg", ".zig-cache/tlc-site-approval-skip-bad", 12, "Invariant MalformedIsUsage is violated");
    addListingTlc(b, formal, tla_jar, "formal/SiteApproval.tla", "formal/SiteApproval-broken-reread.cfg", ".zig-cache/tlc-site-approval-reread", 12, "Invariant SameBytesUsed is violated");
    addListingTlc(b, formal, tla_jar, "formal/SiteApproval.tla", "formal/SiteApproval-broken-early-gate.cfg", ".zig-cache/tlc-site-approval-early-gate", 12, "Invariant CheckBeforeUse is violated");
    addListingTlc(b, formal, tla_jar, "formal/SiteApproval.tla", "formal/SiteApproval-broken-always-on.cfg", ".zig-cache/tlc-site-approval-always-on", 12, "Invariant DefaultUnchecked is violated");

    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/ChallengeDiscoveryModel.lean");
    addLakeLean(b, formal, &lean_install.step, "ChallengeDiscovery.lean");
    addLakeLean(b, formal, &lean_install.step, "ComparatorChallenges/ChallengeDiscovery.lean");
    for ([_][]const u8{
        "ChallengeDiscovery-broken-every-json.lean",
        "ChallengeDiscovery-broken-others.lean",
        "ChallengeDiscovery-broken-order.lean",
        "ChallengeDiscovery-broken-empty.lean",
        "ChallengeDiscovery-broken-unnamed.lean",
        "ChallengeDiscovery-broken-checked.lean",
        "ChallengeDiscovery-broken-build.lean",
    }) |file| addDecideLean(b, formal, &lean_install.step, file);
    addListingTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery.cfg", ".zig-cache/tlc-challenge-discovery", 0, "Model checking completed. No error has been found.");
    addListingTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-type.cfg", ".zig-cache/tlc-challenge-discovery-type", 12, "Invariant TypeOK is violated");
    addListingTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-found.cfg", ".zig-cache/tlc-challenge-discovery-found", 12, "Invariant EveryChallengeFound is violated");
    addListingTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-others.cfg", ".zig-cache/tlc-challenge-discovery-others", 12, "Invariant OnlyChallengesFound is violated");
    addListingTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-empty.cfg", ".zig-cache/tlc-challenge-discovery-empty", 12, "Invariant EmptyRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-orphan.cfg", ".zig-cache/tlc-challenge-discovery-orphan", 12, "Invariant OrphanRefused is violated");
    addListingTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-checked.cfg", ".zig-cache/tlc-challenge-discovery-checked", 12, "Invariant CheckedEqualsDisk is violated");
    addListingTlc(b, formal, tla_jar, "formal/ChallengeDiscovery.tla", "formal/ChallengeDiscovery-broken-build.cfg", ".zig-cache/tlc-challenge-discovery-build", 12, "Invariant BuiltBeforeCheck is violated");

    const comparator_mode = b.option([]const u8, "comparator-mode", "auto, comparator or fallback") orelse "auto";
    if (!std.mem.eql(u8, comparator_mode, "auto") and !std.mem.eql(u8, comparator_mode, "comparator") and !std.mem.eql(u8, comparator_mode, "fallback")) {
        std.debug.print("-Dcomparator-mode must be auto, comparator or fallback, found {s}\n", .{comparator_mode});
        std.process.exit(1);
    }
    const comparator_mod = b.createModule(.{
        .root_source_file = b.path("formal/comparator_check.zig"),
        .target = b.graph.host,
        .optimize = .safe,
    });
    const comparator_exe = b.addExecutable(.{ .name = "comparator-check", .root_module = comparator_mod });
    const comparator_run = b.addRunArtifact(comparator_exe);
    comparator_run.addArg(comparator_mode);
    comparator_run.setCwd(b.path("formal"));
    comparator_run.has_side_effects = true;
    comparator_run.expectExitCode(0);
    comparator_run.step.dependOn(&lean_install.step);
    const comparator_unit = b.addRunArtifact(b.addTest(.{ .root_module = comparator_mod }));
    const comparator = b.step("comparator", "Check the Lean 4 solutions against formal/ComparatorChallenges/");
    comparator.dependOn(&comparator_unit.step);
    comparator.dependOn(&comparator_run.step);
    formal.dependOn(comparator);

    const corpus_mod = b.createModule(.{
        .root_source_file = b.path("zig/fuzz_corpus_check.zig"),
        .target = b.graph.host,
        .optimize = .safe,
    });
    const corpus_exe = b.addExecutable(.{ .name = "fuzz-corpus-check", .root_module = corpus_mod });
    const corpus_run = b.addRunArtifact(corpus_exe);
    corpus_run.setCwd(b.path("."));
    corpus_run.has_side_effects = true;
    corpus_run.expectExitCode(0);
    b.step("fuzz-corpus-check", "Refuse a binary file, a .bin, .gz or .tar name in any letter case, a directory or a symlink in zig/fuzz_corpus/").dependOn(&corpus_run.step);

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
        smoke_mod,
        smoke_assets_mod,
        smoke_reexec_mod,
    }) |m| {
        const unit = b.addTest(.{ .root_module = m });
        const run_unit = b.addRunArtifact(unit);
        // Zig 0.17.1 deadlocks in the test protocol after this binary reports its metadata.
        // The process still returns a failing status when a test fails.
        if (m == pipeline_mod) run_unit.stdio = .inherit;
        test_step.dependOn(&run_unit.step);
    }
    const fuzz_replay = b.addTest(.{ .root_module = fuzzModule(b, target, optimize, build_options_mod) });
    test_step.dependOn(&b.addRunArtifact(fuzz_replay).step);
    const locked_replay = b.addTest(.{ .root_module = lockedFuzzModule(b, target, optimize, build_options_mod), .use_llvm = true });
    test_step.dependOn(&b.addRunArtifact(locked_replay).step);
    const elf_replay = b.addTest(.{ .root_module = elfFuzzModule(b, target, optimize, build_options_mod), .use_llvm = true });
    test_step.dependOn(&b.addRunArtifact(elf_replay).step);
    const durations_replay = b.addTest(.{ .root_module = durationsFuzzModule(b, target, optimize, build_options_mod), .use_llvm = true });
    test_step.dependOn(&b.addRunArtifact(durations_replay).step);
    const env_diff_replay = b.addTest(.{ .root_module = envDiffFuzzModule(b, target, optimize, build_options_mod), .use_llvm = true });
    test_step.dependOn(&b.addRunArtifact(env_diff_replay).step);
    const site_approval_replay = b.addTest(.{ .root_module = siteApprovalFuzzModule(b, target, optimize), .use_llvm = true });
    test_step.dependOn(&b.addRunArtifact(site_approval_replay).step);
    const locked_cli_options = b.addOptions();
    locked_cli_options.addOptionPath("eb_pipeline", pipeline_exe.getEmittedBin());
    const locked_cli_mod = b.createModule(.{
        .root_source_file = b.path("zig/locked_cli.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "locked_cli_options", .module = locked_cli_options.createModule() },
        },
    });
    const run_locked_cli = b.addRunArtifact(b.addTest(.{ .root_module = locked_cli_mod }));
    test_step.dependOn(&run_locked_cli.step);
    const durations_cli_options = b.addOptions();
    durations_cli_options.addOptionPath("eb_pipeline", pipeline_exe.getEmittedBin());
    const durations_cli_mod = b.createModule(.{
        .root_source_file = b.path("zig/durations_cli.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "durations_cli_options", .module = durations_cli_options.createModule() },
        },
    });
    const run_durations_cli = b.addRunArtifact(b.addTest(.{ .root_module = durations_cli_mod }));
    test_step.dependOn(&run_durations_cli.step);
    const env_diff_cli_options = b.addOptions();
    env_diff_cli_options.addOptionPath("eb_pipeline", pipeline_exe.getEmittedBin());
    const env_diff_cli_mod = b.createModule(.{
        .root_source_file = b.path("zig/env_diff_cli.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "env_diff_cli_options", .module = env_diff_cli_options.createModule() },
        },
    });
    const run_env_diff_cli = b.addRunArtifact(b.addTest(.{ .root_module = env_diff_cli_mod }));
    test_step.dependOn(&run_env_diff_cli.step);
    gateRuns(test_step, &corpus_run.step);

    // Debug mode in Zig 0.17.1 can stop the fuzzer with "pcs_len was zero",
    // so the fuzz tests are compiled in safe optimization.
    const fuzz_tests = b.addTest(.{ .root_module = fuzzModule(b, target, .safe, build_options_mod) });
    const run_fuzz_tests = b.addRunArtifact(fuzz_tests);
    const fuzz_step = b.step("fuzz-tests", "Run the fuzz tests in safe optimization, fuzzing under --fuzz");
    fuzz_step.dependOn(&run_fuzz_tests.step);
    const locked_fuzz = b.addTest(.{ .root_module = lockedFuzzModule(b, target, .safe, build_options_mod), .use_llvm = true });
    fuzz_step.dependOn(&b.addRunArtifact(locked_fuzz).step);
    const elf_fuzz = b.addTest(.{ .root_module = elfFuzzModule(b, target, .safe, build_options_mod), .use_llvm = true });
    fuzz_step.dependOn(&b.addRunArtifact(elf_fuzz).step);
    const durations_fuzz = b.addTest(.{ .root_module = durationsFuzzModule(b, target, .safe, build_options_mod), .use_llvm = true });
    fuzz_step.dependOn(&b.addRunArtifact(durations_fuzz).step);
    const env_diff_fuzz = b.addTest(.{ .root_module = envDiffFuzzModule(b, target, .safe, build_options_mod), .use_llvm = true });
    fuzz_step.dependOn(&b.addRunArtifact(env_diff_fuzz).step);
    const site_approval_fuzz = b.addTest(.{ .root_module = siteApprovalFuzzModule(b, target, .safe), .use_llvm = true });
    fuzz_step.dependOn(&b.addRunArtifact(site_approval_fuzz).step);
    gateRuns(fuzz_step, &corpus_run.step);

    const fuzz_limit = b.option(u32, "fuzz-limit", "Iterations of zig build fuzz, from 1 to 1000000") orelse 1000;
    if (fuzz_limit == 0 or fuzz_limit > 1_000_000) {
        std.debug.print("-Dfuzz-limit must be from 1 to 1000000, found {d}\n", .{fuzz_limit});
        std.process.exit(1);
    }
    // Zig 0.17.1 hides -Doptimize when preferred_optimize_mode is set.
    // --release=safe selects that preferred mode, which is safe.
    const fuzz_run = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build",
        "fuzz-tests",
        "--release=safe",
        b.fmt("--fuzz={d}", .{fuzz_limit}),
        "--summary",
        "all",
    });
    if (!target.query.isNative()) {
        const triple = target.result.zigTriple(b.allocator) catch @panic("out of memory");
        fuzz_run.addArg(b.fmt("-Dtarget={s}", .{triple}));
    }
    fuzz_run.setCwd(b.path("."));
    fuzz_run.has_side_effects = true;
    fuzz_run.expectExitCode(0);
    fuzz_run.step.dependOn(&corpus_run.step);
    b.step("fuzz", "Fuzz the eb-pipeline parsers in safe optimization with a bounded --fuzz limit").dependOn(&fuzz_run.step);
}
