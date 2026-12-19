//! Run summary (`summary.json` and `summary.html`) in `<log_root>/<log-stamp>/`,
//! merged across targets under `.summary.lock` with `flock(2)`, plus `status`
//! text and JSON rendering (parity port of `src/summary.rs`).

const std = @import("std");
const linux = std.os.linux;
const build_options = @import("build_options");
const zc = @import("zig_common");
const eb = @import("eb_common");
const plan_mod = @import("plan.zig");
const native_exec = @import("native_exec.zig");
const run_mod = @import("run.zig");

const Allocator = std.mem.Allocator;

pub const SCHEMA_VERSION: u32 = 1;
pub const JSON = "summary.json";
pub const HTML = "summary.html";
const LOCK = ".summary.lock";

pub const CountPair = struct {
    status: []const u8,
    count: usize,
};

pub const PhaseSummary = struct {
    name: []const u8,
    status: []const u8,
    exit_code: ?i32 = null,
    duration_seconds: ?f64 = null,
    reason: ?[]const u8 = null,
};

pub const PackageSummary = struct {
    easyconfig: []const u8,
    module: ?[]const u8 = null,
    unit: []const u8,
    phase: []const u8,
    status: []const u8,
    exit_code: ?i32 = null,
    duration_seconds: ?f64 = null,
    log: []const u8,
    reason: ?[]const u8 = null,
};

pub const TargetSummary = struct {
    name: []const u8,
    command: []const u8,
    build_type: []const u8,
    run_id: []const u8,
    list: []const u8,
    log_dir: []const u8,
    result: ?[]const u8 = null,
    started_at: []const u8,
    ended_at: []const u8,
    duration_seconds: f64,
    exit_code: i32,
    status: []const u8,
    message: ?[]const u8 = null,
    interrupted_by: ?[]const u8 = null,
    counts: []const CountPair,
    phases: []const PhaseSummary,
    packages: []const PackageSummary,
    deselected: []const []const u8 = &.{},
    watch_json: ?std.json.Value = null,
};

pub const Summary = struct {
    schema_version: u32,
    kind: []const u8,
    tool: []const u8,
    site: []const u8,
    run: []const u8,
    updated_at: []const u8,
    exit_code: i32,
    status: []const u8,
    targets: []const TargetSummary,
};

pub const RunEntry = struct {
    run: []const u8,
    dir: []const u8,
    summary: union(enum) {
        ok: Summary,
        err: []const u8,
    },
};

pub fn statusOf(code: i32) []const u8 {
    return switch (code) {
        0 => "success",
        2 => "usage",
        75 => "pending",
        78 => "refused",
        130, 143 => "interrupted",
        else => "failed",
    };
}

pub fn combinedCode(codes: []const i32) i32 {
    const order = [_]i32{ 130, 143, 2, 1, 78 };
    for (order) |c| {
        for (codes) |x| if (x == c) return c;
    }
    var pending: i32 = 0;
    for (codes) |x| {
        if (x == 0) continue;
        if (x == 75) {
            pending = 75;
            continue;
        }
        return x;
    }
    return pending;
}

pub fn runDirOf(log_dir: []const u8) []const u8 {
    return std.fs.path.dirname(log_dir) orelse log_dir;
}

const ParsedSummary = union(enum) {
    current: Summary,
    other_schema: u64,
    err_content: []u8,
    err_kind: []u8,
};

fn parseSummary(a: Allocator, path: []const u8, text: []const u8) !ParsedSummary {
    const val = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |e| {
        return .{ .err_content = try a.dupe(u8, @errorName(e)) };
    };
    if (val != .object) return .{ .err_content = try a.dupe(u8, "not a JSON object") };
    const obj = val.object;

    const kind = blk: {
        if (obj.get("kind")) |k| {
            if (k == .string) break :blk k.string;
        }
        return .{ .err_content = try a.dupe(u8, "missing string `kind`") };
    };
    if (!std.mem.eql(u8, kind, "summary")) {
        return .{ .err_kind = try std.fmt.allocPrint(a, "{s}: kind `{s}` is not `summary`", .{ path, kind }) };
    }

    const version = blk: {
        if (obj.get("schema_version")) |v| {
            if (eb.jsonAsU64(v)) |n| break :blk n;
        }
        return .{ .err_content = try a.dupe(u8, "missing integer `schema_version`") };
    };
    if (version != SCHEMA_VERSION) {
        return .{ .other_schema = version };
    }

    const tool = getStr(obj, "tool") orelse return .{ .err_content = try a.dupe(u8, "missing string `tool`") };
    const site = getStr(obj, "site") orelse return .{ .err_content = try a.dupe(u8, "missing string `site`") };
    const run_s = getStr(obj, "run") orelse return .{ .err_content = try a.dupe(u8, "missing string `run`") };
    const updated_at = getStr(obj, "updated_at") orelse return .{ .err_content = try a.dupe(u8, "missing string `updated_at`") };
    const exit_code_i64 = if (obj.get("exit_code")) |v| (eb.jsonAsI64(v) orelse return .{ .err_content = try a.dupe(u8, "missing integer `exit_code`") }) else return .{ .err_content = try a.dupe(u8, "missing integer `exit_code`") };
    const status = getStr(obj, "status") orelse return .{ .err_content = try a.dupe(u8, "missing string `status`") };

    const raw_targets = blk: {
        if (obj.get("targets")) |tv| {
            if (tv == .array) break :blk tv.array.items;
        }
        return .{ .err_content = try a.dupe(u8, "missing array `targets`") };
    };

    var targets: std.ArrayList(TargetSummary) = .empty;
    for (raw_targets) |tv| {
        if (tv != .object) return .{ .err_content = try a.dupe(u8, "target entry must be object") };
        const to = tv.object;
        const t = (try parseTargetSummary(a, to)) orelse return .{ .err_content = try a.dupe(u8, "invalid target entry in summary") };
        try targets.append(a, t);
    }

    return .{ .current = .{
        .schema_version = SCHEMA_VERSION,
        .kind = kind,
        .tool = tool,
        .site = site,
        .run = run_s,
        .updated_at = updated_at,
        .exit_code = @intCast(exit_code_i64),
        .status = status,
        .targets = try targets.toOwnedSlice(a),
    } };
}

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    if (obj.get(key)) |v| {
        if (v == .string) return v.string;
    }
    return null;
}

fn getOptStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    if (obj.get(key)) |v| {
        if (v == .string) return v.string;
    }
    return null;
}

fn parseTargetSummary(a: Allocator, to: std.json.ObjectMap) Allocator.Error!?TargetSummary {
    const name = getStr(to, "name") orelse return null;
    const command = getStr(to, "command") orelse return null;
    const build_type = getStr(to, "build_type") orelse return null;
    const run_id = getStr(to, "run_id") orelse return null;
    const list = getStr(to, "list") orelse return null;
    const log_dir = getStr(to, "log_dir") orelse return null;
    const started_at = getStr(to, "started_at") orelse return null;
    const ended_at = getStr(to, "ended_at") orelse return null;
    const dur = if (to.get("duration_seconds")) |v| (eb.jsonAsF64(v) orelse return null) else return null;
    const ec = if (to.get("exit_code")) |v| (eb.jsonAsI64(v) orelse return null) else return null;
    const status = getStr(to, "status") orelse return null;

    var counts: std.ArrayList(CountPair) = .empty;
    if (to.get("counts")) |cv| {
        if (cv != .object) return null;
        var keys: std.ArrayList([]const u8) = .empty;
        var it = cv.object.iterator();
        while (it.next()) |ent| try keys.append(a, ent.key_ptr.*);
        std.mem.sort([]const u8, keys.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.lt);
        for (keys.items) |k| {
            const n = eb.jsonAsU64(cv.object.get(k).?) orelse return null;
            try counts.append(a, .{ .status = k, .count = @intCast(n) });
        }
    } else return null;

    var phases: std.ArrayList(PhaseSummary) = .empty;
    if (to.get("phases")) |pv| {
        if (pv != .array) return null;
        for (pv.array.items) |item| {
            if (item != .object) return null;
            const po = item.object;
            const pname = getStr(po, "name") orelse return null;
            const pstatus = getStr(po, "status") orelse return null;
            const pec: ?i32 = if (po.get("exit_code")) |v| (if (v == .null) null else @intCast(eb.jsonAsI64(v) orelse return null)) else null;
            const pdur: ?f64 = if (po.get("duration_seconds")) |v| (if (v == .null) null else (eb.jsonAsF64(v) orelse return null)) else null;
            try phases.append(a, .{
                .name = pname,
                .status = pstatus,
                .exit_code = pec,
                .duration_seconds = pdur,
                .reason = getOptStr(po, "reason"),
            });
        }
    } else return null;

    var packages: std.ArrayList(PackageSummary) = .empty;
    if (to.get("packages")) |pkv| {
        if (pkv != .array) return null;
        for (pkv.array.items) |item| {
            if (item != .object) return null;
            const po = item.object;
            const pec_str = getStr(po, "easyconfig") orelse return null;
            const punit = getStr(po, "unit") orelse return null;
            const pphase = getStr(po, "phase") orelse return null;
            const pstatus = getStr(po, "status") orelse return null;
            const plog = getStr(po, "log") orelse return null;
            const pec: ?i32 = if (po.get("exit_code")) |v| (if (v == .null) null else @intCast(eb.jsonAsI64(v) orelse return null)) else null;
            const pdur: ?f64 = if (po.get("duration_seconds")) |v| (if (v == .null) null else (eb.jsonAsF64(v) orelse return null)) else null;
            try packages.append(a, .{
                .easyconfig = pec_str,
                .module = getOptStr(po, "module"),
                .unit = punit,
                .phase = pphase,
                .status = pstatus,
                .exit_code = pec,
                .duration_seconds = pdur,
                .log = plog,
                .reason = getOptStr(po, "reason"),
            });
        }
    } else return null;

    var deselected: std.ArrayList([]const u8) = .empty;
    if (to.get("deselected")) |dv| {
        if (dv == .array) {
            for (dv.array.items) |item| {
                if (item == .string) try deselected.append(a, item.string);
            }
        }
    }

    const watch_json = if (to.get("watch")) |w| (if (w == .null) null else w) else null;

    return .{
        .name = name,
        .command = command,
        .build_type = build_type,
        .run_id = run_id,
        .list = list,
        .log_dir = log_dir,
        .result = getOptStr(to, "result"),
        .started_at = started_at,
        .ended_at = ended_at,
        .duration_seconds = dur,
        .exit_code = @intCast(ec),
        .status = status,
        .message = getOptStr(to, "message"),
        .interrupted_by = getOptStr(to, "interrupted_by"),
        .counts = try counts.toOwnedSlice(a),
        .phases = try phases.toOwnedSlice(a),
        .packages = try packages.toOwnedSlice(a),
        .deselected = try deselected.toOwnedSlice(a),
        .watch_json = watch_json,
    };
}

pub fn read(a: Allocator, run_dir: []const u8) !union(enum) { ok: Summary, err: []u8 } {
    const path = try std.fs.path.join(a, &.{ run_dir, JSON });
    const text = eb.readTextFile(a, path, 64 * 1024 * 1024) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else if (err == error.NotRegularFile) "not a regular file" else @errorName(err);
        return .{ .err = try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ path, detail }) };
    };
    return switch (try parseSummary(a, path, text)) {
        .current => |s| .{ .ok = s },
        .other_schema => |ver| .{ .err = try std.fmt.allocPrint(a, "{s}: schema_version {d} is not {d}", .{ path, ver, SCHEMA_VERSION }) },
        .err_content => |msg| .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ path, msg }) },
        .err_kind => |msg| .{ .err = msg },
    };
}

pub fn record(a: Allocator, site_name: []const u8, entry: TargetSummary, run_dir: []const u8) !union(enum) { ok: Summary, err: []u8 } {
    native_exec.mkdirAllNative(a, run_dir) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ run_dir, detail }) };
    };

    const lock_path = try std.fs.path.join(a, &.{ run_dir, LOCK });
    const lock_fd = zc.sys.openat(zc.fsx.cwd, lock_path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o666) catch |err| {
        return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ lock_path, try eb.formatOsError(a, err) }) };
    };
    defer zc.sys.close(lock_fd);

    const lock_ex: i32 = 2; // LOCK_EX
    while (true) {
        const rc = linux.flock(lock_fd, lock_ex);
        const e = linux.errno(rc);
        if (e == .SUCCESS) break;
        if (e == .INTR) continue;
        return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ lock_path, try eb.formatErrno(a, e) }) };
    }

    var ent = entry;
    run_mod.applyPendingSignal(&ent.exit_code, &ent.interrupted_by);
    ent.status = statusOf(ent.exit_code);

    const path = try std.fs.path.join(a, &.{ run_dir, JSON });
    var targets: std.ArrayList(TargetSummary) = .empty;
    if (zc.fsx.statAt(zc.fsx.cwd, path, false)) |_| {
        const text = eb.readTextFile(a, path, 64 * 1024 * 1024) catch |err| {
            const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else if (err == error.NotRegularFile) "not a regular file" else @errorName(err);
            return .{ .err = try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ path, detail }) };
        };
        switch (try parseSummary(a, path, text)) {
            .current => |earlier| {
                for (earlier.targets) |t| {
                    if (!std.mem.eql(u8, t.name, ent.name)) {
                        try targets.append(a, t);
                    }
                }
            },
            .other_schema => {},
            .err_content => |e| return .{ .err = try std.fmt.allocPrint(a, "cannot parse {s}: {s}", .{ path, e }) },
            .err_kind => |e| return .{ .err = e },
        }
    } else |err| switch (err) {
        error.NotFound => {},
        else => return .{ .err = try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ path, try eb.formatOsError(a, err) }) },
    }

    try targets.append(a, ent);
    std.mem.sort(TargetSummary, targets.items, {}, struct {
        fn lt(_: void, x: TargetSummary, y: TargetSummary) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.lt);

    var codes: std.ArrayList(i32) = .empty;
    for (targets.items) |t| try codes.append(a, t.exit_code);
    const code = combinedCode(codes.items);

    const summary: Summary = .{
        .schema_version = SCHEMA_VERSION,
        .kind = "summary",
        .tool = try std.fmt.allocPrint(a, "eb-pipeline {s}", .{build_options.version}),
        .site = site_name,
        .run = std.fs.path.basename(run_dir),
        .updated_at = try eb.nowUtcRfc3339(a),
        .exit_code = code,
        .status = statusOf(code),
        .targets = try targets.toOwnedSlice(a),
    };

    var json_out: std.ArrayList(u8) = .empty;
    try writeSummaryJson(&json_out, a, &summary, 0);
    try json_out.append(a, '\n');

    if (try eb.writeAtomic(a, path, json_out.items)) |e| {
        return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ path, e }) };
    }
    const html_path = try std.fs.path.join(a, &.{ run_dir, HTML });
    const html_body = try renderHtml(a, &summary, run_dir);
    if (try eb.writeAtomic(a, html_path, html_body)) |e| {
        return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ html_path, e }) };
    }

    return .{ .ok = summary };
}

pub fn selectedRuns(
    a: Allocator,
    log_root: []const u8,
    target: ?[]const u8,
    last: usize,
    problems_only: bool,
) !union(enum) { ok: []RunEntry, err: []u8 } {
    const raw_names = eb.listDirNames(a, log_root) catch |err| {
        if (err == error.NotFound) return .{ .ok = &.{} };
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ log_root, detail }) };
    };

    var names: std.ArrayList([]const u8) = .empty;
    for (raw_names) |name| {
        if (!eb.isLogStamp(name)) continue;
        const dir = try std.fs.path.join(a, &.{ log_root, name });
        const st = zc.fsx.statAt(zc.fsx.cwd, dir, false) catch continue;
        if (!st.isDir()) continue;
        try names.append(a, name);
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn gt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .gt;
        }
    }.gt);

    var out: std.ArrayList(RunEntry) = .empty;
    for (names.items) |run_name| {
        if (out.items.len >= last) break;
        const dir = try std.fs.path.join(a, &.{ log_root, run_name });
        if (target) |t| {
            const tdir = try std.fs.path.join(a, &.{ dir, t });
            const st = zc.fsx.statAt(zc.fsx.cwd, tdir, true) catch continue;
            if (!st.isDir()) continue;
        }

        const json_path = try std.fs.path.join(a, &.{ dir, JSON });
        const exists = if (zc.fsx.statAt(zc.fsx.cwd, json_path, true)) |_| true else |_| false;

        var entry: RunEntry = .{
            .run = run_name,
            .dir = dir,
            .summary = undefined,
        };
        if (exists) {
            switch (try read(a, dir)) {
                .ok => |s_in| {
                    var s = s_in;
                    if (target) |t| {
                        var filtered: std.ArrayList(TargetSummary) = .empty;
                        for (s.targets) |ts| {
                            if (std.mem.eql(u8, ts.name, t)) try filtered.append(a, ts);
                        }
                        if (filtered.items.len == 0) {
                            entry.summary = .{ .err = try std.fmt.allocPrint(a, "{s} has no target `{s}`", .{ json_path, t }) };
                        } else {
                            var codes: std.ArrayList(i32) = .empty;
                            for (filtered.items) |ts| try codes.append(a, ts.exit_code);
                            s.targets = try filtered.toOwnedSlice(a);
                            s.exit_code = combinedCode(codes.items);
                            s.status = statusOf(s.exit_code);
                            entry.summary = .{ .ok = s };
                        }
                    } else {
                        entry.summary = .{ .ok = s };
                    }
                },
                .err => |e| entry.summary = .{ .err = e },
            }
        } else {
            entry.summary = .{ .err = try std.fmt.allocPrint(a, "no {s}: the run is still going, or ended before writing one", .{JSON}) };
        }

        if (!problems_only or isProblem(&entry, target)) {
            try out.append(a, entry);
        }
    }

    return .{ .ok = try out.toOwnedSlice(a) };
}

fn isProblem(entry: *const RunEntry, target: ?[]const u8) bool {
    return switch (entry.summary) {
        .err => true,
        .ok => |s| blk: {
            if (target != null) {
                if (s.targets.len == 0) break :blk true;
                break :blk s.targets[0].exit_code != 0;
            }
            break :blk s.exit_code != 0;
        },
    };
}

pub fn durationText(a: Allocator, secs: f64) Allocator.Error![]u8 {
    if (secs < 60.0) {
        return std.fmt.allocPrint(a, "{d:.1} s", .{secs});
    }
    const t: u64 = @intFromFloat(@round(secs));
    if (t < 3600) {
        return std.fmt.allocPrint(a, "{d} min {d:0>2} s", .{ t / 60, t % 60 });
    }
    return std.fmt.allocPrint(a, "{d} h {d:0>2} min", .{ t / 3600, (t % 3600) / 60 });
}

fn appendPaddedLeft(out: *std.ArrayList(u8), a: Allocator, s: []const u8, width: usize) Allocator.Error!void {
    try out.appendSlice(a, s);
    if (s.len < width) try out.appendNTimes(a, ' ', width - s.len);
}

fn appendPaddedRight(out: *std.ArrayList(u8), a: Allocator, s: []const u8, width: usize) Allocator.Error!void {
    if (s.len < width) try out.appendNTimes(a, ' ', width - s.len);
    try out.appendSlice(a, s);
}

pub fn statusText(a: Allocator, run_list: []const RunEntry) Allocator.Error![]u8 {
    var name_w: usize = 0;
    var cmd_w: usize = 0;
    var status_w: usize = 0;
    for (run_list) |r| {
        if (r.summary == .ok) {
            for (r.summary.ok.targets) |t| {
                name_w = @max(name_w, t.name.len);
                cmd_w = @max(cmd_w, t.command.len);
                status_w = @max(status_w, t.status.len);
            }
        }
    }

    var out: std.ArrayList(u8) = .empty;
    for (run_list) |r| {
        switch (r.summary) {
            .err => |e| {
                try out.print(a, "{s}  {s}\n", .{ r.run, e });
            },
            .ok => |s| {
                const html_path = try std.fs.path.join(a, &.{ r.dir, HTML });
                try out.print(a, "{s}  {s} (exit {d})  {s}\n", .{ r.run, s.status, s.exit_code, html_path });
                for (s.targets) |t| {
                    var what: std.ArrayList(u8) = .empty;
                    if (t.counts.len == 0) {
                        try what.appendSlice(a, "no packages");
                    } else {
                        for (t.counts, 0..) |c, idx| {
                            if (idx > 0) try what.appendSlice(a, ", ");
                            try what.print(a, "{d} {s}", .{ c.count, c.status });
                        }
                    }

                    var phases_buf: std.ArrayList(u8) = .empty;
                    var pcount: usize = 0;
                    for (t.phases) |p| {
                        if (std.mem.eql(u8, p.status, "ok") or std.mem.eql(u8, p.status, "not configured")) continue;
                        if (pcount > 0) try phases_buf.appendSlice(a, ", ");
                        if (p.exit_code) |ec| {
                            try phases_buf.print(a, "{s} {s} (exit {d})", .{ p.name, p.status, ec });
                        } else {
                            try phases_buf.print(a, "{s} {s}", .{ p.name, p.status });
                        }
                        pcount += 1;
                    }

                    const ec_s = try std.fmt.allocPrint(a, "{d}", .{t.exit_code});
                    const dur_s = try durationText(a, t.duration_seconds);

                    try out.appendSlice(a, "  ");
                    try appendPaddedLeft(&out, a, t.name, name_w);
                    try out.appendSlice(a, "  ");
                    try appendPaddedLeft(&out, a, t.command, cmd_w);
                    try out.appendSlice(a, "  ");
                    try appendPaddedLeft(&out, a, t.status, status_w);
                    try out.appendSlice(a, "  exit ");
                    try appendPaddedLeft(&out, a, ec_s, 3);
                    try out.appendSlice(a, "  ");
                    try appendPaddedRight(&out, a, dur_s, 11);
                    try out.appendSlice(a, "  ");
                    try out.appendSlice(a, what.items);
                    if (phases_buf.items.len > 0) {
                        try out.appendSlice(a, "; ");
                        try out.appendSlice(a, phases_buf.items);
                    }
                    try out.append(a, '\n');
                }
            },
        }
    }
    return out.toOwnedSlice(a);
}

pub fn statusJson(a: Allocator, log_root: []const u8, run_list: []const RunEntry) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\n  \"kind\": \"status\",\n  \"log_root\": ");
    try eb.writeJsonString(&out, a, log_root);
    try out.appendSlice(a, ",\n  \"runs\": ");
    if (run_list.len == 0) {
        try out.appendSlice(a, "[]");
    } else {
        try out.appendSlice(a, "[\n");
        for (run_list, 0..) |r, idx| {
            if (idx > 0) try out.appendSlice(a, ",\n");
            try out.appendSlice(a, "    {\n      \"dir\": ");
            try eb.writeJsonString(&out, a, r.dir);
            switch (r.summary) {
                .err => |e| {
                    try out.appendSlice(a, ",\n      \"error\": ");
                    try eb.writeJsonString(&out, a, e);
                    try out.appendSlice(a, ",\n      \"run\": ");
                    try eb.writeJsonString(&out, a, r.run);
                },
                .ok => |s| {
                    try out.appendSlice(a, ",\n      \"run\": ");
                    try eb.writeJsonString(&out, a, r.run);
                    try out.appendSlice(a, ",\n      \"summary\": ");
                    try writeSummaryJson(&out, a, &s, 3);
                },
            }
            try out.appendSlice(a, "\n    }");
        }
        try out.appendSlice(a, "\n  ]");
    }
    try out.print(a, ",\n  \"schema_version\": {d}\n}}\n", .{SCHEMA_VERSION});
    return out.toOwnedSlice(a);
}

fn indent(out: *std.ArrayList(u8), a: Allocator, depth: usize) Allocator.Error!void {
    try out.appendNTimes(a, ' ', depth * 2);
}

fn writeJsonFloat(out: *std.ArrayList(u8), a: Allocator, v: f64) Allocator.Error!void {
    if (!std.math.isFinite(v)) {
        try out.appendSlice(a, "0.0");
        return;
    }
    const s = try std.fmt.allocPrint(a, "{d}", .{v});
    try out.appendSlice(a, s);
    if (std.mem.indexOfAny(u8, s, ".eE") == null) {
        try out.appendSlice(a, ".0");
    }
}

pub fn writeSummaryJson(out: *std.ArrayList(u8), a: Allocator, s: *const Summary, depth: usize) Allocator.Error!void {
    try out.appendSlice(a, "{\n");
    try indent(out, a, depth + 1);
    try out.print(a, "\"exit_code\": {d},\n", .{s.exit_code});
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"kind\": ");
    try eb.writeJsonString(out, a, s.kind);
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"run\": ");
    try eb.writeJsonString(out, a, s.run);
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.print(a, "\"schema_version\": {d},\n", .{s.schema_version});
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"site\": ");
    try eb.writeJsonString(out, a, s.site);
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"status\": ");
    try eb.writeJsonString(out, a, s.status);
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"targets\": ");
    if (s.targets.len == 0) {
        try out.appendSlice(a, "[]");
    } else {
        try out.appendSlice(a, "[\n");
        for (s.targets, 0..) |t, idx| {
            if (idx > 0) try out.appendSlice(a, ",\n");
            try indent(out, a, depth + 2);
            try writeTargetSummaryJson(out, a, &t, depth + 2);
        }
        try out.append(a, '\n');
        try indent(out, a, depth + 1);
        try out.append(a, ']');
    }
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"tool\": ");
    try eb.writeJsonString(out, a, s.tool);
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"updated_at\": ");
    try eb.writeJsonString(out, a, s.updated_at);
    try out.append(a, '\n');
    try indent(out, a, depth);
    try out.append(a, '}');
}

fn writeTargetSummaryJson(out: *std.ArrayList(u8), a: Allocator, t: *const TargetSummary, depth: usize) Allocator.Error!void {
    // Keys written in alphabetical order to match `serde_json::to_value` + sorted pretty print.
    try out.appendSlice(a, "{\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"build_type\": ");
    try eb.writeJsonString(out, a, t.build_type);
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"command\": ");
    try eb.writeJsonString(out, a, t.command);
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"counts\": ");
    if (t.counts.len == 0) {
        try out.appendSlice(a, "{}");
    } else {
        try out.appendSlice(a, "{\n");
        for (t.counts, 0..) |c, idx| {
            if (idx > 0) try out.appendSlice(a, ",\n");
            try indent(out, a, depth + 2);
            try eb.writeJsonString(out, a, c.status);
            try out.print(a, ": {d}", .{c.count});
        }
        try out.append(a, '\n');
        try indent(out, a, depth + 1);
        try out.append(a, '}');
    }
    if (t.deselected.len > 0) {
        try out.appendSlice(a, ",\n");
        try indent(out, a, depth + 1);
        try out.appendSlice(a, "\"deselected\": [\n");
        for (t.deselected, 0..) |d, idx| {
            if (idx > 0) try out.appendSlice(a, ",\n");
            try indent(out, a, depth + 2);
            try eb.writeJsonString(out, a, d);
        }
        try out.append(a, '\n');
        try indent(out, a, depth + 1);
        try out.append(a, ']');
    }
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"duration_seconds\": ");
    try writeJsonFloat(out, a, t.duration_seconds);
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"ended_at\": ");
    try eb.writeJsonString(out, a, t.ended_at);
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.print(a, "\"exit_code\": {d}", .{t.exit_code});
    if (t.interrupted_by) |ib| {
        try out.appendSlice(a, ",\n");
        try indent(out, a, depth + 1);
        try out.appendSlice(a, "\"interrupted_by\": ");
        try eb.writeJsonString(out, a, ib);
    }
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"list\": ");
    try eb.writeJsonString(out, a, t.list);
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"log_dir\": ");
    try eb.writeJsonString(out, a, t.log_dir);
    if (t.message) |m| {
        try out.appendSlice(a, ",\n");
        try indent(out, a, depth + 1);
        try out.appendSlice(a, "\"message\": ");
        try eb.writeJsonString(out, a, m);
    }
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"name\": ");
    try eb.writeJsonString(out, a, t.name);
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"packages\": ");
    if (t.packages.len == 0) {
        try out.appendSlice(a, "[]");
    } else {
        try out.appendSlice(a, "[\n");
        for (t.packages, 0..) |p, idx| {
            if (idx > 0) try out.appendSlice(a, ",\n");
            try indent(out, a, depth + 2);
            try writePackageJson(out, a, &p, depth + 2);
        }
        try out.append(a, '\n');
        try indent(out, a, depth + 1);
        try out.append(a, ']');
    }
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"phases\": ");
    if (t.phases.len == 0) {
        try out.appendSlice(a, "[]");
    } else {
        try out.appendSlice(a, "[\n");
        for (t.phases, 0..) |p, idx| {
            if (idx > 0) try out.appendSlice(a, ",\n");
            try indent(out, a, depth + 2);
            try writePhaseJson(out, a, &p, depth + 2);
        }
        try out.append(a, '\n');
        try indent(out, a, depth + 1);
        try out.append(a, ']');
    }
    if (t.result) |r| {
        try out.appendSlice(a, ",\n");
        try indent(out, a, depth + 1);
        try out.appendSlice(a, "\"result\": ");
        try eb.writeJsonString(out, a, r);
    }
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"run_id\": ");
    try eb.writeJsonString(out, a, t.run_id);
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"started_at\": ");
    try eb.writeJsonString(out, a, t.started_at);
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"status\": ");
    try eb.writeJsonString(out, a, t.status);
    if (t.watch_json) |w| {
        try out.appendSlice(a, ",\n");
        try indent(out, a, depth + 1);
        try out.appendSlice(a, "\"watch\": ");
        try eb.writePrettyJsonValue(out, a, w, depth + 1);
    }
    try out.append(a, '\n');
    try indent(out, a, depth);
    try out.append(a, '}');
}

fn writePhaseJson(out: *std.ArrayList(u8), a: Allocator, p: *const PhaseSummary, depth: usize) Allocator.Error!void {
    try out.appendSlice(a, "{\n");
    var first = true;
    if (p.duration_seconds) |d| {
        first = false;
        try indent(out, a, depth + 1);
        try out.appendSlice(a, "\"duration_seconds\": ");
        try writeJsonFloat(out, a, d);
    }
    if (p.exit_code) |ec| {
        if (!first) try out.appendSlice(a, ",\n");
        first = false;
        try indent(out, a, depth + 1);
        try out.print(a, "\"exit_code\": {d}", .{ec});
    }
    if (!first) try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"name\": ");
    try eb.writeJsonString(out, a, p.name);
    if (p.reason) |r| {
        try out.appendSlice(a, ",\n");
        try indent(out, a, depth + 1);
        try out.appendSlice(a, "\"reason\": ");
        try eb.writeJsonString(out, a, r);
    }
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"status\": ");
    try eb.writeJsonString(out, a, p.status);
    try out.append(a, '\n');
    try indent(out, a, depth);
    try out.append(a, '}');
}

fn writePackageJson(out: *std.ArrayList(u8), a: Allocator, p: *const PackageSummary, depth: usize) Allocator.Error!void {
    try out.appendSlice(a, "{\n");
    var first = true;
    if (p.duration_seconds) |d| {
        first = false;
        try indent(out, a, depth + 1);
        try out.appendSlice(a, "\"duration_seconds\": ");
        try writeJsonFloat(out, a, d);
    }
    if (!first) try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"easyconfig\": ");
    try eb.writeJsonString(out, a, p.easyconfig);
    if (p.exit_code) |ec| {
        try out.appendSlice(a, ",\n");
        try indent(out, a, depth + 1);
        try out.print(a, "\"exit_code\": {d}", .{ec});
    }
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"log\": ");
    try eb.writeJsonString(out, a, p.log);
    if (p.module) |m| {
        try out.appendSlice(a, ",\n");
        try indent(out, a, depth + 1);
        try out.appendSlice(a, "\"module\": ");
        try eb.writeJsonString(out, a, m);
    }
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"phase\": ");
    try eb.writeJsonString(out, a, p.phase);
    if (p.reason) |r| {
        try out.appendSlice(a, ",\n");
        try indent(out, a, depth + 1);
        try out.appendSlice(a, "\"reason\": ");
        try eb.writeJsonString(out, a, r);
    }
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"status\": ");
    try eb.writeJsonString(out, a, p.status);
    try out.appendSlice(a, ",\n");
    try indent(out, a, depth + 1);
    try out.appendSlice(a, "\"unit\": ");
    try eb.writeJsonString(out, a, p.unit);
    try out.append(a, '\n');
    try indent(out, a, depth);
    try out.append(a, '}');
}

fn htmlEsc(a: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        switch (c) {
            '&' => try out.appendSlice(a, "&amp;"),
            '<' => try out.appendSlice(a, "&lt;"),
            '>' => try out.appendSlice(a, "&gt;"),
            '"' => try out.appendSlice(a, "&quot;"),
            '\'' => try out.appendSlice(a, "&#39;"),
            else => try out.append(a, c),
        }
    }
    return out.toOwnedSlice(a);
}

fn hrefOf(a: Allocator, log_path: []const u8, run_dir: []const u8) Allocator.Error!?[]u8 {
    const p = std.mem.trimEnd(u8, run_dir, "/");
    if (!std.mem.startsWith(u8, log_path, p)) return null;
    if (log_path.len <= p.len or log_path[p.len] != '/') return null;
    const rel = std.mem.trimStart(u8, log_path[p.len + 1 ..], "/");
    const hex = "0123456789ABCDEF";
    var out: std.ArrayList(u8) = .empty;
    for (rel) |b| {
        if (std.ascii.isAlphanumeric(b) or std.mem.indexOfScalar(u8, "-._~/+,=@", b) != null) {
            try out.append(a, b);
        } else {
            try out.appendSlice(a, &[_]u8{ '%', hex[b >> 4], hex[b & 0x0f] });
        }
    }
    return try out.toOwnedSlice(a);
}

const STYLE =
    \\body{font-family:system-ui,sans-serif;margin:1.5rem;color:#1f2328;background:#fff;line-height:1.4}
    \\h1{font-size:1.4rem;margin:0 0 .3rem}
    \\h2{font-size:1.15rem;margin:2rem 0 .3rem}
    \\h3{font-size:1rem;margin:1rem 0 .3rem}
    \\table{border-collapse:collapse;margin:.4rem 0 1rem;font-size:.9rem}
    \\th,td{border-bottom:1px solid #d0d7de;padding:.25rem .6rem;text-align:left;vertical-align:top}
    \\th{background:#f6f8fa}
    \\td.n{text-align:right;font-variant-numeric:tabular-nums}
    \\code{font-family:ui-monospace,monospace;font-size:.85rem}
    \\.meta{color:#59636e}
    \\.success,.ok{color:#1a7f37;font-weight:600}
    \\.failed,.usage{color:#cf222e;font-weight:600}
    \\.refused,.pending,.skipped,.interrupted,.unsharded{color:#9a6700;font-weight:600}
    \\@media (prefers-color-scheme:dark){body{background:#0d1117;color:#e6edf3}th{background:#161b22}th,td{border-color:#30363d}.meta{color:#9198a1}}
    \\
;

fn statusCell(a: Allocator, status: []const u8) Allocator.Error![]u8 {
    var class: std.ArrayList(u8) = .empty;
    for (status) |c| if (std.ascii.isAlphanumeric(c)) try class.append(a, c);
    return std.fmt.allocPrint(a, "<td class=\"{s}\">{s}</td>", .{ class.items, try htmlEsc(a, status) });
}

fn optCell(a: Allocator, v: ?[]const u8) Allocator.Error![]u8 {
    if (v) |s| return std.fmt.allocPrint(a, "<td>{s}</td>", .{try htmlEsc(a, s)});
    return a.dupe(u8, "<td></td>");
}

fn numCell(a: Allocator, v: ?[]const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(a, "<td class=\"n\">{s}</td>", .{try htmlEsc(a, v orelse "")});
}

pub fn renderHtml(a: Allocator, s: *const Summary, run_dir: []const u8) Allocator.Error![]u8 {
    var h: std.ArrayList(u8) = .empty;
    try h.print(
        a,
        "<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n" ++
            "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n" ++
            "<title>eb-pipeline run {s}: {s}</title>\n<style>\n{s}</style>\n</head>\n<body>\n" ++
            "<h1>Run {s}: <span class=\"{s}\">{s}</span></h1>\n" ++
            "<p class=\"meta\">Site <code>{s}</code>, exit code {d}, written {s} by {s}. " ++
            "The same summary as JSON: <a href=\"{s}\">{s}</a>.</p>\n",
        .{
            try htmlEsc(a, s.run),
            try htmlEsc(a, s.status),
            STYLE,
            try htmlEsc(a, s.run),
            try htmlEsc(a, s.status),
            try htmlEsc(a, s.status),
            try htmlEsc(a, s.site),
            s.exit_code,
            try htmlEsc(a, s.updated_at),
            try htmlEsc(a, s.tool),
            JSON,
            JSON,
        },
    );
    try h.appendSlice(
        a,
        "<table>\n<tr><th>Target</th><th>Command</th><th>Status</th><th>Exit</th>" ++
            "<th>Duration</th><th>Packages</th></tr>\n",
    );
    for (s.targets) |t| {
        var counts_buf: std.ArrayList(u8) = .empty;
        for (t.counts, 0..) |c, idx| {
            if (idx > 0) try counts_buf.appendSlice(a, ", ");
            try counts_buf.print(a, "{d} {s}", .{ c.count, c.status });
        }
        try h.print(
            a,
            "<tr><td><a href=\"#target-{s}\">{s}</a></td><td>{s}</td>{s}" ++
                "<td class=\"n\">{d}</td><td class=\"n\">{s}</td><td>{s}</td></tr>\n",
            .{
                try htmlEsc(a, t.name),
                try htmlEsc(a, t.name),
                try htmlEsc(a, t.command),
                try statusCell(a, t.status),
                t.exit_code,
                try durationText(a, t.duration_seconds),
                try htmlEsc(a, counts_buf.items),
            },
        );
    }
    try h.appendSlice(a, "</table>\n");

    for (s.targets) |t| {
        try h.print(
            a,
            "<h2 id=\"target-{s}\">{s}: <span class=\"{s}\">{s}</span></h2>\n" ++
                "<p class=\"meta\"><code>{s}</code> of the {s} build type, run id <code>{s}</code>, " ++
                "list <code>{s}</code>, from {s} to {s} ({s}). Logs in <code>{s}</code>.</p>\n",
            .{
                try htmlEsc(a, t.name),
                try htmlEsc(a, t.name),
                try htmlEsc(a, t.status),
                try htmlEsc(a, t.status),
                try htmlEsc(a, t.command),
                try htmlEsc(a, t.build_type),
                try htmlEsc(a, t.run_id),
                try htmlEsc(a, t.list),
                try htmlEsc(a, t.started_at),
                try htmlEsc(a, t.ended_at),
                try durationText(a, t.duration_seconds),
                try htmlEsc(a, t.log_dir),
            },
        );
        if (t.message) |m| {
            try h.print(a, "<p>{s}</p>\n", .{try htmlEsc(a, m)});
        }
        try h.appendSlice(
            a,
            "<h3>Phases</h3>\n<table>\n<tr><th>Phase</th><th>Status</th><th>Exit</th>" ++
                "<th>Duration</th><th>Reason</th></tr>\n",
        );
        for (t.phases) |p| {
            const ec_s: ?[]const u8 = if (p.exit_code) |c| try std.fmt.allocPrint(a, "{d}", .{c}) else null;
            const dur_s: ?[]const u8 = if (p.duration_seconds) |d| try durationText(a, d) else null;
            try h.print(
                a,
                "<tr><td>{s}</td>{s}{s}{s}{s}</tr>\n",
                .{
                    try htmlEsc(a, p.name),
                    try statusCell(a, p.status),
                    try numCell(a, ec_s),
                    try numCell(a, dur_s),
                    try optCell(a, p.reason),
                },
            );
        }
        try h.appendSlice(a, "</table>\n");
        try h.appendSlice(
            a,
            "<h3>Packages</h3>\n<table>\n<tr><th>Easyconfig</th><th>Module</th><th>Unit</th>" ++
                "<th>Status</th><th>Exit</th><th>Duration</th><th>Log</th><th>Reason</th></tr>\n",
        );
        for (t.packages) |p| {
            const log_cell = if (try hrefOf(a, p.log, run_dir)) |rel| blk: {
                const base = if (std.mem.lastIndexOfScalar(u8, rel, '/')) |idx| rel[idx + 1 ..] else rel;
                break :blk try std.fmt.allocPrint(a, "<td><a href=\"{s}\">{s}</a></td>", .{ try htmlEsc(a, rel), try htmlEsc(a, base) });
            } else try std.fmt.allocPrint(a, "<td><code>{s}</code></td>", .{try htmlEsc(a, p.log)});

            const ec_s: ?[]const u8 = if (p.exit_code) |c| try std.fmt.allocPrint(a, "{d}", .{c}) else null;
            const dur_s: ?[]const u8 = if (p.duration_seconds) |d| try durationText(a, d) else null;
            try h.print(
                a,
                "<tr><td><code>{s}</code></td>{s}<td>{s}</td>{s}{s}{s}{s}{s}</tr>\n",
                .{
                    try htmlEsc(a, p.easyconfig),
                    try optCell(a, p.module),
                    try htmlEsc(a, p.unit),
                    try statusCell(a, p.status),
                    try numCell(a, ec_s),
                    try numCell(a, dur_s),
                    log_cell,
                    try optCell(a, p.reason),
                },
            );
        }
        try h.appendSlice(a, "</table>\n");
        if (t.deselected.len > 0) {
            try h.appendSlice(a, "<p class=\"meta\">Left out by the target's selector: ");
            for (t.deselected, 0..) |d, idx| {
                if (idx > 0) try h.appendSlice(a, ", ");
                try h.print(a, "<code>{s}</code>", .{try htmlEsc(a, d)});
            }
            try h.appendSlice(a, ".</p>\n");
        }
        if (t.watch_json) |w| {
            var wbuf: std.ArrayList(u8) = .empty;
            try eb.writePrettyJsonValue(&wbuf, a, w, 0);
            try h.print(
                a,
                "<details><summary>The plan of <code>watch</code></summary>\n<pre>{s}</pre>\n</details>\n",
                .{try htmlEsc(a, wbuf.items)},
            );
        }
    }
    try h.appendSlice(a, "</body>\n</html>\n");
    return h.toOwnedSlice(a);
}

pub fn phaseOrderIndex(name: []const u8) usize {
    for (plan_mod.PHASES, 0..) |p, idx| {
        if (std.mem.eql(u8, p, name)) return idx;
    }
    return plan_mod.PHASES.len;
}
