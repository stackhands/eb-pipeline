//! Shared wrappers around `eb-stack stack bot-classify --json`
//! (parity port of `src/classify.rs`).
const std = @import("std");
const zc = @import("zig_common");
const eb = @import("eb_common");
const proc = zc.proc;
const env_mod = zc.env;

const Allocator = std.mem.Allocator;

/// One `stack bot-classify` verdict for one log.
pub const JobClass = struct {
    class: []u8,
    sub_class: []u8,
    evidence: [][]u8,

    pub fn deinit(self: *JobClass, gpa: Allocator) void {
        gpa.free(self.class);
        gpa.free(self.sub_class);
        for (self.evidence) |item| gpa.free(item);
        gpa.free(self.evidence);
    }
};

pub const ClassifyResult = union(enum) {
    ok: JobClass,
    err: []u8,
};

/// Classify one log with `eb-stack stack bot-classify --json`.
pub fn classifyLog(
    gpa: Allocator,
    env_map: env_mod.Env,
    envp: proc.Envp,
    log_path: []const u8,
) !ClassifyResult {
    return classifyLogWith(gpa, env_map, envp, "eb-stack", log_path);
}

/// Classify one log with an explicit `eb-stack` binary.
pub fn classifyLogWith(
    gpa: Allocator,
    env_map: env_mod.Env,
    envp: proc.Envp,
    bin: []const u8,
    log_path: []const u8,
) !ClassifyResult {
    const shown = try eb.displayLossy(gpa, log_path);
    defer gpa.free(shown);

    const exe = (try proc.resolveExecutable(gpa, bin, env_map.get("PATH"))) orelse {
        const os_err = try eb.formatErrno(gpa, .NOENT);
        defer gpa.free(os_err);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot run {s} for {s}: {s}", .{ bin, shown, os_err }) };
    };
    defer gpa.free(exe);

    const res = proc.run(
        gpa,
        exe,
        &.{ bin, "stack", "bot-classify", "--json", log_path },
        envp,
        .{
            .stdin = null,
            .stdout_limit = 16 << 20,
            .stderr_limit = 1 << 20,
            .timeout_ms = null,
            .exec_error = true,
        },
    ) catch |err| {
        const detail: []u8 = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => try gpa.dupe(u8, "stdout exceeded limit"),
            error.TimedOut => try gpa.dupe(u8, "timed out"),
            error.Canceled => try gpa.dupe(u8, "canceled"),
            error.NotAbsolute => try gpa.dupe(u8, "executable path is not absolute"),
            else => |sys_err| try eb.formatOsError(gpa, sys_err),
        };
        defer gpa.free(detail);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot run {s} for {s}: {s}", .{ bin, shown, detail }) };
    };
    defer res.deinit(gpa);

    switch (res.term) {
        .exited => |code| {
            if (code != 0) {
                const detail_trimmed = std.mem.trim(u8, res.stderr, " \t\r\n");
                const detail_lossy = try eb.displayLossy(gpa, detail_trimmed);
                defer gpa.free(detail_lossy);
                if (detail_lossy.len == 0) {
                    return .{ .err = try std.fmt.allocPrint(gpa, "{s} failed for {s} with exit status: {d}", .{ bin, shown, code }) };
                }
                return .{ .err = try std.fmt.allocPrint(gpa, "{s} failed for {s} with exit status: {d}: {s}", .{ bin, shown, code, detail_lossy }) };
            }
        },
        .signaled => |sig| {
            const detail_trimmed = std.mem.trim(u8, res.stderr, " \t\r\n");
            const detail_lossy = try eb.displayLossy(gpa, detail_trimmed);
            defer gpa.free(detail_lossy);
            if (detail_lossy.len == 0) {
                return .{ .err = try std.fmt.allocPrint(gpa, "{s} failed for {s} with signal: {d}", .{ bin, shown, sig }) };
            }
            return .{ .err = try std.fmt.allocPrint(gpa, "{s} failed for {s} with signal: {d}: {s}", .{ bin, shown, sig, detail_lossy }) };
        },
    }

    if (!std.unicode.utf8ValidateSlice(res.stdout)) {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} returned invalid JSON for {s}: invalid UTF-8", .{ bin, shown }) };
    }

    var parsed = std.json.parseFromSlice(std.json.Value, gpa, res.stdout, .{
        .parse_numbers = false,
        .duplicate_field_behavior = .use_last,
    }) catch |err| {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} returned invalid JSON for {s}: {s}", .{ bin, shown, @errorName(err) }) };
    };
    defer parsed.deinit();

    const jobs_val = switch (parsed.value) {
        .object => |obj| obj.get("jobs"),
        else => null,
    };
    const jobs = switch (jobs_val orelse std.json.Value.null) {
        .array => |arr| arr.items,
        else => {
            return .{ .err = try std.fmt.allocPrint(gpa, "{s} JSON for {s} has no `jobs` array", .{ bin, shown }) };
        },
    };
    if (jobs.len != 1) {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} JSON for {s} classified {d} jobs, expected 1", .{ bin, shown, jobs.len }) };
    }
    const job_obj = switch (jobs[0]) {
        .object => |obj| obj,
        else => {
            return .{ .err = try std.fmt.allocPrint(gpa, "{s} JSON job for {s} must be an object", .{ bin, shown }) };
        },
    };

    const class_str: []const u8 = if (job_obj.get("class")) |v| switch (v) {
        .string => |s| s,
        else => "",
    } else "";
    const sub_class_str: []const u8 = if (job_obj.get("sub_class")) |v| switch (v) {
        .string => |s| s,
        else => "",
    } else "";

    if (class_str.len == 0 and sub_class_str.len == 0) {
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} JSON job for {s} lacks string `class` and `sub_class`", .{ bin, shown }) };
    }

    var evidence: std.ArrayList([]u8) = .empty;
    errdefer {
        for (evidence.items) |item| gpa.free(item);
        evidence.deinit(gpa);
    }
    if (job_obj.get("evidence")) |ev_val| {
        if (ev_val == .array) {
            for (ev_val.array.items) |item| {
                if (item == .string) {
                    try evidence.append(gpa, try gpa.dupe(u8, item.string));
                }
            }
        }
    }

    const class_owned = try gpa.dupe(u8, class_str);
    errdefer gpa.free(class_owned);
    const sub_owned = try gpa.dupe(u8, sub_class_str);
    errdefer gpa.free(sub_owned);

    return .{ .ok = .{
        .class = class_owned,
        .sub_class = sub_owned,
        .evidence = try evidence.toOwnedSlice(gpa),
    } };
}

fn containsAsciiLower(haystack: []const u8, needle_lower: []const u8) bool {
    if (needle_lower.len == 0) return true;
    if (needle_lower.len > haystack.len) return false;
    const end = haystack.len - needle_lower.len + 1;
    var i: usize = 0;
    while (i < end) : (i += 1) {
        var matched = true;
        for (needle_lower, 0..) |nc, j| {
            if (std.ascii.toLower(haystack[i + j]) != nc) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

/// Infrastructure failure classes used by `eb-retry-list` and `eb-admin-report`
/// (matches `classify::infrastructure_class`).
pub fn infrastructureClass(job: *const JobClass, log_text: []const u8) ?[]const u8 {
    if (containsAsciiLower(log_text, "command not found") or
        containsAsciiLower(log_text, "permission denied") or
        containsAsciiLower(log_text, "exit code 126") or
        containsAsciiLower(log_text, "exit code 127"))
    {
        return "command-path";
    }
    if (containsAsciiLower(log_text, "no space left on device")) {
        return "disk-full";
    }
    if (containsAsciiLower(log_text, "cannot read the eessi module tree") or
        (containsAsciiLower(log_text, "module tree") and containsAsciiLower(log_text, "no such file or directory")))
    {
        return "missing-module-tree";
    }
    const fetch_marker = containsAsciiLower(log_text, "download failed") or
        containsAsciiLower(log_text, "timed out") or
        containsAsciiLower(log_text, "could not resolve host") or
        containsAsciiLower(log_text, "temporary failure in name resolution") or
        containsAsciiLower(log_text, "connection refused") or
        containsAsciiLower(log_text, "connection reset");
    if (std.mem.eql(u8, job.sub_class, "source") and fetch_marker and !containsAsciiLower(log_text, "couldn't find file")) {
        return "fetch-network";
    }
    return null;
}

test "infrastructureClass matches command-path, disk-full, module-tree, and fetch-network" {
    const gpa = std.testing.allocator;
    var job: JobClass = .{
        .class = try gpa.dupe(u8, "infra"),
        .sub_class = try gpa.dupe(u8, "source"),
        .evidence = try gpa.alloc([]u8, 0),
    };
    defer job.deinit(gpa);

    try std.testing.expectEqualStrings("command-path", infrastructureClass(&job, "bash: eb: COMMAND NOT FOUND").?);
    try std.testing.expectEqualStrings("disk-full", infrastructureClass(&job, "write error: No space left on device").?);
    try std.testing.expectEqualStrings("missing-module-tree", infrastructureClass(&job, "module tree: No such file or directory").?);
    try std.testing.expectEqualStrings("fetch-network", infrastructureClass(&job, "ERROR: Download failed: Connection timed out").?);
    try std.testing.expect(infrastructureClass(&job, "ERROR: Couldn't find file foo.tar.gz, download failed") == null);
}
