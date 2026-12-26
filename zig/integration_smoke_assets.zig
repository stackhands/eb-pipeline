const std = @import("std");

fn readRepo(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(1 << 20));
}

test "integration smoke workflow runs the executable" {
    const workflow = try readRepo(".github/workflows/integration-smoke.yml");
    defer std.testing.allocator.free(workflow);
    const needed = [_][]const u8{
        "schedule:",
        "workflow_dispatch:",
        "eessi/github-action-eessi@834df09f7d60de47f10a7cbf59b470d69b9e2852 # v3.4.0",
        "eessi_stack_version: \"2026.06\"",
        "zig build smoke --summary all",
        "./zig-out/bin/integration-smoke",
        "contents: read",
    };
    for (needed) |item| {
        try std.testing.expect(std.mem.indexOf(u8, workflow, item) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, workflow, "pull_request") == null);
    try std.testing.expect(std.mem.indexOf(u8, workflow, "examples/integration-smoke.sh") == null);
}

test "integration smoke source names the published tools" {
    const source = try readRepo("examples/integration-smoke.zig");
    defer std.testing.allocator.free(source);
    const names = [_][]const u8{
        "eessi-arch-guard",
        "eb-local",
        "eb-keep-logs",
        "eb-staged-rebuild",
        "eb-pipeline",
        "eb-cvmfs",
        "eb-stack",
        "stack shard",
        "cvmfs_server",
        "docker://ghcr.io/eessi/client:rocky8",
        "--fusemount",
        "container:cvmfs2 software.eessi.io /cvmfs/software.eessi.io",
        "SMOKE_TOOLS_READY=1",
        "/etc/cvmfs/default.d/90-eb-pipeline-proxy.conf",
        "--umask=077",
        "--sticky-bit",
        "--read-only-installdir",
    };
    for (names) |name| {
        try std.testing.expect(std.mem.indexOf(u8, source, name) != null);
    }
}
