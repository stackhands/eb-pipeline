//! `run --locked PLAN`: compare the plan a run computes with a saved plan-out document.

const std = @import("std");
const zc = @import("zig_common");
const eb = @import("eb_common");
const list_mod = @import("list");
const plan_mod = @import("plan.zig");
const attest_mod = @import("attest.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const max_plan_bytes: usize = 64 * 1024 * 1024;

pub const Saved = struct {
    path: []const u8,
    doc: Value,
    run_id: []const u8,
    log_stamp: []const u8,
    record_sha256: ?[]const u8,
};

pub const LoadResult = union(enum) {
    ok: Saved,
    err: plan_mod.Fail,
};

pub const Verdict = enum { proceed, refuse };

pub const Identity = struct {
    run_id: []const u8,
    log_stamp: []const u8,
};

/// Whether a run goes on: always without a lock, and with one only when the
/// plan and the input record agree with the saved plan.
pub fn decide(locked: bool, same_plan: bool, attest_ok: bool) Verdict {
    if (!locked) return .proceed;
    if (same_plan and attest_ok) return .proceed;
    return .refuse;
}

/// The run id and log stamp of this run. A given value stays. Without one, a
/// locked run takes the saved plan's value and any other run takes the clock.
pub fn identity(given_run_id: ?[]const u8, given_stamp: ?[]const u8, saved: ?*const Saved, clock_stamp: []const u8) Identity {
    const stamp = given_stamp orelse if (saved) |sv| sv.log_stamp else clock_stamp;
    const run_id = given_run_id orelse if (saved) |sv| sv.run_id else stamp;
    return .{ .run_id = run_id, .log_stamp = stamp };
}

/// A saved input record agrees when the run's record has the same SHA-256.
/// A saved plan without one, as a dry run writes, agrees with any record.
pub fn attestAgrees(saved: ?[]const u8, current: ?[]const u8) bool {
    const s = saved orelse return true;
    const c = current orelse return false;
    return std.mem.eql(u8, s, c);
}

/// The saved plan matches when it equals the live rendering or the dry-run
/// rendering of the computed plan. The two differ only in the worker-status
/// wrapper that a live Slurm run adds.
pub fn sameRendering(live: bool, dry: bool) bool {
    return live or dry;
}

fn isRunId(v: []const u8) bool {
    if (v.len == 0 or v.len > 128) return false;
    if (!std.ascii.isAlphanumeric(v[0])) return false;
    for (v) |c| {
        if (std.ascii.isAlphanumeric(c)) continue;
        switch (c) {
            '.', '_', '-', '+', ':', '@' => {},
            else => return false,
        }
    }
    return true;
}

/// The log stamp in `LOG_ROOT/LOG_STAMP/TARGET`, or in the
/// `LOG_STAMP-resume-preview` directory of a resume preview.
pub fn stampOf(log_dir: []const u8) ?[]const u8 {
    const parent = std.fs.path.dirname(log_dir) orelse return null;
    var name = std.fs.path.basename(parent);
    const preview = "-resume-preview";
    if (std.mem.endsWith(u8, name, preview)) name = name[0 .. name.len - preview.len];
    if (!eb.isLogStamp(name)) return null;
    return name;
}

fn usage(a: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!LoadResult {
    return .{ .err = plan_mod.Fail.usage(try std.fmt.allocPrint(a, fmt, args)) };
}

fn str(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

/// Read a plan document as `run --plan-out` writes it.
pub fn parse(a: Allocator, path: []const u8, text: []const u8) Allocator.Error!LoadResult {
    const doc = std.json.parseFromSliceLeaky(Value, a, text, .{
        .parse_numbers = false,
        .duplicate_field_behavior = .@"error",
    }) catch |err| {
        const detail: []const u8 = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.DuplicateField => "a repeated key",
            error.UnexpectedEndOfInput => "EOF while parsing a value",
            else => @errorName(err),
        };
        return usage(a, "--locked {s}: {s}", .{ path, detail });
    };
    if (doc != .object) return usage(a, "--locked {s} is not an eb-pipeline plan", .{path});
    const obj = doc.object;
    const kind = str(obj, "kind") orelse "";
    if (!std.mem.eql(u8, kind, "plan")) return usage(a, "--locked {s} is not an eb-pipeline plan", .{path});
    const version = obj.get("schema_version") orelse return usage(a, "--locked {s} has no schema_version", .{path});
    const version_ok = version == .number_string and std.mem.eql(u8, version.number_string, "1");
    if (!version_ok) return usage(a, "--locked {s} has a schema_version other than 1", .{path});
    for ([_][]const u8{ "site", "target", "build_type", "list", "log_dir", "run_id" }) |key| {
        if (str(obj, key) == null) return usage(a, "--locked {s}: {s} must be a string", .{ path, key });
    }
    const phases = obj.get("phases") orelse return usage(a, "--locked {s} has no phases", .{path});
    if (phases != .array) return usage(a, "--locked {s}: phases must be an array", .{path});
    const run_id = str(obj, "run_id").?;
    const log_dir = str(obj, "log_dir").?;
    if (std.mem.eql(u8, run_id, "<run-id>") or std.mem.indexOf(u8, log_dir, "/<log-stamp>/") != null) {
        return usage(a, "--locked {s} holds the stand-ins of eb-pipeline plan; write it with run --plan-out", .{path});
    }
    if (!isRunId(run_id)) return usage(a, "--locked {s}: run_id {s} is not a run id", .{ path, run_id });
    const log_stamp = stampOf(log_dir) orelse return usage(a, "--locked {s}: log_dir {s} names no log stamp", .{ path, log_dir });

    var record: ?[]const u8 = null;
    if (obj.get("input_attestation")) |att| {
        if (att != .object) return usage(a, "--locked {s}: input_attestation must be an object", .{path});
        record = str(att.object, "record_sha256") orelse return usage(a, "--locked {s}: input_attestation.record_sha256 must be a string", .{path});
    }
    return .{ .ok = .{
        .path = path,
        .doc = doc,
        .run_id = run_id,
        .log_stamp = log_stamp,
        .record_sha256 = record,
    } };
}

pub fn load(a: Allocator, path: []const u8) !LoadResult {
    const text = eb.readTextFile(a, path, max_plan_bytes) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return usage(a, "cannot read --locked {s}: {s}", .{ path, detail });
    };
    return parse(a, path, text);
}

fn sameObject(x: std.json.ObjectMap, y: std.json.ObjectMap, top: bool) bool {
    var nx: usize = 0;
    var it = x.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        if (top and std.mem.eql(u8, k, "input_attestation")) continue;
        nx += 1;
        const other = y.get(k) orelse return false;
        if (!sameValue(e.value_ptr.*, other)) return false;
    }
    var ny: usize = 0;
    var jt = y.iterator();
    while (jt.next()) |e| {
        if (top and std.mem.eql(u8, e.key_ptr.*, "input_attestation")) continue;
        ny += 1;
    }
    return nx == ny;
}

/// Structural equality of two JSON values: the same keys and values, in any
/// key order and with any whitespace in the text they came from.
pub fn sameValue(x: Value, y: Value) bool {
    if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
    return switch (x) {
        .null => true,
        .bool => |b| b == y.bool,
        .integer => |n| n == y.integer,
        .float => |f| f == y.float,
        .number_string => |s| std.mem.eql(u8, s, y.number_string),
        .string => |s| std.mem.eql(u8, s, y.string),
        .array => |arr| blk: {
            const other = y.array.items;
            if (arr.items.len != other.len) break :blk false;
            for (arr.items, other) |p, q| {
                if (!sameValue(p, q)) break :blk false;
            }
            break :blk true;
        },
        .object => |obj| sameObject(obj, y.object, false),
    };
}

/// Whether two plan documents agree outside `input_attestation`.
pub fn samePlan(saved: Value, computed: Value) bool {
    if (saved != .object or computed != .object) return false;
    return sameObject(saved.object, computed.object, true);
}

/// The first top-level key, in the saved plan's order and then the computed
/// plan's, whose values differ.
pub fn differingKey(saved: Value, computed: Value) ?[]const u8 {
    if (saved != .object or computed != .object) return null;
    var it = saved.object.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        if (std.mem.eql(u8, k, "input_attestation")) continue;
        const other = computed.object.get(k) orelse return k;
        if (!sameValue(e.value_ptr.*, other)) return k;
    }
    var jt = computed.object.iterator();
    while (jt.next()) |e| {
        const k = e.key_ptr.*;
        if (std.mem.eql(u8, k, "input_attestation")) continue;
        if (saved.object.get(k) == null) return k;
    }
    return null;
}

fn render(a: Allocator, plan: *const plan_mod.Plan) !Value {
    var bare = plan.*;
    bare.input_attestation_json = null;
    const text = try plan_mod.planToJson(a, &bare);
    return std.json.parseFromSliceLeaky(Value, a, text, .{
        .parse_numbers = false,
        .duplicate_field_behavior = .@"error",
    }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.UnreadablePlan,
    };
}

pub const CheckResult = union(enum) {
    ok: void,
    err: plan_mod.Fail,
};

/// Compare `plan`, computed by `p`, with `saved`. Nothing starts here.
pub fn check(
    a: Allocator,
    saved: *const Saved,
    p: *const plan_mod.Planner,
    lines: []const list_mod.ListLine,
    shard_units: ?[]const plan_mod.Unit,
    plan: *const plan_mod.Plan,
    env_map: zc.env.Env,
    envp: zc.proc.Envp,
) !CheckResult {
    const computed = try render(a, plan);
    const here = samePlan(saved.doc, computed);
    var other = false;
    if (!here) {
        var flipped = p.*;
        flipped.scope.report_worker = !p.scope.report_worker;
        switch (try plan_mod.buildPlan(a, &flipped, lines, shard_units)) {
            .ok => |alt| other = samePlan(saved.doc, try render(a, &alt)),
            .err => {},
        }
    }
    const same_plan = sameRendering(here, other);
    if (!same_plan) {
        const key = differingKey(saved.doc, computed) orelse "plan";
        return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(a, "--locked {s} differs from the plan this run computes at {s}; nothing was started", .{ saved.path, key })) };
    }

    var current: ?[]const u8 = null;
    if (saved.record_sha256 != null) {
        const site = p.site();
        if (site.attestOn()) |conf| {
            if (p.package_plan_input != null) return .{ .err = plan_mod.Fail.usage("attest needs --list") };
            const site_path = p.scope.site_file orelse return .{ .err = plan_mod.Fail.usage("attest needs the site file path") };
            const req: attest_mod.Request = .{
                .site = site,
                .attest = conf,
                .site_path = site_path,
                .site_bytes = p.scope.site_bytes,
                .list_path = p.list_path,
                .lines = lines,
                .target = p.scope.target.name,
            };
            switch (try attest_mod.recordDigest(a, &req, env_map, envp)) {
                .ok => |sha| current = sha,
                .err => |f| return .{ .err = f },
            }
        }
    }
    const attest_ok = attestAgrees(saved.record_sha256, current);
    if (decide(true, same_plan, attest_ok) == .refuse) {
        const why: []const u8 = if (current == null) "this run records no input attestation" else "the input record differs from the saved one";
        return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(a, "--locked {s}: {s}; nothing was started", .{ saved.path, why })) };
    }
    return .{ .ok = {} };
}

const sample_plan =
    \\{
    \\  "build_type": "production",
    \\  "kind": "plan",
    \\  "lines": 1,
    \\  "list": "list.txt",
    \\  "log_dir": "/logs/20261117_090000/cpu",
    \\  "phases": [
    \\    {
    \\      "commands": [
    \\        {
    \\          "argv": [
    \\            "eb",
    \\            "Foo-1.0.eb"
    \\          ],
    \\          "name": "build:Foo-1.0"
    \\        }
    \\      ],
    \\      "env": {
    \\        "EB_PIPELINE_RUN_ID": "nightly"
    \\      },
    \\      "name": "build",
    \\      "status": "planned"
    \\    }
    \\  ],
    \\  "run_id": "nightly",
    \\  "schema_version": 1,
    \\  "site": "example",
    \\  "target": "cpu"
    \\}
    \\
;

fn testSaved(a: Allocator, text: []const u8) !Saved {
    return switch (try parse(a, "plan.json", text)) {
        .ok => |sv| sv,
        .err => error.TestUnexpectedResult,
    };
}

fn testDoc(a: Allocator, text: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, a, text, .{ .parse_numbers = false, .duplicate_field_behavior = .@"error" });
}

test "a saved plan-out document gives its run id and log stamp" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sv = try testSaved(arena.allocator(), sample_plan);
    try std.testing.expectEqualStrings("nightly", sv.run_id);
    try std.testing.expectEqualStrings("20261117_090000", sv.log_stamp);
    try std.testing.expect(sv.record_sha256 == null);
}

test "a resume preview log directory gives its log stamp" {
    try std.testing.expectEqualStrings("20261117_090000", stampOf("/logs/20261117_090000-resume-preview/cpu").?);
    try std.testing.expect(stampOf("/logs/latest/cpu") == null);
    try std.testing.expect(stampOf("cpu") == null);
}

test "without a lock the run id and log stamp are the ones a run takes today" {
    const clock = "20261118_000000";
    const none = identity(null, null, null, clock);
    try std.testing.expectEqualStrings(clock, none.log_stamp);
    try std.testing.expectEqualStrings(clock, none.run_id);
    const stamp_only = identity(null, "20261117_090000", null, clock);
    try std.testing.expectEqualStrings("20261117_090000", stamp_only.run_id);
    const id_only = identity("R", null, null, clock);
    try std.testing.expectEqualStrings("R", id_only.run_id);
    try std.testing.expectEqualStrings(clock, id_only.log_stamp);
    for ([_]bool{ false, true }) |same| {
        for ([_]bool{ false, true }) |att| {
            try std.testing.expectEqual(Verdict.proceed, decide(false, same, att));
        }
    }
}

test "a locked run takes the saved run id and log stamp unless it is given them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sv = try testSaved(arena.allocator(), sample_plan);
    const taken = identity(null, null, &sv, "20261118_000000");
    try std.testing.expectEqualStrings("nightly", taken.run_id);
    try std.testing.expectEqualStrings("20261117_090000", taken.log_stamp);
    const given = identity("other", "20261118_000000", &sv, "20261119_000000");
    try std.testing.expectEqualStrings("other", given.run_id);
    try std.testing.expectEqualStrings("20261118_000000", given.log_stamp);
    const id_only = identity("other", null, &sv, "20261119_000000");
    try std.testing.expectEqualStrings("other", id_only.run_id);
    try std.testing.expectEqualStrings("20261117_090000", id_only.log_stamp);
    const stamp_only = identity(null, "20261118_000000", &sv, "20261119_000000");
    try std.testing.expectEqualStrings("nightly", stamp_only.run_id);
    try std.testing.expectEqualStrings("20261118_000000", stamp_only.log_stamp);
}

test "a locked run proceeds only when the plan and the input record agree" {
    try std.testing.expectEqual(Verdict.proceed, decide(true, true, true));
    try std.testing.expectEqual(Verdict.refuse, decide(true, false, true));
    try std.testing.expectEqual(Verdict.refuse, decide(true, true, false));
    try std.testing.expectEqual(Verdict.refuse, decide(true, false, false));
    try std.testing.expect(attestAgrees(null, null));
    try std.testing.expect(attestAgrees(null, "ab"));
    try std.testing.expect(attestAgrees("ab", "ab"));
    try std.testing.expect(!attestAgrees("ab", "ac"));
    try std.testing.expect(!attestAgrees("ab", null));
    try std.testing.expect(sameRendering(true, false));
    try std.testing.expect(sameRendering(false, true));
    try std.testing.expect(!sameRendering(false, false));
}

test "a plan compares equal across whitespace and key order and differs on any value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sv = try testSaved(a, sample_plan);
    const compact = try testDoc(a,
        \\{"target":"cpu","site":"example","schema_version":1,"run_id":"nightly","phases":[{"status":"planned","name":"build","env":{"EB_PIPELINE_RUN_ID":"nightly"},"commands":[{"name":"build:Foo-1.0","argv":["eb","Foo-1.0.eb"]}]}],"log_dir":"/logs/20261117_090000/cpu","list":"list.txt","lines":1,"kind":"plan","build_type":"production"}
    );
    try std.testing.expect(samePlan(sv.doc, compact));
    try std.testing.expect(differingKey(sv.doc, compact) == null);

    const changed = try std.mem.replaceOwned(u8, a, sample_plan, "Foo-1.0.eb", "Foo-1.1.eb");
    const other = try testDoc(a, changed);
    try std.testing.expect(!samePlan(sv.doc, other));
    try std.testing.expectEqualStrings("phases", differingKey(sv.doc, other).?);

    const extra = try std.mem.replaceOwned(u8, a, sample_plan, "  \"kind\": \"plan\",", "  \"extra\": \"x\",\n  \"kind\": \"plan\",");
    const extra_doc = try testDoc(a, extra);
    try std.testing.expect(!samePlan(sv.doc, extra_doc));
    try std.testing.expectEqualStrings("extra", differingKey(sv.doc, extra_doc).?);
    try std.testing.expectEqualStrings("extra", differingKey(extra_doc, sv.doc).?);

    const attested = try std.mem.replaceOwned(u8, a, sample_plan, "  \"kind\": \"plan\",", "  \"input_attestation\": {\"record_sha256\": \"ab\", \"proof\": {}},\n  \"kind\": \"plan\",");
    const with_att = try testSaved(a, attested);
    try std.testing.expectEqualStrings("ab", with_att.record_sha256.?);
    try std.testing.expect(samePlan(with_att.doc, sv.doc));
}

test "a document that is not a runnable plan is refused as usage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][]const u8{
        "",
        "[]",
        "{\"kind\": \"result\"}",
        "{\"kind\": \"plan\", \"kind\": \"plan\"}",
    };
    for (cases) |c| {
        switch (try parse(a, "plan.json", c)) {
            .ok => return error.TestUnexpectedResult,
            .err => |f| try std.testing.expectEqual(eb.Exit.usage, f.code),
        }
    }
    const refused = [_][]const u8{
        try std.mem.replaceOwned(u8, a, sample_plan, "\"run_id\": \"nightly\"", "\"run_id\": \"<run-id>\""),
        try std.mem.replaceOwned(u8, a, sample_plan, "/20261117_090000/", "/<log-stamp>/"),
        try std.mem.replaceOwned(u8, a, sample_plan, "\"schema_version\": 1", "\"schema_version\": 2"),
        try std.mem.replaceOwned(u8, a, sample_plan, "\"kind\": \"plan\",", "\"kind\": \"plan\",\n  \"kind\": \"plan\","),
    };
    for (refused) |text| {
        switch (try parse(a, "plan.json", text)) {
            .ok => return error.TestUnexpectedResult,
            .err => |f| try std.testing.expectEqual(eb.Exit.usage, f.code),
        }
    }
}
