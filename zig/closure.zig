//! `eb-pipeline closure`: publish and verify signed relocatable software
//! closures via `eb-local closure` and optional `eb-stack ledger` proofs
//! (100% parity port of `src/closure.rs`).

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");
const schema = @import("schema.zig");
const plan_mod = @import("plan.zig");
const tools = @import("tools.zig");

const Allocator = std.mem.Allocator;

const PHASE = "closure";

pub const PublishArgs = struct {
    site: *const schema.Site,
    target: ?[]const u8 = null,
    modules: []const []const u8,
    out: []const u8,
    prefix: ?[]const u8 = null,
    cpu_target: ?[]const u8 = null,
    have: ?[]const u8 = null,
    format: ?[]const u8 = null,
    sign_key: ?[]const u8 = null,
    grant: ?[]const u8 = null,
    include_sources: bool = false,
    include_logs: bool = false,
};

pub const PublishReport = struct {
    schema_version: u32 = 1,
    kind: []const u8 = "pipeline-closure-publish",
    archive: []const u8,
    closure_id: []const u8,
    archive_sha256: []const u8,
    format: []const u8,
    modules: []const []const u8,
    sig_path: ?[]const u8 = null,
    ledger_index: ?u64 = null,
    ledger_proof_path: ?[]const u8 = null,
};

pub const VerifyArgs = struct {
    site: *const schema.Site,
    archive: []const u8,
    sig: ?[]const u8 = null,
    allowed_signers: ?[]const u8 = null,
    ledger_proof: ?[]const u8 = null,
    ledger_pubkey: ?[]const u8 = null,
    json: bool = false,
};

pub const PublishResult = union(enum) {
    ok: PublishReport,
    err: plan_mod.Fail,
};

pub const VerifyResult = union(enum) {
    ok: []u8,
    err: plan_mod.Fail,
};

pub fn normalizeFormat(a: Allocator, raw: []const u8) Allocator.Error!union(enum) { ok: []const u8, err: plan_mod.Fail } {
    if (std.mem.eql(u8, raw, "tar.zst") or std.mem.eql(u8, raw, "zst")) return .{ .ok = "zst" };
    if (std.mem.eql(u8, raw, "tar.gz") or std.mem.eql(u8, raw, "gz")) return .{ .ok = "gz" };
    if (std.mem.eql(u8, raw, "tar")) return .{ .ok = "tar" };
    return .{ .err = plan_mod.Fail.usage(try std.fmt.allocPrint(
        a,
        "closure format `{s}` must be one of tar.zst, tar.gz, tar, zst, gz",
        .{raw},
    )) };
}

fn leadingDash(v: []const u8) bool {
    return v.len > 0 and v[0] == '-';
}

fn formatLabel(short: []const u8) []const u8 {
    if (std.mem.eql(u8, short, "zst")) return "tar.zst";
    if (std.mem.eql(u8, short, "gz")) return "tar.gz";
    return "tar";
}

fn mapToolExit(code: i32) u8 {
    return if (code == 2) eb.Exit.usage else eb.Exit.failed;
}

pub fn publish(a: Allocator, args: *const PublishArgs, env_map: zc.env.Env, envp: zc.proc.Envp) !PublishResult {
    const conf = args.site.closureOn() orelse {
        return .{ .err = plan_mod.Fail.refused("closure publish requires [closure] enabled = true in the site file") };
    };
    if (args.modules.len == 0) {
        return .{ .err = plan_mod.Fail.usage("closure publish requires at least one module") };
    }
    const selected_target: ?*const schema.Target = if (args.target) |t| switch (try args.site.targetOrErr(a, t)) {
        .ok => |tgt| tgt,
        .err => |msg| return .{ .err = plan_mod.Fail.usage(msg) },
    } else null;

    const fmt = switch (try normalizeFormat(a, args.format orelse conf.format)) {
        .ok => |f| f,
        .err => |err| return .{ .err = err },
    };
    const sign_key = args.sign_key orelse conf.sign_key;
    const effective_cpu_target = args.cpu_target orelse (if (selected_target) |t| t.cpu_target else null);
    if (leadingDash(args.out)) return .{ .err = plan_mod.Fail.usage("closure output path must not start with '-'") };
    for (args.modules) |m| {
        if (leadingDash(m)) return .{ .err = plan_mod.Fail.usage("closure module must not start with '-'") };
    }
    if (args.prefix) |pfx| {
        if (leadingDash(pfx)) return .{ .err = plan_mod.Fail.usage("closure prefix must not start with '-'") };
    }
    if (effective_cpu_target) |cpu| {
        if (leadingDash(cpu)) return .{ .err = plan_mod.Fail.usage("closure target must not start with '-'") };
    }
    if (args.have) |h| {
        if (leadingDash(h)) return .{ .err = plan_mod.Fail.usage("closure have value must not start with '-'") };
    }
    if (args.grant) |g| {
        if (leadingDash(g)) return .{ .err = plan_mod.Fail.usage("closure grant value must not start with '-'") };
    }
    if (sign_key) |k| {
        if (leadingDash(k)) return .{ .err = plan_mod.Fail.usage("closure sign key must not start with '-'") };
    }

    const eb_local = tools.Tool.eb_local.bin(args.site);
    var export_argv: std.ArrayList([]const u8) = .empty;
    try export_argv.appendSlice(a, &.{ eb_local, "closure", "export" });
    for (args.modules) |m| try export_argv.append(a, m);
    try export_argv.appendSlice(a, &.{ "-o", args.out, "--format", fmt, "--json" });
    if (effective_cpu_target) |cpu| try export_argv.appendSlice(a, &.{ "--target", cpu });
    if (args.have) |h| try export_argv.appendSlice(a, &.{ "--have", h });
    if (args.grant) |g| try export_argv.appendSlice(a, &.{ "--grant", g });
    if (args.include_sources) try export_argv.append(a, "--include-sources");
    if (args.include_logs) try export_argv.append(a, "--include-logs");
    if (sign_key) |k| try export_argv.appendSlice(a, &.{ "--sign", k });

    const export_envp: zc.proc.Envp = if (args.prefix) |pfx| blk: {
        var b = try zc.env.Builder.fromEnv(a, env_map);
        try b.set("EB_LOCAL_PREFIX", pfx);
        break :blk try b.envp();
    } else envp;

    const export_res = switch (try execTool(a, export_argv.items, try std.fmt.allocPrint(a, "{s} closure export", .{eb_local}), env_map, export_envp)) {
        .ok => |r| r,
        .err => |f| return .{ .err = f },
    };
    if (export_res.code != 0) {
        const err_str = std.mem.trim(u8, try eb.displayLossy(a, export_res.stderr), " \t\r\n");
        return .{ .err = .{
            .code = mapToolExit(export_res.code),
            .msg = try std.fmt.allocPrint(a, "`{s} closure export` failed: {s}", .{ eb_local, err_str }),
        } };
    }

    const export_doc = std.json.parseFromSliceLeaky(std.json.Value, a, export_res.stdout, .{
        .parse_numbers = false,
        .duplicate_field_behavior = .use_last,
    }) catch |err| {
        return .{ .err = plan_mod.Fail.failed(try std.fmt.allocPrint(a, "cannot parse `{s} closure export --json` output: {s}", .{ eb_local, @errorName(err) })) };
    };
    if (export_doc != .object) {
        return .{ .err = plan_mod.Fail.failed("export receipt missing closure_id") };
    }
    const closure_id = blk: {
        if (export_doc.object.get("closure_id")) |v| if (v == .string) break :blk v.string;
        return .{ .err = plan_mod.Fail.failed("export receipt missing closure_id") };
    };
    const archive_sha256 = blk: {
        if (export_doc.object.get("archive_sha256")) |v| if (v == .string) break :blk v.string;
        return .{ .err = plan_mod.Fail.failed("export receipt missing archive_sha256") };
    };
    const source_prefix = blk: {
        if (export_doc.object.get("source_prefix")) |v| if (v == .string) break :blk v.string;
        break :blk "";
    };
    const recorded_target: []const u8 = blk: {
        if (export_doc.object.get("target")) |v| if (v == .string and v.string.len > 0) break :blk v.string;
        if (effective_cpu_target) |ct| break :blk ct;
        if (args.target) |t| break :blk t;
        if (args.site.targets.len > 0) {
            if (args.site.targets[0].cpu_target) |ct| break :blk ct;
            break :blk args.site.targets[0].name;
        }
        break :blk "unknown";
    };
    const bundled_modules: []const []const u8 = blk: {
        if (export_doc.object.get("modules")) |mv| if (mv == .array) {
            var mods: std.ArrayList([]const u8) = .empty;
            for (mv.array.items) |it| if (it == .string) try mods.append(a, it.string);
            break :blk try mods.toOwnedSlice(a);
        };
        break :blk args.modules;
    };

    const sig_path: ?[]const u8 = if (sign_key != null) blk: {
        const cand = try std.fmt.allocPrint(a, "{s}.sig", .{args.out});
        if (!isRegularFile(cand)) {
            return .{ .err = plan_mod.Fail.failed(try std.fmt.allocPrint(
                a,
                "`{s} closure export` succeeded with --sign but did not write {s}",
                .{ eb_local, cand },
            )) };
        }
        break :blk cand;
    } else null;

    var ledger_index: ?u64 = null;
    var ledger_proof_path: ?[]const u8 = null;

    if (conf.ledger_log != null and conf.ledger_key != null and conf.ledger_head != null) {
        const ledger_log = conf.ledger_log.?;
        const ledger_key = conf.ledger_key.?;
        const ledger_head = conf.ledger_head.?;
        const eb_stack = tools.Tool.eb_stack.bin(args.site);
        const stack_label = conf.stack orelse (args.site.site.stack_generation orelse args.site.site.name);
        const actor = conf.actor orelse args.site.site.name;
        const location = if (source_prefix.len == 0) args.site.filesystems.install_root else source_prefix;
        const archive_base = std.fs.path.basename(args.out);

        var rec_buf: std.ArrayList(u8) = .empty;
        try rec_buf.appendSlice(a, "{\"action\":\"closure\",\"actor\":");
        try eb.writeJsonString(&rec_buf, a, actor);
        try rec_buf.appendSlice(a, ",\"build\":{\"event_id\":");
        try eb.writeJsonString(&rec_buf, a, try std.fmt.allocPrint(a, "closure:{s}:{s}", .{ closure_id, archive_sha256 }));
        try rec_buf.appendSlice(a, "},\"closure\":{\"archive\":");
        try eb.writeJsonString(&rec_buf, a, archive_base);
        try rec_buf.appendSlice(a, ",\"archive_sha256\":");
        try eb.writeJsonString(&rec_buf, a, archive_sha256);
        try rec_buf.appendSlice(a, ",\"closure_id\":");
        try eb.writeJsonString(&rec_buf, a, closure_id);
        try rec_buf.appendSlice(a, ",\"format\":");
        try eb.writeJsonString(&rec_buf, a, formatLabel(fmt));
        try rec_buf.appendSlice(a, ",\"modules\":[");
        for (bundled_modules, 0..) |m, i| {
            if (i > 0) try rec_buf.append(a, ',');
            try eb.writeJsonString(&rec_buf, a, m);
        }
        try rec_buf.appendSlice(a, "]},\"location\":");
        try eb.writeJsonString(&rec_buf, a, location);
        try rec_buf.appendSlice(a, ",\"module\":");
        try eb.writeJsonString(&rec_buf, a, args.modules[0]);
        try rec_buf.appendSlice(a, ",\"stack\":");
        try eb.writeJsonString(&rec_buf, a, stack_label);
        try rec_buf.appendSlice(a, ",\"target\":");
        try eb.writeJsonString(&rec_buf, a, recorded_target);
        try rec_buf.append(a, '}');

        const rec_path = switch (try writeTempRecord(a, rec_buf.items, env_map)) {
            .ok => |p| p,
            .err => |f| return .{ .err = f },
        };
        defer zc.sys.unlinkat(zc.fsx.cwd, rec_path, 0) catch {};

        const append_res = switch (try execTool(a, &.{
            eb_stack,
            "ledger",
            "append",
            rec_path,
            "--log",
            ledger_log,
            "--key",
            ledger_key,
            "--head-out",
            ledger_head,
        }, try std.fmt.allocPrint(a, "{s} ledger append", .{eb_stack}), env_map, envp)) {
            .ok => |r| r,
            .err => |f| return .{ .err = f },
        };
        if (append_res.code != 0) {
            const err_str = std.mem.trim(u8, try eb.displayLossy(a, append_res.stderr), " \t\r\n");
            return .{ .err = plan_mod.Fail.failed(try std.fmt.allocPrint(a, "`{s} ledger append` failed: {s}", .{ eb_stack, err_str })) };
        }
        const append_stdout = try eb.displayLossy(a, append_res.stdout);
        const idx = parseLedgerRecordIndex(append_stdout) orelse {
            return .{ .err = plan_mod.Fail.failed(try std.fmt.allocPrint(
                a,
                "cannot read record index from `{s} ledger append` output: {s}",
                .{ eb_stack, std.mem.trim(u8, append_stdout, " \t\r\n") },
            )) };
        };

        const proof_file = try std.fmt.allocPrint(a, "{s}.ledger-proof.json", .{args.out});
        var prove_argv: std.ArrayList([]const u8) = .empty;
        try prove_argv.appendSlice(a, &.{
            eb_stack,
            "ledger",
            "prove",
            "--log",
            ledger_log,
            "--record",
            try std.fmt.allocPrint(a, "{d}", .{idx}),
            "--head",
            ledger_head,
            "--out",
            proof_file,
        });
        if (conf.ledger_pubkey) |pk| try prove_argv.appendSlice(a, &.{ "--public-key", pk });

        const prove_res = switch (try execTool(a, prove_argv.items, try std.fmt.allocPrint(a, "{s} ledger prove", .{eb_stack}), env_map, envp)) {
            .ok => |r| r,
            .err => |f| return .{ .err = f },
        };
        if (prove_res.code != 0) {
            const err_str = std.mem.trim(u8, try eb.displayLossy(a, prove_res.stderr), " \t\r\n");
            return .{ .err = plan_mod.Fail.failed(try std.fmt.allocPrint(a, "`{s} ledger prove` failed: {s}", .{ eb_stack, err_str })) };
        }

        eb.logPrint(
            "INFO [{s}] {s}: recorded closure {s} at ledger index {d} and wrote {s}",
            .{ PHASE, args.site.site.name, closure_id, idx, proof_file },
        );
        ledger_index = idx;
        ledger_proof_path = proof_file;
    }

    return .{ .ok = .{
        .archive = args.out,
        .closure_id = closure_id,
        .archive_sha256 = archive_sha256,
        .format = formatLabel(fmt),
        .modules = bundled_modules,
        .sig_path = sig_path,
        .ledger_index = ledger_index,
        .ledger_proof_path = ledger_proof_path,
    } };
}

pub fn verify(a: Allocator, args: *const VerifyArgs, env_map: zc.env.Env, envp: zc.proc.Envp) !VerifyResult {
    const conf = if (args.site.closure) |*c| c else null;
    const eb_local = tools.Tool.eb_local.bin(args.site);

    const default_sig = try std.fmt.allocPrint(a, "{s}.sig", .{args.archive});
    const sig_path: ?[]const u8 = args.sig orelse (if (isRegularFile(default_sig)) default_sig else null);
    const allowed_signers = args.allowed_signers orelse (if (conf) |c| c.allowed_signers else null);

    const default_proof = try std.fmt.allocPrint(a, "{s}.ledger-proof.json", .{args.archive});
    const ledger_proof: ?[]const u8 = args.ledger_proof orelse (if (isRegularFile(default_proof)) default_proof else null);
    const ledger_pubkey = args.ledger_pubkey orelse (if (conf) |c| c.ledger_pubkey else null);

    if (allowed_signers != null and sig_path == null) {
        return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(
            a,
            "closure signature {s}.sig is missing while allowed_signers is configured",
            .{args.archive},
        )) };
    }
    if (ledger_pubkey != null and ledger_proof == null) {
        return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(
            a,
            "closure ledger proof {s}.ledger-proof.json is missing while ledger_pubkey is configured",
            .{args.archive},
        )) };
    }

    if (leadingDash(args.archive)) return .{ .err = plan_mod.Fail.usage("closure archive must not start with '-'") };
    if (sig_path) |p| {
        if (leadingDash(p)) return .{ .err = plan_mod.Fail.usage("closure signature path must not start with '-'") };
    }
    if (allowed_signers) |p| {
        if (leadingDash(p)) return .{ .err = plan_mod.Fail.usage("closure allowed signers path must not start with '-'") };
    }
    if (ledger_proof) |p| {
        if (leadingDash(p)) return .{ .err = plan_mod.Fail.usage("closure ledger proof path must not start with '-'") };
    }
    if (ledger_pubkey) |p| {
        if (leadingDash(p)) return .{ .err = plan_mod.Fail.usage("closure ledger pubkey path must not start with '-'") };
    }

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ eb_local, "closure", "verify", args.archive });
    if (sig_path) |p| {
        if (allowed_signers != null or args.sig != null) try argv.appendSlice(a, &.{ "--sig", p });
    }
    if (allowed_signers) |p| try argv.appendSlice(a, &.{ "--allowed-signers", p });
    if (ledger_proof) |p| {
        if (ledger_pubkey != null or args.ledger_proof != null) try argv.appendSlice(a, &.{ "--ledger-proof", p });
    }
    if (ledger_pubkey) |p| try argv.appendSlice(a, &.{ "--ledger-pubkey", p });
    if (args.json) try argv.append(a, "--json");

    const res = switch (try execTool(a, argv.items, try std.fmt.allocPrint(a, "{s} closure verify", .{eb_local}), env_map, envp)) {
        .ok => |r| r,
        .err => |f| return .{ .err = f },
    };
    if (res.code != 0) {
        const err_str = std.mem.trim(u8, try eb.displayLossy(a, res.stderr), " \t\r\n");
        const out_str = std.mem.trim(u8, try eb.displayLossy(a, res.stdout), " \t\r\n");
        const detail = if (err_str.len > 0) err_str else out_str;
        return .{ .err = .{
            .code = mapToolExit(res.code),
            .msg = try std.fmt.allocPrint(a, "`{s} closure verify` failed: {s}", .{ eb_local, detail }),
        } };
    }
    return .{ .ok = try eb.displayLossy(a, res.stdout) };
}

pub fn publishReportJson(a: Allocator, r: *const PublishReport) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\n  \"archive\": ");
    try eb.writeJsonString(&out, a, r.archive);
    try out.appendSlice(a, ",\n  \"archive_sha256\": ");
    try eb.writeJsonString(&out, a, r.archive_sha256);
    try out.appendSlice(a, ",\n  \"closure_id\": ");
    try eb.writeJsonString(&out, a, r.closure_id);
    try out.appendSlice(a, ",\n  \"format\": ");
    try eb.writeJsonString(&out, a, r.format);
    try out.appendSlice(a, ",\n  \"kind\": ");
    try eb.writeJsonString(&out, a, r.kind);
    try out.appendSlice(a, ",\n  \"ledger_index\": ");
    if (r.ledger_index) |v| try out.print(a, "{d}", .{v}) else try out.appendSlice(a, "null");
    try out.appendSlice(a, ",\n  \"ledger_proof_path\": ");
    if (r.ledger_proof_path) |v| try eb.writeJsonString(&out, a, v) else try out.appendSlice(a, "null");
    try out.appendSlice(a, ",\n  \"modules\": [");
    if (r.modules.len > 0) {
        try out.append(a, '\n');
        for (r.modules, 0..) |m, idx| {
            if (idx > 0) try out.appendSlice(a, ",\n");
            try out.appendSlice(a, "    ");
            try eb.writeJsonString(&out, a, m);
        }
        try out.appendSlice(a, "\n  ]");
    } else {
        try out.append(a, ']');
    }
    try out.print(a, ",\n  \"schema_version\": {d}", .{r.schema_version});
    try out.appendSlice(a, ",\n  \"sig_path\": ");
    if (r.sig_path) |v| try eb.writeJsonString(&out, a, v) else try out.appendSlice(a, "null");
    try out.appendSlice(a, "\n}\n");
    return out.toOwnedSlice(a);
}

fn parseLedgerRecordIndex(stdout: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |line| {
        const rest = if (std.mem.startsWith(u8, line, "appended record "))
            line["appended record ".len..]
        else if (std.mem.startsWith(u8, line, "already recorded record "))
            line["already recorded record ".len..]
        else
            continue;
        var toks = std.mem.tokenizeAny(u8, rest, " \t\r");
        if (toks.next()) |tok| {
            if (std.fmt.parseInt(u64, tok, 10)) |n| return n else |_| {}
        }
    }
    return null;
}

var temp_rec_seq: std.atomic.Value(u64) = .init(0);

fn writeTempRecord(a: Allocator, bytes: []const u8, env_map: zc.env.Env) !union(enum) { ok: []u8, err: plan_mod.Fail } {
    const tmp_dir = if (env_map.get("TMPDIR")) |d| (if (d.len > 0) d else "/tmp") else "/tmp";
    if (tmp_dir.len == 0 or tmp_dir[0] != '/' or leadingDash(tmp_dir)) {
        return .{ .err = plan_mod.Fail.failed("TMPDIR must be an absolute directory") };
    }
    var seg_it = std.mem.splitScalar(u8, tmp_dir, '/');
    while (seg_it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..") or leadingDash(seg)) {
            return .{ .err = plan_mod.Fail.failed("TMPDIR must be an absolute directory") };
        }
    }
    const pid = linux.getpid();
    const now = eb.monoNanos();
    var attempt: usize = 0;
    while (attempt < 32) : (attempt += 1) {
        const seq = temp_rec_seq.fetchAdd(1, .monotonic);
        const path = try std.fmt.allocPrint(a, "{s}/eb-pipeline-closure-record-{d}-{d}-{d}.json", .{ tmp_dir, pid, now, seq });
        const fd = zc.sys.openat(zc.fsx.cwd, path, .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .EXCL = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        }, 0o600) catch |err| {
            if (err == error.Exists) continue;
            return .{ .err = plan_mod.Fail.failed(try std.fmt.allocPrint(a, "cannot write temporary ledger record {s}: {s}", .{ path, try eb.formatOsError(a, err) })) };
        };
        const wres = zc.sys.writeAll(fd, bytes);
        zc.sys.close(fd);
        if (wres) |_| {
            return .{ .ok = path };
        } else |err| {
            zc.sys.unlinkat(zc.fsx.cwd, path, 0) catch {};
            return .{ .err = plan_mod.Fail.failed(try std.fmt.allocPrint(a, "cannot write temporary ledger record {s}: {s}", .{ path, try eb.formatOsError(a, err) })) };
        }
    }
    return .{ .err = plan_mod.Fail.failed("cannot allocate temporary ledger record path") };
}

fn isRegularFile(path: []const u8) bool {
    const st = zc.fsx.statAt(zc.fsx.cwd, path, true) catch return false;
    return st.isReg();
}

const ExecOut = struct {
    code: i32,
    stdout: []u8,
    stderr: []u8,
};

fn execTool(a: Allocator, argv: []const []const u8, label: []const u8, env_map: zc.env.Env, envp: zc.proc.Envp) !union(enum) { ok: ExecOut, err: plan_mod.Fail } {
    const bin = argv[0];
    const resolved = (try zc.proc.resolveExecutable(a, bin, env_map.get("PATH"))) orelse {
        return .{ .err = plan_mod.Fail.failed(try std.fmt.allocPrint(a, "cannot start `{s}`: No such file or directory (os error 2)", .{label})) };
    };
    const r = zc.proc.run(a, resolved, argv, envp, .{
        .stdout_limit = 32 * 1024 * 1024,
        .stderr_limit = 4 * 1024 * 1024,
        .exec_error = true,
    }) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return .{ .err = plan_mod.Fail.failed(try std.fmt.allocPrint(a, "cannot start `{s}`: {s}", .{ label, detail })) };
    };
    return .{ .ok = .{
        .code = @intCast(r.term.code()),
        .stdout = r.stdout,
        .stderr = r.stderr,
    } };
}

test "normalizeFormat and parseLedgerRecordIndex" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectEqualStrings("zst", (try normalizeFormat(a, "tar.zst")).ok);
    try std.testing.expectEqualStrings("gz", (try normalizeFormat(a, "gz")).ok);
    try std.testing.expectEqual(@as(?u64, 42), parseLedgerRecordIndex("appended record 42 head=abc\n"));
    try std.testing.expectEqual(@as(?u64, 7), parseLedgerRecordIndex("already recorded record 7\n"));
}
