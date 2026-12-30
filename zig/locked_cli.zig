//! Command-line behaviour of `eb-pipeline run --locked`.
//! The tests run the eb-pipeline binary that build.zig builds. They do not call the planner.

const std = @import("std");
const eb_pipeline = @import("locked_cli_options").eb_pipeline;

const testing = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const site_toml =
    \\schema_version = 1
    \\kind = "site"
    \\
    \\[site]
    \\name = "example"
    \\
    \\[scheduler]
    \\kind = "local"
    \\
    \\[[targets]]
    \\name = "cpu"
    \\
    \\[filesystems]
    \\scratch = "{s}/scratch"
    \\tmp = "{s}/scratch/tmp"
    \\build_path = "{s}/scratch/build"
    \\install_root = "{s}/software"
    \\log_root = "{s}/logs"
    \\
    \\[modules]
    \\init = []
    \\
;

const Outcome = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    fn end(self: Outcome, a: Allocator) void {
        a.free(self.stdout);
        a.free(self.stderr);
    }
};

const Work = struct {
    tmp: testing.TmpDir,
    root: []u8,
    bin: []u8,

    fn deinit(self: *Work, a: Allocator) void {
        a.free(self.root);
        a.free(self.bin);
        self.tmp.cleanup();
    }
};

/// A scratch site whose paths sit under a fresh directory, plus the installed binary.
fn openWork(a: Allocator) !Work {
    var tmp = testing.tmpDir(.{});
    errdefer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &buf);
    const root = try a.dupe(u8, buf[0..n]);
    errdefer a.free(root);
    const text = try std.fmt.allocPrint(a, site_toml, .{ root, root, root, root, root });
    defer a.free(text);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "site.toml", .data = text });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.list", .data = "Example-1.0.eb\n" });
    try tmp.dir.createDirPath(testing.io, "scratch/tmp");
    try tmp.dir.createDirPath(testing.io, "scratch/build");
    try tmp.dir.createDirPath(testing.io, "software");
    try tmp.dir.createDirPath(testing.io, "logs");
    const bin = try installedBin(a);
    return .{ .tmp = tmp, .root = root, .bin = bin };
}

/// Absolute path of the eb-pipeline binary the tests run.
/// Zig 0.17 records that binary as a path relative to the build root.
/// These tests move to a scratch directory, so the relative path would not be found.
fn installedBin(a: Allocator) ![]u8 {
    if (std.fs.path.isAbsolute(eb_pipeline)) return a.dupe(u8, eb_pipeline);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.cwd().realPathFile(testing.io, eb_pipeline, &buf);
    return a.dupe(u8, buf[0..n]);
}

/// Run `eb-pipeline run` in `cwd` with the site, the list, the target and `extra`.
fn invoke(a: Allocator, bin: []const u8, cwd: []const u8, extra: []const []const u8) !Outcome {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.appendSlice(a, &.{
        bin,
        "run",
        "--site",
        "site.toml",
        "--list",
        "build.list",
        "--target",
        "cpu",
        "--build-type",
        "production",
    });
    try argv.appendSlice(a, extra);
    const result = try std.process.run(a, testing.io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
    });
    const code: u8 = switch (result.term) {
        .exited => |c| c,
        else => {
            a.free(result.stdout);
            a.free(result.stderr);
            return error.TestUnexpectedResult;
        },
    };
    return .{ .code = code, .stdout = result.stdout, .stderr = result.stderr };
}

fn expectCode(got: Outcome, code: u8) !void {
    if (got.code != code) {
        std.debug.print("exit {d}, want {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ got.code, code, got.stdout, got.stderr });
        return error.TestUnexpectedResult;
    }
}

fn expectContains(hay: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, hay, needle) == null) {
        std.debug.print("missing `{s}` in:\n{s}\n", .{ needle, hay });
        return error.TestUnexpectedResult;
    }
}

fn expectAbsent(hay: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, hay, needle) != null) {
        std.debug.print("found `{s}` in:\n{s}\n", .{ needle, hay });
        return error.TestUnexpectedResult;
    }
}

fn fileMissing(dir: Io.Dir, name: []const u8) !void {
    if (dir.statFile(testing.io, name, .{})) |_| {
        std.debug.print("wrote {s}\n", .{name});
        return error.TestUnexpectedResult;
    } else |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    }
}

fn savePlan(a: Allocator, work: *Work) !Outcome {
    return invoke(a, work.bin, work.root, &.{ "--dry-run", "--plan-out", "plan.json" });
}

test "run --help names --locked" {
    const result = try std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ eb_pipeline, "run", "--help" },
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expect(result.term.success());
    try expectContains(result.stdout, "--locked <PLAN>");
    try expectContains(result.stdout, "Run only the plan saved in PLAN");
}

test "--locked without a value is usage" {
    const result = try std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ eb_pipeline, "run", "--locked" },
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| try testing.expectEqual(@as(u8, 2), code),
        else => return error.TestUnexpectedResult,
    }
    try expectContains(result.stderr, "--locked requires a value");
}

test "--locked - is usage" {
    const a = testing.allocator;
    var work = try openWork(a);
    defer work.deinit(a);
    const got = try invoke(a, work.bin, work.root, &.{ "--locked", "-" });
    defer got.end(a);
    try expectCode(got, 2);
    try expectContains(got.stderr, "--locked must name a file");
}

test "a missing plan file is usage" {
    const a = testing.allocator;
    var work = try openWork(a);
    defer work.deinit(a);
    const got = try invoke(a, work.bin, work.root, &.{ "--locked", "missing.json" });
    defer got.end(a);
    try expectCode(got, 2);
    try expectContains(got.stderr, "cannot read --locked missing.json");
}

test "a result document and a repeated key are usage" {
    const a = testing.allocator;
    var work = try openWork(a);
    defer work.deinit(a);
    try work.tmp.dir.writeFile(testing.io, .{ .sub_path = "result.json", .data = "{\"kind\":\"result\"}\n" });
    const result_doc = try invoke(a, work.bin, work.root, &.{ "--locked", "result.json" });
    defer result_doc.end(a);
    try expectCode(result_doc, 2);
    try expectContains(result_doc.stderr, "is not an eb-pipeline plan");

    try work.tmp.dir.writeFile(testing.io, .{ .sub_path = "twice.json", .data = "{\"kind\":\"plan\",\"kind\":\"plan\"}\n" });
    const twice = try invoke(a, work.bin, work.root, &.{ "--locked", "twice.json" });
    defer twice.end(a);
    try expectCode(twice, 2);
    try expectContains(twice.stderr, "a repeated key");
}

test "a saved dry-run plan runs and a changed list is refused before any output file" {
    const a = testing.allocator;
    var work = try openWork(a);
    defer work.deinit(a);

    const saved = try savePlan(a, &work);
    defer saved.end(a);
    try expectCode(saved, 0);
    try expectContains(saved.stdout, "Example-1.0.eb");
    try expectContains(saved.stderr, "dry run: nothing executed");

    const locked = try invoke(a, work.bin, work.root, &.{ "--dry-run", "--locked", "plan.json" });
    defer locked.end(a);
    try expectCode(locked, 0);
    try testing.expectEqualStrings(saved.stdout, locked.stdout);

    try work.tmp.dir.writeFile(testing.io, .{ .sub_path = "build.list", .data = "Example-1.1.eb\n" });
    const refused = try invoke(a, work.bin, work.root, &.{
        "--dry-run",
        "--locked",
        "plan.json",
        "--plan-out",
        "other.json",
        "--result",
        "result.json",
        "--metrics-file",
        "metrics.txt",
        "--summary",
        "summary.txt",
    });
    defer refused.end(a);
    try expectCode(refused, 78);
    try expectContains(refused.stderr, "differs from the plan this run computes at phases");
    try expectContains(refused.stderr, "nothing was started");
    try testing.expectEqual(@as(usize, 0), refused.stdout.len);
    try fileMissing(work.tmp.dir, "other.json");
    try fileMissing(work.tmp.dir, "result.json");
    try fileMissing(work.tmp.dir, "metrics.txt");
    try fileMissing(work.tmp.dir, "summary.txt");

    const unlocked = try invoke(a, work.bin, work.root, &.{ "--dry-run", "--plan-out", "unlocked.json" });
    defer unlocked.end(a);
    try expectCode(unlocked, 0);
    try expectContains(unlocked.stdout, "Example-1.1.eb");
    try expectAbsent(unlocked.stderr, "nothing was started");
}

test "whitespace in the saved plan still matches" {
    const a = testing.allocator;
    var work = try openWork(a);
    defer work.deinit(a);
    const saved = try savePlan(a, &work);
    defer saved.end(a);
    try expectCode(saved, 0);
    const bytes = try work.tmp.dir.readFileAlloc(testing.io, "plan.json", a, .limited(1 << 20));
    defer a.free(bytes);
    const open = std.mem.indexOfScalar(u8, bytes, '{') orelse return error.TestUnexpectedResult;
    const spaced = try std.fmt.allocPrint(a, "{s}\n {s}", .{ bytes[0 .. open + 1], bytes[open + 1 ..] });
    defer a.free(spaced);
    try work.tmp.dir.writeFile(testing.io, .{ .sub_path = "spaced.json", .data = spaced });
    const locked = try invoke(a, work.bin, work.root, &.{ "--dry-run", "--locked", "spaced.json" });
    defer locked.end(a);
    try expectCode(locked, 0);
    try testing.expectEqualStrings(saved.stdout, locked.stdout);
}

test "the stand-in run id of eb-pipeline plan is usage" {
    const a = testing.allocator;
    var work = try openWork(a);
    defer work.deinit(a);
    const saved = try savePlan(a, &work);
    defer saved.end(a);
    try expectCode(saved, 0);
    const bytes = try work.tmp.dir.readFileAlloc(testing.io, "plan.json", a, .limited(1 << 20));
    defer a.free(bytes);
    const key = "\n  \"run_id\": \"";
    const at = std.mem.indexOf(u8, bytes, key) orelse return error.TestUnexpectedResult;
    const start = at + key.len;
    const end = std.mem.indexOfScalarPos(u8, bytes, start, '"') orelse return error.TestUnexpectedResult;
    const stand = try std.fmt.allocPrint(a, "{s}<run-id>{s}", .{ bytes[0..start], bytes[end..] });
    defer a.free(stand);
    try work.tmp.dir.writeFile(testing.io, .{ .sub_path = "stand.json", .data = stand });
    const got = try invoke(a, work.bin, work.root, &.{ "--dry-run", "--locked", "stand.json" });
    defer got.end(a);
    try expectCode(got, 2);
    try expectContains(got.stderr, "holds the stand-ins of eb-pipeline plan");
}

test "a given run id or log stamp that differs is refused" {
    const a = testing.allocator;
    var work = try openWork(a);
    defer work.deinit(a);
    const saved = try savePlan(a, &work);
    defer saved.end(a);
    try expectCode(saved, 0);

    const run_id = try invoke(a, work.bin, work.root, &.{ "--dry-run", "--locked", "plan.json", "--run-id", "other-run" });
    defer run_id.end(a);
    try expectCode(run_id, 78);
    try expectContains(run_id.stderr, "nothing was started");

    const stamp = try invoke(a, work.bin, work.root, &.{ "--dry-run", "--locked", "plan.json", "--log-stamp", "20000101_000000" });
    defer stamp.end(a);
    try expectCode(stamp, 78);
    try expectContains(stamp.stderr, "at log_dir");
    try expectContains(stamp.stderr, "nothing was started");
}

test "the plan file must differ from the output paths" {
    const a = testing.allocator;
    var work = try openWork(a);
    defer work.deinit(a);
    const saved = try savePlan(a, &work);
    defer saved.end(a);
    try expectCode(saved, 0);

    const outs = [_][]const []const u8{
        &.{ "--dry-run", "--locked", "plan.json", "--plan-out", "plan.json" },
        &.{ "--dry-run", "--locked", "plan.json", "--result", "plan.json" },
        &.{ "--dry-run", "--locked", "plan.json", "--metrics-file", "plan.json" },
        &.{ "--dry-run", "--locked", "plan.json", "--result", "result.json", "--summary", "plan.json" },
    };
    const needles = [_][]const u8{
        "--locked and --plan-out must name different files",
        "--locked and --result must name different files",
        "--locked and --metrics-file must name different files",
        "--locked and --summary must name different files",
    };
    for (outs, needles) |extra, needle| {
        const got = try invoke(a, work.bin, work.root, extra);
        defer got.end(a);
        try expectCode(got, 2);
        try expectContains(got.stderr, needle);
    }
}

test "a differing plan is refused before --verify-install" {
    const a = testing.allocator;
    var work = try openWork(a);
    defer work.deinit(a);
    const saved = try savePlan(a, &work);
    defer saved.end(a);
    try expectCode(saved, 0);

    try work.tmp.dir.writeFile(testing.io, .{ .sub_path = "build.list", .data = "Example-1.1.eb\n" });
    const early = try invoke(a, work.bin, work.root, &.{ "--dry-run", "--locked", "plan.json", "--verify-install" });
    defer early.end(a);
    try expectCode(early, 78);
    try expectContains(early.stderr, "differs from the plan this run computes at phases");
    try expectAbsent(early.stderr, "install --verify");

    try work.tmp.dir.writeFile(testing.io, .{ .sub_path = "build.list", .data = "Example-1.0.eb\n" });
    const gate = try invoke(a, work.bin, work.root, &.{ "--dry-run", "--locked", "plan.json", "--verify-install" });
    defer gate.end(a);
    try expectAbsent(gate.stderr, "differs from the plan this run computes");
    try expectContains(gate.stderr, "install --verify");
}

test "a saved input record with no attestation on this run is refused" {
    const a = testing.allocator;
    var work = try openWork(a);
    defer work.deinit(a);
    const saved = try savePlan(a, &work);
    defer saved.end(a);
    try expectCode(saved, 0);
    const bytes = try work.tmp.dir.readFileAlloc(testing.io, "plan.json", a, .limited(1 << 20));
    defer a.free(bytes);
    const open = std.mem.indexOf(u8, bytes, "{\n") orelse return error.TestUnexpectedResult;
    const with_att = try std.fmt.allocPrint(a, "{s}  \"input_attestation\": {{\"record_sha256\": \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\", \"proof\": {{}}}},\n{s}", .{
        bytes[0 .. open + 2],
        bytes[open + 2 ..],
    });
    defer a.free(with_att);
    try work.tmp.dir.writeFile(testing.io, .{ .sub_path = "attested.json", .data = with_att });
    const got = try invoke(a, work.bin, work.root, &.{ "--dry-run", "--locked", "attested.json", "--result", "result.json" });
    defer got.end(a);
    try expectCode(got, 78);
    try expectContains(got.stderr, "this run records no input attestation");
    try expectContains(got.stderr, "nothing was started");
    try fileMissing(work.tmp.dir, "result.json");
}
