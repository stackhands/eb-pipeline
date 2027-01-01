//! Opt-in attestation of the exact inputs of a finalized plan, with native
//! pure-Zig RFC 9162 Merkle inclusion verification (parity port of
//! `src/attest.rs` and `rfc9162`).

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");
const list_mod = @import("list");
const easystack = @import("easystack");
const schema = @import("schema.zig");
const plan_mod = @import("plan.zig");
const tools = @import("tools.zig");
const native_exec = @import("native_exec.zig");

const Allocator = std.mem.Allocator;

pub const KIND = "eb-pipeline-input-attestation-v1";

pub const InputAttestation = struct {
    record_sha256: []const u8,
    proof: std.json.Value,
};

pub const Request = struct {
    site: *const schema.Site,
    attest: *const schema.Attest,
    site_path: []const u8,
    /// The approved bytes of the site file. When set, the content of `site_path` is not read.
    site_bytes: ?[]const u8 = null,
    list_path: []const u8,
    lines: []const list_mod.ListLine,
    target: []const u8,
};

pub const AppendResult = union(enum) {
    ok: InputAttestation,
    err: plan_mod.Fail,
};

pub const VoidResult = union(enum) {
    ok: void,
    err: plan_mod.Fail,
};

// ---------- Pure-Zig RFC 9162 Merkle primitives ----------

pub fn leafHash(material: []const u8) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(&[_]u8{0x00});
    h.update(material);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

pub fn nodeHash(left: *const [32]u8, right: *const [32]u8) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(&[_]u8{0x01});
    h.update(left);
    h.update(right);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

pub fn hex32(bytes: *const [32]u8) [64]u8 {
    const hex = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (bytes.*, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0x0f];
    }
    return out;
}

pub fn fromHex32(text: []const u8) ?[32]u8 {
    if (text.len != 64) return null;
    var out: [32]u8 = undefined;
    for (0..32) |i| {
        const hi = hexNibbleLower(text[i * 2]) orelse return null;
        const lo = hexNibbleLower(text[i * 2 + 1]) orelse return null;
        out[i] = (hi << 4) | lo;
    }
    return out;
}

fn hexNibbleLower(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        else => null,
    };
}

/// Exact RFC 9162 section 2.1.3 inclusion proof verification.
pub fn verifyInclusion(
    leaf: *const [32]u8,
    index: usize,
    size: usize,
    path: []const [32]u8,
    root_hex: []const u8,
) bool {
    if (index >= size) return false;
    var hash = leaf.*;
    var at = index;
    var last = size - 1;
    var step_idx: usize = 0;
    while (last > 0) {
        if (step_idx >= path.len) return false;
        const step = &path[step_idx];
        step_idx += 1;
        if (at % 2 == 1 or at == last) {
            hash = nodeHash(step, &hash);
            while (at != 0 and at % 2 == 0) {
                at /= 2;
                last /= 2;
            }
        } else {
            hash = nodeHash(&hash, step);
        }
        at /= 2;
        last /= 2;
    }
    if (step_idx != path.len) return false;
    const computed = hex32(&hash);
    return std.mem.eql(u8, &computed, root_hex);
}

// ---------- Public API ----------

pub fn easyconfigTrees(site: *const schema.Site) []const []const u8 {
    if (site.attest) |att| {
        if (att.enabled and att.easyconfigs.len > 0) return att.easyconfigs;
    }
    return plan_mod.resumeEasyconfigTrees(site);
}

/// Format `InputAttestation` as indented JSON value (for embedding in Plan / RunResult).
pub fn writeAttestationJson(out: *std.ArrayList(u8), a: Allocator, att: *const InputAttestation, indent: usize) Allocator.Error!void {
    try out.appendSlice(a, "{\n");
    try writeIndent(out, a, indent + 1);
    try out.appendSlice(a, "\"proof\": ");
    try eb.writePrettyJsonValue(out, a, att.proof, indent + 1);
    try out.appendSlice(a, ",\n");
    try writeIndent(out, a, indent + 1);
    try out.appendSlice(a, "\"record_sha256\": ");
    try eb.writeJsonString(out, a, att.record_sha256);
    try out.append(a, '\n');
    try writeIndent(out, a, indent);
    try out.append(a, '}');
}

/// Parse stored `input_attestation` JSON object.
pub fn parseInputAttestation(a: Allocator, v: std.json.Value) !union(enum) { ok: InputAttestation, err: []u8 } {
    if (v != .object) return .{ .err = try a.dupe(u8, "expected JSON object") };
    const sha_v = v.object.get("record_sha256") orelse return .{ .err = try a.dupe(u8, "missing field `record_sha256`") };
    if (sha_v != .string) return .{ .err = try a.dupe(u8, "field `record_sha256` must be a string") };
    const proof_v = v.object.get("proof") orelse return .{ .err = try a.dupe(u8, "missing field `proof`") };
    return .{ .ok = .{
        .record_sha256 = sha_v.string,
        .proof = proof_v,
    } };
}

pub const RecordDigest = union(enum) {
    ok: []u8,
    err: plan_mod.Fail,
};

/// The SHA-256 of the canonical input record, computed without writing the
/// record or the attestation log.
pub fn recordDigest(a: Allocator, req: *const Request, env_map: zc.env.Env, envp: zc.proc.Envp) !RecordDigest {
    return switch (try canonical(a, req, env_map, envp)) {
        .ok => |c| .{ .ok = c.sha },
        .err => |f| .{ .err = f },
    };
}

pub fn append(a: Allocator, req: *const Request, env_map: zc.env.Env, envp: zc.proc.Envp) !AppendResult {
    const can = switch (try canonical(a, req, env_map, envp)) {
        .ok => |v| v,
        .err => |f| return .{ .err = f },
    };
    const sha = can.sha;
    const bytes = can.bytes;

    const rel = try std.fmt.allocPrint(a, "inputs/{s}.json", .{sha});
    const log_dir = req.attest.log_dir orelse "";
    const dest = try std.fs.path.join(a, &.{ log_dir, rel });
    if (std.fs.path.dirname(dest)) |parent| {
        native_exec.mkdirAllNative(a, parent) catch |err| {
            const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
            return .{ .err = plan_mod.Fail.failed(try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ parent, detail })) };
        };
    }

    if (isRegularFile(dest)) {
        const existing = readRawBytes(a, dest) catch |err| {
            return .{ .err = plan_mod.Fail.failed(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ dest, @errorName(err) })) };
        };
        if (!std.mem.eql(u8, existing, bytes)) {
            return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(a, "{s} exists and is not the record just hashed", .{dest})) };
        }
    } else {
        if (try eb.writeAtomic(a, dest, bytes)) |e| {
            return .{ .err = plan_mod.Fail.failed(try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ dest, e })) };
        }
    }

    const bin = req.attest.bin;
    const key = req.attest.key orelse "";
    if (!isRegularFile(key)) {
        return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(a, "[attest] key `{s}` is not a file", .{key})) };
    }
    const origin = req.attest.origin orelse "";

    switch (try runTool(a, &.{ bin, "init", "--dir", log_dir }, eb.Exit.failed, env_map, envp)) {
        .ok => {},
        .err => |f| return .{ .err = f },
    }
    switch (try runTool(a, &.{ bin, "sync", "--dir", log_dir }, eb.Exit.failed, env_map, envp)) {
        .ok => {},
        .err => |f| return .{ .err = f },
    }
    switch (try runTool(a, &.{ bin, "snapshot", "--dir", log_dir, "--key", key, "--origin", origin }, eb.Exit.failed, env_map, envp)) {
        .ok => {},
        .err => |f| return .{ .err = f },
    }
    const proof_text = switch (try runTool(a, &.{ bin, "prove", "--dir", log_dir, "--path", rel }, eb.Exit.failed, env_map, envp)) {
        .ok => |s| s,
        .err => |f| return .{ .err = f },
    };

    const proof = std.json.parseFromSliceLeaky(std.json.Value, a, proof_text, .{
        .parse_numbers = false,
        .duplicate_field_behavior = .use_last,
    }) catch |err| {
        return .{ .err = plan_mod.Fail.failed(try std.fmt.allocPrint(a, "rfc9162-sidecar prove wrote no JSON object: {s}", .{@errorName(err)})) };
    };
    if (proof != .object) {
        return .{ .err = plan_mod.Fail.failed("rfc9162-sidecar prove wrote no JSON object: not an object") };
    }
    const blob = if (proof.object.get("blob")) |bv| (if (bv == .string) bv.string else "") else "";
    if (!std.mem.eql(u8, blob, sha)) {
        return .{ .err = plan_mod.Fail.failed(try std.fmt.allocPrint(a, "rfc9162-sidecar prove blob is not the record {s}", .{sha})) };
    }
    const ppath = if (proof.object.get("path")) |pv| (if (pv == .string) pv.string else "") else "";
    if (!std.mem.eql(u8, ppath, rel)) {
        return .{ .err = plan_mod.Fail.failed(try std.fmt.allocPrint(a, "rfc9162-sidecar prove path is not {s}", .{rel})) };
    }
    if (try verifyInclusionProof(a, proof, bytes, sha)) |f| return .{ .err = f };
    return .{ .ok = .{
        .record_sha256 = sha,
        .proof = proof,
    } };
}

pub fn verify(a: Allocator, req: *const Request, stored: *const InputAttestation, env_map: zc.env.Env, envp: zc.proc.Envp) !VoidResult {
    const can = switch (try canonical(a, req, env_map, envp)) {
        .ok => |v| v,
        .err => |f| return .{ .err = f },
    };
    const sha = can.sha;
    const bytes = can.bytes;

    if (!std.mem.eql(u8, sha, stored.record_sha256)) {
        return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(
            a,
            "input record {s} does not match attestation {s}",
            .{ sha, stored.record_sha256 },
        )) };
    }
    const blob = if (stored.proof == .object)
        (if (stored.proof.object.get("blob")) |bv| (if (bv == .string) bv.string else "") else "")
    else
        "";
    if (!std.mem.eql(u8, blob, sha)) {
        return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(
            a,
            "proof blob {s} does not match input record {s}",
            .{ blob, sha },
        )) };
    }
    if (try verifyInclusionProof(a, stored.proof, bytes, sha)) |f| return .{ .err = f };

    const scratch = switch (try eb.privateTempDir(a, env_map, "eb-pipeline-proof")) {
        .ok => |d| d,
        .err => |e| return .{ .err = plan_mod.Fail.failed(try std.fmt.allocPrint(a, "cannot create a directory for the proof: {s}", .{e})) },
    };
    defer eb.removeTree(a, scratch);

    const proof_path = try std.fs.path.join(a, &.{ scratch, "proof.json" });
    const blob_path = try std.fs.path.join(a, &.{ scratch, "record.json" });

    var pbuf: std.ArrayList(u8) = .empty;
    try eb.writePrettyJsonValue(&pbuf, a, stored.proof, 0);
    try pbuf.append(a, '\n');

    if (try eb.writeAtomic(a, proof_path, pbuf.items)) |e| {
        return .{ .err = plan_mod.Fail.failed(try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ proof_path, e })) };
    }
    if (try eb.writeAtomic(a, blob_path, bytes)) |e| {
        return .{ .err = plan_mod.Fail.failed(try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ blob_path, e })) };
    }

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{
        req.attest.bin,
        "verify-proof",
        "--proof",
        proof_path,
        "--blob-file",
        blob_path,
    });
    for (req.attest.trusted) |line| {
        try argv.appendSlice(a, &.{ "--trusted", line });
    }
    switch (try runTool(a, argv.items, eb.Exit.failed, env_map, envp)) {
        .ok => return .{ .ok = {} },
        .err => |f| return .{ .err = plan_mod.Fail.failed(f.msg) },
    }
}

/// The checkpoint leaf is the sidecar entry, not the raw record. It still has
/// to name this record: either the entry is the record itself, or it is the
/// put-entry whose blob is the record's sha256.
fn entryNamesRecord(
    a: Allocator,
    entry: []const u8,
    record_bytes: []const u8,
    record_sha: []const u8,
    proof_path: []const u8,
) Allocator.Error!bool {
    if (std.mem.eql(u8, entry, record_bytes) or std.mem.eql(u8, entry, record_sha)) return true;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, entry, .{
        .parse_numbers = false,
        .duplicate_field_behavior = .use_last,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    if (parsed != .object) return false;
    const blob = parsed.object.get("blob") orelse return false;
    if (blob != .string or !std.mem.eql(u8, blob.string, record_sha)) return false;
    if (parsed.object.get("op")) |op| {
        if (op != .string or !std.mem.eql(u8, op.string, "put")) return false;
    }
    if (proof_path.len > 0) {
        const path = parsed.object.get("path") orelse return false;
        if (path != .string or !std.mem.eql(u8, path.string, proof_path)) return false;
    }
    return true;
}

fn verifyInclusionProof(a: Allocator, proof: std.json.Value, record_bytes: []const u8, record_sha: []const u8) !?plan_mod.Fail {
    if (proof != .object) return plan_mod.Fail.failed("proof entry is not a string");
    const obj = proof.object;

    const entry = blk: {
        if (obj.get("entry")) |v| if (v == .string) break :blk v.string;
        return plan_mod.Fail.failed("proof entry is not a string");
    };
    const proof_path = if (obj.get("path")) |v| (if (v == .string) v.string else "") else "";
    if (!try entryNamesRecord(a, entry, record_bytes, record_sha, proof_path)) {
        return plan_mod.Fail.failed("proof entry is not the canonical record");
    }
    const root = blk: {
        if (obj.get("root")) |v| if (v == .string) break :blk v.string;
        return plan_mod.Fail.failed("proof root is not a string");
    };
    const index: usize = blk: {
        const v = obj.get("index") orelse return plan_mod.Fail.failed("proof index is not a number");
        const n = eb.jsonAsU64(v) orelse return plan_mod.Fail.failed("proof index is not a number");
        break :blk @intCast(n);
    };
    const size: usize = blk: {
        const v = obj.get("size") orelse return plan_mod.Fail.failed("proof size is not a number");
        const n = eb.jsonAsU64(v) orelse return plan_mod.Fail.failed("proof size is not a number");
        break :blk @intCast(n);
    };
    const inc_v = obj.get("inclusion") orelse return plan_mod.Fail.failed("proof inclusion is not an array");
    if (inc_v != .array) return plan_mod.Fail.failed("proof inclusion is not an array");

    var path: std.ArrayList([32]u8) = .empty;
    for (inc_v.array.items) |h| {
        if (h != .string) return plan_mod.Fail.failed("proof inclusion hash is not a string");
        const decoded = fromHex32(h.string) orelse {
            return plan_mod.Fail.failed(try std.fmt.allocPrint(a, "proof inclusion hash \"{s}\" is not 32 bytes", .{h.string}));
        };
        try path.append(a, decoded);
    }

    const leaf = leafHash(entry);
    if (!verifyInclusion(&leaf, index, size, path.items, root)) {
        return plan_mod.Fail.failed("RFC 9162 inclusion proof does not meet its checkpoint root");
    }
    return null;
}

// ---------- Canonical record construction ----------

const CanonicalOut = struct {
    sha: []u8,
    bytes: []u8,
};

const ResolvedFile = struct {
    path: []const u8,
    sha256: []const u8,
};

const EasyconfigRow = struct {
    path: []const u8,
    sha256: []const u8,
};

const PatchRow = struct {
    name: []const u8,
    path: []const u8,
    sha256: []const u8,
};

const EasyblockRow = struct {
    class_name: []const u8,
    path: ?[]const u8,
    sha256: ?[]const u8,
};

fn canonical(a: Allocator, req: *const Request, env_map: zc.env.Env, envp: zc.proc.Envp) !union(enum) { ok: CanonicalOut, err: plan_mod.Fail } {
    const site_path = switch (try absolutePath(a, req.site_path)) {
        .ok => |p| p,
        .err => |f| return .{ .err = f },
    };
    const list_path = switch (try absolutePath(a, req.list_path)) {
        .ok => |p| p,
        .err => |f| return .{ .err = f },
    };
    const list_bytes = switch (try readBytesRefused(a, list_path)) {
        .ok => |b| b,
        .err => |f| return .{ .err = f },
    };
    const list_kind: []const u8 = if (easystack.isEasystack(list_path)) "easystack" else "list";

    const easyconfigs = switch (try resolvedEasyconfigs(a, req, env_map, envp)) {
        .ok => |p| p,
        .err => |f| return .{ .err = f },
    };

    var ec_rows: std.ArrayList(EasyconfigRow) = .empty;
    var classes: std.StringHashMapUnmanaged(void) = .{};
    var patch_names: std.StringHashMapUnmanaged(void) = .{};
    var ec_dirs: std.ArrayList([]const u8) = .empty;

    for (easyconfigs) |ec_path| {
        const bytes = switch (try readBytesRefused(a, ec_path)) {
            .ok => |b| b,
            .err => |f| return .{ .err = f },
        };
        if (!std.unicode.utf8ValidateSlice(bytes)) {
            return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(a, "{s} is not UTF-8", .{ec_path})) };
        }
        const sha = try a.dupe(u8, &eb.sha256Hex(bytes));
        try ec_rows.append(a, .{ .path = ec_path, .sha256 = sha });
        if (std.fs.path.dirname(ec_path)) |dir| {
            try ec_dirs.append(a, dir);
        }
        if (try hasUnsafeBinding(a, bytes, "easyblock")) {
            return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(a, "{s}: refusing nested or conditional `easyblock` assignment", .{ec_path})) };
        }
        const class_name = if (try easyblockLiteral(a, bytes)) |c|
            c
        else switch (try recipeEasyblock(a, req, ec_path, env_map, envp)) {
            .ok => |c| c,
            .err => |f| return .{ .err = f },
        };
        try classes.put(a, class_name, {});

        const pl = switch (try patchLiterals(a, bytes)) {
            .ok => |ps| ps,
            .err => |e| return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(a, "{s}: {s}", .{ ec_path, e })) },
        };
        for (pl) |pname| try patch_names.put(a, pname, {});
    }

    // Sort and dedup easyconfig rows by path.
    std.mem.sort(EasyconfigRow, ec_rows.items, {}, struct {
        fn lt(_: void, x: EasyconfigRow, y: EasyconfigRow) bool {
            return std.mem.order(u8, x.path, y.path) == .lt;
        }
    }.lt);
    var dedup_ec: std.ArrayList(EasyconfigRow) = .empty;
    for (ec_rows.items) |row| {
        if (dedup_ec.items.len > 0 and std.mem.eql(u8, dedup_ec.items[dedup_ec.items.len - 1].path, row.path)) continue;
        try dedup_ec.append(a, row);
    }

    var search_roots: std.ArrayList([]const u8) = .empty;
    try search_roots.appendSlice(a, ec_dirs.items);
    for (easyconfigTrees(req.site)) |tree| try search_roots.append(a, tree);
    for (req.attest.patches) |extra| try search_roots.append(a, extra);

    const patches_index = switch (try indexFiles(a, search_roots.items, ".patch")) {
        .ok => |idx| idx,
        .err => |f| return .{ .err = f },
    };

    var sorted_patches: std.ArrayList([]const u8) = .empty;
    var pit = patch_names.keyIterator();
    while (pit.next()) |k| try sorted_patches.append(a, k.*);
    std.mem.sort([]const u8, sorted_patches.items, {}, strLt);

    var patch_rows: std.ArrayList(PatchRow) = .empty;
    for (sorted_patches.items) |pname| {
        const res = switch (try resolvePatch(a, pname, ec_dirs.items, &patches_index)) {
            .ok => |r| r,
            .err => |f| return .{ .err = f },
        };
        try patch_rows.append(a, .{ .name = pname, .path = res.path, .sha256 = res.sha256 });
    }

    const block_index = switch (try indexFiles(a, req.attest.easyblocks, ".py")) {
        .ok => |idx| idx,
        .err => |f| return .{ .err = f },
    };

    var sorted_classes: std.ArrayList([]const u8) = .empty;
    var cit = classes.keyIterator();
    while (cit.next()) |k| try sorted_classes.append(a, k.*);
    std.mem.sort([]const u8, sorted_classes.items, {}, strLt);

    var eb_rows: std.ArrayList(EasyblockRow) = .empty;
    for (sorted_classes.items) |cls| {
        const found = switch (try findEasyblock(a, cls, &block_index)) {
            .ok => |r| r,
            .err => |f| return .{ .err = f },
        };
        try eb_rows.append(a, .{
            .class_name = cls,
            .path = if (found) |f| f.path else null,
            .sha256 = if (found) |f| f.sha256 else null,
        });
    }

    const image: ?[]const u8 = if (req.attest.image_digest_env) |ename| blk: {
        const v = env_map.get(ename) orelse "";
        if (v.len == 0) {
            return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(a, "[attest] image_digest_env {s} is unset or empty", .{ename})) };
        }
        break :blk v;
    } else null;

    const receipt: ?[]const u8 = switch (try routeReceipt(a, req, env_map)) {
        .ok => |v| v,
        .err => |f| return .{ .err = f },
    };
    const site_bytes: []const u8 = req.site_bytes orelse switch (try readBytesRefused(a, site_path)) {
        .ok => |b| b,
        .err => |f| return .{ .err = f },
    };

    // Render canonical pretty-printed JSON with sorted keys matching serde_json::to_vec_pretty + '\n'.
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\n  \"easyblocks\": ");
    if (eb_rows.items.len == 0) {
        try out.appendSlice(a, "[]");
    } else {
        try out.appendSlice(a, "[\n");
        for (eb_rows.items, 0..) |row, idx| {
            if (idx > 0) try out.appendSlice(a, ",\n");
            try out.appendSlice(a, "    {\n      \"class\": ");
            try eb.writeJsonString(&out, a, row.class_name);
            try out.appendSlice(a, ",\n      \"path\": ");
            if (row.path) |p| try eb.writeJsonString(&out, a, p) else try out.appendSlice(a, "null");
            try out.appendSlice(a, ",\n      \"sha256\": ");
            if (row.sha256) |s| try eb.writeJsonString(&out, a, s) else try out.appendSlice(a, "null");
            try out.appendSlice(a, "\n    }");
        }
        try out.appendSlice(a, "\n  ]");
    }

    try out.appendSlice(a, ",\n  \"easyconfigs\": ");
    if (dedup_ec.items.len == 0) {
        try out.appendSlice(a, "[]");
    } else {
        try out.appendSlice(a, "[\n");
        for (dedup_ec.items, 0..) |row, idx| {
            if (idx > 0) try out.appendSlice(a, ",\n");
            try out.appendSlice(a, "    {\n      \"path\": ");
            try eb.writeJsonString(&out, a, row.path);
            try out.appendSlice(a, ",\n      \"sha256\": ");
            try eb.writeJsonString(&out, a, row.sha256);
            try out.appendSlice(a, "\n    }");
        }
        try out.appendSlice(a, "\n  ]");
    }

    try out.appendSlice(a, ",\n  \"image_digest\": ");
    if (image) |img| try eb.writeJsonString(&out, a, img) else try out.appendSlice(a, "null");

    try out.appendSlice(a, ",\n  \"kind\": ");
    try eb.writeJsonString(&out, a, KIND);

    try out.appendSlice(a, ",\n  \"list\": {\n    \"kind\": ");
    try eb.writeJsonString(&out, a, list_kind);
    try out.appendSlice(a, ",\n    \"path\": ");
    try eb.writeJsonString(&out, a, list_path);
    try out.appendSlice(a, ",\n    \"sha256\": ");
    const list_sha = eb.sha256Hex(list_bytes);
    try eb.writeJsonString(&out, a, &list_sha);
    try out.appendSlice(a, "\n  }");

    try out.appendSlice(a, ",\n  \"patches\": ");
    if (patch_rows.items.len == 0) {
        try out.appendSlice(a, "[]");
    } else {
        try out.appendSlice(a, "[\n");
        for (patch_rows.items, 0..) |row, idx| {
            if (idx > 0) try out.appendSlice(a, ",\n");
            try out.appendSlice(a, "    {\n      \"name\": ");
            try eb.writeJsonString(&out, a, row.name);
            try out.appendSlice(a, ",\n      \"path\": ");
            try eb.writeJsonString(&out, a, row.path);
            try out.appendSlice(a, ",\n      \"sha256\": ");
            try eb.writeJsonString(&out, a, row.sha256);
            try out.appendSlice(a, "\n    }");
        }
        try out.appendSlice(a, "\n  ]");
    }

    try out.appendSlice(a, ",\n  \"route_receipt\": ");
    if (receipt) |rc| try eb.writeJsonString(&out, a, rc) else try out.appendSlice(a, "null");

    try out.appendSlice(a, ",\n  \"site\": {\n    \"path\": ");
    try eb.writeJsonString(&out, a, site_path);
    try out.appendSlice(a, ",\n    \"sha256\": ");
    const site_sha = eb.sha256Hex(site_bytes);
    try eb.writeJsonString(&out, a, &site_sha);
    try out.appendSlice(a, "\n  },\n  \"target\": ");
    try eb.writeJsonString(&out, a, req.target);
    try out.appendSlice(a, "\n}\n");

    const bytes = try out.toOwnedSlice(a);
    const sha = try a.dupe(u8, &eb.sha256Hex(bytes));
    return .{ .ok = .{ .sha = sha, .bytes = bytes } };
}

fn resolvedEasyconfigs(a: Allocator, req: *const Request, env_map: zc.env.Env, envp: zc.proc.Envp) !union(enum) { ok: [][]const u8, err: plan_mod.Fail } {
    const trees = easyconfigTrees(req.site);
    if (trees.len == 0) {
        return .{ .err = plan_mod.Fail.refused("[attest] needs easyconfigs, on attest.easyconfigs, resume.easyconfigs or shards.easyconfigs") };
    }
    const roots = try plan_mod.resumeRoots(a, req.lines);
    if (roots.len == 0) {
        return .{ .err = plan_mod.Fail.refused("[attest] the build list names no package for stack order --root") };
    }
    const scratch = switch (try eb.privateTempDir(a, env_map, "eb-pipeline-order")) {
        .ok => |d| d,
        .err => |e| return .{ .err = plan_mod.Fail.failed(try std.fmt.allocPrint(a, "cannot create a directory for the stack order: {s}", .{e})) },
    };
    defer eb.removeTree(a, scratch);

    const order_file = try std.fs.path.join(a, &.{ scratch, "order.txt" });
    const bin = tools.Tool.eb_stack.bin(req.site);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ bin, "stack", "order", "--out", order_file });
    for (trees) |t| try argv.appendSlice(a, &.{ "--easyconfigs", t });
    for (roots) |r| try argv.appendSlice(a, &.{ "--root", r });

    switch (try runTool(a, argv.items, eb.Exit.refused, env_map, envp)) {
        .ok => {},
        .err => |f| return .{ .err = f },
    }

    const text = eb.readTextFile(a, order_file, 32 * 1024 * 1024) catch |err| {
        return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(a, "cannot read stack order output {s}: {s}", .{ order_file, @errorName(err) })) };
    };
    var paths: std.ArrayList([]const u8) = .empty;
    var lines_it = std.mem.splitScalar(u8, text, '\n');
    while (lines_it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) try paths.append(a, try a.dupe(u8, trimmed));
    }
    if (paths.items.len == 0) {
        return .{ .err = plan_mod.Fail.refused("eb-stack stack order wrote no easyconfig paths") };
    }
    return .{ .ok = try paths.toOwnedSlice(a) };
}

fn recipeEasyblock(a: Allocator, req: *const Request, easyconfig: []const u8, env_map: zc.env.Env, envp: zc.proc.Envp) !union(enum) { ok: []const u8, err: plan_mod.Fail } {
    const pkg = try eb.packageOf(a, easyconfig);
    if (pkg.name.len == 0) {
        return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(a, "{s} names no package for recipe easyblock", .{easyconfig})) };
    }
    const bin = tools.Tool.eb_stack.bin(req.site);
    const text = switch (try runTool(a, &.{ bin, "recipe", "easyblock", pkg.name }, eb.Exit.refused, env_map, envp)) {
        .ok => |s| s,
        .err => |f| return .{ .err = f },
    };
    var it = std.mem.splitScalar(u8, text, '\n');
    const first = std.mem.trim(u8, it.next() orelse "", " \t\r");
    if (first.len == 0 or !isIdent(first)) {
        return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(a, "eb-stack recipe easyblock {s} printed no class", .{pkg.name})) };
    }
    return .{ .ok = try a.dupe(u8, first) };
}

fn routeReceipt(a: Allocator, req: *const Request, env_map: zc.env.Env) !union(enum) { ok: ?[]const u8, err: plan_mod.Fail } {
    for (req.site.targets) |*t| {
        if (!std.mem.eql(u8, t.name, req.target)) continue;
        const r = &(t.route orelse return .{ .ok = null });
        const name = r.receipt_digest_env orelse return .{ .ok = null };
        const v = env_map.get(name) orelse "";
        if (v.len == 0) {
            return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(a, "[attest] receipt_digest_env {s} is unset or empty", .{name})) };
        }
        return .{ .ok = v };
    }
    return .{ .ok = null };
}

// ---------- Python easyconfig parser (easyblock & patches) ----------

const QuotedAssignment = union(enum) {
    absent,
    value: []const u8,
    not_a_string,
};

fn isBindChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Byte offset of a real `key =` / `key +=` outside strings and comments.
fn findAssignment(stmt: []const u8, key: []const u8) ?usize {
    var i: usize = 0;
    var quote: ?u8 = null;
    var triple = false;
    var escaped = false;
    var comment = false;
    while (i < stmt.len) {
        const c = stmt[i];
        if (comment) {
            if (c == '\n') comment = false;
            i += 1;
            continue;
        }
        if (quote) |q| {
            if (triple) {
                if (c == '\\' and i + 1 < stmt.len) {
                    i += 2;
                    continue;
                }
                if (i + 2 < stmt.len and stmt[i] == q and stmt[i + 1] == q and stmt[i + 2] == q) {
                    i += 3;
                    quote = null;
                    triple = false;
                    continue;
                }
                i += 1;
                continue;
            }
            if (escaped) {
                escaped = false;
                i += 1;
                continue;
            }
            if (c == '\\') {
                escaped = true;
                i += 1;
                continue;
            }
            if (c == q) quote = null;
            i += 1;
            continue;
        }
        if ((c == '\'' or c == '"') and i + 2 < stmt.len and stmt[i + 1] == c and stmt[i + 2] == c) {
            quote = c;
            triple = true;
            escaped = false;
            i += 3;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            triple = false;
            escaped = false;
            i += 1;
            continue;
        }
        if (c == '#') {
            comment = true;
            i += 1;
            continue;
        }
        if (i + key.len <= stmt.len and std.mem.eql(u8, stmt[i .. i + key.len], key)) {
            const before_ok = i == 0 or !isBindChar(stmt[i - 1]);
            const after = i + key.len;
            const after_ok = after == stmt.len or !isBindChar(stmt[after]);
            if (before_ok and after_ok) {
                var j = after;
                while (j < stmt.len and (stmt[j] == ' ' or stmt[j] == '\t')) : (j += 1) {}
                if (j + 1 < stmt.len and stmt[j] == '+' and stmt[j + 1] == '=') return i;
                if (j < stmt.len and stmt[j] == '=' and !(j + 1 < stmt.len and stmt[j + 1] == '=')) return i;
            }
        }
        i += 1;
    }
    return null;
}

fn bindingIsUnsafe(stmt: []const u8, key: []const u8) bool {
    const at = findAssignment(stmt, key) orelse return false;
    var i: usize = 0;
    while (i < stmt.len and (stmt[i] == ' ' or stmt[i] == '\t')) : (i += 1) {}
    return i != 0 or at != i;
}

fn hasUnsafeBinding(a: Allocator, text: []const u8, key: []const u8) Allocator.Error!bool {
    const stmts = try pythonStatements(a, text);
    for (stmts) |stmt| {
        if (bindingIsUnsafe(stmt, key)) return true;
    }
    return false;
}

pub fn patchLiterals(a: Allocator, text: []const u8) !union(enum) { ok: [][]const u8, err: []const u8 } {
    const name = try stringAssignment(a, text, "name");
    const version = try stringAssignment(a, text, "version");
    const versionsuffix: ?[]const u8 = switch (try quotedAssignment(a, text, "versionsuffix")) {
        .absent => "",
        .value => |v| v,
        .not_a_string => null,
    };

    var out: std.ArrayList([]const u8) = .empty;
    const stmts = try pythonStatements(a, text);
    for (stmts) |stmt| {
        if (bindingIsUnsafe(stmt, "patches")) {
            return .{ .err = "refusing nested or conditional `patches` assignment" };
        }
        const trimmed = std.mem.trim(u8, stmt, " \t\r\n");
        if (!std.mem.startsWith(u8, trimmed, "patches")) continue;
        const rest = std.mem.trimStart(u8, trimmed["patches".len..], " \t\r\n");
        var append_mode = false;
        var rhs: []const u8 = "";
        if (std.mem.startsWith(u8, rest, "+=")) {
            append_mode = true;
            rhs = rest[2..];
        } else if (std.mem.startsWith(u8, rest, "=")) {
            append_mode = false;
            rhs = rest[1..];
        } else {
            continue;
        }
        if (!append_mode) out.clearRetainingCapacity();

        const lits = switch (try pythonStringLiterals(a, rhs)) {
            .ok => |ls| ls,
            .err => |e| return .{ .err = e },
        };
        for (lits) |lit| {
            const expanded = try expandPatchTemplate(a, lit, name, version, versionsuffix);
            if (std.mem.endsWith(u8, expanded, ".patch") and !std.mem.eql(u8, expanded, ".patch")) {
                try out.append(a, expanded);
            }
        }
    }
    return .{ .ok = try out.toOwnedSlice(a) };
}

fn expandPatchTemplate(
    a: Allocator,
    literal: []const u8,
    name: ?[]const u8,
    version: ?[]const u8,
    versionsuffix: ?[]const u8,
) Allocator.Error![]u8 {
    const Pair = struct { key: []const u8, val: []const u8 };
    var pairs: std.ArrayList(Pair) = .empty;
    if (versionsuffix) |vs| try pairs.append(a, .{ .key = "versionsuffix", .val = vs });
    if (name) |n| {
        try pairs.append(a, .{ .key = "name", .val = n });
        const lower = try a.alloc(u8, n.len);
        for (n, 0..) |c, i| lower[i] = std.ascii.toLower(c);
        try pairs.append(a, .{ .key = "namelower", .val = lower });
    }
    if (version) |v| try pairs.append(a, .{ .key = "version", .val = v });

    // Pick a sentinel string (UTF-8 encoding of U+E000..U+F8FF) not occurring anywhere.
    var sentinel_buf: [3]u8 = undefined;
    var cp: u21 = 0xE000;
    while (cp <= 0xF8FF) : (cp += 1) {
        const len = std.unicode.utf8Encode(cp, &sentinel_buf) catch continue;
        const cand = sentinel_buf[0..len];
        var used = std.mem.indexOf(u8, literal, cand) != null;
        if (!used) {
            for (pairs.items) |pr| {
                if (std.mem.indexOf(u8, pr.val, cand) != null) {
                    used = true;
                    break;
                }
            }
        }
        if (!used) break;
    }
    const sentinel = sentinel_buf[0..3];

    var current = try replaceToken(a, literal, "%%", sentinel);
    for (0..2) |_| {
        var next: std.ArrayList(u8) = .empty;
        var rest: []const u8 = current;
        var changed = false;
        while (std.mem.indexOf(u8, rest, "%(")) |start| {
            try next.appendSlice(a, rest[0..start]);
            const after = rest[start + 2 ..];
            if (std.mem.indexOf(u8, after, ")s")) |end_rel| {
                const key = after[0..end_rel];
                const tail = after[end_rel + 2 ..];
                var found: ?[]const u8 = null;
                for (pairs.items) |pr| {
                    if (std.mem.eql(u8, pr.key, key)) {
                        found = pr.val;
                        break;
                    }
                }
                if (found) |val| {
                    try next.appendSlice(a, val);
                    changed = true;
                    rest = tail;
                    continue;
                }
            }
            try next.appendSlice(a, "%(");
            rest = after;
        }
        try next.appendSlice(a, rest);
        current = try next.toOwnedSlice(a);
        if (!changed) break;
    }
    return replaceToken(a, current, sentinel, "%");
}

fn replaceToken(a: Allocator, hay: []const u8, needle: []const u8, repl: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = hay;
    while (std.mem.indexOf(u8, rest, needle)) |idx| {
        try out.appendSlice(a, rest[0..idx]);
        try out.appendSlice(a, repl);
        rest = rest[idx + needle.len ..];
    }
    try out.appendSlice(a, rest);
    return out.toOwnedSlice(a);
}

fn pythonStringLiterals(a: Allocator, text: []const u8) Allocator.Error!union(enum) { ok: [][]const u8, err: []const u8 } {
    var literals: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and text[i] != '\'' and text[i] != '"') : (i += 1) {}
        if (i >= text.len) break;

        var lit: std.ArrayList(u8) = .empty;
        while (true) {
            const quote = text[i];
            i += 1;
            var closed = false;
            while (i < text.len) {
                const c = text[i];
                i += 1;
                if (c == quote) {
                    closed = true;
                    break;
                }
                if (c == '\\' and i < text.len) {
                    const esc = text[i];
                    i += 1;
                    switch (esc) {
                        'n' => try lit.append(a, '\n'),
                        'r' => try lit.append(a, '\r'),
                        't' => try lit.append(a, '\t'),
                        '\\', '\'', '"' => try lit.append(a, esc),
                        else => {
                            try lit.append(a, '\\');
                            try lit.append(a, esc);
                        },
                    }
                } else {
                    try lit.append(a, c);
                }
            }
            if (!closed) return .{ .err = "unclosed quoted string in `patches`" };
            while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\r' or text[i] == '\n')) : (i += 1) {}
            if (i >= text.len or (text[i] != '\'' and text[i] != '"')) break;
        }
        try literals.append(a, try lit.toOwnedSlice(a));
    }
    return .{ .ok = try literals.toOwnedSlice(a) };
}

fn pythonStatements(a: Allocator, text: []const u8) Allocator.Error![][]const u8 {
    var stmts: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var quote: ?u8 = null;
    var escaped = false;
    var triple = false;
    var comment = false;
    var depth: u32 = 0;

    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (comment) {
            if (c == '\n') {
                comment = false;
                if (depth == 0) {
                    try finishStmt(a, &stmts, &cur);
                } else {
                    try cur.append(a, ' ');
                }
            }
            i += 1;
            continue;
        }
        if (quote) |q| {
            if (triple) {
                if (c == '\\' and i + 1 < text.len) {
                    try cur.append(a, c);
                    try cur.append(a, text[i + 1]);
                    i += 2;
                    continue;
                }
                if (i + 2 < text.len and text[i] == q and text[i + 1] == q and text[i + 2] == q) {
                    try cur.appendSlice(a, text[i .. i + 3]);
                    i += 3;
                    quote = null;
                    triple = false;
                    continue;
                }
                try cur.append(a, c);
                i += 1;
                continue;
            }
            try cur.append(a, c);
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == q) {
                quote = null;
            }
            i += 1;
            continue;
        }
        if ((c == '\'' or c == '"') and i + 2 < text.len and text[i + 1] == c and text[i + 2] == c) {
            quote = c;
            triple = true;
            escaped = false;
            try cur.appendSlice(a, text[i .. i + 3]);
            i += 3;
            continue;
        }
        switch (c) {
            '\'', '"' => {
                quote = c;
                triple = false;
                escaped = false;
                try cur.append(a, c);
            },
            '#' => comment = true,
            '[', '(', '{' => {
                depth += 1;
                try cur.append(a, c);
            },
            ']', ')', '}' => {
                depth = if (depth > 0) depth - 1 else 0;
                try cur.append(a, c);
            },
            '\n' => {
                if (depth == 0) try finishStmt(a, &stmts, &cur) else try cur.append(a, ' ');
            },
            ';' => {
                if (depth == 0) try finishStmt(a, &stmts, &cur) else try cur.append(a, c);
            },
            else => try cur.append(a, c),
        }
        i += 1;
    }
    try finishStmt(a, &stmts, &cur);
    return try stmts.toOwnedSlice(a);
}

fn finishStmt(a: Allocator, stmts: *std.ArrayList([]const u8), cur: *std.ArrayList(u8)) Allocator.Error!void {
    if (std.mem.trim(u8, cur.items, " \t\r\n").len > 0) {
        try stmts.append(a, try cur.toOwnedSlice(a));
    } else {
        cur.clearRetainingCapacity();
    }
}

pub fn easyblockLiteral(a: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    const val = (try stringAssignment(a, text, "easyblock")) orelse return null;
    if (!isIdent(val)) return null;
    return val;
}

fn stringAssignment(a: Allocator, text: []const u8, key: []const u8) Allocator.Error!?[]const u8 {
    return switch (try quotedAssignment(a, text, key)) {
        .value => |v| v,
        .absent, .not_a_string => null,
    };
}

fn quotedAssignment(a: Allocator, text: []const u8, key: []const u8) Allocator.Error!QuotedAssignment {
    var seen = false;
    var found: ?[]const u8 = null;
    const stmts = try pythonStatements(a, text);
    for (stmts) |stmt| {
        const trimmed = std.mem.trim(u8, stmt, " \t\r\n");
        if (!std.mem.startsWith(u8, trimmed, key)) continue;
        const after_key = std.mem.trim(u8, trimmed[key.len..], " \t\r\n");
        if (!std.mem.startsWith(u8, after_key, "=")) continue;
        // Guard against `==` comparison.
        if (after_key.len >= 2 and after_key[1] == '=') continue;
        seen = true;
        found = null;
        const rhs = std.mem.trim(u8, after_key[1..], " \t\r\n");
        if (rhs.len < 2) continue;
        const quote = rhs[0];
        if (quote != '\'' and quote != '"') continue;
        const body = rhs[1..];
        const end = std.mem.indexOfScalar(u8, body, quote) orelse continue;
        if (std.mem.trim(u8, body[end + 1 ..], " \t\r\n").len == 0) {
            found = try a.dupe(u8, body[0..end]);
        }
    }
    if (found) |v| return .{ .value = v };
    if (seen) return .not_a_string;
    return .absent;
}

fn isIdent(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

// ---------- File indexing & resolution ----------

const FileIndex = struct {
    by_name: std.StringHashMapUnmanaged(std.ArrayList([]const u8)) = .{},
};

fn indexFiles(a: Allocator, roots: []const []const u8, suffix: []const u8) !union(enum) { ok: FileIndex, err: plan_mod.Fail } {
    var idx: FileIndex = .{};
    for (roots) |root| {
        if (root.len == 0) continue;
        const st = zc.fsx.statAt(zc.fsx.cwd, root, true) catch {
            return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(a, "{s} is not a directory", .{root})) };
        };
        if (!st.isDir()) {
            return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(a, "{s} is not a directory", .{root})) };
        }
        if (try walkDir(a, root, suffix, &idx)) |f| return .{ .err = f };
    }
    return .{ .ok = idx };
}

fn walkDir(a: Allocator, dir: []const u8, suffix: []const u8, idx: *FileIndex) !?plan_mod.Fail {
    const dir_fd = zc.sys.openat(zc.fsx.cwd, dir, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .CLOEXEC = true,
    }, 0) catch |err| {
        return plan_mod.Fail.refused(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ dir, try eb.formatOsError(a, err) }));
    };

    const Entry = struct { name: []u8, dtype: u8 };
    var entries: std.ArrayList(Entry) = .empty;
    {
        defer zc.sys.close(dir_fd);
        var dents: [16 * 1024]u8 align(8) = undefined;
        while (true) {
            const rc = linux.getdents64(dir_fd, &dents, dents.len);
            const e = linux.errno(rc);
            if (e == .INTR) continue;
            if (e != .SUCCESS) {
                return plan_mod.Fail.refused(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ dir, try eb.formatErrno(a, e) }));
            }
            if (rc == 0) break;
            var pos: usize = 0;
            while (pos < rc) {
                const rec = zc.fsx.direntAt(&dents, pos, rc) catch break;
                pos = rec.next;
                if (std.mem.eql(u8, rec.name, ".") or std.mem.eql(u8, rec.name, "..")) continue;
                try entries.append(a, .{ .name = try a.dupe(u8, rec.name), .dtype = rec.type });
            }
        }
    }

    for (entries.items) |ent| {
        const full = try std.fs.path.join(a, &.{ dir, ent.name });
        const lst = zc.fsx.statAt(zc.fsx.cwd, full, false) catch |err| {
            return plan_mod.Fail.refused(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ full, try eb.formatOsError(a, err) }));
        };
        if (lst.isLink()) {
            const tst = zc.fsx.statAt(zc.fsx.cwd, full, true) catch |err| {
                return plan_mod.Fail.refused(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ full, try eb.formatOsError(a, err) }));
            };
            if (tst.isDir()) {
                return plan_mod.Fail.refused(try std.fmt.allocPrint(a, "[attest] refusing symlink directory {s}", .{full}));
            }
            if (!tst.isReg()) continue;
        } else if (lst.isDir()) {
            if (try walkDir(a, full, suffix, idx)) |f| return f;
            continue;
        } else if (!lst.isReg()) {
            continue;
        }
        if (std.mem.endsWith(u8, ent.name, suffix)) {
            const gop = try idx.by_name.getOrPut(a, ent.name);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(a, full);
        }
    }
    return null;
}

fn findEasyblock(a: Allocator, class_name: []const u8, index: *const FileIndex) !plan_mod.Result(?ResolvedFile) {
    var found: std.ArrayList([]const u8) = .empty;
    var it = index.by_name.valueIterator();
    while (it.next()) |paths| {
        for (paths.items) |path| {
            const text = eb.readTextFile(a, path, 32 * 1024 * 1024) catch |err| {
                return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ path, @errorName(err) })) };
            };
            if (definesClass(text, class_name)) try found.append(a, path);
        }
    }
    return pickOne(a, class_name, found.items);
}

fn definesClass(text: []const u8, class_name: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, "class ")) continue;
        const rest = trimmed["class ".len..];
        var end: usize = 0;
        while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_')) : (end += 1) {}
        if (!std.mem.eql(u8, rest[0..end], class_name)) continue;
        const after = std.mem.trimStart(u8, rest[end..], " \t");
        if (after.len > 0 and (after[0] == ':' or after[0] == '(')) return true;
    }
    return false;
}

fn resolvePatch(a: Allocator, literal: []const u8, ec_dirs: []const []const u8, index: *const FileIndex) !union(enum) { ok: ResolvedFile, err: plan_mod.Fail } {
    var found: std.ArrayList([]const u8) = .empty;
    if (std.fs.path.isAbsolute(literal) and isRegularFile(literal)) {
        try found.append(a, literal);
    }
    for (ec_dirs) |dir| {
        const beside = try std.fs.path.join(a, &.{ dir, literal });
        if (isRegularFile(beside)) try found.append(a, beside);
    }
    const base = std.fs.path.basename(literal);
    if (base.len > 0) {
        if (index.by_name.get(base)) |paths| {
            try found.appendSlice(a, paths.items);
        }
    }
    std.mem.sort([]const u8, found.items, {}, strLt);
    var dedup: std.ArrayList([]const u8) = .empty;
    for (found.items) |p| {
        if (dedup.items.len > 0 and std.mem.eql(u8, dedup.items[dedup.items.len - 1], p)) continue;
        try dedup.append(a, p);
    }
    const picked = switch (try pickOne(a, literal, dedup.items)) {
        .ok => |r| r,
        .err => |f| return .{ .err = f },
    };
    return if (picked) |r|
        .{ .ok = r }
    else
        .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(a, "[attest] found no file for patch `{s}`", .{literal})) };
}

fn pickOne(a: Allocator, what: []const u8, paths: []const []const u8) !plan_mod.Result(?ResolvedFile) {
    if (paths.len == 0) return .{ .ok = null };
    var hashed: std.ArrayList(ResolvedFile) = .empty;
    for (paths) |p| {
        const bytes = switch (try readBytesRefused(a, p)) {
            .ok => |b| b,
            .err => |f| return .{ .err = f },
        };
        const sha = try a.dupe(u8, &eb.sha256Hex(bytes));
        try hashed.append(a, .{ .path = p, .sha256 = sha });
    }
    std.mem.sort(ResolvedFile, hashed.items, {}, struct {
        fn lt(_: void, x: ResolvedFile, y: ResolvedFile) bool {
            return std.mem.order(u8, x.path, y.path) == .lt;
        }
    }.lt);
    const first = hashed.items[0].sha256;
    for (hashed.items[1..]) |h| {
        if (!std.mem.eql(u8, h.sha256, first)) {
            var listed: std.ArrayList(u8) = .empty;
            for (hashed.items, 0..) |f, i| {
                if (i > 0) try listed.appendSlice(a, ", ");
                try listed.appendSlice(a, f.path);
            }
            return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(
                a,
                "[attest] {s} resolves to more than one file: {s}",
                .{ what, listed.items },
            )) };
        }
    }
    return .{ .ok = hashed.items[0] };
}

// ---------- Helpers ----------

fn absolutePath(a: Allocator, path: []const u8) !union(enum) { ok: []u8, err: plan_mod.Fail } {
    if (std.fs.path.isAbsolute(path)) return .{ .ok = try a.dupe(u8, path) };
    var buf: [zc.sys.path_max]u8 = undefined;
    const cwd = zc.fsx.realpath(zc.fsx.cwd, ".", &buf) catch |err| {
        return .{ .err = plan_mod.Fail.usage(try std.fmt.allocPrint(a, "cannot resolve {s}: {s}", .{ path, try eb.formatOsError(a, err) })) };
    };
    return .{ .ok = try std.fs.path.join(a, &.{ cwd, path }) };
}

fn isRegularFile(path: []const u8) bool {
    const st = zc.fsx.statAt(zc.fsx.cwd, path, true) catch return false;
    return st.isReg();
}

fn readRawBytes(a: Allocator, path: []const u8) ![]u8 {
    const fd = try eb.openRegularFile(path);
    defer zc.sys.close(fd);
    return try zc.fsx.readAll(a, fd, 64 * 1024 * 1024);
}

fn readBytesRefused(a: Allocator, path: []const u8) !union(enum) { ok: []u8, err: plan_mod.Fail } {
    const fd = eb.openRegularFile(path) catch |err| {
        return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ path, try eb.formatOsError(a, err) })) };
    };
    defer zc.sys.close(fd);
    const bytes = zc.fsx.readAll(a, fd, 64 * 1024 * 1024) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return .{ .err = plan_mod.Fail.refused(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ path, detail })) };
    };
    return .{ .ok = bytes };
}

fn runTool(a: Allocator, argv: []const []const u8, on_error: u8, env_map: zc.env.Env, envp: zc.proc.Envp) !union(enum) { ok: []u8, err: plan_mod.Fail } {
    const bin = argv[0];
    const resolved = (try zc.proc.resolveExecutable(a, bin, env_map.get("PATH"))) orelse {
        return .{ .err = plan_mod.Fail.usage(try std.fmt.allocPrint(a, "cannot run `{s}`: No such file or directory (os error 2)", .{bin})) };
    };
    const r = zc.proc.run(a, resolved, argv, envp, .{
        .stdout_limit = 32 * 1024 * 1024,
        .stderr_limit = 1024 * 1024,
        .exec_error = true,
    }) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return .{ .err = plan_mod.Fail.usage(try std.fmt.allocPrint(a, "cannot run `{s}`: {s}", .{ bin, detail })) };
    };
    const code = r.term.code();
    if (code != 0) {
        const is_sig = switch (r.term) {
            .signaled => true,
            else => false,
        };
        const exit_code: u8 = if (code == 2)
            eb.Exit.usage
        else if (is_sig)
            @intCast(@min(code, 255))
        else
            on_error;
        const err_text = try formatStderr(a, r.stderr);
        const joined = try joinSpace(a, argv);
        return .{ .err = .{
            .code = exit_code,
            .msg = try std.fmt.allocPrint(a, "`{s}` exited {d}: {s}", .{ joined, code, err_text }),
        } };
    }
    return .{ .ok = r.stdout };
}

fn formatStderr(a: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    const lossy = try eb.displayLossy(a, bytes);
    const trimmed = std.mem.trim(u8, lossy, " \t\r\n");
    if (trimmed.len == 0) return try a.dupe(u8, "no message");
    // Cap at 500 Unicode scalar values.
    var count: usize = 0;
    var i: usize = 0;
    while (i < trimmed.len and count < 500) {
        const slen = std.unicode.utf8ByteSequenceLength(trimmed[i]) catch 1;
        i = @min(i + slen, trimmed.len);
        count += 1;
    }
    if (i < trimmed.len) {
        return try std.fmt.allocPrint(a, "{s}...", .{trimmed[0..i]});
    }
    return try a.dupe(u8, trimmed);
}

fn joinSpace(a: Allocator, items: []const []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (items, 0..) |it, idx| {
        if (idx > 0) try out.append(a, ' ');
        try out.appendSlice(a, it);
    }
    return out.toOwnedSlice(a);
}

fn writeIndent(out: *std.ArrayList(u8), a: Allocator, level: usize) Allocator.Error!void {
    for (0..level * 2) |_| try out.append(a, ' ');
}

fn strLt(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

test "RFC 9162 inclusion verification matches known tree" {
    const l0 = leafHash("alpha");
    const l1 = leafHash("beta");
    const l2 = leafHash("gamma");
    const h01 = nodeHash(&l0, &l1);
    const root_hash = nodeHash(&h01, &l2);
    const root_hex = hex32(&root_hash);

    // Proof for index 1 in size 3: sibling l0, then l2.
    const path = [_][32]u8{ l0, l2 };
    try std.testing.expect(verifyInclusion(&l1, 1, 3, &path, &root_hex));
    try std.testing.expect(!verifyInclusion(&l0, 1, 3, &path, &root_hex));
    try std.testing.expect(!verifyInclusion(&l1, 2, 3, &path, &root_hex));
}

test "easyblockLiteral and patchLiterals handle templates and overrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const text =
        \\name = 'Foo'
        \\version = '1.2'
        \\easyblock = 'EB_Foo'  # comment
        \\patches = ['%(name)s-%(version)s.patch', '%%(version)s.patch']
        \\
    ;
    try std.testing.expectEqualStrings("EB_Foo", (try easyblockLiteral(a, text)).?);
    const ps = switch (try patchLiterals(a, text)) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 2), ps.len);
    try std.testing.expectEqualStrings("Foo-1.2.patch", ps[0]);
    try std.testing.expectEqualStrings("%(version)s.patch", ps[1]);
}
