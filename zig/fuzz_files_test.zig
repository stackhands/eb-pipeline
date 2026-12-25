//! Fuzz tests for the readers of eb-pipeline that open a path:
//! `readJsonOutput`, `readSpec`, `digestFromLog`, `readContext` and the
//! archive check.
//! Every open goes through `staysInside`, so it stays in the scratch tree.
const std = @import("std");
const testing = std.testing;
const Smith = testing.Smith;
const corpus = @import("fuzz_corpus.zig");
const eb = @import("eb_common");
const archive = @import("cvmfs_archive");
const guest = @import("guest.zig");
const resume_mod = @import("resume.zig");
const receipt = @import("receipt.zig");
const scratch = @import("fuzz_scratch.zig");
const Scratch = scratch.Scratch;

const max_input = 8192;

const file_seeds = [_][]const u8{
    corpus.seed("json-object.json"),
    corpus.seed("guest-spec.json"),
    corpus.seed("context.json"),
    corpus.seed("resume-log.txt"),
    corpus.seed("text-mixed.bin"),
    corpus.seed("empty.bin"),
};

const resume_seeds = [_][]const u8{
    corpus.pair("resume-log.txt", "hex32.txt"),
    corpus.pair("resume-log.txt", "empty.bin"),
    corpus.pair("empty.bin", "empty.bin"),
};

const path_seeds = [_][]const u8{
    corpus.seed("path-rel.txt"),
    corpus.seed("path-child.txt"),
    corpus.seed("path-back.txt"),
    corpus.seed("path-escape.txt"),
    corpus.seed("path-root.txt"),
    corpus.seed("path-abs.txt"),
    corpus.seed("path-link.txt"),
    corpus.seed("path-out.txt"),
    corpus.seed("path-nul.bin"),
    corpus.seed("empty.bin"),
};

const archive_seeds = [_][]const u8{
    corpus.seed("archive.tar"),
    corpus.seed("archive.tar.gz"),
    corpus.seed("archive-escape.tar"),
    corpus.seed("archive-truncated.tar"),
    corpus.seed("empty.bin"),
};

const manifest_seeds = [_][]const u8{
    corpus.seed("manifest.json"),
    corpus.seed("manifest-escape.json"),
    corpus.seed("manifest-abs.json"),
    corpus.seed("json-object.json"),
    corpus.seed("empty.bin"),
};

fn fixed(s: Scratch, gpa: std.mem.Allocator, name: []const u8) ![]u8 {
    return (try s.join(gpa, name)) orelse error.OutsideScratch;
}

/// Read `path` with every file reader. `path` came from `Scratch.join`.
fn readAll(s: Scratch, gpa: std.mem.Allocator, path: []const u8, hashes: []const u8) !void {
    try testing.expect(s.holds(path));
    switch (try eb.readJsonOutput(gpa, path, "fuzz")) {
        .ok => |loaded| {
            var l = loaded;
            l.parsed.deinit();
            gpa.free(l.bytes);
        },
        .err => |msg| gpa.free(msg),
    }
    switch (try guest.readSpec(gpa, path)) {
        .ok => |spec| {
            var sp = spec;
            sp.deinit();
        },
        .err => |msg| gpa.free(msg),
    }
    switch (try receipt.readContext(gpa, path)) {
        .ok => |doc| {
            var d = doc;
            d.deinit();
        },
        .err => |msg| gpa.free(msg),
    }
    switch (try resume_mod.digestFromLog(gpa, path, hashes)) {
        .ok => |digest| {
            defer gpa.free(digest);
            try testing.expectEqual(@as(usize, 64), digest.len);
        },
        .err => |e| gpa.free(e.msg),
    }
}

fn fuzzFiles(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];
    const s = try Scratch.init(a, "files");
    defer s.deinit();
    try s.write("input", raw);
    try s.write("hashes", raw);
    const path = try fixed(s, a, "input");
    const hashes = try fixed(s, a, "hashes");
    try readAll(s, a, path, hashes);
}

test "fuzz readJsonOutput, readSpec, readContext and digestFromLog read any bytes" {
    try testing.fuzz({}, fuzzFiles, .{ .corpus = &file_seeds });
}

fn fuzzResume(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var log_buf: [max_input]u8 = undefined;
    const log = log_buf[0..smith.slice(&log_buf)];
    var hash_buf: [max_input]u8 = undefined;
    const hash = hash_buf[0..smith.slice(&hash_buf)];
    const s = try Scratch.init(a, "resume");
    defer s.deinit();
    try s.write("log", log);
    try s.write("hashes", hash);
    const log_path = try fixed(s, a, "log");
    const hash_path = try fixed(s, a, "hashes");
    switch (try resume_mod.digestFromLog(a, log_path, hash_path)) {
        .ok => |digest| {
            try testing.expect(hash.len > 0);
            const want = eb.sha256Hex(hash);
            try testing.expectEqualStrings(&want, digest);
        },
        .err => |e| try testing.expect(e.msg.len > 0),
    }
}

test "fuzz digestFromLog digests the hash file of a complete log" {
    try testing.fuzz({}, fuzzResume, .{ .corpus = &resume_seeds });
}

fn fuzzPaths(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [512]u8 = undefined;
    const rel = buf[0..smith.slice(&buf)];
    const s = try Scratch.init(a, "paths");
    defer s.deinit();
    try s.write("input", "{}");
    const hashes = try fixed(s, a, "hashes");
    const path = (try s.join(a, rel)) orelse {
        try testing.expect(!scratch.staysInside(s.fd, rel));
        return;
    };
    try testing.expect(std.mem.indexOfScalar(u8, rel, 0) == null);
    try testing.expect(rel.len == 0 or rel[0] != '/');
    try readAll(s, a, path, hashes);
}

test "fuzz path opens stay inside the scratch tree" {
    try testing.fuzz({}, fuzzPaths, .{ .corpus = &path_seeds });
}

fn sha256Hex(bytes: []const u8) [64]u8 {
    return eb.sha256Hex(bytes);
}

fn checkArchive(s: Scratch, a: std.mem.Allocator, manifest: []const u8) !archive.CheckResult {
    try s.write("manifest.json", manifest);
    const path = try fixed(s, a, "manifest.json");
    return archive.check(a, path);
}

fn fuzzArchive(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];
    const s = try Scratch.init(a, "archive");
    defer s.deinit();
    const gzip = raw.len >= 2 and raw[0] == 0x1f and raw[1] == 0x8b;
    const name: []const u8 = if (gzip) "cache.tar.gz" else "cache.tar";
    const member = try std.fmt.allocPrint(a, "ingest/{s}", .{name});
    try s.write(member, raw);
    const sha = sha256Hex(raw);
    const manifest = try std.fmt.allocPrint(a, "{{\"directory\":\"ingest\",\"name\":\"{s}\",\"sha256\":\"{s}\",\"uid_type\":\"i32\",\"gid_type\":\"i32\"}}", .{ name, sha });
    switch (try checkArchive(s, a, manifest)) {
        .ok => {},
        .err => |msg| try testing.expect(std.mem.startsWith(u8, msg, "archive manifest: ")),
    }
}

test "fuzz the archive check reads any archive bytes" {
    try testing.fuzz({}, fuzzArchive, .{ .corpus = &archive_seeds });
}

/// True when the manifest `text` names no directory outside the scratch tree.
fn manifestStays(s: Scratch, a: std.mem.Allocator, text: []const u8) bool {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{ .duplicate_field_behavior = .@"error" }) catch return true;
    if (v != .object) return true;
    const dir = v.object.get("directory") orelse return true;
    if (dir != .string) return true;
    return scratch.staysInside(s.fd, dir.string);
}

fn fuzzManifest(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];
    const s = try Scratch.init(a, "manifest");
    defer s.deinit();
    try s.write("ingest/cache.tar", corpus.raw("archive.tar"));
    if (!manifestStays(s, a, raw)) return;
    switch (try checkArchive(s, a, raw)) {
        .ok => {},
        .err => |msg| try testing.expect(std.mem.startsWith(u8, msg, "archive manifest: ")),
    }
}

test "fuzz the archive check reads any manifest that stays inside the scratch tree" {
    try testing.fuzz({}, fuzzManifest, .{ .corpus = &manifest_seeds });
}

test "the archive check accepts the committed archive seeds" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const s = try Scratch.init(a, "seeds");
    defer s.deinit();
    const cases = [_]struct { bytes: []const u8, name: []const u8, ok: bool }{
        .{ .bytes = corpus.raw("archive.tar"), .name = "cache.tar", .ok = true },
        .{ .bytes = corpus.raw("archive.tar.gz"), .name = "cache.tar.gz", .ok = true },
        .{ .bytes = corpus.raw("archive-escape.tar"), .name = "cache.tar", .ok = false },
        .{ .bytes = corpus.raw("archive-truncated.tar"), .name = "cache.tar", .ok = false },
    };
    for (cases) |c| {
        s.remove("ingest/cache.tar");
        s.remove("ingest/cache.tar.gz");
        const bytes = c.bytes;
        try s.write(try std.fmt.allocPrint(a, "ingest/{s}", .{c.name}), bytes);
        const sha = sha256Hex(bytes);
        const manifest = try std.fmt.allocPrint(a, "{{\"directory\":\"ingest\",\"name\":\"{s}\",\"sha256\":\"{s}\",\"uid_type\":\"i32\",\"gid_type\":\"i32\"}}", .{ c.name, sha });
        const got = try checkArchive(s, a, manifest);
        try testing.expectEqual(c.ok, got == .ok);
    }
}

test "staysInside refuses a NUL byte, an absolute path, a climb and a symbolic link" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const s = try Scratch.init(a, "gate");
    defer s.deinit();
    const refused = [_][]const u8{ "in\x00put", "/", "/etc/passwd", "..", "d/../..", "../x", "link", "link/x", "out", "out/etc", "d/../link" };
    for (refused) |rel| try testing.expect(!scratch.staysInside(s.fd, rel));
    const kept = [_][]const u8{ "", ".", "input", "d/b", "d/../input", "missing/child", "./d//b" };
    for (kept) |rel| try testing.expect(scratch.staysInside(s.fd, rel));
    try testing.expect((try s.join(a, "..")) == null);
}

/// Run `digestFromLog` on `std.testing.allocator`, release what it returns
/// and require the outcome `want_ok`.
fn digestReleases(log_path: []const u8, hashes_path: []const u8, want_ok: bool) !void {
    const gpa = testing.allocator;
    switch (try resume_mod.digestFromLog(gpa, log_path, hashes_path)) {
        .ok => |digest| {
            defer gpa.free(digest);
            try testing.expect(want_ok);
            try testing.expectEqual(@as(usize, 64), digest.len);
        },
        .err => |e| {
            defer gpa.free(e.msg);
            try testing.expect(!want_ok);
            try testing.expect(e.msg.len > 0);
        },
    }
}

test "digestFromLog frees the formatted OS error, the log text and the hash file" {
    const gpa = testing.allocator;
    const s = try Scratch.init(gpa, "digest-leak");
    defer s.deinit();
    try s.write("log", "stack order\nhashes=4 incomplete=0\n");
    try s.write("hashes", "0123456789abcdef\n");
    const log_path = try fixed(s, gpa, "log");
    defer gpa.free(log_path);
    const hash_path = try fixed(s, gpa, "hashes");
    defer gpa.free(hash_path);
    const missing = try fixed(s, gpa, "missing");
    defer gpa.free(missing);
    const dir = try fixed(s, gpa, "d");
    defer gpa.free(dir);

    // A missing log and a log that is a directory format an OS error.
    try digestReleases(missing, hash_path, false);
    try digestReleases(dir, hash_path, false);
    // The log text was read before the hash file failed.
    try digestReleases(log_path, missing, false);
    try digestReleases(log_path, dir, false);
    // Both files were read and the digest is returned.
    try digestReleases(log_path, hash_path, true);

    try s.write("hashes", "");
    try digestReleases(log_path, hash_path, false);
    try s.write("hashes", "0123456789abcdef\n");
    try s.write("log", "stack order\nhashes=4 incomplete=2\n");
    try digestReleases(log_path, hash_path, false);
    try s.write("log", "stack order\n");
    try digestReleases(log_path, hash_path, false);
}

test "load frees the formatted OS error when the result is missing" {
    const gpa = testing.allocator;
    const s = try Scratch.init(gpa, "load-leak");
    defer s.deinit();
    const missing = try fixed(s, gpa, "missing");
    defer gpa.free(missing);
    switch (try resume_mod.load(gpa, missing)) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| {
            defer gpa.free(e.msg);
            try testing.expect(std.mem.startsWith(u8, e.msg, "cannot read "));
        },
    }
}

const flate = std.compress.flate;

/// Write `value` as octal digits into `dst` and end it with a NUL.
fn octalField(dst: []u8, value: usize) void {
    var v = value;
    dst[dst.len - 1] = 0;
    var i = dst.len - 1;
    while (i > 0) {
        i -= 1;
        dst[i] = @intCast('0' + (v & 7));
        v >>= 3;
    }
}

/// A ustar archive of one file named `file` whose bytes are `payload`.
fn oneFileTar(a: std.mem.Allocator, payload: []const u8) ![]u8 {
    const data_blocks = (payload.len + 511) / 512;
    const out = try a.alloc(u8, (1 + data_blocks + 2) * 512);
    @memset(out, 0);
    const header = out[0..512];
    @memcpy(header[0..4], "file");
    octalField(header[100..108], 0o644);
    octalField(header[108..116], 0);
    octalField(header[116..124], 0);
    octalField(header[124..136], payload.len);
    octalField(header[136..148], 0);
    header[156] = '0';
    @memcpy(header[257..263], "ustar\x00");
    @memcpy(header[263..265], "00");
    var sum: u32 = 0;
    for (header, 0..) |b, i| sum += if (i >= 148 and i < 156) @as(u32, ' ') else @as(u32, b);
    octalField(header[148..155], sum);
    header[155] = ' ';
    @memcpy(out[512 .. 512 + payload.len], payload);
    return out;
}

/// One gzip member holding `plain`.
fn gzipBytes(a: std.mem.Allocator, plain: []const u8) ![]u8 {
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    var aw: std.Io.Writer.Allocating = try .initCapacity(a, 64);
    errdefer aw.deinit();
    var comp = try flate.Compress.init(&aw.writer, window, .gzip, .default);
    try comp.writer.writeAll(plain);
    try comp.finish();
    return aw.toOwnedSlice();
}

/// Store `bytes` as the only archive `name` in `ingest` and run the archive check.
fn checkStored(s: Scratch, a: std.mem.Allocator, name: []const u8, bytes: []const u8) !archive.CheckResult {
    s.remove("ingest/cache.tar");
    s.remove("ingest/cache.tar.gz");
    try s.write(try std.fmt.allocPrint(a, "ingest/{s}", .{name}), bytes);
    const sha = sha256Hex(bytes);
    const manifest = try std.fmt.allocPrint(a, "{{\"directory\":\"ingest\",\"name\":\"{s}\",\"sha256\":\"{s}\",\"uid_type\":\"i32\",\"gid_type\":\"i32\"}}", .{ name, sha });
    return checkArchive(s, a, manifest);
}

fn hasGzipMagic(raw: []const u8) bool {
    return raw.len >= 2 and raw[0] == 0x1f and raw[1] == 0x8b;
}

fn fuzzGzipRoundTrip(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];
    const s = try Scratch.init(a, "gzip");
    defer s.deinit();
    const tar = try oneFileTar(a, raw);
    try testing.expect((try checkStored(s, a, "cache.tar", tar)) == .ok);
    const packed_bytes = try gzipBytes(a, tar);
    try testing.expect(hasGzipMagic(packed_bytes));
    try testing.expect((try checkStored(s, a, "cache.tar.gz", packed_bytes)) == .ok);
}

test "fuzz the archive check accepts a gzip of a tar it accepts" {
    try testing.fuzz({}, fuzzGzipRoundTrip, .{ .corpus = &archive_seeds });
}

fn fuzzNotGzip(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];
    const s = try Scratch.init(a, "not-gzip");
    defer s.deinit();
    if (!hasGzipMagic(raw)) {
        switch (try checkStored(s, a, "cache.tar.gz", raw)) {
            .ok => return error.TestUnexpectedResult,
            .err => |msg| try testing.expect(std.mem.startsWith(u8, msg, "archive manifest: ")),
        }
    }
    const packed_bytes = try gzipBytes(a, corpus.raw("archive.tar"));
    const trailing = try std.mem.concat(a, u8, &.{ packed_bytes, &.{if (raw.len > 0) raw[0] else 0} });
    switch (try checkStored(s, a, "cache.tar.gz", trailing)) {
        .ok => return error.TestUnexpectedResult,
        .err => |msg| try testing.expect(std.mem.startsWith(u8, msg, "archive manifest: ")),
    }
}

test "fuzz the archive check refuses a .tar.gz that is not gzip" {
    try testing.fuzz({}, fuzzNotGzip, .{ .corpus = &archive_seeds });
}

test "a manifest that names an absolute directory outside the scratch root is not opened" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const s = try Scratch.init(a, "manifest-abs");
    defer s.deinit();
    const absolute = corpus.raw("manifest-abs.json");
    try testing.expect(!manifestStays(s, a, absolute));
    var listed = false;
    for (manifest_seeds) |seed| {
        if (std.mem.eql(u8, seed, corpus.seed("manifest-abs.json"))) listed = true;
    }
    try testing.expect(listed);
    const inside = try std.fmt.allocPrint(a, "{{\"directory\":\"{s}/ingest\",\"name\":\"cache.tar\"}}", .{s.root});
    try testing.expect(!manifestStays(s, a, inside));
    try testing.expect(!manifestStays(s, a, corpus.raw("manifest-escape.json")));
    try testing.expect(manifestStays(s, a, corpus.raw("manifest.json")));
    try testing.expect(manifestStays(s, a, "{\"not\":\"json"));
}
