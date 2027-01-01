//! Independent checks for the no-mount re-exec.
//!
//! The argv check compares `reexecArgv` with the published rocky8 command.
//! The order check reads `run`, `maybeReexec`, and the formal models.

const std = @import("std");
const smoke = @import("smoke");

const fuse_spec = "container:cvmfs2 software.eessi.io /cvmfs/software.eessi.io";
const client_image = "docker://ghcr.io/eessi/client:rocky8";

fn readRepo(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(1 << 20));
}

fn sliceBetween(source: []const u8, start: []const u8, end: []const u8) ![]const u8 {
    const at = std.mem.indexOf(u8, source, start) orelse return error.TestUnexpectedResult;
    const rest = source[at..];
    const stop = std.mem.indexOf(u8, rest[start.len..], end) orelse return error.TestUnexpectedResult;
    return rest[0 .. start.len + stop];
}

fn expectOrder(body: []const u8, marks: []const []const u8) !void {
    var rest = body;
    for (marks) |mark| {
        const at = std.mem.indexOf(u8, rest, mark) orelse return error.TestUnexpectedResult;
        rest = rest[at + mark.len ..];
    }
}

fn expectArgv(argv: []const []const u8, want: []const []const u8) !void {
    try std.testing.expectEqual(want.len, argv.len);
    for (want, argv) |expected, got| try std.testing.expectEqualStrings(expected, got);
}

test "re-exec argv is the rocky8 fusemount and the cache binds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const first = try smoke.reexecArgv(a, "/usr/bin/apptainer", "/tmp/work", "/tmp/work/cvmfs-run", "/tmp/work/cvmfs-lib", "2026.06", "/tmp/home", "/tmp/work/integration-smoke", null);
    const first_want = [_][]const u8{
        "/usr/bin/apptainer",
        "exec",
        "--cleanenv",
        "--fusemount",
        fuse_spec,
        "--bind",
        "/tmp/work:/tmp/work",
        "--bind",
        "/tmp/work/cvmfs-run:/var/run/cvmfs",
        "--bind",
        "/tmp/work/cvmfs-lib:/var/lib/cvmfs",
        "--home",
        "/tmp/home",
        "--env",
        "SMOKE_INSIDE_APPTAINER=1",
        "--env",
        "SMOKE_TOOLS_READY=1",
        "--env",
        "SMOKE_WORK=/tmp/work",
        "--env",
        "SMOKE_EESSI_VERSION=2026.06",
        client_image,
        "/tmp/work/integration-smoke",
    };
    try expectArgv(first, &first_want);

    const second = try smoke.reexecArgv(a, "/opt/apptainer", "/var/smoke/work", "/var/smoke/work/cvmfs-run", "/var/smoke/work/cvmfs-lib", "2025.06", "/var/smoke/home", "/var/smoke/work/integration-smoke", null);
    const second_want = [_][]const u8{
        "/opt/apptainer",
        "exec",
        "--cleanenv",
        "--fusemount",
        fuse_spec,
        "--bind",
        "/var/smoke/work:/var/smoke/work",
        "--bind",
        "/var/smoke/work/cvmfs-run:/var/run/cvmfs",
        "--bind",
        "/var/smoke/work/cvmfs-lib:/var/lib/cvmfs",
        "--home",
        "/var/smoke/home",
        "--env",
        "SMOKE_INSIDE_APPTAINER=1",
        "--env",
        "SMOKE_TOOLS_READY=1",
        "--env",
        "SMOKE_WORK=/var/smoke/work",
        "--env",
        "SMOKE_EESSI_VERSION=2025.06",
        client_image,
        "/var/smoke/work/integration-smoke",
    };
    try expectArgv(second, &second_want);

    const proxied = try smoke.reexecArgv(a, "/usr/bin/apptainer", "/tmp/work", "/tmp/work/cvmfs-run", "/tmp/work/cvmfs-lib", "2026.06", "/tmp/home", "/tmp/work/integration-smoke", .{
        .value = "DIRECT",
        .conf = "/tmp/work/cvmfs-proxy.conf",
    });
    const proxied_want = [_][]const u8{
        "/usr/bin/apptainer",
        "exec",
        "--cleanenv",
        "--fusemount",
        fuse_spec,
        "--bind",
        "/tmp/work:/tmp/work",
        "--bind",
        "/tmp/work/cvmfs-run:/var/run/cvmfs",
        "--bind",
        "/tmp/work/cvmfs-lib:/var/lib/cvmfs",
        "--bind",
        "/tmp/work/cvmfs-proxy.conf:/etc/cvmfs/default.d/90-eb-pipeline-proxy.conf",
        "--home",
        "/tmp/home",
        "--env",
        "SMOKE_INSIDE_APPTAINER=1",
        "--env",
        "SMOKE_TOOLS_READY=1",
        "--env",
        "SMOKE_WORK=/tmp/work",
        "--env",
        "SMOKE_EESSI_VERSION=2026.06",
        client_image,
        "/tmp/work/integration-smoke",
    };
    try expectArgv(proxied, &proxied_want);

    for (first) |arg| try std.testing.expect(std.mem.indexOf(u8, arg, "debian12") == null);
    try std.testing.expectEqualStrings(client_image, first[first.len - 2]);
    try std.testing.expectEqualStrings("/tmp/work/integration-smoke", first[first.len - 1]);
    try std.testing.expect(std.mem.indexOf(u8, first[4], "software.eessi.io") != null);
}

test "host download follows apptainer and precedes the re-exec" {
    const source = try readRepo("examples/integration-smoke.zig");
    defer std.testing.allocator.free(source);
    const howto = try readRepo("docs/orgmode/howto/integration-smoke.org");
    defer std.testing.allocator.free(howto);

    try std.testing.expect(std.mem.indexOf(u8, source, "debian12") == null);
    try std.testing.expect(std.mem.indexOf(u8, howto, "debian12") == null);
    try std.testing.expect(std.mem.indexOf(u8, source, "const client_image = \"docker://ghcr.io/eessi/client:rocky8\";") != null);
    try std.testing.expect(std.mem.indexOf(u8, source, "const eessi_fuse = \"container:cvmfs2 software.eessi.io /cvmfs/software.eessi.io\";") != null);
    try std.testing.expect(std.mem.indexOf(u8, source, "const published_tools = [_][]const u8{ \"eessi-arch-guard\", \"eb-local\", \"eb-keep-logs\", \"eb-staged-rebuild\", \"eb-pipeline\", \"eb-stack\" };") != null);
    try expectOrder(source, &.{
        "//! On a host with no mount, and outside GitHub Actions, an installed apptainer runs this program inside the EESSI client image.",
        "//! That re-exec fusemounts software.eessi.io.",
        "//! A missing apptainer fails the run before that re-exec and before the tool download.",
        "//! The client image includes curl and has no xz, so that download and its extraction run on the host.",
        "//! CVMFS_HTTP_PROXY is bind-mounted into the client configuration when it is set.",
        "//! The run fails on a newline, a carriage return, a NUL byte, a single quote, or a tab.",
        "//! BashOptionsManager prints the value with an unquoted echo.",
        "//! That echo drops a leading or trailing space or tab and collapses an interior run of spaces or tabs to one space.",
        "//! An asterisk, a question mark, or an opening bracket expands when a file name in a parsed config directory matches.",
        "//! The run fails on those bytes.",
        "//! A first word that is a dash followed only by n, e, and E is an echo flag.",
        "//! Echo drops every leading word of that form.",
        "//! Echo prints the words after the last dropped word.",
        "//! In the dropped words, e turns backslash escapes on, E turns them off, and the last of those letters wins.",
        "//! When a dropped word contains n, echo adds no newline after the printed words.",
        "//! With escapes on, backslash-c ends the output and adds no newline.",
        "//! When the echoed output contains a newline, cvmfs2 -o parse keeps the first line.",
        "//! An empty first line leaves the value empty.",
        "//! When the echoed output has no newline, cvmfs2 -o parse waits.",
        "//! When no word remains and no dropped word contains n, echo leaves the value empty.",
        "//! eessi.io.conf stores DIRECT when the value is empty and the client profile is single.",
        "//! Parsing replaces @fqrn@ with the fully qualified repository name and @org@ with the unqualified repository name.",
        "//! The run fails on those two templates.",
        "//! One internal space stays allowed, because that echo keeps a single space.",
        "//! A rejected proxy value fails the run before the tool download.",
        "//! The container home is set with --home.",
        "//! Apptainer 1.6 ignores --env HOME.",
        "//! A colon in the home path fails the run, because Apptainer treats --home as a source and destination pair.",
        "//! A relative home path is resolved against the working directory.",
        "//! A newline or a carriage return in the home path fails the run.",
        "//! An empty or unset HOME uses /tmp.",
    });
    try expectOrder(howto, &.{
        "Apptainer fusemounts =software.eessi.io= in the EESSI client image =docker://ghcr.io/eessi/client:rocky8=.",
        "That image includes curl and has no xz.",
        "With no mount, a missing apptainer fails the run before the tool download.",
        "The program downloads the tools on the host and extracts them there before the re-exec.",
        "=CVMFS_HTTP_PROXY= is bind-mounted into the client configuration when it is set.",
        "The run fails on a newline, a carriage return, a NUL byte, a single quote, or a tab.",
        "=BashOptionsManager= prints the value with an unquoted echo.",
        "That echo drops a leading or trailing space or tab and collapses an interior run of spaces or tabs to one space.",
        "An asterisk, a question mark, or an opening bracket expands when a file name in a parsed config directory matches.",
        "The run fails on those bytes.",
        "A first word that is a dash followed only by n, e, and E is an echo flag.",
        "Echo drops every leading word of that form.",
        "Echo prints the words after the last dropped word.",
        "In the dropped words, e turns backslash escapes on, E turns them off, and the last of those letters wins.",
        "When a dropped word contains n, echo adds no newline after the printed words.",
        "With escapes on, backslash-c ends the output and adds no newline.",
        "When the echoed output contains a newline, cvmfs2 -o parse keeps the first line.",
        "An empty first line leaves the value empty.",
        "When the echoed output has no newline, cvmfs2 -o parse waits.",
        "When no word remains and no dropped word contains n, echo leaves the value empty.",
        "eessi.io.conf stores DIRECT when the value is empty and the client profile is single.",
        "Parsing replaces @fqrn@ with the fully qualified repository name and @org@ with the unqualified repository name.",
        "The run fails on those two templates.",
        "One internal space stays allowed, because that echo keeps a single space.",
        "A rejected proxy value fails the run before the tool download.",
        "The container home is set with =--home=.",
        "Apptainer 1.6 ignores =--env HOME=.",
        "A colon in the home path fails the run, because Apptainer treats =--home= as a source and destination pair.",
        "A relative home path is resolved against the working directory.",
        "A newline or a carriage return in the home path fails the run.",
        "An empty or unset =HOME= uses =/tmp=.",
    });

    const reexec = try sliceBetween(source, "fn maybeReexec(s: *Smoke, init: []const u8, eessi_version: []const u8) void {", "\npub fn reexecArgv(");
    try expectOrder(reexec, &.{
        "if (std.mem.eql(u8, via, \"host\"))",
        "apptainer is not installed",
        "containerHome(s.a, s.get(\"HOME\"), cwd)",
        "hostCvmfsProxy(s.get(\"CVMFS_HTTP_PROXY\")",
        "ensureTools(s);",
        "s.writeFile(conf, text);",
        "reexecArgv(",
    });

    const reuse = try sliceBetween(source, "fn reuseDownloaded(s: *Smoke, bindir: []const u8) bool {", "\nfn ensureTools(");
    try expectOrder(reuse, &.{
        "SMOKE_INSIDE_APPTAINER",
        "inside.len == 0",
        "SMOKE_TOOLS_READY",
        "flag, \"1\"",
        "published_tools",
        "executable(",
    });

    const tools = try sliceBetween(source, "fn ensureTools(s: *Smoke) void {", "\nfn linkUnpacked(");
    try expectOrder(tools, &.{
        "if (reuseDownloaded(s, bindir)) {",
        "using the tools downloaded before the re-exec",
        "} else {",
        "download published releases",
        "installTool(s, repo, arch, bindir, cache);",
    });
}

test "load EESSI follows the download in run and in the models" {
    const source = try readRepo("examples/integration-smoke.zig");
    defer std.testing.allocator.free(source);
    const lean_model = try readRepo("formal/ComparatorChallenges/IntegrationSmokeModel.lean");
    defer std.testing.allocator.free(lean_model);
    const lean_solution = try readRepo("formal/IntegrationSmoke.lean");
    defer std.testing.allocator.free(lean_solution);
    const lean = try std.mem.concat(std.testing.allocator, u8, &.{ lean_model, "\n", lean_solution });
    defer std.testing.allocator.free(lean);
    const lean_swap = try readRepo("formal/IntegrationSmoke-broken-order.lean");
    defer std.testing.allocator.free(lean_swap);
    const tla = try readRepo("formal/IntegrationSmoke.tla");
    defer std.testing.allocator.free(tla);
    const cfg = try readRepo("formal/IntegrationSmoke.cfg");
    defer std.testing.allocator.free(cfg);
    const cfg_swap = try readRepo("formal/IntegrationSmoke-broken-order.cfg");
    defer std.testing.allocator.free(cfg_swap);

    const run = try sliceBetween(source, "fn run(s: *Smoke) void {", "\npub fn main(");
    try expectOrder(run, &.{
        "maybeReexec(s, init, version);",
        "ensureTools(s);",
        "load EESSI",
        "loadEessi(s, init, false);",
    });

    try expectOrder(lean, &.{
        "| .download => 0",
        "| .loadEessi => 1",
        "mayFollow .download .loadEessi = true",
    });
    try expectOrder(lean_swap, &.{
        "| .download => 1",
        "| .loadEessi => 0",
    });
    try std.testing.expect(std.mem.indexOf(u8, lean, "| .download => 1") == null);
    try std.testing.expect(std.mem.indexOf(u8, lean_swap, "| .download => 0") == null);

    try expectOrder(tla, &.{
        "step 0 download, 1 load EESSI, 2 guard, 3 prepare, 4 stamp,",
        "Install ==",
        "/\\ step = 0",
        "/\\ step' = 1",
        "/\\ step \\in 1..7",
        "SkipStep /\\ step = 4",
    });
    try std.testing.expect(std.mem.indexOf(u8, cfg, "SkipStep = FALSE") != null);
    try std.testing.expect(std.mem.indexOf(u8, cfg_swap, "SkipStep = TRUE") != null);
}
