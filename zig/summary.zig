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
    /// True when a lenient read found `duration_seconds` absent or null on this target.
    duration_missing: bool = false,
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

/// The runs `status` lists, or the text of the error that stopped the listing.
/// Zig 0.17.1 gives each inline `union(enum)` its own type, so both listing functions share this one.
pub const RunSelection = union(enum) {
    ok: []RunEntry,
    err: []u8,
};

/// A summary loaded from one run directory, or the text of the error.
/// Zig 0.17.1 gives each inline `union(enum)` its own type, so both read functions share this one.
pub const SummaryRead = union(enum) {
    ok: Summary,
    err: []u8,
};

/// Status recorded when a package is present on only one of the two runs.
pub const absentPackageStatus = "absent";

/// One package whose status differs between the newest run and the named run.
pub const ComparedPackage = struct {
    target: []const u8,
    easyconfig: []const u8,
    unit: []const u8,
    phase: []const u8,
    status: []const u8,
    compared_status: []const u8,
};

/// The newest run and the packages whose statuses differ from the named run.
pub const CompareResult = struct {
    newest: []const u8,
    rows: []const ComparedPackage,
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

const TargetParse = union(enum) {
    ok: TargetSummary,
    bad: []const u8,
};

const max_counted_seconds: f64 = 18446744073709551616.0;

const IntFit = union(enum) { ok: i32, structural: void, range: void };
const OptI32 = union(enum) { ok: ?i32, structural: void, range: void };
const DurFit = union(enum) { ok: f64, structural: void, range: void };
const OptDur = union(enum) { ok: ?f64, structural: void, range: void };

fn fitI32(v: std.json.Value) IntFit {
    const f: f64 = switch (v) {
        .integer => |n| {
            if (n < std.math.minInt(i32) or n > std.math.maxInt(i32)) return .range;
            return .{ .ok = @intCast(n) };
        },
        .float => |n| n,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return .structural,
        else => return .structural,
    };
    if (!std.math.isFinite(f) or f < @as(f64, std.math.minInt(i32)) or f > @as(f64, std.math.maxInt(i32))) return .range;
    return .structural;
}

fn optI32(v: std.json.Value) OptI32 {
    if (v == .null) return .{ .ok = null };
    return switch (fitI32(v)) {
        .ok => |n| .{ .ok = n },
        .structural => .structural,
        .range => .range,
    };
}

pub fn durationFits(secs: f64) bool {
    if (!std.math.isFinite(secs) or secs < 0.0 or secs >= max_counted_seconds) return false;
    const rounded = @round(secs);
    return std.math.isFinite(rounded) and rounded >= 0.0 and rounded < max_counted_seconds;
}

fn fitDuration(v: std.json.Value) DurFit {
    const f: f64 = switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return .structural,
        else => return .structural,
    };
    if (!durationFits(f)) return .range;
    return .{ .ok = f };
}

fn optDuration(v: std.json.Value) OptDur {
    if (v == .null) return .{ .ok = null };
    return switch (fitDuration(v)) {
        .ok => |f| .{ .ok = f },
        .structural => .structural,
        .range => .range,
    };
}

/// A recorded duration read by `status --durations`.
/// `missing` is true for an absent or null value.
/// `seconds` is NaN when the value is missing or does not fit.
const LenientDuration = struct { seconds: f64, missing: bool };

fn lenientDuration(v: ?std.json.Value) LenientDuration {
    const value = v orelse return .{ .seconds = std.math.nan(f64), .missing = true };
    if (value == .null) return .{ .seconds = std.math.nan(f64), .missing = true };
    return switch (fitDuration(value)) {
        .ok => |f| .{ .seconds = f, .missing = false },
        .structural, .range => .{ .seconds = std.math.nan(f64), .missing = false },
    };
}

fn lenientStepDuration(v: ?std.json.Value) ?f64 {
    const got = lenientDuration(v);
    return if (got.missing) null else got.seconds;
}

fn parseSummary(a: Allocator, path: []const u8, text: []const u8) !ParsedSummary {
    return parseSummaryWith(a, path, text, false);
}

/// Parse a summary document.
/// With `lenient`, a missing or invalid `duration_seconds` is kept for `status --durations` instead of refusing the target.
pub fn parseSummaryWith(a: Allocator, path: []const u8, text: []const u8, lenient: bool) !ParsedSummary {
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
    const exit_code: i32 = blk: {
        const raw = obj.get("exit_code") orelse return .{ .err_content = try a.dupe(u8, "missing integer `exit_code`") };
        switch (fitI32(raw)) {
            .ok => |n| break :blk n,
            .structural => return .{ .err_content = try a.dupe(u8, "missing integer `exit_code`") },
            .range => return .{ .err_content = try a.dupe(u8, "exit_code is out of range") },
        }
    };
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
        switch (try parseTargetSummary(a, to, lenient)) {
            .ok => |t| try targets.append(a, t),
            .bad => |msg| return .{ .err_content = try a.dupe(u8, msg) },
        }
    }

    return .{ .current = .{
        .schema_version = SCHEMA_VERSION,
        .kind = kind,
        .tool = tool,
        .site = site,
        .run = run_s,
        .updated_at = updated_at,
        .exit_code = exit_code,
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

fn badTarget() TargetParse {
    return .{ .bad = "invalid target entry in summary" };
}

fn parseTargetSummary(a: Allocator, to: std.json.ObjectMap, lenient: bool) Allocator.Error!TargetParse {
    const name = getStr(to, "name") orelse return badTarget();
    const command = getStr(to, "command") orelse return badTarget();
    const build_type = getStr(to, "build_type") orelse return badTarget();
    const run_id = getStr(to, "run_id") orelse return badTarget();
    const list = getStr(to, "list") orelse return badTarget();
    const log_dir = getStr(to, "log_dir") orelse return badTarget();
    const started_at = getStr(to, "started_at") orelse return badTarget();
    const ended_at = getStr(to, "ended_at") orelse return badTarget();
    var dur_missing = false;
    const dur = if (lenient) blk: {
        const got = lenientDuration(to.get("duration_seconds"));
        dur_missing = got.missing;
        break :blk got.seconds;
    } else if (to.get("duration_seconds")) |v| switch (fitDuration(v)) {
        .ok => |f| f,
        .structural => return badTarget(),
        .range => return .{ .bad = "duration_seconds must be a finite non-negative number that fits in 64 bits" },
    } else return badTarget();
    const ec = if (to.get("exit_code")) |v| switch (fitI32(v)) {
        .ok => |n| n,
        .structural => return badTarget(),
        .range => return .{ .bad = "exit_code is out of range" },
    } else return badTarget();
    const status = getStr(to, "status") orelse return badTarget();

    var counts: std.ArrayList(CountPair) = .empty;
    if (to.get("counts")) |cv| {
        if (cv != .object) return badTarget();
        var keys: std.ArrayList([]const u8) = .empty;
        var it = cv.object.iterator();
        while (it.next()) |ent| try keys.append(a, ent.key_ptr.*);
        std.mem.sort([]const u8, keys.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.lt);
        for (keys.items) |k| {
            const n = eb.jsonAsU64(cv.object.get(k).?) orelse return badTarget();
            if (n > std.math.maxInt(usize)) return badTarget();
            try counts.append(a, .{ .status = k, .count = @intCast(n) });
        }
    } else return badTarget();

    var phases: std.ArrayList(PhaseSummary) = .empty;
    if (to.get("phases")) |pv| {
        if (pv != .array) return badTarget();
        for (pv.array.items) |item| {
            if (item != .object) return badTarget();
            const po = item.object;
            const pname = getStr(po, "name") orelse return badTarget();
            const pstatus = getStr(po, "status") orelse return badTarget();
            const pec: ?i32 = if (po.get("exit_code")) |v| switch (optI32(v)) {
                .ok => |n| n,
                .structural => return badTarget(),
                .range => return .{ .bad = "exit_code is out of range" },
            } else null;
            const pdur: ?f64 = if (lenient) lenientStepDuration(po.get("duration_seconds")) else if (po.get("duration_seconds")) |v| switch (optDuration(v)) {
                .ok => |f| f,
                .structural => return badTarget(),
                .range => return .{ .bad = "duration_seconds must be a finite non-negative number that fits in 64 bits" },
            } else null;
            try phases.append(a, .{
                .name = pname,
                .status = pstatus,
                .exit_code = pec,
                .duration_seconds = pdur,
                .reason = getOptStr(po, "reason"),
            });
        }
    } else return badTarget();

    var packages: std.ArrayList(PackageSummary) = .empty;
    if (to.get("packages")) |pkv| {
        if (pkv != .array) return badTarget();
        for (pkv.array.items) |item| {
            if (item != .object) return badTarget();
            const po = item.object;
            const pec_str = getStr(po, "easyconfig") orelse return badTarget();
            const punit = getStr(po, "unit") orelse return badTarget();
            const pphase = getStr(po, "phase") orelse return badTarget();
            const pstatus = getStr(po, "status") orelse return badTarget();
            const plog = getStr(po, "log") orelse return badTarget();
            const pec: ?i32 = if (po.get("exit_code")) |v| switch (optI32(v)) {
                .ok => |n| n,
                .structural => return badTarget(),
                .range => return .{ .bad = "exit_code is out of range" },
            } else null;
            const pdur: ?f64 = if (lenient) lenientStepDuration(po.get("duration_seconds")) else if (po.get("duration_seconds")) |v| switch (optDuration(v)) {
                .ok => |f| f,
                .structural => return badTarget(),
                .range => return .{ .bad = "duration_seconds must be a finite non-negative number that fits in 64 bits" },
            } else null;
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
    } else return badTarget();

    var deselected: std.ArrayList([]const u8) = .empty;
    if (to.get("deselected")) |dv| {
        if (dv == .array) {
            for (dv.array.items) |item| {
                if (item == .string) try deselected.append(a, item.string);
            }
        }
    }

    const watch_json = if (to.get("watch")) |w| (if (w == .null) null else w) else null;

    return .{ .ok = .{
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
        .duration_missing = dur_missing,
        .exit_code = ec,
        .status = status,
        .message = getOptStr(to, "message"),
        .interrupted_by = getOptStr(to, "interrupted_by"),
        .counts = try counts.toOwnedSlice(a),
        .phases = try phases.toOwnedSlice(a),
        .packages = try packages.toOwnedSlice(a),
        .deselected = try deselected.toOwnedSlice(a),
        .watch_json = watch_json,
    } };
}

const SummaryBytes = union(enum) { ok: []u8, missing: void, err: []u8 };

fn readErrorDetail(a: Allocator, err: anyerror) Allocator.Error![]u8 {
    if (zc.sys.asError(err)) |se| return eb.formatOsError(a, se);
    if (err == error.NotRegularFile) return a.dupe(u8, "not a regular file");
    return a.dupe(u8, @errorName(err));
}

fn openSummary(a: Allocator, path: []const u8) !SummaryBytes {
    zc.sys.last_errno = .SUCCESS;
    const opened = zc.fsx.openRegular(zc.fsx.cwd, path, false) catch |err| {
        if (err == error.NotFound) return .missing;
        if (err == error.SymLink) {
            return .{ .err = try std.fmt.allocPrint(a, "{s}: output path is a symbolic link", .{path}) };
        }
        const detail = try readErrorDetail(a, err);
        return .{ .err = try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ path, detail }) };
    };
    defer zc.sys.close(opened.fd);
    const bytes = zc.fsx.readAll(a, opened.fd, 64 * 1024 * 1024) catch |err| {
        const detail = try readErrorDetail(a, err);
        return .{ .err = try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ path, detail }) };
    };
    if (!std.unicode.utf8ValidateSlice(bytes)) {
        a.free(bytes);
        return .{ .err = try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ path, "InvalidUtf8" }) };
    }
    return .{ .ok = bytes };
}

pub fn read(a: Allocator, run_dir: []const u8) !SummaryRead {
    return readWith(a, run_dir, false);
}

fn readWith(a: Allocator, run_dir: []const u8, lenient: bool) !SummaryRead {
    const path = try std.fs.path.join(a, &.{ run_dir, JSON });
    const text = switch (try openSummary(a, path)) {
        .ok => |t| t,
        .missing => return .{ .err = try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ path, try eb.formatOsError(a, error.NotFound) }) },
        .err => |e| return .{ .err = e },
    };
    return switch (try parseSummaryWith(a, path, text, lenient)) {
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
    const lock_fd = eb.openLock(lock_path, .{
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
    switch (try openSummary(a, path)) {
        .missing => {},
        .err => |e| return .{ .err = e },
        .ok => |text| switch (try parseSummary(a, path, text)) {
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
        },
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

fn listingKeeps(a: Allocator, parent: []const u8, name: []const u8, dtype: u8) Allocator.Error!bool {
    if (dtype == linux.DT.DIR) return true;
    if (dtype != linux.DT.UNKNOWN) return false;
    const dir = try std.fs.path.join(a, &.{ parent, name });
    defer a.free(dir);
    const st = zc.fsx.statAt(zc.fsx.cwd, dir, false) catch return false;
    return st.isDir();
}

pub fn selectedRuns(
    a: Allocator,
    log_root: []const u8,
    target: ?[]const u8,
    last: usize,
    problems_only: bool,
) !RunSelection {
    return selectedRunsWith(a, log_root, target, last, problems_only, false);
}

/// The runs `status` lists, newest first.
/// With `lenient`, a missing or invalid duration stays on its run instead of turning the run into an error.
pub fn selectedRunsWith(
    a: Allocator,
    log_root: []const u8,
    target: ?[]const u8,
    last: usize,
    problems_only: bool,
    lenient: bool,
) !RunSelection {
    const raw_entries = eb.listDirEntries(a, log_root) catch |err| {
        if (err == error.NotFound) return .{ .ok = &.{} };
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ log_root, detail }) };
    };
    defer a.free(raw_entries);
    var names: std.ArrayList([]const u8) = .empty;
    for (raw_entries) |entry| {
        const name = entry.name;
        if (!eb.isLogStamp(name)) continue;
        if (!(try listingKeeps(a, log_root, name, entry.dtype))) continue;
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
        // lstat only, so a dangling link is present. `read` opens with O_NOFOLLOW.
        const exists = if (zc.fsx.statAt(zc.fsx.cwd, json_path, false)) |_| true else |_| false;

        var entry: RunEntry = .{
            .run = run_name,
            .dir = dir,
            .summary = undefined,
        };
        if (exists) {
            switch (try readWith(a, dir, lenient)) {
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
    if (!durationFits(secs)) return a.dupe(u8, "invalid");
    if (secs < 60.0) {
        return std.fmt.allocPrint(a, "{d:.1} s", .{secs});
    }
    const rounded = @round(secs);
    const t: u64 = @intFromFloat(rounded);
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

pub fn unfinishedStatus(status: []const u8) bool {
    return !std.mem.eql(u8, status, "success");
}

pub fn unfinishedCount(packages: []const PackageSummary) usize {
    var n: usize = 0;
    for (packages) |pk| {
        if (unfinishedStatus(pk.status)) n += 1;
    }
    return n;
}

pub fn statusText(a: Allocator, run_list: []const RunEntry) Allocator.Error![]u8 {
    return statusTextWith(a, run_list, false);
}

/// A recorded step duration, read as missing, invalid, or known.
pub const StepDuration = enum { missing, invalid, known };

/// Classify a recorded step duration.
/// Null is missing, a value that `durationFits` refuses is invalid, and every other value is known.
pub fn stepDuration(secs: ?f64) StepDuration {
    const d = secs orelse return .missing;
    return if (durationFits(d)) .known else .invalid;
}

/// The duration column of `status --durations`.
/// A missing duration is `-`, an invalid duration is `invalid`, and a known duration is `durationText`.
pub fn stepDurationText(a: Allocator, secs: ?f64) Allocator.Error![]u8 {
    return switch (stepDuration(secs)) {
        .missing => a.dupe(u8, "-"),
        .invalid => a.dupe(u8, "invalid"),
        .known => durationText(a, secs.?),
    };
}

/// The target duration that `status --durations` shows.
/// Returns null when that duration was absent or null.
pub fn targetDuration(t: *const TargetSummary) ?f64 {
    return if (t.duration_missing) null else t.duration_seconds;
}

pub fn statusTextWith(a: Allocator, run_list: []const RunEntry, lines: bool) Allocator.Error![]u8 {
    return statusTextMode(a, run_list, lines, false);
}

/// The text of `status --durations`.
/// Under each target, every phase is one `step` line with its status and its duration.
/// With `lines`, each unfinished package line ends with that package's duration.
pub fn statusTextDurations(a: Allocator, run_list: []const RunEntry, lines: bool) Allocator.Error![]u8 {
    return statusTextMode(a, run_list, lines, true);
}

fn statusTextMode(a: Allocator, run_list: []const RunEntry, lines: bool, durations: bool) Allocator.Error![]u8 {
    var name_w: usize = 0;
    var cmd_w: usize = 0;
    var status_w: usize = 0;
    var easy_w: usize = 0;
    var pkg_status_w: usize = 0;
    var step_w: usize = 0;
    var step_status_w: usize = 0;
    var step_dur_w: usize = 11;
    for (run_list) |r| {
        if (r.summary == .ok) {
            for (r.summary.ok.targets) |t| {
                name_w = @max(name_w, t.name.len);
                cmd_w = @max(cmd_w, t.command.len);
                status_w = @max(status_w, t.status.len);
                if (lines) {
                    for (t.packages) |pk| {
                        if (!unfinishedStatus(pk.status)) continue;
                        easy_w = @max(easy_w, pk.easyconfig.len);
                        pkg_status_w = @max(pkg_status_w, pk.status.len);
                    }
                }
                if (durations) {
                    for (t.phases) |ph| {
                        step_w = @max(step_w, ph.name.len);
                        step_status_w = @max(step_status_w, ph.status.len);
                        const d = try stepDurationText(a, ph.duration_seconds);
                        step_dur_w = @max(step_dur_w, d.len);
                    }
                }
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
                    const dur_s = if (durations) try stepDurationText(a, targetDuration(&t)) else try durationText(a, t.duration_seconds);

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
                    if (durations) {
                        for (t.phases) |ph| {
                            try out.appendSlice(a, "    step ");
                            try appendPaddedLeft(&out, a, ph.name, step_w);
                            try out.appendSlice(a, "  ");
                            try appendPaddedLeft(&out, a, ph.status, step_status_w);
                            try out.appendSlice(a, "  ");
                            try appendPaddedRight(&out, a, try stepDurationText(a, ph.duration_seconds), step_dur_w);
                            try out.append(a, '\n');
                        }
                    }
                    if (lines) {
                        for (t.packages) |pk| {
                            if (!unfinishedStatus(pk.status)) continue;
                            try out.appendSlice(a, "    ");
                            try appendPaddedLeft(&out, a, pk.easyconfig, easy_w);
                            try out.appendSlice(a, "  ");
                            try appendPaddedLeft(&out, a, pk.status, pkg_status_w);
                            try out.appendSlice(a, "  ");
                            try out.appendSlice(a, if (pk.log.len == 0) "-" else pk.log);
                            if (durations) {
                                try out.appendSlice(a, "  ");
                                try out.appendSlice(a, try stepDurationText(a, pk.duration_seconds));
                            }
                            try out.append(a, '\n');
                        }
                    }
                }
            },
        }
    }
    return out.toOwnedSlice(a);
}

pub fn statusJson(a: Allocator, log_root: []const u8, run_list: []const RunEntry) Allocator.Error![]u8 {
    return statusJsonWith(a, log_root, run_list, false);
}

pub fn statusJsonWith(a: Allocator, log_root: []const u8, run_list: []const RunEntry, lines: bool) Allocator.Error![]u8 {
    return statusJsonMode(a, log_root, run_list, lines, false);
}

/// The JSON document of `status --format json --durations`.
/// Each target gains `durations`, one entry per phase in summary order.
/// A missing or invalid duration in that entry is null, and so is the target duration.
pub fn statusJsonDurations(a: Allocator, log_root: []const u8, run_list: []const RunEntry, lines: bool) Allocator.Error![]u8 {
    return statusJsonMode(a, log_root, run_list, lines, true);
}

fn statusJsonMode(a: Allocator, log_root: []const u8, run_list: []const RunEntry, lines: bool, durations: bool) Allocator.Error![]u8 {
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
                    try writeSummaryJsonMode(&out, a, &s, 3, lines, durations);
                },
            }
            try out.appendSlice(a, "\n    }");
        }
        try out.appendSlice(a, "\n  ]");
    }
    try out.print(a, ",\n  \"schema_version\": {d}\n}}\n", .{SCHEMA_VERSION});
    return out.toOwnedSlice(a);
}

const SeenPackage = struct {
    target: []const u8,
    package: PackageSummary,
};

fn flattenPackages(a: Allocator, summary: *const Summary) Allocator.Error![]SeenPackage {
    var out: std.ArrayList(SeenPackage) = .empty;
    for (summary.targets) |t| {
        for (t.packages) |pk| {
            try out.append(a, .{ .target = t.name, .package = pk });
        }
    }
    return out.toOwnedSlice(a);
}

fn samePackage(left: SeenPackage, right: SeenPackage) bool {
    return std.mem.eql(u8, left.target, right.target) and
        std.mem.eql(u8, left.package.easyconfig, right.package.easyconfig) and
        std.mem.eql(u8, left.package.unit, right.package.unit) and
        std.mem.eql(u8, left.package.phase, right.package.phase);
}

fn comparedFrom(item: SeenPackage, status: []const u8, compared_status: []const u8) ComparedPackage {
    return .{
        .target = item.target,
        .easyconfig = item.package.easyconfig,
        .unit = item.package.unit,
        .phase = item.package.phase,
        .status = status,
        .compared_status = compared_status,
    };
}

/// The packages whose statuses differ between `newest` and `prior`.
pub fn differingPackages(a: Allocator, newest: *const Summary, prior: *const Summary) Allocator.Error![]ComparedPackage {
    const left = try flattenPackages(a, newest);
    const right = try flattenPackages(a, prior);
    const used = try a.alloc(bool, right.len);
    @memset(used, false);
    var rows: std.ArrayList(ComparedPackage) = .empty;
    for (left) |item| {
        var match: ?usize = null;
        for (right, 0..) |other, idx| {
            if (used[idx]) continue;
            if (!samePackage(item, other)) continue;
            match = idx;
            break;
        }
        if (match) |idx| {
            used[idx] = true;
            if (std.mem.eql(u8, item.package.status, right[idx].package.status)) continue;
            try rows.append(a, comparedFrom(item, item.package.status, right[idx].package.status));
        } else {
            try rows.append(a, comparedFrom(item, item.package.status, absentPackageStatus));
        }
    }
    for (right, 0..) |other, idx| {
        if (used[idx]) continue;
        try rows.append(a, comparedFrom(other, absentPackageStatus, other.package.status));
    }
    return rows.toOwnedSlice(a);
}

/// The text of `status --compare` names the two runs.
/// When a package differs, it prints one column header and one line for each differing package.
pub fn compareText(a: Allocator, newest_stamp: []const u8, stamp: []const u8, rows: []const ComparedPackage) Allocator.Error![]u8 {
    var target_w: usize = 0;
    var easy_w: usize = 0;
    var unit_w: usize = 0;
    var phase_w: usize = 0;
    var status_w: usize = 0;
    for (rows) |row| {
        target_w = @max(target_w, row.target.len);
        easy_w = @max(easy_w, row.easyconfig.len);
        unit_w = @max(unit_w, row.unit.len);
        phase_w = @max(phase_w, row.phase.len);
        status_w = @max(status_w, row.status.len);
    }
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s} compared with {s}\n", .{ newest_stamp, stamp });
    if (rows.len > 0) {
        target_w = @max(target_w, "TARGET".len);
        easy_w = @max(easy_w, "EASYCONFIG".len);
        unit_w = @max(unit_w, "UNIT".len);
        phase_w = @max(phase_w, "PHASE".len);
        status_w = @max(status_w, "NEWEST".len);
        try out.appendSlice(a, "  ");
        try appendPaddedLeft(&out, a, "TARGET", target_w);
        try out.appendSlice(a, "  ");
        try appendPaddedLeft(&out, a, "EASYCONFIG", easy_w);
        try out.appendSlice(a, "  ");
        try appendPaddedLeft(&out, a, "UNIT", unit_w);
        try out.appendSlice(a, "  ");
        try appendPaddedLeft(&out, a, "PHASE", phase_w);
        try out.appendSlice(a, "  ");
        try appendPaddedLeft(&out, a, "NEWEST", status_w);
        try out.appendSlice(a, "  NAMED\n");
    }
    for (rows) |row| {
        try out.appendSlice(a, "  ");
        try appendPaddedLeft(&out, a, row.target, target_w);
        try out.appendSlice(a, "  ");
        try appendPaddedLeft(&out, a, row.easyconfig, easy_w);
        try out.appendSlice(a, "  ");
        try appendPaddedLeft(&out, a, row.unit, unit_w);
        try out.appendSlice(a, "  ");
        try appendPaddedLeft(&out, a, row.phase, phase_w);
        try out.appendSlice(a, "  ");
        try appendPaddedLeft(&out, a, row.status, status_w);
        try out.appendSlice(a, "  ");
        try out.appendSlice(a, row.compared_status);
        try out.append(a, '\n');
    }
    return out.toOwnedSlice(a);
}

/// The `status --compare --format json` document.
pub fn compareJson(
    a: Allocator,
    log_root: []const u8,
    newest_stamp: []const u8,
    stamp: []const u8,
    rows: []const ComparedPackage,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\n  \"kind\": \"status-compare\",\n  \"log_root\": ");
    try eb.writeJsonString(&out, a, log_root);
    try out.appendSlice(a, ",\n  \"newest\": ");
    try eb.writeJsonString(&out, a, newest_stamp);
    try out.appendSlice(a, ",\n  \"compare\": ");
    try eb.writeJsonString(&out, a, stamp);
    try out.appendSlice(a, ",\n  \"packages\": ");
    if (rows.len == 0) {
        try out.appendSlice(a, "[]");
    } else {
        try out.appendSlice(a, "[\n");
        for (rows, 0..) |row, idx| {
            if (idx > 0) try out.appendSlice(a, ",\n");
            try out.appendSlice(a, "    {\n      \"compared_status\": ");
            try eb.writeJsonString(&out, a, row.compared_status);
            try out.appendSlice(a, ",\n      \"easyconfig\": ");
            try eb.writeJsonString(&out, a, row.easyconfig);
            try out.appendSlice(a, ",\n      \"phase\": ");
            try eb.writeJsonString(&out, a, row.phase);
            try out.appendSlice(a, ",\n      \"status\": ");
            try eb.writeJsonString(&out, a, row.status);
            try out.appendSlice(a, ",\n      \"target\": ");
            try eb.writeJsonString(&out, a, row.target);
            try out.appendSlice(a, ",\n      \"unit\": ");
            try eb.writeJsonString(&out, a, row.unit);
            try out.appendSlice(a, "\n    }");
        }
        try out.appendSlice(a, "\n  ]");
    }
    try out.print(a, ",\n  \"schema_version\": {d}\n}}\n", .{SCHEMA_VERSION});
    return out.toOwnedSlice(a);
}

fn loadComparable(a: Allocator, log_root: []const u8, stamp: []const u8, target: ?[]const u8) !union(enum) { ok: Summary, err: []u8 } {
    const dir = try std.fs.path.join(a, &.{ log_root, stamp });
    const dir_st = zc.fsx.statAt(zc.fsx.cwd, dir, false) catch {
        return .{ .err = try std.fmt.allocPrint(a, "no run {s} under {s}", .{ stamp, log_root }) };
    };
    if (!dir_st.isDir()) {
        return .{ .err = try std.fmt.allocPrint(a, "no run {s} under {s}", .{ stamp, log_root }) };
    }
    if (target) |t| {
        const tdir = try std.fs.path.join(a, &.{ dir, t });
        const target_st = zc.fsx.statAt(zc.fsx.cwd, tdir, true) catch {
            return .{ .err = try std.fmt.allocPrint(a, "{s} has no target directory `{s}`", .{ stamp, t }) };
        };
        if (!target_st.isDir()) {
            return .{ .err = try std.fmt.allocPrint(a, "{s} has no target directory `{s}`", .{ stamp, t }) };
        }
    }
    const json_path = try std.fs.path.join(a, &.{ dir, JSON });
    // lstat only, so a dangling link is present. `read` opens with O_NOFOLLOW.
    const exists = if (zc.fsx.statAt(zc.fsx.cwd, json_path, false)) |_| true else |_| false;
    if (!exists) {
        return .{ .err = try std.fmt.allocPrint(a, "{s}: no {s}: the run is still going, or ended before writing one", .{ stamp, JSON }) };
    }
    switch (try read(a, dir)) {
        .err => |e| return .{ .err = e },
        .ok => |s_in| {
            if (target) |t| {
                var filtered: std.ArrayList(TargetSummary) = .empty;
                for (s_in.targets) |ts| {
                    if (std.mem.eql(u8, ts.name, t)) try filtered.append(a, ts);
                }
                if (filtered.items.len == 0) {
                    return .{ .err = try std.fmt.allocPrint(a, "{s} has no target `{s}`", .{ json_path, t }) };
                }
                var s = s_in;
                s.targets = try filtered.toOwnedSlice(a);
                return .{ .ok = s };
            }
            return .{ .ok = s_in };
        },
    }
}

fn narrowComparable(
    a: Allocator,
    dir: []const u8,
    stamp: []const u8,
    summary: Summary,
    target: ?[]const u8,
) !union(enum) { ok: Summary, err: []u8 } {
    const t = target orelse return .{ .ok = summary };
    const tdir = try std.fs.path.join(a, &.{ dir, t });
    const target_st = zc.fsx.statAt(zc.fsx.cwd, tdir, true) catch {
        return .{ .err = try std.fmt.allocPrint(a, "{s} has no target directory `{s}`", .{ stamp, t }) };
    };
    if (!target_st.isDir()) {
        return .{ .err = try std.fmt.allocPrint(a, "{s} has no target directory `{s}`", .{ stamp, t }) };
    }
    var filtered: std.ArrayList(TargetSummary) = .empty;
    for (summary.targets) |ts| {
        if (std.mem.eql(u8, ts.name, t)) try filtered.append(a, ts);
    }
    if (filtered.items.len == 0) {
        const json_path = try std.fs.path.join(a, &.{ dir, JSON });
        return .{ .err = try std.fmt.allocPrint(a, "{s} has no target `{s}`", .{ json_path, t }) };
    }
    var narrowed = summary;
    narrowed.targets = try filtered.toOwnedSlice(a);
    return .{ .ok = narrowed };
}

/// Compare the package statuses of the newest run with the run named `stamp`.
/// The newest run is the newest log stamp under `log_root`.
pub fn compareRuns(
    a: Allocator,
    log_root: []const u8,
    stamp: []const u8,
    target: ?[]const u8,
) !union(enum) { ok: CompareResult, err: []u8 } {
    if (!eb.isLogStamp(stamp)) {
        return .{ .err = try std.fmt.allocPrint(a, "invalid value '{s}' for '--compare <STAMP>'", .{stamp}) };
    }
    const newest_runs = switch (try selectedRuns(a, log_root, null, 1, false)) {
        .ok => |runs| runs,
        .err => |e| return .{ .err = e },
    };
    if (newest_runs.len == 0) {
        return .{ .err = try std.fmt.allocPrint(a, "no runs under {s}", .{log_root}) };
    }
    const newest_entry = newest_runs[0];
    const newest_summary = switch (newest_entry.summary) {
        .err => |e| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ newest_entry.run, e }) },
        .ok => |s| switch (try narrowComparable(a, newest_entry.dir, newest_entry.run, s, target)) {
            .ok => |narrowed| narrowed,
            .err => |e| return .{ .err = e },
        },
    };
    const prior = switch (try loadComparable(a, log_root, stamp, target)) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    return .{ .ok = .{
        .newest = newest_entry.run,
        .rows = try differingPackages(a, &newest_summary, &prior),
    } };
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
    return writeSummaryJsonWith(out, a, s, depth, false);
}

fn writeSummaryJsonWith(out: *std.ArrayList(u8), a: Allocator, s: *const Summary, depth: usize, lines: bool) Allocator.Error!void {
    return writeSummaryJsonMode(out, a, s, depth, lines, false);
}

fn writeSummaryJsonMode(out: *std.ArrayList(u8), a: Allocator, s: *const Summary, depth: usize, lines: bool, durations: bool) Allocator.Error!void {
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
            try writeTargetSummaryJson(out, a, &t, depth + 2, lines, durations);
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

fn writePackageArray(
    out: *std.ArrayList(u8),
    a: Allocator,
    packages: []const PackageSummary,
    depth: usize,
    unfinished_only: bool,
    durations: bool,
) Allocator.Error!void {
    const count = if (unfinished_only) unfinishedCount(packages) else packages.len;
    if (count == 0) {
        try out.appendSlice(a, "[]");
        return;
    }
    try out.appendSlice(a, "[\n");
    var wrote: usize = 0;
    for (packages) |pk| {
        if (unfinished_only and !unfinishedStatus(pk.status)) continue;
        if (wrote > 0) try out.appendSlice(a, ",\n");
        try indent(out, a, depth + 2);
        try writePackageJson(out, a, &pk, depth + 2, durations, durations and unfinished_only);
        wrote += 1;
    }
    try out.append(a, '\n');
    try indent(out, a, depth + 1);
    try out.append(a, ']');
}

fn writeJsonStepDuration(out: *std.ArrayList(u8), a: Allocator, secs: ?f64) Allocator.Error!void {
    switch (stepDuration(secs)) {
        .known => try writeJsonFloat(out, a, secs.?),
        .missing, .invalid => try out.appendSlice(a, "null"),
    }
}

fn writeDurationArray(out: *std.ArrayList(u8), a: Allocator, phases: []const PhaseSummary, depth: usize) Allocator.Error!void {
    if (phases.len == 0) {
        try out.appendSlice(a, "[]");
        return;
    }
    try out.appendSlice(a, "[\n");
    for (phases, 0..) |ph, idx| {
        if (idx > 0) try out.appendSlice(a, ",\n");
        try indent(out, a, depth + 2);
        try out.appendSlice(a, "{\n");
        try indent(out, a, depth + 3);
        try out.appendSlice(a, "\"duration\": ");
        try eb.writeJsonString(out, a, try stepDurationText(a, ph.duration_seconds));
        try out.appendSlice(a, ",\n");
        try indent(out, a, depth + 3);
        try out.appendSlice(a, "\"duration_seconds\": ");
        try writeJsonStepDuration(out, a, ph.duration_seconds);
        try out.appendSlice(a, ",\n");
        try indent(out, a, depth + 3);
        try out.appendSlice(a, "\"status\": ");
        try eb.writeJsonString(out, a, ph.status);
        try out.appendSlice(a, ",\n");
        try indent(out, a, depth + 3);
        try out.appendSlice(a, "\"step\": ");
        try eb.writeJsonString(out, a, ph.name);
        try out.append(a, '\n');
        try indent(out, a, depth + 2);
        try out.append(a, '}');
    }
    try out.append(a, '\n');
    try indent(out, a, depth + 1);
    try out.append(a, ']');
}

fn writeTargetSummaryJson(out: *std.ArrayList(u8), a: Allocator, t: *const TargetSummary, depth: usize, lines: bool, durations: bool) Allocator.Error!void {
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
    if (durations) {
        try writeJsonStepDuration(out, a, targetDuration(t));
        try out.appendSlice(a, ",\n");
        try indent(out, a, depth + 1);
        try out.appendSlice(a, "\"durations\": ");
        try writeDurationArray(out, a, t.phases, depth);
    } else try writeJsonFloat(out, a, t.duration_seconds);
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
    if (lines) {
        try indent(out, a, depth + 1);
        try out.appendSlice(a, "\"lines\": ");
        try writePackageArray(out, a, t.packages, depth, true, durations);
        try out.appendSlice(a, ",\n");
    }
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
    try writePackageArray(out, a, t.packages, depth, false, durations);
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
            try writePhaseJson(out, a, &p, depth + 2, durations);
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

fn writePhaseJson(out: *std.ArrayList(u8), a: Allocator, p: *const PhaseSummary, depth: usize, durations: bool) Allocator.Error!void {
    try out.appendSlice(a, "{\n");
    var first = true;
    if (p.duration_seconds) |d| {
        first = false;
        try indent(out, a, depth + 1);
        try out.appendSlice(a, "\"duration_seconds\": ");
        if (durations) try writeJsonStepDuration(out, a, d) else try writeJsonFloat(out, a, d);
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

fn writePackageJson(out: *std.ArrayList(u8), a: Allocator, p: *const PackageSummary, depth: usize, durations: bool, duration_text: bool) Allocator.Error!void {
    try out.appendSlice(a, "{\n");
    var first = true;
    if (duration_text) {
        first = true;
        try indent(out, a, depth + 1);
        try out.appendSlice(a, "\"duration\": ");
        try eb.writeJsonString(out, a, try stepDurationText(a, p.duration_seconds));
        try out.appendSlice(a, ",\n");
    }
    if (p.duration_seconds) |d| {
        first = false;
        try indent(out, a, depth + 1);
        try out.appendSlice(a, "\"duration_seconds\": ");
        if (durations) try writeJsonStepDuration(out, a, d) else try writeJsonFloat(out, a, d);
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

const summary_ok =
    \\{"schema_version":1,"kind":"summary","tool":"eb-pipeline test","site":"example","run":"20261117_090000","updated_at":"2026-11-17T09:00:00+00:00","exit_code":0,"status":"success","targets":[{"name":"cpu","command":"run","build_type":"production","run_id":"r","list":"list.txt","log_dir":"logs/cpu","started_at":"2026-11-17T09:00:00+00:00","ended_at":"2026-11-17T09:00:01+00:00","duration_seconds":1.5,"exit_code":0,"status":"success","counts":{"success":1},"phases":[{"name":"build","status":"ok","exit_code":0,"duration_seconds":1.5}],"packages":[{"easyconfig":"Example-1.0.eb","unit":"all","phase":"build","status":"success","exit_code":0,"duration_seconds":1.5,"log":"Example.stdout.log"}]}]}
;

fn expectSummaryError(text: []const u8, needle: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    switch (try parseSummary(arena.allocator(), "summary.json", text)) {
        .err_content => |msg| try std.testing.expect(std.mem.indexOf(u8, msg, needle) != null),
        else => return error.TestUnexpectedResult,
    }
}

test "a fitting summary parses and an exit code or duration outside range is named" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    switch (try parseSummary(arena.allocator(), "summary.json", summary_ok)) {
        .current => |s| {
            try std.testing.expectEqual(@as(i32, 0), s.exit_code);
            try std.testing.expectEqual(@as(f64, 1.5), s.targets[0].duration_seconds);
            try std.testing.expectEqual(@as(?i32, 0), s.targets[0].phases[0].exit_code);
        },
        else => return error.TestUnexpectedResult,
    }

    const wide = std.mem.replaceOwned(u8, std.testing.allocator, summary_ok, "\"exit_code\":0", "\"exit_code\":2147483648") catch return error.TestUnexpectedResult;
    defer std.testing.allocator.free(wide);
    try expectSummaryError(wide, "exit_code is out of range");

    const long = std.mem.replaceOwned(u8, std.testing.allocator, summary_ok, "\"duration_seconds\":1.5", "\"duration_seconds\":1e20") catch return error.TestUnexpectedResult;
    defer std.testing.allocator.free(long);
    try expectSummaryError(long, "duration_seconds must be a finite non-negative number that fits in 64 bits");

    const neg = std.mem.replaceOwned(u8, std.testing.allocator, summary_ok, "\"duration_seconds\":1.5", "\"duration_seconds\":-1") catch return error.TestUnexpectedResult;
    defer std.testing.allocator.free(neg);
    try expectSummaryError(neg, "duration_seconds must be a finite non-negative number that fits in 64 bits");

    const phase = std.mem.replaceOwned(u8, std.testing.allocator, summary_ok, "\"exit_code\":0,\"duration_seconds\":1.5}],", "\"exit_code\":3000000000,\"duration_seconds\":1.5}],") catch return error.TestUnexpectedResult;
    defer std.testing.allocator.free(phase);
    try expectSummaryError(phase, "exit_code is out of range");

    const edge = try std.mem.replaceOwned(u8, std.testing.allocator, summary_ok, "\"exit_code\":0", "\"exit_code\":2147483647");
    defer std.testing.allocator.free(edge);
    switch (try parseSummary(arena.allocator(), "summary.json", edge)) {
        .current => |s| {
            try std.testing.expectEqual(@as(i32, 2147483647), s.exit_code);
            try std.testing.expectEqual(@as(i32, 2147483647), s.targets[0].exit_code);
            try std.testing.expectEqual(@as(?i32, 2147483647), s.targets[0].phases[0].exit_code);
            try std.testing.expectEqual(@as(?i32, 2147483647), s.targets[0].packages[0].exit_code);
        },
        else => return error.TestUnexpectedResult,
    }

    const low = try std.mem.replaceOwned(u8, std.testing.allocator, summary_ok, "\"exit_code\":0", "\"exit_code\":-2147483648");
    defer std.testing.allocator.free(low);
    switch (try parseSummary(arena.allocator(), "summary.json", low)) {
        .current => |s| try std.testing.expectEqual(@as(i32, -2147483648), s.exit_code),
        else => return error.TestUnexpectedResult,
    }

    const too_low = try std.mem.replaceOwned(u8, std.testing.allocator, summary_ok, "\"exit_code\":0", "\"exit_code\":-2147483649");
    defer std.testing.allocator.free(too_low);
    try expectSummaryError(too_low, "exit_code is out of range");

    const past_i64 = try std.mem.replaceOwned(u8, std.testing.allocator, summary_ok, "\"exit_code\":0", "\"exit_code\":9223372036854775808");
    defer std.testing.allocator.free(past_i64);
    try expectSummaryError(past_i64, "exit_code is out of range");

    const below_i64 = try std.mem.replaceOwned(u8, std.testing.allocator, summary_ok, "\"exit_code\":0", "\"exit_code\":-9223372036854775809");
    defer std.testing.allocator.free(below_i64);
    try expectSummaryError(below_i64, "exit_code is out of range");

    const float_wide = try std.mem.replaceOwned(u8, std.testing.allocator, summary_ok, "\"exit_code\":0", "\"exit_code\":1e20");
    defer std.testing.allocator.free(float_wide);
    try expectSummaryError(float_wide, "exit_code is out of range");

    const inf_code = try std.mem.replaceOwned(u8, std.testing.allocator, summary_ok, "\"exit_code\":0", "\"exit_code\":1e309");
    defer std.testing.allocator.free(inf_code);
    try expectSummaryError(inf_code, "exit_code is out of range");

    const inf = try std.mem.replaceOwned(u8, std.testing.allocator, summary_ok, "\"duration_seconds\":1.5", "\"duration_seconds\":1e309");
    defer std.testing.allocator.free(inf);
    try expectSummaryError(inf, "duration_seconds must be a finite non-negative number that fits in 64 bits");

    const neg_inf = try std.mem.replaceOwned(u8, std.testing.allocator, summary_ok, "\"duration_seconds\":1.5", "\"duration_seconds\":-1e309");
    defer std.testing.allocator.free(neg_inf);
    try expectSummaryError(neg_inf, "duration_seconds must be a finite non-negative number that fits in 64 bits");

    const top_dur = try std.mem.replaceOwned(u8, std.testing.allocator, summary_ok, "\"duration_seconds\":1.5", "\"duration_seconds\":18446744073709551616");
    defer std.testing.allocator.free(top_dur);
    try expectSummaryError(top_dur, "duration_seconds must be a finite non-negative number that fits in 64 bits");
}

test "duration text keeps its forms and names a value that does not fit" {
    const a = std.testing.allocator;
    const small = try durationText(a, 12.5);
    defer a.free(small);
    try std.testing.expectEqualStrings("12.5 s", small);
    const minute = try durationText(a, 90);
    defer a.free(minute);
    try std.testing.expectEqualStrings("1 min 30 s", minute);
    const hour = try durationText(a, 3660);
    defer a.free(hour);
    try std.testing.expectEqualStrings("1 h 01 min", hour);
    const huge = try durationText(a, 1e20);
    defer a.free(huge);
    try std.testing.expectEqualStrings("invalid", huge);
    const neg = try durationText(a, -1);
    defer a.free(neg);
    try std.testing.expectEqualStrings("invalid", neg);
    const zero = try durationText(a, 0);
    defer a.free(zero);
    try std.testing.expectEqualStrings("0.0 s", zero);
    const under = try durationText(a, 59.9);
    defer a.free(under);
    try std.testing.expectEqualStrings("59.9 s", under);
    const minute_edge = try durationText(a, 60);
    defer a.free(minute_edge);
    try std.testing.expectEqualStrings("1 min 00 s", minute_edge);
    const nan = try durationText(a, std.math.nan(f64));
    defer a.free(nan);
    try std.testing.expectEqualStrings("invalid", nan);
    const inf = try durationText(a, std.math.inf(f64));
    defer a.free(inf);
    try std.testing.expectEqualStrings("invalid", inf);
}

fn testingScratch(gpa: Allocator, prefix: []const u8) ![]u8 {
    switch (try eb.privateDirIn(gpa, "/tmp", prefix)) {
        .ok => |p| return p,
        .err => |e| {
            std.debug.print("{s}\n", .{e});
            gpa.free(e);
            return error.TestUnexpectedResult;
        },
    }
}

fn joinName(gpa: Allocator, dir: []const u8, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, name });
}

fn mkdirOne(path: []const u8) !void {
    var zb: [zc.sys.path_max:0]u8 = undefined;
    _ = try zc.sys.call(linux.mkdirat, .{ zc.fsx.cwd, (try zc.sys.z(&zb, path)).ptr, @as(linux.mode_t, 0o700) });
}

fn writeBytes(path: []const u8, bytes: []const u8) !void {
    const fd = try zc.sys.openat(zc.fsx.cwd, path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
        .CLOEXEC = true,
    }, 0o644);
    defer zc.sys.close(fd);
    try zc.sys.writeAll(fd, bytes);
}

fn makeRun(gpa: Allocator, logs: []const u8, stamp: []const u8, text: []const u8) !void {
    const run_dir = try joinName(gpa, logs, stamp);
    defer gpa.free(run_dir);
    try mkdirOne(run_dir);
    const path = try joinName(gpa, run_dir, JSON);
    defer gpa.free(path);
    try writeBytes(path, text);
}

fn laterEntry() TargetSummary {
    return .{
        .name = "gpu",
        .command = "run",
        .build_type = "production",
        .run_id = "r",
        .list = "list.txt",
        .log_dir = "logs/gpu",
        .started_at = "2026-11-17T09:00:00+00:00",
        .ended_at = "2026-11-17T09:00:01+00:00",
        .duration_seconds = 1.0,
        .exit_code = 0,
        .status = "success",
        .counts = &.{},
        .phases = &.{},
        .packages = &.{},
    };
}

fn keptOutside(gpa: Allocator, root: []const u8, name: []const u8, text: []const u8, needle: []const u8) !void {
    const logs = try joinName(gpa, root, name);
    defer gpa.free(logs);
    try mkdirOne(logs);
    try makeRun(gpa, logs, "20261117_090000", text);
    const path = try joinName(gpa, logs, "20261117_090000/" ++ JSON);
    defer gpa.free(path);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const runs = switch (try selectedRuns(a, logs, null, 10, false)) {
        .ok => |r| r,
        .err => |e| {
            std.debug.print("{s}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
    try std.testing.expectEqual(@as(usize, 1), runs.len);
    const shown = try statusText(a, runs);
    try std.testing.expect(std.mem.startsWith(u8, shown, "20261117_090000  "));
    try std.testing.expect(std.mem.indexOf(u8, shown, needle) != null);
    const js = try statusJson(a, logs, runs);
    try std.testing.expect(std.mem.indexOf(u8, js, needle) != null);

    const after_status = try eb.readTextFile(gpa, path, 1024 * 1024);
    defer gpa.free(after_status);
    try std.testing.expectEqualSlices(u8, text, after_status);

    const run_dir = try joinName(gpa, logs, "20261117_090000");
    defer gpa.free(run_dir);
    switch (try record(a, "example", laterEntry(), run_dir)) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| {
            if (std.mem.indexOf(u8, e, needle) == null) {
                std.debug.print("{s}\n", .{e});
                return error.TestUnexpectedResult;
            }
        },
    }
    const after_run = try eb.readTextFile(gpa, path, 1024 * 1024);
    defer gpa.free(after_run);
    try std.testing.expectEqualSlices(u8, text, after_run);
}

test "status and a later run keep a summary outside range and name the field" {
    const gpa = std.testing.allocator;
    const root = try testingScratch(gpa, "sumrange");
    defer {
        eb.removeTree(gpa, root);
        gpa.free(root);
    }

    const wide = try std.mem.replaceOwned(u8, gpa, summary_ok, "\"exit_code\":0", "\"exit_code\":2147483648");
    defer gpa.free(wide);
    try keptOutside(gpa, root, "exit", wide, "exit_code is out of range");

    const long = try std.mem.replaceOwned(u8, gpa, summary_ok, "\"duration_seconds\":1.5", "\"duration_seconds\":1e20");
    defer gpa.free(long);
    try keptOutside(gpa, root, "duration", long, "duration_seconds must be a finite non-negative number that fits in 64 bits");

    const neg = try std.mem.replaceOwned(u8, gpa, summary_ok, "\"duration_seconds\":1.5", "\"duration_seconds\":-1");
    defer gpa.free(neg);
    try keptOutside(gpa, root, "negative", neg, "duration_seconds must be a finite non-negative number that fits in 64 bits");

    const past_i64 = try std.mem.replaceOwned(u8, gpa, summary_ok, "\"exit_code\":0", "\"exit_code\":9223372036854775808");
    defer gpa.free(past_i64);
    try keptOutside(gpa, root, "past-i64", past_i64, "exit_code is out of range");

    const inf = try std.mem.replaceOwned(u8, gpa, summary_ok, "\"duration_seconds\":1.5", "\"duration_seconds\":1e309");
    defer gpa.free(inf);
    try keptOutside(gpa, root, "nonfinite", inf, "duration_seconds must be a finite non-negative number that fits in 64 bits");

    const logs = try joinName(gpa, root, "both");
    defer gpa.free(logs);
    try mkdirOne(logs);
    try makeRun(gpa, logs, "20261117_090000", wide);
    try makeRun(gpa, logs, "20261117_100000", summary_ok);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const runs = switch (try selectedRuns(arena.allocator(), logs, null, 10, false)) {
        .ok => |r| r,
        .err => |e| {
            std.debug.print("{s}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
    try std.testing.expectEqual(@as(usize, 2), runs.len);
    const shown = try statusText(arena.allocator(), runs);
    try std.testing.expect(std.mem.indexOf(u8, shown, "20261117_090000") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "exit_code is out of range") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "20261117_100000") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "1.5 s") != null);
}

fn symlinkTo(target: []const u8, link: []const u8) !void {
    var zt: [zc.sys.path_max:0]u8 = undefined;
    var zl: [zc.sys.path_max:0]u8 = undefined;
    _ = try zc.sys.call(linux.symlinkat, .{
        (try zc.sys.z(&zt, target)).ptr,
        zc.fsx.cwd,
        (try zc.sys.z(&zl, link)).ptr,
    });
}

fn makeFifo(path: []const u8) !void {
    var zb: [zc.sys.path_max:0]u8 = undefined;
    const z = try zc.sys.z(&zb, path);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknod(z.ptr, linux.S.IFIFO | 0o600, 0)));
}

test "status and a later run refuse a summary.json symbolic link" {
    const gpa = std.testing.allocator;
    const root = try testingScratch(gpa, "sumlink");
    defer {
        eb.removeTree(gpa, root);
        gpa.free(root);
    }
    const logs = try joinName(gpa, root, "logs");
    defer gpa.free(logs);
    try mkdirOne(logs);

    const swapped_site = try std.mem.replaceOwned(u8, gpa, summary_ok, "\"site\":\"example\"", "\"site\":\"elsewhere\"");
    defer gpa.free(swapped_site);
    const foreign_text = try std.mem.replaceOwned(u8, gpa, swapped_site, "\"name\":\"cpu\"", "\"name\":\"smuggled\"");
    defer gpa.free(foreign_text);
    const marked = try std.mem.replaceOwned(u8, gpa, foreign_text, "\"exit_code\":0", "\"exit_code\":41");
    defer gpa.free(marked);
    const foreign = try joinName(gpa, root, "other.json");
    defer gpa.free(foreign);
    try writeBytes(foreign, marked);

    const linked = try joinName(gpa, logs, "20261117_090000");
    defer gpa.free(linked);
    try mkdirOne(linked);
    const link = try joinName(gpa, linked, JSON);
    defer gpa.free(link);
    try symlinkTo(foreign, link);

    const dangling_dir = try joinName(gpa, logs, "20261117_080000");
    defer gpa.free(dangling_dir);
    try mkdirOne(dangling_dir);
    const dangling = try joinName(gpa, dangling_dir, JSON);
    defer gpa.free(dangling);
    const missing = try joinName(gpa, root, "missing.json");
    defer gpa.free(missing);
    try symlinkTo(missing, dangling);

    const fifo = try joinName(gpa, root, "pipe");
    defer gpa.free(fifo);
    try makeFifo(fifo);
    const fifo_dir = try joinName(gpa, logs, "20261117_070000");
    defer gpa.free(fifo_dir);
    try mkdirOne(fifo_dir);
    const fifo_link = try joinName(gpa, fifo_dir, JSON);
    defer gpa.free(fifo_link);
    try symlinkTo(fifo, fifo_link);

    try makeRun(gpa, logs, "20261117_100000", summary_ok);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const runs = switch (try selectedRuns(a, logs, null, 10, false)) {
        .ok => |r| r,
        .err => |e| {
            std.debug.print("{s}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
    try std.testing.expectEqual(@as(usize, 4), runs.len);
    const shown = try statusText(a, runs);
    try std.testing.expect(std.mem.indexOf(u8, shown, "output path is a symbolic link") != null);
    for ([_][]const u8{ "20261117_090000", "20261117_080000", "20261117_070000" }) |stamp| {
        var found = false;
        var lines = std.mem.splitScalar(u8, shown, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, stamp)) continue;
            found = true;
            try std.testing.expect(std.mem.indexOf(u8, line, "output path is a symbolic link") != null);
        }
        try std.testing.expect(found);
    }
    try std.testing.expect(std.mem.indexOf(u8, shown, "elsewhere") == null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "smuggled") == null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "exit 41") == null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "no summary.json") == null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "not a regular file") == null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "20261117_090000") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "20261117_080000") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "20261117_070000") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "20261117_100000") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "1.5 s") != null);
    const js = try statusJson(a, logs, runs);
    try std.testing.expect(std.mem.indexOf(u8, js, "output path is a symbolic link") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "elsewhere") == null);
    try std.testing.expect(std.mem.indexOf(u8, js, "smuggled") == null);

    const linked_st = try zc.fsx.statAt(zc.fsx.cwd, link, false);
    try std.testing.expect(linked_st.isLink());
    const dangling_st = try zc.fsx.statAt(zc.fsx.cwd, dangling, false);
    try std.testing.expect(dangling_st.isLink());
    const still = try eb.readTextFile(gpa, foreign, 1024 * 1024);
    defer gpa.free(still);
    try std.testing.expectEqualSlices(u8, marked, still);

    switch (try record(a, "example", laterEntry(), linked)) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| {
            try std.testing.expect(std.mem.indexOf(u8, e, "output path is a symbolic link") != null);
            try std.testing.expect(std.mem.indexOf(u8, e, "elsewhere") == null);
        },
    }
    switch (try record(a, "example", laterEntry(), dangling_dir)) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| {
            try std.testing.expect(std.mem.indexOf(u8, e, "output path is a symbolic link") != null);
        },
    }
    switch (try record(a, "example", laterEntry(), fifo_dir)) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| {
            try std.testing.expect(std.mem.indexOf(u8, e, "output path is a symbolic link") != null);
            try std.testing.expect(std.mem.indexOf(u8, e, "not a regular file") == null);
        },
    }
    const after = try eb.readTextFile(gpa, foreign, 1024 * 1024);
    defer gpa.free(after);
    try std.testing.expectEqualSlices(u8, marked, after);
    const link_after = try zc.fsx.statAt(zc.fsx.cwd, link, false);
    try std.testing.expect(link_after.isLink());
}

test "status lists a regular summary and a later run still records it" {
    const gpa = std.testing.allocator;
    const root = try testingScratch(gpa, "sumkept");
    defer {
        eb.removeTree(gpa, root);
        gpa.free(root);
    }
    const logs = try joinName(gpa, root, "logs");
    defer gpa.free(logs);
    try mkdirOne(logs);
    try makeRun(gpa, logs, "20261117_090000", summary_ok);
    const run_dir = try joinName(gpa, logs, "20261117_090000");
    defer gpa.free(run_dir);
    const path = try joinName(gpa, run_dir, JSON);
    defer gpa.free(path);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const runs = switch (try selectedRuns(a, logs, null, 10, false)) {
        .ok => |r| r,
        .err => |e| {
            std.debug.print("{s}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
    try std.testing.expectEqual(@as(usize, 1), runs.len);
    switch (runs[0].summary) {
        .ok => |s| {
            try std.testing.expectEqual(@as(i32, 0), s.exit_code);
            try std.testing.expectEqualStrings("example", s.site);
            try std.testing.expectEqual(@as(f64, 1.5), s.targets[0].duration_seconds);
        },
        .err => return error.TestUnexpectedResult,
    }
    const shown = try statusText(a, runs);
    try std.testing.expect(std.mem.indexOf(u8, shown, "success (exit 0)") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "1.5 s") != null);
    const kept = try eb.readTextFile(a, path, 1024 * 1024);
    try std.testing.expectEqualStrings(summary_ok, kept);

    switch (try record(a, "example", laterEntry(), run_dir)) {
        .ok => |s| try std.testing.expectEqual(@as(usize, 2), s.targets.len),
        .err => return error.TestUnexpectedResult,
    }
}

test "status keeps run directories from the listing type" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const root = try zc.fsx.mkdtemp(gpa, "/tmp", "ebp-stamp-");
    defer gpa.free(root);
    defer zc.fsx.deleteTree(gpa, zc.fsx.cwd, root) catch {};

    const older = try std.fs.path.join(a, &.{ root, "20260101_000000" });
    const newer = try std.fs.path.join(a, &.{ root, "20260102_000000" });
    const stamp_file = try std.fs.path.join(a, &.{ root, "20260101_000001" });
    const stamp_link = try std.fs.path.join(a, &.{ root, "20260101_000002" });
    const bad_day = try std.fs.path.join(a, &.{ root, "20260230_000000" });
    const notes = try std.fs.path.join(a, &.{ root, "notes" });
    try mkdirOne(older);
    try mkdirOne(newer);
    try writeBytes(stamp_file, "x");
    try symlinkTo(older, stamp_link);
    try mkdirOne(bad_day);
    try mkdirOne(notes);

    const entries = try eb.listDirEntries(a, root);
    const listed = try eb.listDirNames(a, root);
    try std.testing.expectEqual(entries.len, listed.len);
    var seen_dir = false;
    var seen_file = false;
    var seen_link = false;
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.name, "20260101_000000")) {
            try std.testing.expect(entry.dtype == linux.DT.DIR or entry.dtype == linux.DT.UNKNOWN);
            seen_dir = true;
        } else if (std.mem.eql(u8, entry.name, "20260101_000001")) {
            try std.testing.expect(entry.dtype == linux.DT.REG or entry.dtype == linux.DT.UNKNOWN);
            seen_file = true;
        } else if (std.mem.eql(u8, entry.name, "20260101_000002")) {
            try std.testing.expect(entry.dtype == linux.DT.LNK or entry.dtype == linux.DT.UNKNOWN);
            seen_link = true;
        }
    }
    try std.testing.expect(seen_dir and seen_file and seen_link);

    try std.testing.expect(try listingKeeps(a, root, "20260101_000001", linux.DT.DIR));
    try std.testing.expect(try listingKeeps(a, root, "20260103_000000", linux.DT.DIR));
    try std.testing.expect(!try listingKeeps(a, root, "20260102_000000", linux.DT.REG));
    try std.testing.expect(!try listingKeeps(a, root, "20260101_000002", linux.DT.LNK));
    try std.testing.expect(!try listingKeeps(a, root, "20260102_000000", linux.DT.FIFO));
    try std.testing.expect(try listingKeeps(a, root, "20260102_000000", linux.DT.UNKNOWN));
    try std.testing.expect(!try listingKeeps(a, root, "20260101_000001", linux.DT.UNKNOWN));
    try std.testing.expect(!try listingKeeps(a, root, "20260101_000002", linux.DT.UNKNOWN));
    try std.testing.expect(!try listingKeeps(a, root, "20260103_000000", linux.DT.UNKNOWN));

    const runs = switch (try selectedRuns(a, root, null, 10, false)) {
        .ok => |r| r,
        .err => |e| {
            std.debug.print("{s}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
    try std.testing.expectEqual(@as(usize, 2), runs.len);
    try std.testing.expectEqualStrings("20260102_000000", runs[0].run);
    try std.testing.expectEqualStrings("20260101_000000", runs[1].run);
    try std.testing.expect(runs[0].summary == .err);
    const text = try statusText(a, runs);
    try std.testing.expectEqualStrings(
        "20260102_000000  no summary.json: the run is still going, or ended before writing one\n" ++
            "20260101_000000  no summary.json: the run is still going, or ended before writing one\n",
        text,
    );

    const missing = try std.fs.path.join(a, &.{ root, "absent" });
    const none = switch (try selectedRuns(a, missing, null, 10, false)) {
        .ok => |r| r,
        .err => |e| {
            std.debug.print("{s}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

fn summaryLockChild(a: Allocator, run_dir: []const u8, wr: zc.sys.fd_t) noreturn {
    var code: u8 = 2;
    const got = record(a, "example", laterEntry(), run_dir) catch {
        code = 2;
        _ = linux.write(wr, @ptrCast(&code), 1);
        linux.exit_group(0);
    };
    switch (got) {
        .ok => code = 0,
        .err => |e| code = if (std.mem.indexOf(u8, e, "not a regular file") != null) 1 else 2,
    }
    _ = linux.write(wr, @ptrCast(&code), 1);
    linux.exit_group(0);
}

fn probeSummaryLock(a: Allocator, run_dir: []const u8) !u8 {
    var pipes: [2]zc.sys.fd_t = undefined;
    if (linux.errno(linux.pipe2(&pipes, .{ .CLOEXEC = true })) != .SUCCESS) return error.TestUnexpectedResult;
    const rd = pipes[0];
    const wr = pipes[1];
    defer zc.sys.close(rd);
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) {
        zc.sys.close(wr);
        return error.TestUnexpectedResult;
    }
    if (pid_rc == 0) {
        zc.sys.close(rd);
        summaryLockChild(a, run_dir, wr);
    }
    zc.sys.close(wr);
    const pid: linux.pid_t = @intCast(pid_rc);
    var status: i32 = 0;
    var waited: u32 = 0;
    while (waited < 100) : (waited += 1) {
        const w = linux.wait4(pid, &status, linux.W.NOHANG, null);
        if (linux.errno(w) == .SUCCESS and w != 0) break;
        const ts: linux.timespec = .{ .sec = 0, .nsec = 20 * 1_000_000 };
        _ = linux.nanosleep(&ts, null);
    } else {
        _ = linux.kill(pid, linux.SIG.KILL);
        var reaped: i32 = 0;
        _ = linux.wait4(pid, &reaped, 0, null);
        return error.TestUnexpectedResult;
    }
    var code: [1]u8 = .{9};
    const n = linux.read(rd, &code, 1);
    if (linux.errno(n) != .SUCCESS or n != 1) return error.TestUnexpectedResult;
    return code[0];
}

test "record refuses a FIFO summary lock without waiting" {
    const gpa = std.testing.allocator;
    const root = try testingScratch(gpa, "sumlock");
    defer {
        eb.removeTree(gpa, root);
        gpa.free(root);
    }
    const run_dir = try joinName(gpa, root, "20261117_090000");
    defer gpa.free(run_dir);
    try mkdirOne(run_dir);
    const lock = try joinName(gpa, run_dir, LOCK);
    defer gpa.free(lock);
    try makeFifo(lock);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(@as(u8, 1), try probeSummaryLock(a, run_dir));

    const reader = try zc.sys.openat(zc.fsx.cwd, lock, .{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true }, 0);
    defer zc.sys.close(reader);
    try std.testing.expectEqual(@as(u8, 1), try probeSummaryLock(a, run_dir));
    const st = try zc.fsx.statAt(zc.fsx.cwd, lock, false);
    try std.testing.expect(!st.isReg());

    const regular_dir = try joinName(gpa, root, "20261117_100000");
    defer gpa.free(regular_dir);
    try mkdirOne(regular_dir);
    try std.testing.expectEqual(@as(u8, 0), try probeSummaryLock(a, regular_dir));
}

fn linesPackage(easyconfig: []const u8, status: []const u8, log: []const u8) PackageSummary {
    return .{ .easyconfig = easyconfig, .unit = "all", .phase = "build", .status = status, .log = log };
}

fn linesTarget(name: []const u8, status: []const u8, code: i32, counts: []const CountPair, packages: []const PackageSummary) TargetSummary {
    return .{
        .name = name,
        .command = "run",
        .build_type = "production",
        .run_id = "r",
        .list = "list.txt",
        .log_dir = "logs",
        .started_at = "2026-01-01T00:00:00Z",
        .ended_at = "2026-01-01T00:00:01Z",
        .duration_seconds = 1.5,
        .exit_code = code,
        .status = status,
        .counts = counts,
        .phases = &.{},
        .packages = packages,
    };
}

test "status --lines lists unfinished packages under each target and keeps the run and target lines" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const cpu_packages = [_]PackageSummary{
        linesPackage("Foo-1.0.eb", "success", "foo.log"),
        linesPackage("Bar-2.0.eb", "failed", "bar.log"),
        linesPackage("B-3.eb", "pending", ""),
    };
    const gpu_packages = [_]PackageSummary{
        linesPackage("Qux-4.0.eb", "success", "qux.log"),
    };
    const cpu_counts = [_]CountPair{
        .{ .status = "failed", .count = 1 },
        .{ .status = "pending", .count = 1 },
        .{ .status = "success", .count = 1 },
    };
    const gpu_counts = [_]CountPair{
        .{ .status = "success", .count = 1 },
    };
    try std.testing.expectEqual(@as(usize, 2), unfinishedCount(&cpu_packages));
    try std.testing.expectEqual(@as(usize, 0), unfinishedCount(&gpu_packages));
    try std.testing.expect(!unfinishedStatus("success"));
    try std.testing.expect(unfinishedStatus("failed"));
    try std.testing.expect(unfinishedStatus("skipped"));
    try std.testing.expect(unfinishedStatus("pending"));
    try std.testing.expect(unfinishedStatus("refused"));

    const summary: Summary = .{
        .schema_version = SCHEMA_VERSION,
        .kind = "summary",
        .tool = "eb-pipeline test",
        .site = "example",
        .run = "20260102_000000",
        .updated_at = "2026-01-02T00:00:00Z",
        .exit_code = 1,
        .status = "failed",
        .targets = &.{
            linesTarget("cpu", "failed", 1, &cpu_counts, &cpu_packages),
            linesTarget("gpu", "success", 0, &gpu_counts, &gpu_packages),
        },
    };
    const runs = [_]RunEntry{
        .{ .run = "20260103_000000", .dir = "logs/20260103_000000", .summary = .{ .err = "no summary.json: the run is still going, or ended before writing one" } },
        .{ .run = "20260102_000000", .dir = "logs/20260102_000000", .summary = .{ .ok = summary } },
    };

    const plain = try statusText(a, &runs);
    const shown = try statusTextWith(a, &runs, true);
    try std.testing.expectEqualStrings(plain, try statusTextWith(a, &runs, false));
    try std.testing.expect(std.mem.indexOf(u8, plain, "Bar-2.0.eb") == null);
    try std.testing.expect(std.mem.startsWith(u8, shown, "20260103_000000  no summary.json: the run is still going, or ended before writing one\n"));
    const bar_line = "    Bar-2.0.eb  failed   bar.log\n";
    const b_line = "    B-3.eb      pending  -\n";
    const cpu_at = std.mem.indexOf(u8, shown, "  cpu  ").?;
    const bar_at = std.mem.indexOf(u8, shown, bar_line).?;
    const b_at = std.mem.indexOf(u8, shown, b_line).?;
    const gpu_at = std.mem.indexOf(u8, shown, "  gpu  ").?;
    try std.testing.expect(cpu_at < bar_at and bar_at < b_at and b_at < gpu_at);
    try std.testing.expect(std.mem.indexOf(u8, shown, "Foo-1.0.eb") == null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "Qux-4.0.eb") == null);

    var kept: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, shown, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "    ")) continue;
        try kept.appendSlice(a, line);
        if (it.index != null) try kept.append(a, '\n');
    }
    try std.testing.expectEqualStrings(plain, kept.items);

    const plain_json = try statusJson(a, "logs", &runs);
    try std.testing.expectEqualStrings(plain_json, try statusJsonWith(a, "logs", &runs, false));
    try std.testing.expect(std.mem.indexOf(u8, plain_json, "\"lines\"") == null);
    const js = try statusJsonWith(a, "logs", &runs, true);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, js, .{});
    const doc = parsed.object;
    try std.testing.expectEqualStrings("status", doc.get("kind").?.string);
    const listed = doc.get("runs").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), listed.len);
    try std.testing.expect(listed[0].object.get("lines") == null);
    try std.testing.expect(listed[0].object.get("error") != null);
    try std.testing.expect(listed[1].object.get("lines") == null);
    const targets = listed[1].object.get("summary").?.object.get("targets").?.array.items;
    const cpu_lines = targets[0].object.get("lines").?.array.items;
    const gpu_lines = targets[1].object.get("lines").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), cpu_lines.len);
    try std.testing.expectEqual(@as(usize, 0), gpu_lines.len);
    try std.testing.expectEqualStrings("Bar-2.0.eb", cpu_lines[0].object.get("easyconfig").?.string);
    try std.testing.expectEqualStrings("failed", cpu_lines[0].object.get("status").?.string);
    try std.testing.expectEqualStrings("bar.log", cpu_lines[0].object.get("log").?.string);
    try std.testing.expectEqualStrings("pending", cpu_lines[1].object.get("status").?.string);
    try std.testing.expectEqualStrings("", cpu_lines[1].object.get("log").?.string);
    const cpu_pkgs = targets[0].object.get("packages").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), cpu_pkgs.len);
    try std.testing.expectEqualStrings("Foo-1.0.eb", cpu_pkgs[0].object.get("easyconfig").?.string);
    const lines_at = std.mem.indexOf(u8, js, "\"lines\":").?;
    const list_at = std.mem.indexOf(u8, js, "\"list\":").?;
    try std.testing.expect(lines_at < list_at);
    try std.testing.expectEqual(unfinishedCount(&cpu_packages), cpu_lines.len);
}

fn compareSummary(run: []const u8, status: []const u8, targets: []const TargetSummary) Summary {
    return .{
        .schema_version = SCHEMA_VERSION,
        .kind = "summary",
        .tool = "eb-pipeline test",
        .site = "example",
        .run = run,
        .updated_at = "2026-01-02T00:00:00Z",
        .exit_code = 0,
        .status = status,
        .targets = targets,
    };
}

fn packageOf(easyconfig: []const u8, unit: []const u8, phase: []const u8, status: []const u8) PackageSummary {
    var package = linesPackage(easyconfig, status, "log");
    package.unit = unit;
    package.phase = phase;
    return package;
}

test "a run compared with itself reports no differing package" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const packages = [_]PackageSummary{
        linesPackage("Foo-1.0.eb", "success", "foo.log"),
        linesPackage("Bar-2.0.eb", "failed", "bar.log"),
        packageOf("Foo-1.0.eb", "gpu", "build", "pending"),
    };
    const targets = [_]TargetSummary{
        linesTarget("cpu", "failed", 1, &.{}, &packages),
    };
    const summary = compareSummary("20260102_000000", "failed", &targets);
    const rows = try differingPackages(a, &summary, &summary);
    try std.testing.expectEqual(@as(usize, 0), rows.len);

    const dup = [_]PackageSummary{
        linesPackage("Foo-1.0.eb", "failed", "a.log"),
        linesPackage("Foo-1.0.eb", "success", "b.log"),
    };
    const dup_summary = compareSummary("20260102_000000", "failed", &.{
        linesTarget("cpu", "failed", 1, &.{}, &dup),
    });
    try std.testing.expectEqual(@as(usize, 0), (try differingPackages(a, &dup_summary, &dup_summary)).len);
}

test "status --compare reports a changed status and a package only one run has" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const newest_cpu = [_]PackageSummary{
        linesPackage("Bar-2.0.eb", "failed", "bar.log"),
        linesPackage("Foo-1.0.eb", "success", "foo.log"),
        packageOf("New-1.0.eb", "all", "test", "pending"),
    };
    const newest_gpu = [_]PackageSummary{
        linesPackage("Qux-4.0.eb", "success", "qux.log"),
    };
    const prior_cpu = [_]PackageSummary{
        linesPackage("Foo-1.0.eb", "success", "foo.log"),
        linesPackage("Bar-2.0.eb", "success", "bar.log"),
        packageOf("Old-1.0.eb", "all", "build", "failed"),
    };
    const prior_gpu = [_]PackageSummary{
        linesPackage("Qux-4.0.eb", "failed", "qux.log"),
    };
    const newest = compareSummary("20260103_000000", "failed", &.{
        linesTarget("cpu", "failed", 1, &.{}, &newest_cpu),
        linesTarget("gpu", "success", 0, &.{}, &newest_gpu),
    });
    const prior = compareSummary("20260101_000000", "failed", &.{
        linesTarget("cpu", "failed", 1, &.{}, &prior_cpu),
        linesTarget("gpu", "failed", 1, &.{}, &prior_gpu),
    });
    const rows = try differingPackages(a, &newest, &prior);
    try std.testing.expectEqual(@as(usize, 4), rows.len);
    try std.testing.expectEqualStrings("Bar-2.0.eb", rows[0].easyconfig);
    try std.testing.expectEqualStrings("failed", rows[0].status);
    try std.testing.expectEqualStrings("success", rows[0].compared_status);
    try std.testing.expectEqualStrings("New-1.0.eb", rows[1].easyconfig);
    try std.testing.expectEqualStrings("test", rows[1].phase);
    try std.testing.expectEqualStrings("pending", rows[1].status);
    try std.testing.expectEqualStrings(absentPackageStatus, rows[1].compared_status);
    try std.testing.expectEqualStrings("Qux-4.0.eb", rows[2].easyconfig);
    try std.testing.expectEqualStrings("gpu", rows[2].target);
    try std.testing.expectEqualStrings("success", rows[2].status);
    try std.testing.expectEqualStrings("failed", rows[2].compared_status);
    try std.testing.expectEqualStrings("Old-1.0.eb", rows[3].easyconfig);
    try std.testing.expectEqualStrings(absentPackageStatus, rows[3].status);
    try std.testing.expectEqualStrings("failed", rows[3].compared_status);

    const text = try compareText(a, "20260103_000000", "20260101_000000", rows);
    const expected =
        \\20260103_000000 compared with 20260101_000000
        \\  TARGET  EASYCONFIG  UNIT  PHASE  NEWEST   NAMED
        \\  cpu     Bar-2.0.eb  all   build  failed   success
        \\  cpu     New-1.0.eb  all   test   pending  absent
        \\  gpu     Qux-4.0.eb  all   build  success  failed
        \\  cpu     Old-1.0.eb  all   build  absent   failed
        \\
    ;
    try std.testing.expectEqualStrings(expected, text);

    const self = try compareText(a, "20260103_000000", "20260103_000000", &.{});
    try std.testing.expectEqualStrings("20260103_000000 compared with 20260103_000000\n", self);

    const js = try compareJson(a, "logs", "20260103_000000", "20260101_000000", rows);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, js, .{});
    const doc = parsed.object;
    try std.testing.expectEqualStrings("status-compare", doc.get("kind").?.string);
    try std.testing.expectEqual(@as(i64, SCHEMA_VERSION), doc.get("schema_version").?.integer);
    try std.testing.expectEqualStrings("20260103_000000", doc.get("newest").?.string);
    try std.testing.expectEqualStrings("20260101_000000", doc.get("compare").?.string);
    try std.testing.expectEqual(@as(usize, 4), doc.get("packages").?.array.items.len);
    const first = doc.get("packages").?.array.items[0].object;
    try std.testing.expectEqualStrings("failed", first.get("status").?.string);
    try std.testing.expectEqualStrings("success", first.get("compared_status").?.string);
    const kind_at = std.mem.indexOf(u8, js, "\"kind\":").?;
    const root_at = std.mem.indexOf(u8, js, "\"log_root\":").?;
    const newest_at = std.mem.indexOf(u8, js, "\"newest\":").?;
    const compare_at = std.mem.indexOf(u8, js, "\"compare\":").?;
    const packages_at = std.mem.indexOf(u8, js, "\"packages\":").?;
    const schema_at = std.mem.indexOf(u8, js, "\"schema_version\":").?;
    try std.testing.expect(kind_at < root_at and root_at < newest_at and newest_at < compare_at);
    try std.testing.expect(compare_at < packages_at and packages_at < schema_at);
    const compared_at = std.mem.indexOf(u8, js, "\"compared_status\":").?;
    const easy_at = std.mem.indexOf(u8, js, "\"easyconfig\":").?;
    const phase_at = std.mem.indexOf(u8, js, "\"phase\":").?;
    const status_at = std.mem.indexOf(u8, js, "\"status\":").?;
    const target_at = std.mem.indexOf(u8, js, "\"target\":").?;
    const unit_at = std.mem.indexOf(u8, js, "\"unit\":").?;
    try std.testing.expect(compared_at < easy_at and easy_at < phase_at and phase_at < status_at);
    try std.testing.expect(status_at < target_at and target_at < unit_at);
    try std.testing.expect(std.mem.endsWith(u8, js, "}\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, js, "\"schema_version\""));

    const empty = try compareJson(a, "logs", "20260103_000000", "20260103_000000", &.{});
    const empty_doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, empty, .{})).object;
    try std.testing.expectEqual(@as(usize, 0), empty_doc.get("packages").?.array.items.len);
}

fn sortedNames(gpa: Allocator, dir: []const u8) ![][]u8 {
    const entries = eb.listDirEntries(gpa, dir) catch return error.TestUnexpectedResult;
    defer gpa.free(entries);
    const names = try gpa.alloc([]u8, entries.len);
    for (entries, 0..) |entry, idx| names[idx] = entry.name;
    std.mem.sort([]u8, names, {}, struct {
        fn lt(_: void, x: []u8, y: []u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return names;
}

fn freeNames(gpa: Allocator, names: [][]u8) void {
    for (names) |name| gpa.free(name);
    gpa.free(names);
}

fn expectNames(before: [][]u8, after: [][]u8) !void {
    try std.testing.expectEqual(before.len, after.len);
    for (before, after) |left, right| try std.testing.expectEqualStrings(left, right);
}

fn replaceOnce(a: Allocator, text: []const u8, from: []const u8, to: []const u8) ![]u8 {
    const at = std.mem.indexOf(u8, text, from) orelse return error.TestUnexpectedResult;
    return std.fmt.allocPrint(a, "{s}{s}{s}", .{ text[0..at], to, text[at + from.len ..] });
}

test "compareRuns reads two runs and writes no result file" {
    const gpa = std.testing.allocator;
    const root = try testingScratch(gpa, "cmp");
    defer {
        eb.removeTree(gpa, root);
        gpa.free(root);
    }
    const logs = try joinName(gpa, root, "logs");
    defer gpa.free(logs);
    try mkdirOne(logs);
    try makeRun(gpa, logs, "20260101_000000", summary_ok);
    const newer = try replaceOnce(
        gpa,
        summary_ok,
        "\"easyconfig\":\"Example-1.0.eb\",\"unit\":\"all\",\"phase\":\"build\",\"status\":\"success\"",
        "\"easyconfig\":\"Example-1.0.eb\",\"unit\":\"all\",\"phase\":\"build\",\"status\":\"failed\"",
    );
    defer gpa.free(newer);
    try makeRun(gpa, logs, "20260102_000000", newer);
    const old_dir = try joinName(gpa, logs, "20260101_000000");
    defer gpa.free(old_dir);
    const new_dir = try joinName(gpa, logs, "20260102_000000");
    defer gpa.free(new_dir);
    const cpu_dir = try joinName(gpa, new_dir, "cpu");
    defer gpa.free(cpu_dir);
    const old_cpu = try joinName(gpa, old_dir, "cpu");
    defer gpa.free(old_cpu);
    const gpu_dir = try joinName(gpa, new_dir, "gpu");
    defer gpa.free(gpu_dir);
    try mkdirOne(cpu_dir);
    try mkdirOne(old_cpu);
    try mkdirOne(gpu_dir);

    const before_root = try sortedNames(gpa, logs);
    defer freeNames(gpa, before_root);
    const before_new = try sortedNames(gpa, new_dir);
    defer freeNames(gpa, before_new);
    const before_old = try sortedNames(gpa, old_dir);
    defer freeNames(gpa, before_old);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    switch (try compareRuns(a, logs, "20260101_000000", null)) {
        .err => |e| {
            std.debug.print("{s}\n", .{e});
            return error.TestUnexpectedResult;
        },
        .ok => |got| {
            try std.testing.expectEqualStrings("20260102_000000", got.newest);
            try std.testing.expectEqual(@as(usize, 1), got.rows.len);
            try std.testing.expectEqualStrings("cpu", got.rows[0].target);
            try std.testing.expectEqualStrings("Example-1.0.eb", got.rows[0].easyconfig);
            try std.testing.expectEqualStrings("all", got.rows[0].unit);
            try std.testing.expectEqualStrings("build", got.rows[0].phase);
            try std.testing.expectEqualStrings("failed", got.rows[0].status);
            try std.testing.expectEqualStrings("success", got.rows[0].compared_status);
        },
    }
    switch (try compareRuns(a, logs, "20260102_000000", null)) {
        .err => |e| {
            std.debug.print("{s}\n", .{e});
            return error.TestUnexpectedResult;
        },
        .ok => |got| try std.testing.expectEqual(@as(usize, 0), got.rows.len),
    }
    switch (try compareRuns(a, logs, "20260101_000000", "cpu")) {
        .err => |e| {
            std.debug.print("{s}\n", .{e});
            return error.TestUnexpectedResult;
        },
        .ok => |got| try std.testing.expectEqual(@as(usize, 1), got.rows.len),
    }
    switch (try compareRuns(a, logs, "20260103_000000", null)) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| try std.testing.expect(std.mem.indexOf(u8, e, "no run 20260103_000000 under") != null),
    }
    switch (try compareRuns(a, logs, "../20260101_000000", null)) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| try std.testing.expect(std.mem.indexOf(u8, e, "invalid value '../20260101_000000'") != null),
    }
    switch (try compareRuns(a, logs, "20260102_000000", "gpu")) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| try std.testing.expect(std.mem.indexOf(u8, e, "has no target `gpu`") != null),
    }
    const empty_logs = try joinName(gpa, root, "empty");
    defer gpa.free(empty_logs);
    try mkdirOne(empty_logs);
    switch (try compareRuns(a, empty_logs, "20260101_000000", null)) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| try std.testing.expect(std.mem.indexOf(u8, e, "no runs under") != null),
    }

    const after_root = try sortedNames(gpa, logs);
    defer freeNames(gpa, after_root);
    const after_new = try sortedNames(gpa, new_dir);
    defer freeNames(gpa, after_new);
    const after_old = try sortedNames(gpa, old_dir);
    defer freeNames(gpa, after_old);
    try expectNames(before_root, after_root);
    try expectNames(before_new, after_new);
    try expectNames(before_old, after_old);
    for (after_root) |name| try std.testing.expect(!std.mem.eql(u8, name, "result.json"));
    for (after_new) |name| try std.testing.expect(!std.mem.eql(u8, name, "result.json"));
    for (after_old) |name| try std.testing.expect(!std.mem.eql(u8, name, "result.json"));
}

test "compareRuns keeps the newest log stamp when an older run failed or the target is elsewhere" {
    const gpa = std.testing.allocator;
    const root = try testingScratch(gpa, "cmpnew");
    defer {
        eb.removeTree(gpa, root);
        gpa.free(root);
    }
    const logs = try joinName(gpa, root, "logs");
    defer gpa.free(logs);
    try mkdirOne(logs);
    const failed = try replaceOnce(
        gpa,
        summary_ok,
        "\"easyconfig\":\"Example-1.0.eb\",\"unit\":\"all\",\"phase\":\"build\",\"status\":\"success\"",
        "\"easyconfig\":\"Example-1.0.eb\",\"unit\":\"all\",\"phase\":\"build\",\"status\":\"failed\"",
    );
    defer gpa.free(failed);
    try makeRun(gpa, logs, "20260101_000000", summary_ok);
    try makeRun(gpa, logs, "20260102_000000", failed);
    try makeRun(gpa, logs, "20260103_000000", summary_ok);
    const notes = try joinName(gpa, logs, "notes");
    defer gpa.free(notes);
    try mkdirOne(notes);
    const decoy = try joinName(gpa, logs, "20260104_000000");
    defer gpa.free(decoy);
    try writeBytes(decoy, "not a directory");
    const old_cpu = try joinName(gpa, logs, "20260101_000000/cpu");
    defer gpa.free(old_cpu);
    const mid_cpu = try joinName(gpa, logs, "20260102_000000/cpu");
    defer gpa.free(mid_cpu);
    try mkdirOne(old_cpu);
    try mkdirOne(mid_cpu);

    const before = try sortedNames(gpa, logs);
    defer freeNames(gpa, before);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    switch (try compareRuns(a, logs, "20260101_000000", null)) {
        .err => |e| {
            std.debug.print("{s}\n", .{e});
            return error.TestUnexpectedResult;
        },
        .ok => |got| {
            try std.testing.expectEqualStrings("20260103_000000", got.newest);
            try std.testing.expectEqual(@as(usize, 0), got.rows.len);
        },
    }
    switch (try compareRuns(a, logs, "20260101_000000", "cpu")) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| try std.testing.expect(std.mem.indexOf(u8, e, "20260103_000000 has no target directory `cpu`") != null),
    }
    switch (try compareRuns(a, logs, "20260103_000000", null)) {
        .err => |e| {
            std.debug.print("{s}\n", .{e});
            return error.TestUnexpectedResult;
        },
        .ok => |got| {
            try std.testing.expectEqualStrings("20260103_000000", got.newest);
            try std.testing.expectEqual(@as(usize, 0), got.rows.len);
        },
    }
    const after = try sortedNames(gpa, logs);
    defer freeNames(gpa, after);
    try expectNames(before, after);
    for (after) |name| try std.testing.expect(!std.mem.eql(u8, name, "result.json"));
}

test "compareRuns refuses a missing target directory or summary entry on either run" {
    const gpa = std.testing.allocator;
    const root = try testingScratch(gpa, "cmptgt");
    defer {
        eb.removeTree(gpa, root);
        gpa.free(root);
    }
    const logs = try joinName(gpa, root, "logs");
    defer gpa.free(logs);
    try mkdirOne(logs);
    const gpu = try replaceOnce(gpa, summary_ok, "\"name\":\"cpu\"", "\"name\":\"gpu\"");
    defer gpa.free(gpu);
    try makeRun(gpa, logs, "20260101_000000", summary_ok);
    try makeRun(gpa, logs, "20260102_000000", summary_ok);
    const named_cpu = try joinName(gpa, logs, "20260101_000000/cpu");
    defer gpa.free(named_cpu);
    const newest_cpu = try joinName(gpa, logs, "20260102_000000/cpu");
    defer gpa.free(newest_cpu);
    const named_json = try joinName(gpa, logs, "20260101_000000/" ++ JSON);
    defer gpa.free(named_json);
    const newest_json = try joinName(gpa, logs, "20260102_000000/" ++ JSON);
    defer gpa.free(newest_json);
    try mkdirOne(named_cpu);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    switch (try compareRuns(a, logs, "20260101_000000", "cpu")) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| try std.testing.expect(std.mem.indexOf(u8, e, "20260102_000000 has no target directory `cpu`") != null),
    }
    try mkdirOne(newest_cpu);
    eb.removeTree(gpa, named_cpu);
    switch (try compareRuns(a, logs, "20260101_000000", "cpu")) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| try std.testing.expect(std.mem.indexOf(u8, e, "20260101_000000 has no target directory `cpu`") != null),
    }
    try mkdirOne(named_cpu);
    try writeBytes(newest_json, gpu);
    switch (try compareRuns(a, logs, "20260101_000000", "cpu")) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| try std.testing.expect(std.mem.indexOf(u8, e, "20260102_000000/summary.json has no target `cpu`") != null),
    }
    try writeBytes(newest_json, summary_ok);
    try writeBytes(named_json, gpu);
    switch (try compareRuns(a, logs, "20260101_000000", "cpu")) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| try std.testing.expect(std.mem.indexOf(u8, e, "20260101_000000/summary.json has no target `cpu`") != null),
    }
    const after = try sortedNames(gpa, logs);
    defer freeNames(gpa, after);
    for (after) |name| try std.testing.expect(!std.mem.eql(u8, name, "result.json"));
}

test "compareRuns names the run that has not written summary.json" {
    const gpa = std.testing.allocator;
    const root = try testingScratch(gpa, "cmpmiss");
    defer {
        eb.removeTree(gpa, root);
        gpa.free(root);
    }
    const logs = try joinName(gpa, root, "logs");
    defer gpa.free(logs);
    try mkdirOne(logs);
    try makeRun(gpa, logs, "20260102_000000", summary_ok);
    const named = try joinName(gpa, logs, "20260101_000000");
    defer gpa.free(named);
    try mkdirOne(named);
    const named_cpu = try joinName(gpa, named, "cpu");
    defer gpa.free(named_cpu);
    try mkdirOne(named_cpu);
    const newest = try joinName(gpa, logs, "20260103_000000");
    defer gpa.free(newest);
    try mkdirOne(newest);
    const newest_cpu = try joinName(gpa, newest, "cpu");
    defer gpa.free(newest_cpu);
    try mkdirOne(newest_cpu);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const missing = "no summary.json: the run is still going, or ended before writing one";

    switch (try compareRuns(a, logs, "20260102_000000", null)) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| try std.testing.expectEqualStrings("20260103_000000: " ++ missing, e),
    }
    switch (try compareRuns(a, logs, "20260102_000000", "cpu")) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| try std.testing.expectEqualStrings("20260103_000000: " ++ missing, e),
    }
    eb.removeTree(gpa, newest);
    const kept_cpu = try joinName(gpa, logs, "20260102_000000/cpu");
    defer gpa.free(kept_cpu);
    try mkdirOne(kept_cpu);
    switch (try compareRuns(a, logs, "20260101_000000", null)) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| try std.testing.expectEqualStrings("20260101_000000: " ++ missing, e),
    }
    switch (try compareRuns(a, logs, "20260101_000000", "cpu")) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| try std.testing.expectEqualStrings("20260101_000000: " ++ missing, e),
    }
    const after = try sortedNames(gpa, logs);
    defer freeNames(gpa, after);
    for (after) |name| try std.testing.expect(!std.mem.eql(u8, name, "result.json"));
}

/// Render one summary document as `status --durations` renders its run.
/// Null means the lenient read refused the document.
pub fn durationsFromBytes(a: Allocator, raw: []const u8, lines: bool, json: bool) !?[]u8 {
    switch (try parseSummaryWith(a, JSON, raw, true)) {
        .current => |s| {
            const runs = [_]RunEntry{.{ .run = s.run, .dir = "logs/run", .summary = .{ .ok = s } }};
            if (json) return try statusJsonDurations(a, "logs", &runs, lines);
            return try statusTextDurations(a, &runs, lines);
        },
        else => return null,
    }
}

test "step durations name a missing duration and an invalid one" {
    const a = std.testing.allocator;
    const cases = [_]struct { secs: ?f64, kind: StepDuration, text: []const u8 }{
        .{ .secs = null, .kind = .missing, .text = "-" },
        .{ .secs = std.math.nan(f64), .kind = .invalid, .text = "invalid" },
        .{ .secs = std.math.inf(f64), .kind = .invalid, .text = "invalid" },
        .{ .secs = -1, .kind = .invalid, .text = "invalid" },
        .{ .secs = 1e20, .kind = .invalid, .text = "invalid" },
        .{ .secs = 0, .kind = .known, .text = "0.0 s" },
        .{ .secs = 12.5, .kind = .known, .text = "12.5 s" },
        .{ .secs = 65, .kind = .known, .text = "1 min 05 s" },
        .{ .secs = 3660, .kind = .known, .text = "1 h 01 min" },
    };
    for (cases) |c| {
        try std.testing.expectEqual(c.kind, stepDuration(c.secs));
        const got = try stepDurationText(a, c.secs);
        defer a.free(got);
        try std.testing.expectEqualStrings(c.text, got);
    }
}

fn durationsTarget(phases: []const PhaseSummary, packages: []const PackageSummary) TargetSummary {
    var t = linesTarget("cpu", "failed", 1, &.{.{ .status = "failed", .count = 1 }}, packages);
    t.duration_seconds = 90;
    t.phases = phases;
    return t;
}

test "status --durations lists each step under its target and keeps the plain text without it" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const phases = [_]PhaseSummary{
        .{ .name = "fetch", .status = "ok", .duration_seconds = 12.5 },
        .{ .name = "build", .status = "failed", .exit_code = 1, .duration_seconds = 65 },
        .{ .name = "logs", .status = "ok" },
        .{ .name = "install", .status = "ok", .duration_seconds = std.math.nan(f64) },
    };
    const packages = [_]PackageSummary{
        .{ .easyconfig = "Bar-2.0.eb", .unit = "all", .phase = "build", .status = "failed", .log = "bar.log", .duration_seconds = 3.2 },
        .{ .easyconfig = "B-3.eb", .unit = "all", .phase = "build", .status = "pending", .log = "" },
    };
    var target = durationsTarget(&phases, &packages);
    target.duration_missing = true;
    const summary: Summary = .{
        .schema_version = SCHEMA_VERSION,
        .kind = "summary",
        .tool = "eb-pipeline test",
        .site = "example",
        .run = "20260102_000000",
        .updated_at = "2026-01-02T00:00:00Z",
        .exit_code = 1,
        .status = "failed",
        .targets = &.{target},
    };
    const runs = [_]RunEntry{
        .{ .run = "20260103_000000", .dir = "logs/20260103_000000", .summary = .{ .err = "no summary.json" } },
        .{ .run = "20260102_000000", .dir = "logs/20260102_000000", .summary = .{ .ok = summary } },
    };

    const plain = try statusTextWith(a, &runs, false);
    const plain_lines = try statusTextWith(a, &runs, true);
    try std.testing.expect(std.mem.indexOf(u8, plain, "step ") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain_lines, "step ") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, " 1 min 30 s  1 failed") != null);

    const shown = try statusTextDurations(a, &runs, false);
    const want =
        "20260103_000000  no summary.json\n" ++
        "20260102_000000  failed (exit 1)  logs/20260102_000000/summary.html\n" ++
        "  cpu  run  failed  exit 1              -  1 failed; build failed (exit 1)\n" ++
        "    step fetch    ok           12.5 s\n" ++
        "    step build    failed   1 min 05 s\n" ++
        "    step logs     ok                -\n" ++
        "    step install  ok          invalid\n";
    try std.testing.expectEqualStrings(want, shown);

    const lined = try statusTextDurations(a, &runs, true);
    try std.testing.expect(std.mem.startsWith(u8, lined, want));
    try std.testing.expectEqualStrings(
        "    Bar-2.0.eb  failed   bar.log  3.2 s\n" ++
            "    B-3.eb      pending  -  -\n",
        lined[want.len..],
    );

    const plain_json = try statusJsonWith(a, "logs", &runs, false);
    try std.testing.expect(std.mem.indexOf(u8, plain_json, "\"durations\"") == null);
    const js = try statusJsonDurations(a, "logs", &runs, true);
    const doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, js, .{})).object;
    const targets = doc.get("runs").?.array.items[1].object.get("summary").?.object.get("targets").?.array.items;
    const t = targets[0].object;
    try std.testing.expect(t.get("duration_seconds").? == .null);
    const steps = t.get("durations").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), steps.len);
    try std.testing.expectEqualStrings("fetch", steps[0].object.get("step").?.string);
    try std.testing.expectEqualStrings("12.5 s", steps[0].object.get("duration").?.string);
    try std.testing.expectEqual(@as(f64, 12.5), steps[0].object.get("duration_seconds").?.float);
    try std.testing.expectEqualStrings("-", steps[2].object.get("duration").?.string);
    try std.testing.expect(steps[2].object.get("duration_seconds").? == .null);
    try std.testing.expectEqualStrings("invalid", steps[3].object.get("duration").?.string);
    try std.testing.expect(steps[3].object.get("duration_seconds").? == .null);
    const ph = t.get("phases").?.array.items;
    try std.testing.expect(ph[3].object.get("duration_seconds").? == .null);
    const ls = t.get("lines").?.array.items;
    try std.testing.expectEqualStrings("3.2 s", ls[0].object.get("duration").?.string);
    try std.testing.expectEqualStrings("-", ls[1].object.get("duration").?.string);
    try std.testing.expect(t.get("packages").?.array.items[0].object.get("duration") == null);
}

test "a lenient summary read keeps a missing or invalid duration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bad_phase = try std.mem.replaceOwned(u8, a, summary_ok, "\"name\":\"build\",\"status\":\"ok\",\"exit_code\":0,\"duration_seconds\":1.5", "\"name\":\"build\",\"status\":\"ok\",\"exit_code\":0,\"duration_seconds\":\"soon\"");
    try expectSummaryError(bad_phase, "invalid target entry in summary");
    switch (try parseSummaryWith(a, "summary.json", bad_phase, true)) {
        .current => |s| {
            try std.testing.expectEqual(StepDuration.invalid, stepDuration(s.targets[0].phases[0].duration_seconds));
            try std.testing.expectEqual(StepDuration.known, stepDuration(targetDuration(&s.targets[0])));
        },
        else => return error.TestUnexpectedResult,
    }

    const no_target = try std.mem.replaceOwned(u8, a, summary_ok, "\"duration_seconds\":1.5,\"exit_code\":0,\"status\":\"success\"", "\"exit_code\":0,\"status\":\"success\"");
    try expectSummaryError(no_target, "invalid target entry in summary");
    switch (try parseSummaryWith(a, "summary.json", no_target, true)) {
        .current => |s| {
            try std.testing.expect(s.targets[0].duration_missing);
            try std.testing.expectEqual(StepDuration.missing, stepDuration(targetDuration(&s.targets[0])));
        },
        else => return error.TestUnexpectedResult,
    }

    const negative = try std.mem.replaceOwned(u8, a, summary_ok, "\"duration_seconds\":1.5,\"exit_code\":0,\"status\":\"success\"", "\"duration_seconds\":-4,\"exit_code\":0,\"status\":\"success\"");
    switch (try parseSummaryWith(a, "summary.json", negative, true)) {
        .current => |s| {
            try std.testing.expect(!s.targets[0].duration_missing);
            try std.testing.expectEqual(StepDuration.invalid, stepDuration(targetDuration(&s.targets[0])));
        },
        else => return error.TestUnexpectedResult,
    }

    switch (try parseSummaryWith(a, "summary.json", summary_ok, true)) {
        .current => |s| {
            try std.testing.expect(!s.targets[0].duration_missing);
            try std.testing.expectEqual(@as(f64, 1.5), s.targets[0].duration_seconds);
            try std.testing.expectEqual(@as(?f64, 1.5), s.targets[0].packages[0].duration_seconds);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "lenient durations keep a missing or invalid value on the target, the phase and the package" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const target_null = try replaceOnce(a, summary_ok, "\"duration_seconds\":1.5,\"exit_code\":0,\"status\":\"success\"", "\"duration_seconds\":null,\"exit_code\":0,\"status\":\"success\"");
    try expectSummaryError(target_null, "invalid target entry in summary");
    const phase_neg = try replaceOnce(a, summary_ok, "\"name\":\"build\",\"status\":\"ok\",\"exit_code\":0,\"duration_seconds\":1.5", "\"name\":\"build\",\"status\":\"ok\",\"exit_code\":0,\"duration_seconds\":-2");
    try expectSummaryError(phase_neg, "duration_seconds must be a finite non-negative number that fits in 64 bits");
    const phase_null = try replaceOnce(a, summary_ok, "\"name\":\"build\",\"status\":\"ok\",\"exit_code\":0,\"duration_seconds\":1.5", "\"name\":\"build\",\"status\":\"ok\",\"exit_code\":0,\"duration_seconds\":null");
    const phase_gone = try replaceOnce(a, summary_ok, "\"name\":\"build\",\"status\":\"ok\",\"exit_code\":0,\"duration_seconds\":1.5", "\"name\":\"build\",\"status\":\"ok\",\"exit_code\":0");
    const package_neg = try replaceOnce(a, summary_ok, "\"duration_seconds\":1.5,\"log\":\"Example.stdout.log\"", "\"duration_seconds\":-8,\"log\":\"Example.stdout.log\"");
    try expectSummaryError(package_neg, "duration_seconds must be a finite non-negative number that fits in 64 bits");
    const package_word = try replaceOnce(a, summary_ok, "\"duration_seconds\":1.5,\"log\":\"Example.stdout.log\"", "\"duration_seconds\":\"nope\",\"log\":\"Example.stdout.log\"");
    try expectSummaryError(package_word, "invalid target entry in summary");
    const package_null = try replaceOnce(a, summary_ok, "\"duration_seconds\":1.5,\"log\":\"Example.stdout.log\"", "\"duration_seconds\":null,\"log\":\"Example.stdout.log\"");
    const package_gone = try replaceOnce(a, summary_ok, ",\"duration_seconds\":1.5,\"log\":\"Example.stdout.log\"", ",\"log\":\"Example.stdout.log\"");
    const package_inf = try replaceOnce(a, summary_ok, "\"duration_seconds\":1.5,\"log\":\"Example.stdout.log\"", "\"duration_seconds\":1e309,\"log\":\"Example.stdout.log\"");
    try expectSummaryError(package_inf, "duration_seconds must be a finite non-negative number that fits in 64 bits");

    switch (try parseSummary(a, "summary.json", phase_null)) {
        .current => |s| try std.testing.expectEqual(StepDuration.missing, stepDuration(s.targets[0].phases[0].duration_seconds)),
        else => return error.TestUnexpectedResult,
    }
    switch (try parseSummary(a, "summary.json", phase_gone)) {
        .current => |s| try std.testing.expectEqual(StepDuration.missing, stepDuration(s.targets[0].phases[0].duration_seconds)),
        else => return error.TestUnexpectedResult,
    }
    switch (try parseSummary(a, "summary.json", package_null)) {
        .current => |s| try std.testing.expectEqual(StepDuration.missing, stepDuration(s.targets[0].packages[0].duration_seconds)),
        else => return error.TestUnexpectedResult,
    }
    switch (try parseSummary(a, "summary.json", package_gone)) {
        .current => |s| try std.testing.expectEqual(StepDuration.missing, stepDuration(s.targets[0].packages[0].duration_seconds)),
        else => return error.TestUnexpectedResult,
    }

    switch (try parseSummaryWith(a, "summary.json", target_null, true)) {
        .current => |s| {
            try std.testing.expect(s.targets[0].duration_missing);
            const text = try statusTextDurations(a, &.{.{ .run = s.run, .dir = "logs/run", .summary = .{ .ok = s } }}, false);
            try std.testing.expect(std.mem.indexOf(u8, text, "step ") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "-  1 success\n") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "invalid") == null);
            const plain = try statusTextWith(a, &.{.{ .run = "other", .dir = "logs/other", .summary = .{ .ok = s } }}, false);
            try std.testing.expect(std.mem.indexOf(u8, plain, "step ") == null);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try parseSummaryWith(a, "summary.json", phase_neg, true)) {
        .current => |s| {
            try std.testing.expectEqual(StepDuration.invalid, stepDuration(s.targets[0].phases[0].duration_seconds));
            try std.testing.expectEqual(StepDuration.known, stepDuration(targetDuration(&s.targets[0])));
            const text = try statusTextDurations(a, &.{.{ .run = s.run, .dir = "logs/run", .summary = .{ .ok = s } }}, false);
            try std.testing.expect(std.mem.indexOf(u8, text, "    step build  ok      invalid\n") != null);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try parseSummaryWith(a, "summary.json", package_word, true)) {
        .current => |s| {
            try std.testing.expectEqual(StepDuration.invalid, stepDuration(s.targets[0].packages[0].duration_seconds));
            var failed = s.targets[0].packages[0];
            failed.status = "failed";
            var target = s.targets[0];
            target.packages = &.{failed};
            var summary = s;
            summary.targets = &.{target};
            const text = try statusTextDurations(a, &.{.{ .run = s.run, .dir = "logs/run", .summary = .{ .ok = summary } }}, true);
            try std.testing.expect(std.mem.endsWith(u8, text, "  invalid\n"));
            const js = try statusJsonDurations(a, "logs", &.{.{ .run = s.run, .dir = "logs/run", .summary = .{ .ok = summary } }}, true);
            const doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, js, .{})).object;
            const row = doc.get("runs").?.array.items[0].object.get("summary").?.object.get("targets").?.array.items[0].object;
            const line = row.get("lines").?.array.items[0].object;
            try std.testing.expectEqualStrings("invalid", line.get("duration").?.string);
            try std.testing.expect(line.get("duration_seconds").? == .null);
            try std.testing.expectEqual(@as(f64, 1.5), row.get("duration_seconds").?.float);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try parseSummaryWith(a, "summary.json", package_inf, true)) {
        .current => |s| try std.testing.expectEqual(StepDuration.invalid, stepDuration(s.targets[0].packages[0].duration_seconds)),
        else => return error.TestUnexpectedResult,
    }
    switch (try parseSummaryWith(a, "summary.json", package_neg, true)) {
        .current => |s| try std.testing.expectEqual(StepDuration.invalid, stepDuration(s.targets[0].packages[0].duration_seconds)),
        else => return error.TestUnexpectedResult,
    }
}
