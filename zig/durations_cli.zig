//! Command-line behaviour of `eb-pipeline status --durations`.
//! The tests run the eb-pipeline binary that build.zig builds.

const std = @import("std");
const eb_pipeline = @import("durations_cli_options").eb_pipeline;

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

const summary_json =
    \\{"schema_version":1,"kind":"summary","tool":"eb-pipeline test","site":"example","run":"20260102_000000","updated_at":"2026-01-02T00:00:00+00:00","exit_code":1,"status":"failed","targets":[{"name":"cpu","command":"run","build_type":"production","run_id":"r","list":"list.txt","log_dir":"logs/cpu","started_at":"2026-01-02T00:00:00+00:00","ended_at":"2026-01-02T00:01:30+00:00","duration_seconds":90,"exit_code":1,"status":"failed","counts":{"failed":1},"phases":[{"name":"fetch","status":"ok","exit_code":0,"duration_seconds":12.5},{"name":"build","status":"failed","exit_code":1,"duration_seconds":65},{"name":"logs","status":"ok"}],"packages":[{"easyconfig":"Bar-2.0.eb","unit":"all","phase":"build","status":"failed","exit_code":1,"duration_seconds":3.2,"log":"bar.log"}]}]}
;

const broken_json =
    \\{"schema_version":1,"kind":"summary","tool":"eb-pipeline test","site":"example","run":"20260101_000000","updated_at":"2026-01-01T00:00:00+00:00","exit_code":0,"status":"success","targets":[{"name":"cpu","command":"run","build_type":"production","run_id":"r","list":"list.txt","log_dir":"logs/cpu","started_at":"2026-01-01T00:00:00+00:00","ended_at":"2026-01-01T00:00:01+00:00","duration_seconds":null,"exit_code":0,"status":"success","counts":{},"phases":[{"name":"build","status":"ok","duration_seconds":-2},{"name":"logs","status":"ok","duration_seconds":"later"}],"packages":[]}]}
;

const Outcome = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,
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

/// A scratch site with two recorded runs, plus the installed binary.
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
    try tmp.dir.createDirPath(testing.io, "scratch/tmp");
    try tmp.dir.createDirPath(testing.io, "scratch/build");
    try tmp.dir.createDirPath(testing.io, "software");
    try tmp.dir.createDirPath(testing.io, "logs/20260102_000000");
    try tmp.dir.createDirPath(testing.io, "logs/20260101_000000");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "logs/20260102_000000/summary.json", .data = summary_json });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "logs/20260101_000000/summary.json", .data = broken_json });
    const bin = try installedBin(a);
    return .{ .tmp = tmp, .root = root, .bin = bin };
}

/// Absolute path of the eb-pipeline binary the tests run.
/// Zig 0.17.1 records that binary as a path relative to the build root.
/// These tests move to a scratch directory, so the relative path would not be found.
fn installedBin(a: Allocator) ![]u8 {
    if (std.fs.path.isAbsolute(eb_pipeline)) return a.dupe(u8, eb_pipeline);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.cwd().realPathFile(testing.io, eb_pipeline, &buf);
    return a.dupe(u8, buf[0..n]);
}

/// Run `status` with `argv_tail` and no site flag.
fn invokeRaw(a: Allocator, w: *const Work, argv_tail: []const []const u8) !Outcome {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.appendSlice(a, &.{ w.bin, "status" });
    try argv.appendSlice(a, argv_tail);
    return finishInvoke(a, w, argv.items);
}

fn invoke(a: Allocator, w: *const Work, extra: []const []const u8) !Outcome {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.appendSlice(a, &.{ w.bin, "status", "--site", "site.toml" });
    try argv.appendSlice(a, extra);
    return finishInvoke(a, w, argv.items);
}

fn finishInvoke(a: Allocator, w: *const Work, argv: []const []const u8) !Outcome {
    const result = try std.process.run(a, testing.io, .{
        .argv = argv,
        .cwd = .{ .path = w.root },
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

test "status --durations prints one step line per phase and marks a missing or invalid duration" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var w = try openWork(testing.allocator);
    defer w.deinit(testing.allocator);

    const plain = try invoke(a, &w, &.{});
    try expectCode(plain, 0);
    try expectAbsent(plain.stdout, "step ");
    try expectContains(plain.stdout, "20260101_000000  ");
    try expectContains(plain.stdout, "invalid target entry in summary");

    const shown = try invoke(a, &w, &.{"--durations"});
    try expectCode(shown, 0);
    try testing.expectEqualStrings("", shown.stderr);
    try expectContains(shown.stdout, "    step fetch  ok           12.5 s\n");
    try expectContains(shown.stdout, "    step build  failed   1 min 05 s\n");
    try expectContains(shown.stdout, "    step logs   ok                -\n");
    try expectContains(shown.stdout, "    step build  ok          invalid\n");
    try expectContains(shown.stdout, "    step logs   ok          invalid\n");
    try expectContains(shown.stdout, "-  no packages\n");
    try expectAbsent(shown.stdout, "invalid target entry in summary");

    const again = try invoke(a, &w, &.{ "--durations", "--durations" });
    try expectCode(again, 0);
    try testing.expectEqualStrings(shown.stdout, again.stdout);

    const lined = try invoke(a, &w, &.{ "--lines", "--durations", "--last", "1" });
    try expectCode(lined, 0);
    try expectContains(lined.stdout, "    Bar-2.0.eb  failed  bar.log  3.2 s\n");

    const json = try invoke(a, &w, &.{ "--durations", "--format", "json" });
    try expectCode(json, 0);
    try expectContains(json.stdout, "\"durations\": [");
    try expectContains(json.stdout, "\"duration\": \"invalid\"");

    const plain_again = try invoke(a, &w, &.{});
    try testing.expectEqualStrings(plain.stdout, plain_again.stdout);
    try testing.expectEqualStrings(plain.stderr, plain_again.stderr);
}

test "status --durations is refused with --compare and takes no value" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var w = try openWork(testing.allocator);
    defer w.deinit(testing.allocator);

    const both = try invoke(a, &w, &.{ "--durations", "--compare", "20260101_000000" });
    try expectCode(both, 2);
    try testing.expectEqualStrings("", both.stdout);
    try expectContains(both.stderr, "--durations cannot be used with --compare");

    const valued = try invoke(a, &w, &.{"--durations=1"});
    try expectCode(valued, 2);
    try testing.expectEqualStrings("", valued.stdout);
    try expectContains(valued.stderr, "unexpected argument `--durations=1`");

    const empty = try invoke(a, &w, &.{"--durations="});
    try expectCode(empty, 2);
    try testing.expectEqualStrings("", empty.stdout);
    try expectContains(empty.stderr, "unexpected argument `--durations=`");

    const separate = try invoke(a, &w, &.{ "--durations", "1" });
    try expectCode(separate, 2);
    try testing.expectEqualStrings("", separate.stdout);
    try expectContains(separate.stderr, "unexpected argument `1`");

    const reversed = try invoke(a, &w, &.{ "--compare", "20260101_000000", "--durations" });
    try expectCode(reversed, 2);
    try testing.expectEqualStrings("", reversed.stdout);
    try testing.expectEqualStrings(both.stderr, reversed.stderr);

    const equated = try invoke(a, &w, &.{ "--durations", "--compare=20260101_000000" });
    try expectCode(equated, 2);
    try testing.expectEqualStrings("", equated.stdout);
    try testing.expectEqualStrings(both.stderr, equated.stderr);

    const bad_stamp = try invoke(a, &w, &.{ "--durations", "--compare", "not-a-stamp" });
    try expectCode(bad_stamp, 2);
    try testing.expectEqualStrings("", bad_stamp.stdout);
    try testing.expectEqualStrings(both.stderr, bad_stamp.stderr);

    const repeated = try invoke(a, &w, &.{ "--durations", "--last", "1", "--durations", "--durations" });
    const once = try invoke(a, &w, &.{ "--durations", "--last", "1" });
    try expectCode(repeated, 0);
    try expectCode(once, 0);
    try testing.expectEqualStrings(once.stdout, repeated.stdout);
    try testing.expectEqualStrings(once.stderr, repeated.stderr);

    const json_eq = try invoke(a, &w, &.{ "--durations", "--format=json", "--last", "1" });
    try expectCode(json_eq, 0);
    try expectContains(json_eq.stdout, "\"durations\": [");
    try expectAbsent(json_eq.stdout, "invalid target entry in summary");

    const help = try invoke(a, &w, &.{ "--help", "--durations", "--compare", "20260101_000000" });
    try expectCode(help, 0);
    try expectContains(help.stdout, "--durations        Under each target, list the duration of each step");

    const no_site = try invokeRaw(a, &w, &.{ "--durations", "--compare", "20260101_000000" });
    try expectCode(no_site, 2);
    try testing.expectEqualStrings("", no_site.stdout);
    try testing.expectEqualStrings(both.stderr, no_site.stderr);
}

const edge_json =
    \\{"schema_version":1,"kind":"summary","tool":"eb-pipeline test","site":"example","run":"20260104_000000","updated_at":"2026-01-04T00:00:00+00:00","exit_code":1,"status":"failed","targets":[{"name":"cpu","command":"run","build_type":"production","run_id":"r","list":"list.txt","log_dir":"logs/cpu","started_at":"2026-01-04T00:00:00+00:00","ended_at":"2026-01-04T00:01:00+00:00","duration_seconds":-4,"exit_code":1,"status":"failed","counts":{"failed":4,"pending":1},"phases":[{"name":"fetch","status":"ok","duration_seconds":null},{"name":"build","status":"ok"},{"name":"logs","status":"ok","duration_seconds":"later"},{"name":"install","status":"ok","duration_seconds":1e309}],"packages":[{"easyconfig":"Neg-1.eb","unit":"all","phase":"build","status":"failed","exit_code":1,"duration_seconds":-3,"log":"neg.log"},{"easyconfig":"Miss-1.eb","unit":"all","phase":"build","status":"pending","log":""},{"easyconfig":"Null-1.eb","unit":"all","phase":"build","status":"failed","duration_seconds":null,"log":"null.log"},{"easyconfig":"Word-1.eb","unit":"all","phase":"build","status":"failed","duration_seconds":"nope","log":"word.log"},{"easyconfig":"Ok-9.eb","unit":"all","phase":"build","status":"failed","duration_seconds":4.5,"log":"ok.log"}]}]}
;

const clean_bad_json =
    \\{"schema_version":1,"kind":"summary","tool":"eb-pipeline test","site":"example","run":"20260103_000000","updated_at":"2026-01-03T00:00:00+00:00","exit_code":0,"status":"success","targets":[{"name":"cpu","command":"run","build_type":"production","run_id":"r","list":"list.txt","log_dir":"logs/cpu","started_at":"2026-01-03T00:00:00+00:00","ended_at":"2026-01-03T00:00:01+00:00","exit_code":0,"status":"success","counts":{"success":1},"phases":[{"name":"fetch","status":"ok","duration_seconds":-1}],"packages":[{"easyconfig":"Example-1.0.eb","unit":"all","phase":"fetch","status":"success","exit_code":0,"duration_seconds":"soon","log":"example.log"}]}]}
;

/// Write one summary under the scratch log root.
fn writeRun(w: *const Work, stamp: []const u8, json: []const u8) !void {
    const dir = try std.fmt.allocPrint(testing.allocator, "logs/{s}", .{stamp});
    defer testing.allocator.free(dir);
    try w.tmp.dir.createDirPath(testing.io, dir);
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/summary.json", .{dir});
    defer testing.allocator.free(path);
    try w.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = json });
}

test "status --durations keeps missing and invalid durations on targets, phases and packages" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var w = try openWork(testing.allocator);
    defer w.deinit(testing.allocator);
    try writeRun(&w, "20260104_000000", edge_json);
    try writeRun(&w, "20260103_000000", clean_bad_json);

    const plain = try invoke(a, &w, &.{ "--last", "1" });
    try expectCode(plain, 0);
    try testing.expectEqualStrings("", plain.stderr);
    try expectAbsent(plain.stdout, "step ");
    try expectContains(plain.stdout, "duration_seconds must be a finite non-negative number that fits in 64 bits");

    const shown = try invoke(a, &w, &.{ "--durations", "--lines", "--last", "1" });
    try expectCode(shown, 0);
    try testing.expectEqualStrings("", shown.stderr);
    try expectContains(shown.stdout, "invalid  4 failed, 1 pending\n");
    try expectContains(shown.stdout, "    step fetch    ok            -\n");
    try expectContains(shown.stdout, "    step build    ok            -\n");
    try expectContains(shown.stdout, "    step logs     ok      invalid\n");
    try expectContains(shown.stdout, "    step install  ok      invalid\n");
    try expectContains(shown.stdout, "    Neg-1.eb   failed   neg.log  invalid\n");
    try expectContains(shown.stdout, "    Miss-1.eb  pending  -  -\n");
    try expectContains(shown.stdout, "    Null-1.eb  failed   null.log  -\n");
    try expectContains(shown.stdout, "    Word-1.eb  failed   word.log  invalid\n");
    try expectContains(shown.stdout, "    Ok-9.eb    failed   ok.log  4.5 s\n");

    const json = try invoke(a, &w, &.{ "--durations", "--lines", "--format", "json", "--last", "1" });
    try expectCode(json, 0);
    const doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, json.stdout, .{})).object;
    const target = doc.get("runs").?.array.items[0].object.get("summary").?.object.get("targets").?.array.items[0].object;
    try testing.expect(target.get("duration_seconds").? == .null);
    const steps = target.get("durations").?.array.items;
    try testing.expectEqual(@as(usize, 4), steps.len);
    try testing.expectEqualStrings("-", steps[0].object.get("duration").?.string);
    try testing.expect(steps[0].object.get("duration_seconds").? == .null);
    try testing.expectEqualStrings("-", steps[1].object.get("duration").?.string);
    try testing.expect(steps[1].object.get("duration_seconds").? == .null);
    try testing.expectEqualStrings("invalid", steps[2].object.get("duration").?.string);
    try testing.expect(steps[2].object.get("duration_seconds").? == .null);
    try testing.expectEqualStrings("invalid", steps[3].object.get("duration").?.string);
    try testing.expect(steps[3].object.get("duration_seconds").? == .null);
    const lines = target.get("lines").?.array.items;
    try testing.expectEqualStrings("invalid", lines[0].object.get("duration").?.string);
    try testing.expect(lines[0].object.get("duration_seconds").? == .null);
    try testing.expectEqualStrings("-", lines[1].object.get("duration").?.string);
    try testing.expect(lines[1].object.get("duration_seconds") == null);
    try testing.expectEqualStrings("-", lines[2].object.get("duration").?.string);
    try testing.expect(lines[2].object.get("duration_seconds") == null);
    try testing.expectEqualStrings("invalid", lines[3].object.get("duration").?.string);
    try testing.expect(lines[3].object.get("duration_seconds").? == .null);
    try testing.expectEqualStrings("4.5 s", lines[4].object.get("duration").?.string);
    try testing.expectEqual(@as(f64, 4.5), lines[4].object.get("duration_seconds").?.float);

    const problems_one = try invoke(a, &w, &.{ "--problems-only", "--durations", "--lines", "--last", "1" });
    try expectCode(problems_one, 0);
    try testing.expectEqualStrings(shown.stdout, problems_one.stdout);

    const problems = try invoke(a, &w, &.{ "--problems-only", "--durations", "--last", "5" });
    try expectCode(problems, 0);
    try expectContains(problems.stdout, "20260104_000000");
    try expectContains(problems.stdout, "step ");
    try expectAbsent(problems.stdout, "20260103_000000");

    const problems_plain = try invoke(a, &w, &.{ "--problems-only", "--last", "5" });
    try expectCode(problems_plain, 0);
    try expectContains(problems_plain.stdout, "20260103_000000");
    try expectContains(problems_plain.stdout, "invalid target entry in summary");
    try expectAbsent(problems_plain.stdout, "step ");
}
