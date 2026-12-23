//! Prometheus text and short JSON status from one pipeline result file
//! (parity port of `src/metrics.rs`).

const std = @import("std");
const eb = @import("eb_common");
const summary_mod = @import("summary.zig");

const Allocator = std.mem.Allocator;

pub const LINE_STATUSES = [_][]const u8{ "failed", "pending", "refused", "skipped", "success" };

pub const PhaseStatus = struct {
    name: []const u8,
    status: []const u8,
};

pub const Status = struct {
    site: []const u8,
    target: []const u8,
    build_type: []const u8,
    run_id: []const u8,
    sharded: bool,
    exit_code: i32,
    ended_at_seconds: f64,
    duration_seconds: f64,
    /// Counts in `LINE_STATUSES` order (`failed`, `pending`, `refused`, `skipped`, `success`).
    counts: [5]u64,
    phases: []const PhaseStatus,

    pub fn ok(self: *const Status) bool {
        return self.exit_code == 0;
    }

    pub fn countOf(self: *const Status, name: []const u8) u64 {
        for (LINE_STATUSES, 0..) |st, idx| {
            if (std.mem.eql(u8, st, name)) return self.counts[idx];
        }
        return 0;
    }
};

pub const StatusResult = union(enum) {
    ok: Status,
    err: []u8,
};

fn statusIndex(name: []const u8) ?usize {
    for (LINE_STATUSES, 0..) |st, idx| {
        if (std.mem.eql(u8, st, name)) return idx;
    }
    return null;
}

fn needStr(a: Allocator, obj: std.json.ObjectMap, key: []const u8) !union(enum) { ok: []const u8, err: []u8 } {
    if (obj.get(key)) |v| {
        if (v == .string) return .{ .ok = v.string };
    }
    return .{ .err = try std.fmt.allocPrint(a, "result.{s} must be a string", .{key}) };
}

pub fn fromResult(a: Allocator, v: std.json.Value) !StatusResult {
    if (v != .object) {
        return .{ .err = try a.dupe(u8, "result must be a JSON object") };
    }
    const obj = v.object;

    const kind = switch (try needStr(a, obj, "kind")) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    if (!std.mem.eql(u8, kind, "result")) {
        return .{ .err = try std.fmt.allocPrint(a, "metrics reads a result file, found kind `{s}`", .{kind}) };
    }

    if (obj.get("schema_version")) |sv| {
        const ver = eb.jsonAsU64(sv);
        if (ver == null or ver.? != 1) {
            return .{ .err = try a.dupe(u8, "result.schema_version must be 1") };
        }
    }

    const exit_i64 = blk: {
        const raw = obj.get("exit_code") orelse return .{ .err = try a.dupe(u8, "result.exit_code must be an integer") };
        break :blk eb.jsonAsI64(raw) orelse return .{ .err = try a.dupe(u8, "result.exit_code must be an integer") };
    };
    if (exit_i64 < std.math.minInt(i32) or exit_i64 > std.math.maxInt(i32)) {
        return .{ .err = try a.dupe(u8, "result.exit_code is out of range") };
    }
    const exit_code: i32 = @intCast(exit_i64);

    const sharded = blk: {
        const raw = obj.get("sharded") orelse return .{ .err = try a.dupe(u8, "result.sharded must be a boolean") };
        if (raw != .bool) return .{ .err = try a.dupe(u8, "result.sharded must be a boolean") };
        break :blk raw.bool;
    };

    const ended_str = switch (try needStr(a, obj, "ended_at")) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    const ended_at_seconds = eb.parseRfc3339Seconds(ended_str) orelse {
        return .{ .err = try std.fmt.allocPrint(a, "result.ended_at must be RFC 3339: invalid timestamp `{s}`", .{ended_str}) };
    };

    const duration_seconds = blk: {
        const raw = obj.get("duration_seconds") orelse return .{ .err = try a.dupe(u8, "result.duration_seconds must be a finite non-negative number") };
        const f = eb.jsonAsF64(raw) orelse return .{ .err = try a.dupe(u8, "result.duration_seconds must be a finite non-negative number") };
        if (!summary_mod.durationFits(f)) {
            if (!std.math.isFinite(f) or f < 0.0) {
                return .{ .err = try a.dupe(u8, "result.duration_seconds must be a finite non-negative number") };
            }
            return .{ .err = try a.dupe(u8, "result.duration_seconds must be a finite non-negative number that fits in 64 bits") };
        }
        break :blk f;
    };

    var counts = [_]u64{ 0, 0, 0, 0, 0 };
    if (obj.get("counts")) |raw_counts| {
        if (raw_counts != .object) {
            return .{ .err = try a.dupe(u8, "result.counts must be an object") };
        }
        var it = raw_counts.object.iterator();
        while (it.next()) |ent| {
            const k = ent.key_ptr.*;
            const idx = statusIndex(k) orelse {
                return .{ .err = try std.fmt.allocPrint(a, "result.counts has unknown status `{s}`", .{k}) };
            };
            const n = eb.jsonAsU64(ent.value_ptr.*) orelse {
                return .{ .err = try std.fmt.allocPrint(a, "result.counts.{s} must be a non-negative integer", .{k}) };
            };
            counts[idx] = n;
        }
    } else if (obj.get("lines")) |raw_lines| {
        if (raw_lines != .array) {
            return .{ .err = try a.dupe(u8, "result.lines must be an array") };
        }
        for (raw_lines.array.items, 0..) |item, i| {
            if (item != .object) {
                return .{ .err = try std.fmt.allocPrint(a, "result.lines[{d}] must be an object", .{i}) };
            }
            const st_val = item.object.get("status") orelse {
                return .{ .err = try std.fmt.allocPrint(a, "result.lines[{d}].status must be a string", .{i}) };
            };
            if (st_val != .string) {
                return .{ .err = try std.fmt.allocPrint(a, "result.lines[{d}].status must be a string", .{i}) };
            }
            const idx = statusIndex(st_val.string) orelse {
                return .{ .err = try std.fmt.allocPrint(a, "result.lines[{d}].status has unknown value `{s}`", .{ i, st_val.string }) };
            };
            counts[idx] += 1;
        }
    }

    var phases: std.ArrayList(PhaseStatus) = .empty;
    var seen_phases: std.StringHashMapUnmanaged(void) = .{};
    if (obj.get("phases")) |raw_phases| {
        if (raw_phases != .array) {
            return .{ .err = try a.dupe(u8, "result.phases must be an array") };
        }
        for (raw_phases.array.items, 0..) |item, i| {
            if (item != .object) {
                return .{ .err = try std.fmt.allocPrint(a, "result.phases[{d}] must be an object", .{i}) };
            }
            const name_val = item.object.get("name") orelse {
                return .{ .err = try std.fmt.allocPrint(a, "result.phases[{d}].name must be a string", .{i}) };
            };
            if (name_val != .string) {
                return .{ .err = try std.fmt.allocPrint(a, "result.phases[{d}].name must be a string", .{i}) };
            }
            const st_val = item.object.get("status") orelse {
                return .{ .err = try std.fmt.allocPrint(a, "result.phases[{d}].status must be a string", .{i}) };
            };
            if (st_val != .string) {
                return .{ .err = try std.fmt.allocPrint(a, "result.phases[{d}].status must be a string", .{i}) };
            }
            if (seen_phases.contains(name_val.string)) {
                return .{ .err = try std.fmt.allocPrint(a, "result.phases[{d}] has duplicate name `{s}`", .{ i, name_val.string }) };
            }
            try seen_phases.put(a, name_val.string, {});
            try phases.append(a, .{ .name = name_val.string, .status = st_val.string });
        }
    }

    const site = switch (try needStr(a, obj, "site")) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    const target = switch (try needStr(a, obj, "target")) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    const build_type = switch (try needStr(a, obj, "build_type")) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    const run_id = switch (try needStr(a, obj, "run_id")) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };

    return .{ .ok = .{
        .site = site,
        .target = target,
        .build_type = build_type,
        .run_id = run_id,
        .sharded = sharded,
        .exit_code = exit_code,
        .ended_at_seconds = ended_at_seconds,
        .duration_seconds = duration_seconds,
        .counts = counts,
        .phases = try phases.toOwnedSlice(a),
    } };
}

fn appendEscapedLabel(out: *std.ArrayList(u8), a: Allocator, val: []const u8) Allocator.Error!void {
    var i: usize = 0;
    while (i < val.len) {
        const c = val[i];
        if (c == '\\') {
            try out.appendSlice(a, "\\\\");
            i += 1;
        } else if (c == '\n') {
            try out.appendSlice(a, "\\n");
            i += 1;
        } else if (c == '"') {
            try out.appendSlice(a, "\\\"");
            i += 1;
        } else if (c < 0x20 or c == 0x7f) {
            try out.append(a, '_');
            i += 1;
        } else if (c == 0xC2 and i + 1 < val.len and val[i + 1] == 0x85) {
            try out.append(a, '_');
            i += 2;
        } else if (c == 0xE2 and i + 2 < val.len and val[i + 1] == 0x80 and (val[i + 2] == 0xA8 or val[i + 2] == 0xA9)) {
            try out.append(a, '_');
            i += 3;
        } else {
            try out.append(a, c);
            i += 1;
        }
    }
}

const Label = struct { k: []const u8, v: []const u8 };

fn appendSample(out: *std.ArrayList(u8), a: Allocator, name: []const u8, labels: []const Label, value: []const u8) Allocator.Error!void {
    try out.appendSlice(a, name);
    try out.append(a, '{');
    for (labels, 0..) |l, idx| {
        if (idx > 0) try out.append(a, ',');
        try out.appendSlice(a, l.k);
        try out.appendSlice(a, "=\"");
        try appendEscapedLabel(out, a, l.v);
        try out.append(a, '"');
    }
    try out.appendSlice(a, "} ");
    try out.appendSlice(a, value);
    try out.append(a, '\n');
}

fn appendFamilyHeader(out: *std.ArrayList(u8), a: Allocator, name: []const u8, help: []const u8) Allocator.Error!void {
    if (out.items.len > 0) try out.append(a, '\n');
    try out.appendSlice(a, "# HELP ");
    try out.appendSlice(a, name);
    try out.append(a, ' ');
    try out.appendSlice(a, help);
    try out.appendSlice(a, "\n# TYPE ");
    try out.appendSlice(a, name);
    try out.appendSlice(a, " gauge\n");
}

fn formatPromFloat(a: Allocator, v: f64) Allocator.Error![]u8 {
    // Match Rust `f64::to_string()`: decimal without scientific notation for normal ranges.
    const floor_v = @floor(v);
    if (v == floor_v and v >= -9007199254740992.0 and v <= 9007199254740992.0) {
        return std.fmt.allocPrint(a, "{d}", .{@as(i64, @intFromFloat(v))});
    }
    return std.fmt.allocPrint(a, "{d}", .{v});
}

pub fn prometheus(a: Allocator, s: *const Status) Allocator.Error![]u8 {
    const sharded_s: []const u8 = if (s.sharded) "true" else "false";
    const id = [_]Label{
        .{ .k = "site", .v = s.site },
        .{ .k = "target", .v = s.target },
        .{ .k = "build_type", .v = s.build_type },
        .{ .k = "run_id", .v = s.run_id },
        .{ .k = "sharded", .v = sharded_s },
    };

    var out: std.ArrayList(u8) = .empty;

    try appendFamilyHeader(&out, a, "eb_pipeline_info", "One pipeline run.");
    try appendSample(&out, a, "eb_pipeline_info", &id, "1");

    try appendFamilyHeader(&out, a, "eb_pipeline_exit_code", "Process exit code of the run.");
    try appendSample(&out, a, "eb_pipeline_exit_code", &id, try std.fmt.allocPrint(a, "{d}", .{s.exit_code}));

    try appendFamilyHeader(&out, a, "eb_pipeline_last_run_timestamp_seconds", "Unix timestamp at which the run ended.");
    try appendSample(&out, a, "eb_pipeline_last_run_timestamp_seconds", &id, try formatPromFloat(a, s.ended_at_seconds));

    try appendFamilyHeader(&out, a, "eb_pipeline_last_run_result", "Whether the run succeeded: 1 for success and 0 otherwise.");
    try appendSample(&out, a, "eb_pipeline_last_run_result", &id, if (s.ok()) "1" else "0");

    try appendFamilyHeader(&out, a, "eb_pipeline_last_run_duration_seconds", "Wall-clock duration of the run in seconds.");
    try appendSample(&out, a, "eb_pipeline_last_run_duration_seconds", &id, try formatPromFloat(a, s.duration_seconds));

    try appendFamilyHeader(&out, a, "eb_pipeline_items_built", "Build lines that succeeded.");
    try appendSample(&out, a, "eb_pipeline_items_built", &id, try std.fmt.allocPrint(a, "{d}", .{s.countOf("success")}));

    try appendFamilyHeader(&out, a, "eb_pipeline_items_failed", "Build lines that failed.");
    try appendSample(&out, a, "eb_pipeline_items_failed", &id, try std.fmt.allocPrint(a, "{d}", .{s.countOf("failed")}));

    try appendFamilyHeader(&out, a, "eb_pipeline_lines", "Build lines by status. A status the run did not use is 0.");
    for (LINE_STATUSES, 0..) |st, idx| {
        const labels = [_]Label{ id[0], id[1], id[2], id[3], id[4], .{ .k = "status", .v = st } };
        try appendSample(&out, a, "eb_pipeline_lines", &labels, try std.fmt.allocPrint(a, "{d}", .{s.counts[idx]}));
    }

    try appendFamilyHeader(&out, a, "eb_pipeline_phase", "Recorded outcome of one phase.");
    for (s.phases) |p| {
        const labels = [_]Label{
            id[0],
            id[1],
            id[2],
            id[3],
            id[4],
            .{ .k = "phase", .v = p.name },
            .{ .k = "status", .v = p.status },
        };
        try appendSample(&out, a, "eb_pipeline_phase", &labels, "1");
    }

    return out.toOwnedSlice(a);
}

pub fn statusJson(a: Allocator, s: *const Status) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\n  \"build_type\": ");
    try eb.writeJsonString(&out, a, s.build_type);
    try out.appendSlice(a, ",\n  \"counts\": {\n");
    for (LINE_STATUSES, 0..) |st, idx| {
        if (idx > 0) try out.appendSlice(a, ",\n");
        try out.appendSlice(a, "    ");
        try eb.writeJsonString(&out, a, st);
        try out.print(a, ": {d}", .{s.counts[idx]});
    }
    try out.appendSlice(a, "\n  },\n  \"exit_code\": ");
    try out.print(a, "{d}", .{s.exit_code});
    try out.appendSlice(a, ",\n  \"kind\": \"status\",\n  \"ok\": ");
    try out.appendSlice(a, if (s.ok()) "true" else "false");
    try out.appendSlice(a, ",\n  \"phases\": ");
    if (s.phases.len == 0) {
        try out.appendSlice(a, "[]");
    } else {
        try out.appendSlice(a, "[\n");
        for (s.phases, 0..) |p, idx| {
            if (idx > 0) try out.appendSlice(a, ",\n");
            try out.appendSlice(a, "    {\n      \"name\": ");
            try eb.writeJsonString(&out, a, p.name);
            try out.appendSlice(a, ",\n      \"status\": ");
            try eb.writeJsonString(&out, a, p.status);
            try out.appendSlice(a, "\n    }");
        }
        try out.appendSlice(a, "\n  ]");
    }
    try out.appendSlice(a, ",\n  \"run_id\": ");
    try eb.writeJsonString(&out, a, s.run_id);
    try out.appendSlice(a, ",\n  \"schema_version\": 1,\n  \"sharded\": ");
    try out.appendSlice(a, if (s.sharded) "true" else "false");
    try out.appendSlice(a, ",\n  \"site\": ");
    try eb.writeJsonString(&out, a, s.site);
    try out.appendSlice(a, ",\n  \"target\": ");
    try eb.writeJsonString(&out, a, s.target);
    try out.appendSlice(a, "\n}\n");
    return out.toOwnedSlice(a);
}

test "prometheus and statusJson render expected fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const s: Status = .{
        .site = "test",
        .target = "cpu",
        .build_type = "production",
        .run_id = "r1",
        .sharded = false,
        .exit_code = 0,
        .ended_at_seconds = 1700000000.0,
        .duration_seconds = 12.5,
        .counts = .{ 0, 0, 0, 1, 2 },
        .phases = &.{.{ .name = "build", .status = "ok" }},
    };
    const prom = try prometheus(a, &s);
    try std.testing.expect(std.mem.indexOf(u8, prom, "eb_pipeline_items_built{site=\"test\",target=\"cpu\",build_type=\"production\",run_id=\"r1\",sharded=\"false\"} 2\n") != null);
    const js = try statusJson(a, &s);
    try std.testing.expect(std.mem.indexOf(u8, js, "\"ok\": true") != null);
}

fn resultWithDuration(a: Allocator, duration: []const u8) ![]u8 {
    return std.fmt.allocPrint(a,
        \\{{"kind":"result","site":"s","target":"cpu","build_type":"production","run_id":"r","sharded":false,"exit_code":0,"ended_at":"2026-11-17T20:00:00Z","duration_seconds":{s},"counts":{{"success":1}}}}
    , .{duration});
}

fn expectKeptDuration(duration: []const u8, expected: f64) !void {
    const a = std.testing.allocator;
    const text = try resultWithDuration(a, duration);
    defer a.free(text);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, text, .{});
    defer parsed.deinit();
    const got = try fromResult(a, parsed.value);
    switch (got) {
        .ok => |s| {
            defer a.free(s.phases);
            try std.testing.expectEqual(expected, s.duration_seconds);
        },
        .err => |e| {
            defer a.free(e);
            return error.TestUnexpectedResult;
        },
    }
}

fn expectRefusedDuration(duration: []const u8, msg: []const u8) !void {
    const a = std.testing.allocator;
    const text = try resultWithDuration(a, duration);
    defer a.free(text);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, text, .{});
    defer parsed.deinit();
    const got = try fromResult(a, parsed.value);
    switch (got) {
        .ok => |s| {
            a.free(s.phases);
            return error.TestUnexpectedResult;
        },
        .err => |e| {
            defer a.free(e);
            try std.testing.expectEqualStrings(msg, e);
        },
    }
}

test "fromResult keeps a duration a summary keeps" {
    try expectKeptDuration("12.5", 12.5);
    try expectKeptDuration("0", 0.0);
    try expectKeptDuration("18446744073709549568", 18446744073709549568.0);
    try expectRefusedDuration("-1", "result.duration_seconds must be a finite non-negative number");
    try expectRefusedDuration("1e309", "result.duration_seconds must be a finite non-negative number");
    try expectRefusedDuration("-1e309", "result.duration_seconds must be a finite non-negative number");
    try expectRefusedDuration("1e20", "result.duration_seconds must be a finite non-negative number that fits in 64 bits");
    try expectRefusedDuration("18446744073709551616", "result.duration_seconds must be a finite non-negative number that fits in 64 bits");
}
