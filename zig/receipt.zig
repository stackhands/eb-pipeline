//! Admission receipt of a guest phase. The host seals the admitted context
//! (argv, job, inode counts, input hashes) into a mode-0600 canonical JSON
//! file; the guest checks that file against `kb.admission=` on the kernel
//! command line and against the phase it is about to run.
//!
//! Canonical JSON: sorted keys, no whitespace, non-ASCII as `\uXXXX`
//! (UTF-16 code units), one trailing newline. Every path is opened component
//! by component without following a symbolic link.
//!
//! A refusal is `receipt: CODE` and status 2. `Result.err` is an
//! allocator-owned code; the caller frees it. `Result.ok` slices and
//! `Document` values are owned by the caller as well.

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");

const sys = zc.sys;
const fsx = zc.fsx;

const Allocator = std.mem.Allocator;

const max_json: u64 = 4 * 1024 * 1024;
const max_file: u64 = 128 * 1024 * 1024;
const max_sources: usize = 4096;
const max_argv: usize = 128;
const max_path: usize = 4096;
const max_text: usize = 256;
const max_jobid: usize = 20;
const max_arg: usize = 4096;
const max_inodes: u64 = 1 << 40;
const max_start: u64 = 4_000_000_000_000;
const read_chunk: usize = 64 * 1024;

const context_keys = [_][]const u8{
    "argv",
    "cluster",
    "cpu_target",
    "footprint_inodes",
    "job_id",
    "job_start",
    "list_path",
    "margin_inodes",
    "prefix",
    "source_paths",
};
const context_keys_v2 = [_][]const u8{
    "argv",
    "cluster",
    "cpu_target",
    "footprint_inodes",
    "job_id",
    "job_start",
    "list_path",
    "margin_inodes",
    "optional_source_paths",
    "prefix",
    "source_bindings",
    "source_paths",
};
const receipt_keys = [_][]const u8{
    "argv",
    "cluster",
    "cpu_target",
    "footprint_inodes",
    "job_id",
    "job_start",
    "list_sha256",
    "margin_inodes",
    "nonce",
    "prefix",
    "schema",
    "sources",
};
const receipt_keys_v2 = [_][]const u8{
    "argv",
    "cluster",
    "cpu_target",
    "footprint_inodes",
    "job_id",
    "job_start",
    "list_sha256",
    "margin_inodes",
    "nonce",
    "optional_source_paths",
    "prefix",
    "schema",
    "source_bindings",
    "sources",
};
const selection_keys = [_][]const u8{ "optional_source_paths", "source_bindings" };

/// Owned JSON document. `deinit` frees the parse arena.
pub const Document = struct {
    parsed: std.json.Parsed(std.json.Value),

    pub fn deinit(self: *Document) void {
        self.parsed.deinit();
    }

    pub fn value(self: Document) std.json.Value {
        return self.parsed.value;
    }
};

/// `ok` is the success payload. `err` is an allocator-owned refusal code.
pub fn Result(comptime T: type) type {
    return union(enum) {
        ok: T,
        err: []u8,
    };
}

fn refuse(gpa: Allocator, code: []const u8) Allocator.Error![]u8 {
    return gpa.dupe(u8, code);
}

fn openCode(err: sys.Error) []const u8 {
    return if (err == error.SymLink) "symlink" else "open";
}

// ---------------------------------------------------------------- values

/// An absolute path that `os.path.normpath` leaves unchanged.
pub fn normalAbsolute(s: []const u8) bool {
    if (std.mem.eql(u8, s, "/") or std.mem.eql(u8, s, "//")) return true;
    const rest = if (std.mem.startsWith(u8, s, "//") and (s.len == 2 or s[2] != '/'))
        s[2..]
    else if (std.mem.startsWith(u8, s, "/"))
        s[1..]
    else
        return false;
    if (rest.len == 0) return false;
    var it = std.mem.splitScalar(u8, rest, '/');
    while (it.next()) |c| {
        if (c.len == 0 or std.mem.eql(u8, c, ".") or std.mem.eql(u8, c, "..")) return false;
    }
    return true;
}

const Num = union(enum) { u: u64, i: i64, float, none };

fn classifyNum(v: std.json.Value) Num {
    return switch (v) {
        .integer => |n| if (n >= 0) .{ .u = @intCast(n) } else .{ .i = n },
        .float => .float,
        .number_string => |s| blk: {
            if (s.len == 0 or std.mem.indexOfAny(u8, s, ".eE+") != null) break :blk .float;
            if (s[0] == '-') {
                const n = std.fmt.parseInt(i64, s, 10) catch break :blk .float;
                break :blk .{ .i = n };
            }
            const n = std.fmt.parseInt(u64, s, 10) catch break :blk .float;
            break :blk .{ .u = n };
        },
        else => .none,
    };
}

fn asU64(v: std.json.Value) ?u64 {
    return switch (classifyNum(v)) {
        .u => |n| n,
        .i => |n| if (n >= 0) @intCast(n) else null,
        else => null,
    };
}

fn asI64(v: std.json.Value) ?i64 {
    return switch (classifyNum(v)) {
        .i => |n| n,
        .u => |n| std.math.cast(i64, n),
        else => null,
    };
}

fn isU64(v: std.json.Value) bool {
    return classifyNum(v) == .u;
}

fn isI64(v: std.json.Value) bool {
    return switch (classifyNum(v)) {
        .i => true,
        .u => |n| n <= std.math.maxInt(i64),
        else => false,
    };
}

fn isFloat(v: std.json.Value) bool {
    return classifyNum(v) == .float;
}

fn utf8Count(s: []const u8) ?usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch return null;
        if (i + len > s.len) return null;
        _ = std.unicode.utf8Decode(s[i..][0..len]) catch return null;
        i += len;
        n += 1;
    }
    return n;
}

fn text(v: std.json.Value, limit: usize) ?[]const u8 {
    if (v != .string) return null;
    const s = v.string;
    if (s.len == 0 or std.mem.indexOfScalar(u8, s, 0) != null) return null;
    const n = utf8Count(s) orelse return null;
    if (n > limit) return null;
    return s;
}

fn isHex(s: []const u8, n: usize) bool {
    if (s.len != n) return false;
    for (s) |b| {
        if (!std.ascii.isDigit(b) and (b < 'a' or b > 'f')) return false;
    }
    return true;
}

fn hexOf(bytes: []const u8, out: []u8) void {
    const digits = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = digits[b >> 4];
        out[i * 2 + 1] = digits[b & 0x0f];
    }
}

fn sha256(bytes: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

fn sha256Hex(bytes: []const u8) [64]u8 {
    var out: [64]u8 = undefined;
    hexOf(&sha256(bytes), &out);
    return out;
}

fn jobId(v: std.json.Value) []const u8 {
    const s = text(v, max_jobid) orelse return "text";
    if (s[0] == '0') return "jobid";
    for (s) |b| if (!std.ascii.isDigit(b)) return "jobid";
    return "";
}

fn jobStart(v: std.json.Value) []const u8 {
    if (!isU64(v) and !isI64(v)) return "int";
    const n = asU64(v) orelse return "start";
    if (n < 1 or n > max_start) return "start";
    return "";
}

fn intOk(v: std.json.Value, limit: u64) []const u8 {
    const n = asU64(v) orelse return "int";
    if (!isU64(v) or n > limit) return "int";
    return "";
}

fn absPath(v: std.json.Value) []const u8 {
    const s = text(v, max_path) orelse return "text";
    if (!normalAbsolute(s)) return "path";
    return "";
}

fn checkArgv(v: std.json.Value) []const u8 {
    if (v != .array) return "argv";
    const items = v.array.items;
    if (items.len == 0 or items.len > max_argv) return "argv";
    for (items) |x| if (text(x, max_arg) == null) return "text";
    if (items[0].string.len == 0 or items[0].string[0] != '/') return "argv";
    return "";
}

fn strList(v: std.json.Value) ?[]const std.json.Value {
    if (v != .array) return null;
    for (v.array.items) |x| if (x != .string) return null;
    return v.array.items;
}

fn containsStr(items: []const std.json.Value, s: []const u8) bool {
    for (items) |x| if (std.mem.eql(u8, x.string, s)) return true;
    return false;
}

fn sortedKeys(gpa: Allocator, obj: std.json.ObjectMap) Allocator.Error![][]const u8 {
    var keys: std.ArrayList([]const u8) = .empty;
    errdefer keys.deinit(gpa);
    var it = obj.iterator();
    while (it.next()) |ent| try keys.append(gpa, ent.key_ptr.*);
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return keys.toOwnedSlice(gpa);
}

fn keysMatch(gpa: Allocator, obj: std.json.ObjectMap, expect: []const []const u8) Allocator.Error!bool {
    const keys = try sortedKeys(gpa, obj);
    defer gpa.free(keys);
    if (keys.len != expect.len) return false;
    for (keys, expect) |k, e| if (!std.mem.eql(u8, k, e)) return false;
    return true;
}

fn uniqueStrings(gpa: Allocator, items: []const std.json.Value) Allocator.Error!bool {
    var copy: std.ArrayList([]const u8) = .empty;
    defer copy.deinit(gpa);
    for (items) |x| try copy.append(gpa, x.string);
    std.mem.sort([]const u8, copy.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    if (copy.items.len == 0) return true;
    var n: usize = 1;
    for (copy.items[1..]) |s| {
        if (!std.mem.eql(u8, s, copy.items[n - 1])) n += 1;
    }
    return n == items.len;
}

fn checkSelection(gpa: Allocator, obj: std.json.ObjectMap, source_paths: []const std.json.Value) Allocator.Error![]const u8 {
    const optional = strList(obj.get("optional_source_paths") orelse return "optional-sources") orelse return "optional-sources";
    if (!try uniqueStrings(gpa, optional)) return "optional-sources";
    for (optional) |p| {
        if (!containsStr(source_paths, p.string)) return "optional-sources";
        const c = absPath(p);
        if (c.len != 0) return c;
    }
    const rows_v = obj.get("source_bindings") orelse return "bindings";
    if (rows_v != .array) return "bindings";
    if (rows_v.array.items.len > max_sources) return "bindings";
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    for (rows_v.array.items) |row| {
        if (row != .object) return "bindings";
        if (!try keysMatch(gpa, row.object, &.{ "logical", "physical" })) return "bindings";
        var vit = row.object.iterator();
        while (vit.next()) |ent| {
            const c = absPath(ent.value_ptr.*);
            if (c.len != 0) return c;
        }
        const logical = row.object.get("logical").?.string;
        const gop = try seen.getOrPut(gpa, logical);
        if (gop.found_existing) return "bindings";
    }
    return "";
}

fn checkContext(gpa: Allocator, c: std.json.Value) Allocator.Error![]const u8 {
    if (c != .object) return "context";
    const v2 = try keysMatch(gpa, c.object, &context_keys_v2);
    if (!v2 and !try keysMatch(gpa, c.object, &context_keys)) return "context";
    const sources = strList(c.object.get("source_paths") orelse return "sources") orelse return "sources";
    if (sources.len == 0 or sources.len > max_sources or !try uniqueStrings(gpa, sources)) return "sources";
    const checks = [_][]const u8{
        if (text(c.object.get("cluster").?, max_text) == null) "text" else "",
        jobId(c.object.get("job_id").?),
        if (text(c.object.get("cpu_target").?, max_text) == null) "text" else "",
        jobStart(c.object.get("job_start").?),
        intOk(c.object.get("footprint_inodes").?, max_inodes),
        intOk(c.object.get("margin_inodes").?, max_inodes),
        absPath(c.object.get("prefix").?),
        absPath(c.object.get("list_path").?),
        checkArgv(c.object.get("argv").?),
    };
    for (checks) |code| if (code.len != 0) return code;
    for (sources) |s| {
        const code = absPath(s);
        if (code.len != 0) return code;
    }
    if (v2) {
        const code = try checkSelection(gpa, c.object, sources);
        if (code.len != 0) return code;
    }
    return "";
}

// ---------------------------------------------------------------- JSON

fn appendHex4(gpa: Allocator, out: *std.ArrayList(u8), n: u16) Allocator.Error!void {
    const digits = "0123456789abcdef";
    try out.appendSlice(gpa, &[_]u8{
        '\\',
        'u',
        digits[(n >> 12) & 0xf],
        digits[(n >> 8) & 0xf],
        digits[(n >> 4) & 0xf],
        digits[n & 0xf],
    });
}

fn appendCodepoint(gpa: Allocator, out: *std.ArrayList(u8), cp: u21) Allocator.Error!void {
    if (cp < 0x10000) {
        try appendHex4(gpa, out, @intCast(cp));
        return;
    }
    const adj = cp - 0x10000;
    const high: u16 = @intCast(0xD800 + (adj >> 10));
    const low: u16 = @intCast(0xDC00 + (adj & 0x3FF));
    try appendHex4(gpa, out, high);
    try appendHex4(gpa, out, low);
}

fn quote(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try out.append(gpa, '"');
    var i: usize = 0;
    while (i < s.len) {
        const seq = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const len = if (i + seq <= s.len) seq else 1;
        const cp = std.unicode.utf8Decode(s[i..][0..len]) catch s[i];
        const step: usize = if (std.unicode.utf8Decode(s[i..][0..len])) |_| len else |_| 1;
        switch (cp) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0x08 => try out.appendSlice(gpa, "\\b"),
            0x0c => try out.appendSlice(gpa, "\\f"),
            else => if (cp < 0x20 or cp > 0x7e) {
                try appendCodepoint(gpa, out, @intCast(cp));
            } else try out.append(gpa, @intCast(cp)),
        }
        i += step;
    }
    try out.append(gpa, '"');
}

const CanonFailure = Allocator.Error || error{Float};

fn putValue(gpa: Allocator, out: *std.ArrayList(u8), v: std.json.Value) CanonFailure!void {
    switch (v) {
        .null => try out.appendSlice(gpa, "null"),
        .bool => |b| try out.appendSlice(gpa, if (b) "true" else "false"),
        .integer => |n| try out.print(gpa, "{d}", .{n}),
        .float => return error.Float,
        .number_string => |s| {
            if (s.len != 0 and s[0] == '-') {
                const n = std.fmt.parseInt(i64, s, 10) catch return error.Float;
                try out.print(gpa, "{d}", .{n});
            } else {
                const n = std.fmt.parseInt(u64, s, 10) catch return error.Float;
                try out.print(gpa, "{d}", .{n});
            }
        },
        .string => |s| try quote(gpa, out, s),
        .array => |a| {
            try out.append(gpa, '[');
            for (a.items, 0..) |x, i| {
                if (i > 0) try out.append(gpa, ',');
                try putValue(gpa, out, x);
            }
            try out.append(gpa, ']');
        },
        .object => |o| {
            try out.append(gpa, '{');
            const keys = try sortedKeys(gpa, o);
            defer gpa.free(keys);
            for (keys, 0..) |k, i| {
                if (i > 0) try out.append(gpa, ',');
                try quote(gpa, out, k);
                try out.append(gpa, ':');
                try putValue(gpa, out, o.get(k).?);
            }
            try out.append(gpa, '}');
        },
    }
}

/// Python `json.dumps(obj, sort_keys=True, separators=(",", ":"))` plus a newline.
pub fn canonical(gpa: Allocator, v: std.json.Value) Allocator.Error!Result([]u8) {
    var out: std.ArrayList(u8) = .empty;
    var live = true;
    errdefer if (live) out.deinit(gpa);
    putValue(gpa, &out, v) catch |e| switch (e) {
        error.Float => {
            live = false;
            out.deinit(gpa);
            return .{ .err = try refuse(gpa, "float") };
        },
        else => |err| return err,
    };
    try out.append(gpa, '\n');
    if (out.items.len > max_json) {
        const msg = try refuse(gpa, "size");
        live = false;
        out.deinit(gpa);
        return .{ .err = msg };
    }
    const owned = try out.toOwnedSlice(gpa);
    live = false;
    return .{ .ok = owned };
}

fn loads(gpa: Allocator, data: []const u8, code: []const u8) Allocator.Error!Result(std.json.Parsed(std.json.Value)) {
    if (!std.unicode.utf8ValidateSlice(data)) return .{ .err = try refuse(gpa, code) };
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, data, .{
        .duplicate_field_behavior = .@"error",
    }) catch |e| switch (e) {
        error.DuplicateField => return .{ .err = try refuse(gpa, "duplicate") },
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .err = try refuse(gpa, code) },
    };
    return .{ .ok = parsed };
}

// ---------------------------------------------------------------- files

const Ident = struct {
    dev: u64,
    ino: u64,
    size: u64,
    sec: i64,
    nsec: i64,

    fn of(st: fsx.Stat) Ident {
        return .{
            .dev = st.dev,
            .ino = st.ino,
            .size = st.size,
            .sec = st.mtime.sec,
            .nsec = st.mtime.nsec,
        };
    }

    fn eq(a: Ident, b: Ident) bool {
        return a.dev == b.dev and a.ino == b.ino and a.size == b.size and a.sec == b.sec and a.nsec == b.nsec;
    }
};

const Walk = struct { fd: sys.fd_t, leaf: []const u8 };

fn walkParent(gpa: Allocator, path: []const u8) Allocator.Error!Result(Walk) {
    if (!normalAbsolute(path)) return .{ .err = try refuse(gpa, "path") };
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);
    var it = std.mem.splitScalar(u8, path, '/');
    _ = it.next();
    while (it.next()) |p| try parts.append(gpa, p);
    if (parts.items.len == 0) return .{ .err = try refuse(gpa, "path") };
    for (parts.items) |p| if (p.len == 0) return .{ .err = try refuse(gpa, "path") };

    var cur = sys.openat(fsx.cwd, "/", .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0) catch |e| {
        return .{ .err = try refuse(gpa, openCode(e)) };
    };
    var live = true;
    errdefer if (live) sys.close(cur);
    for (parts.items[0 .. parts.items.len - 1]) |part| {
        const next = sys.openat(cur, part, .{
            .ACCMODE = .RDONLY,
            .NOFOLLOW = true,
            .NONBLOCK = true,
        }, 0) catch |e| {
            const msg = try refuse(gpa, openCode(e));
            live = false;
            sys.close(cur);
            return .{ .err = msg };
        };
        const st = fsx.fstat(next) catch {
            sys.close(next);
            const msg = try refuse(gpa, "open");
            live = false;
            sys.close(cur);
            return .{ .err = msg };
        };
        if (!st.isDir()) {
            sys.close(next);
            const msg = try refuse(gpa, "path");
            live = false;
            sys.close(cur);
            return .{ .err = msg };
        }
        sys.close(cur);
        cur = next;
    }
    live = false;
    return .{ .ok = .{ .fd = cur, .leaf = parts.items[parts.items.len - 1] } };
}

fn openLeaf(gpa: Allocator, path: []const u8) Allocator.Error!Result(sys.fd_t) {
    const walked = try walkParent(gpa, path);
    const walk = switch (walked) {
        .ok => |w| w,
        .err => |e| return .{ .err = e },
    };
    const fd = sys.openat(walk.fd, walk.leaf, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true,
    }, 0) catch |e| {
        sys.close(walk.fd);
        return .{ .err = try refuse(gpa, openCode(e)) };
    };
    sys.close(walk.fd);
    return .{ .ok = fd };
}

fn readSome(fd: sys.fd_t, buf: []u8) sys.Error!usize {
    return sys.read(fd, buf);
}

fn readRegular(gpa: Allocator, path: []const u8, max: u64, receipt_mode: bool) Allocator.Error!Result([]u8) {
    const opened = try openLeaf(gpa, path);
    const fd = switch (opened) {
        .ok => |f| f,
        .err => |e| return .{ .err = e },
    };
    var fd_live = true;
    errdefer if (fd_live) sys.close(fd);
    const st = fsx.fstat(fd) catch {
        const msg = try refuse(gpa, "open");
        fd_live = false;
        sys.close(fd);
        return .{ .err = msg };
    };
    if (!st.isReg()) {
        const msg = try refuse(gpa, "type");
        fd_live = false;
        sys.close(fd);
        return .{ .err = msg };
    }
    if (receipt_mode and st.perm() != 0o600) {
        const msg = try refuse(gpa, "mode");
        fd_live = false;
        sys.close(fd);
        return .{ .err = msg };
    }
    if (st.size > max) {
        const msg = try refuse(gpa, "size");
        fd_live = false;
        sys.close(fd);
        return .{ .err = msg };
    }
    const size: usize = @intCast(st.size);
    const data = try gpa.alloc(u8, size);
    var data_live = true;
    errdefer if (data_live) gpa.free(data);
    const id = Ident.of(st);
    var got: usize = 0;
    while (got < size) {
        const end = @min(got + read_chunk, size);
        const n = readSome(fd, data[got..end]) catch {
            const msg = try refuse(gpa, "read");
            data_live = false;
            gpa.free(data);
            fd_live = false;
            sys.close(fd);
            return .{ .err = msg };
        };
        if (n == 0) {
            const msg = try refuse(gpa, "truncated");
            data_live = false;
            gpa.free(data);
            fd_live = false;
            sys.close(fd);
            return .{ .err = msg };
        }
        got += n;
    }
    const after = fsx.fstat(fd) catch {
        const msg = try refuse(gpa, "open");
        data_live = false;
        gpa.free(data);
        fd_live = false;
        sys.close(fd);
        return .{ .err = msg };
    };
    if (!Ident.eq(Ident.of(after), id)) {
        const msg = try refuse(gpa, "mutated");
        data_live = false;
        gpa.free(data);
        fd_live = false;
        sys.close(fd);
        return .{ .err = msg };
    }
    fd_live = false;
    sys.close(fd);
    data_live = false;
    return .{ .ok = data };
}

fn hashFile(gpa: Allocator, path: []const u8) Allocator.Error!Result([64]u8) {
    const opened = try openLeaf(gpa, path);
    const fd = switch (opened) {
        .ok => |f| f,
        .err => |e| return .{ .err = e },
    };
    defer sys.close(fd);
    const st = fsx.fstat(fd) catch return .{ .err = try refuse(gpa, "open") };
    if (!st.isReg()) return .{ .err = try refuse(gpa, "type") };
    if (st.size > max_file) return .{ .err = try refuse(gpa, "size") };
    const id = Ident.of(st);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [read_chunk]u8 = undefined;
    if (st.size == 0) {
        // procfs and sysfs report size 0 for non-empty files.
        var got: u64 = 0;
        while (true) {
            const n = readSome(fd, &buf) catch return .{ .err = try refuse(gpa, "read") };
            if (n == 0) break;
            const add: u64 = @intCast(n);
            if (add > max_file or got > max_file - add) return .{ .err = try refuse(gpa, "size") };
            hasher.update(buf[0..n]);
            got += add;
            const now = fsx.fstat(fd) catch return .{ .err = try refuse(gpa, "open") };
            if (!Ident.eq(Ident.of(now), id)) return .{ .err = try refuse(gpa, "mutated") };
        }
    } else {
        var remaining: usize = @intCast(st.size);
        while (remaining > 0) {
            const want = @min(remaining, read_chunk);
            const n = readSome(fd, buf[0..want]) catch return .{ .err = try refuse(gpa, "read") };
            if (n == 0) return .{ .err = try refuse(gpa, "truncated") };
            hasher.update(buf[0..n]);
            remaining -= n;
            const now = fsx.fstat(fd) catch return .{ .err = try refuse(gpa, "open") };
            if (!Ident.eq(Ident.of(now), id)) return .{ .err = try refuse(gpa, "mutated") };
        }
        const extra = readSome(fd, &buf) catch return .{ .err = try refuse(gpa, "read") };
        if (extra != 0) return .{ .err = try refuse(gpa, "size") };
    }
    const end = fsx.fstat(fd) catch return .{ .err = try refuse(gpa, "open") };
    if (!Ident.eq(Ident.of(end), id)) return .{ .err = try refuse(gpa, "mutated") };
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    var out: [64]u8 = undefined;
    hexOf(&digest, &out);
    return .{ .ok = out };
}

fn optionalMissing(gpa: Allocator, path: []const u8) Allocator.Error!Result(bool) {
    if (!normalAbsolute(path)) return .{ .err = try refuse(gpa, "path") };
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);
    var it = std.mem.splitScalar(u8, path, '/');
    _ = it.next();
    while (it.next()) |p| try parts.append(gpa, p);
    if (parts.items.len == 0) return .{ .err = try refuse(gpa, "path") };

    var cur = sys.openat(fsx.cwd, "/", .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0) catch |e| {
        return .{ .err = try refuse(gpa, openCode(e)) };
    };
    var live = true;
    errdefer if (live) sys.close(cur);
    for (parts.items, 0..) |part, i| {
        if (part.len == 0) {
            const msg = try refuse(gpa, "path");
            live = false;
            sys.close(cur);
            return .{ .err = msg };
        }
        const st = fsx.statAtFlags(cur, part, linux.AT.SYMLINK_NOFOLLOW, fsx.default_statx_mask) catch |e| {
            if (e == error.NotFound) {
                live = false;
                sys.close(cur);
                return .{ .ok = true };
            }
            const msg = try refuse(gpa, "open");
            live = false;
            sys.close(cur);
            return .{ .err = msg };
        };
        if (st.isLink()) {
            const msg = try refuse(gpa, "symlink");
            live = false;
            sys.close(cur);
            return .{ .err = msg };
        }
        if (i == parts.items.len - 1) {
            if (!st.isReg()) {
                const msg = try refuse(gpa, "type");
                live = false;
                sys.close(cur);
                return .{ .err = msg };
            }
            live = false;
            sys.close(cur);
            return .{ .ok = false };
        }
        if (!st.isDir()) {
            const msg = try refuse(gpa, "path");
            live = false;
            sys.close(cur);
            return .{ .err = msg };
        }
        const next = sys.openat(cur, part, .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .NOFOLLOW = true,
        }, 0) catch |e| {
            const msg = try refuse(gpa, openCode(e));
            live = false;
            sys.close(cur);
            return .{ .err = msg };
        };
        sys.close(cur);
        cur = next;
    }
    const msg = try refuse(gpa, "path");
    live = false;
    sys.close(cur);
    return .{ .err = msg };
}

const SourceHash = union(enum) { some: [64]u8, none };

fn sourceHash(gpa: Allocator, path: []const u8, optional: bool) Allocator.Error!Result(SourceHash) {
    if (optional) {
        switch (try optionalMissing(gpa, path)) {
            .ok => |missing| if (missing) return .{ .ok = .none },
            .err => |e| return .{ .err = e },
        }
    }
    switch (try hashFile(gpa, path)) {
        .ok => |h| return .{ .ok = .{ .some = h } },
        .err => |e| return .{ .err = e },
    }
}

fn writeAllFd(fd: sys.fd_t, data: []const u8) sys.Error!void {
    return sys.writeAll(fd, data);
}

fn randomBytes(buf: []u8) sys.Error!void {
    var got: usize = 0;
    while (got < buf.len) {
        const n = try sys.call(linux.getrandom, .{ buf[got..].ptr, buf.len - got, @as(u32, 0) });
        if (n == 0) return error.Unexpected;
        got += n;
    }
}

fn randomHex(gpa: Allocator, n: usize) Allocator.Error!Result([]u8) {
    const buf = try gpa.alloc(u8, n);
    defer gpa.free(buf);
    randomBytes(buf) catch return .{ .err = try refuse(gpa, "random") };
    const out = try gpa.alloc(u8, n * 2);
    hexOf(buf, out);
    return .{ .ok = out };
}

fn publishFile(gpa: Allocator, path: []const u8, payload: []const u8) Allocator.Error!Result(void) {
    const walked = try walkParent(gpa, path);
    const walk = switch (walked) {
        .ok => |w| w,
        .err => |e| return .{ .err = e },
    };
    defer sys.close(walk.fd);
    const rnd = switch (try randomHex(gpa, 4)) {
        .ok => |h| h,
        .err => |e| return .{ .err = e },
    };
    defer gpa.free(rnd);
    const tmp = try std.fmt.allocPrint(gpa, ".receipt-{d}-{s}.tmp", .{ linux.getpid(), rnd });
    defer gpa.free(tmp);

    var created = false;
    defer if (created) sys.unlinkat(walk.fd, tmp, 0) catch {};

    const fd = sys.openat(walk.fd, tmp, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
    }, 0o600) catch |e| return .{ .err = try refuse(gpa, openCode(e)) };
    created = true;
    var fd_live = true;
    errdefer if (fd_live) sys.close(fd);
    sys.fchmod(fd, 0o600) catch {
        const msg = try refuse(gpa, "open");
        fd_live = false;
        sys.close(fd);
        return .{ .err = msg };
    };
    writeAllFd(fd, payload) catch {
        const msg = try refuse(gpa, "write");
        fd_live = false;
        sys.close(fd);
        return .{ .err = msg };
    };
    sys.fsync(fd) catch {
        const msg = try refuse(gpa, "write");
        fd_live = false;
        sys.close(fd);
        return .{ .err = msg };
    };
    fd_live = false;
    sys.close(fd);
    sys.renameat(walk.fd, tmp, walk.fd, walk.leaf) catch |e| {
        return .{ .err = try refuse(gpa, openCode(e)) };
    };
    created = false;
    sys.fsync(walk.fd) catch {};
    return .{ .ok = {} };
}

// ---------------------------------------------------------------- receipt

fn objectGet(obj: std.json.ObjectMap, key: []const u8) std.json.Value {
    return obj.get(key) orelse .null;
}

fn jsonEq(a: std.json.Value, b: std.json.Value) bool {
    if (isFloat(a) or isFloat(b) or isU64(a) or isU64(b) or isI64(a) or isI64(b) or a == .integer or a == .float or a == .number_string or b == .integer or b == .float or b == .number_string) {
        if ((a == .integer or a == .float or a == .number_string) and (b == .integer or b == .float or b == .number_string)) {
            if (asI64(a)) |x| if (asI64(b)) |y| return x == y;
            if (asU64(a)) |x| if (asU64(b)) |y| return x == y;
            return false;
        }
    }
    switch (a) {
        .null => return b == .null,
        .bool => |x| return b == .bool and b.bool == x,
        .string => |x| return b == .string and std.mem.eql(u8, x, b.string),
        .array => |xs| {
            if (b != .array or xs.items.len != b.array.items.len) return false;
            for (xs.items, b.array.items) |x, y| if (!jsonEq(x, y)) return false;
            return true;
        },
        .object => |obj| {
            if (b != .object or obj.count() != b.object.count()) return false;
            var it = obj.iterator();
            while (it.next()) |ent| {
                const other = b.object.get(ent.key_ptr.*) orelse return false;
                if (!jsonEq(ent.value_ptr.*, other)) return false;
            }
            return true;
        },
        .integer, .float, .number_string => return false,
    }
}

/// Seal `context` in a receipt at `path`. Returns the receipt's SHA-256 hex.
pub fn freeze(gpa: Allocator, path: []const u8, context: std.json.Value) Allocator.Error!Result([64]u8) {
    const bad = try checkContext(gpa, context);
    if (bad.len != 0) return .{ .err = try refuse(gpa, bad) };
    const c = context.object;
    const v2 = c.get("optional_source_paths") != null;
    const sources = c.get("source_paths").?.array.items;
    const optional = if (v2) c.get("optional_source_paths").?.array.items else &.{};

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var rows = std.json.Array.init(arena);
    for (sources) |s| {
        const p = s.string;
        var opt = false;
        for (optional) |o| if (std.mem.eql(u8, o.string, p)) {
            opt = true;
        };
        const hashed = try sourceHash(gpa, p, opt);
        const hash = switch (hashed) {
            .ok => |h| h,
            .err => |e| return .{ .err = e },
        };
        var row = std.json.ObjectMap.empty;
        try row.put(arena, "path", .{ .string = p });
        switch (hash) {
            .none => try row.put(arena, "sha256", .null),
            .some => |hex| {
                const copy = try arena.dupe(u8, &hex);
                try row.put(arena, "sha256", .{ .string = copy });
            },
        }
        try rows.append(.{ .object = row });
    }

    var body = std.json.ObjectMap.empty;
    for ([_][]const u8{
        "argv",
        "cluster",
        "cpu_target",
        "footprint_inodes",
        "job_id",
        "job_start",
        "margin_inodes",
        "prefix",
    }) |k| {
        try body.put(arena, k, c.get(k).?);
    }
    const list_path = c.get("list_path").?.string;
    const list_hash = switch (try hashFile(gpa, list_path)) {
        .ok => |h| h,
        .err => |e| return .{ .err = e },
    };
    try body.put(arena, "list_sha256", .{ .string = try arena.dupe(u8, &list_hash) });
    const nonce = switch (try randomHex(gpa, 16)) {
        .ok => |h| h,
        .err => |e| return .{ .err = e },
    };
    defer gpa.free(nonce);
    try body.put(arena, "nonce", .{ .string = try arena.dupe(u8, nonce) });
    try body.put(arena, "schema", .{ .integer = if (v2) 2 else 1 });
    try body.put(arena, "sources", .{ .array = rows });
    if (v2) {
        for (selection_keys) |k| try body.put(arena, k, c.get(k).?);
    }

    const payload = switch (try canonical(gpa, .{ .object = body })) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    };
    defer gpa.free(payload);
    switch (try publishFile(gpa, path, payload)) {
        .ok => {},
        .err => |e| return .{ .err = e },
    }
    return .{ .ok = sha256Hex(payload) };
}

fn parseReceipt(gpa: Allocator, data: []const u8) Allocator.Error!Result(std.json.Parsed(std.json.Value)) {
    const loaded = try loads(gpa, data, "truncated");
    var parsed = switch (loaded) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    var alive = true;
    errdefer if (alive) parsed.deinit();
    const fail = struct {
        fn go(g: Allocator, p: *std.json.Parsed(std.json.Value), live: *bool, code: []const u8) Allocator.Error!Result(std.json.Parsed(std.json.Value)) {
            const msg = try refuse(g, code);
            live.* = false;
            p.deinit();
            return .{ .err = msg };
        }
    }.go;

    if (parsed.value != .object) return fail(gpa, &parsed, &alive, "schema");
    const o = parsed.value.object;
    const schema_v = o.get("schema") orelse return fail(gpa, &parsed, &alive, "schema");
    if (!isU64(schema_v) and !isI64(schema_v)) return fail(gpa, &parsed, &alive, "schema");
    const schema = asI64(schema_v) orelse -1;
    const expect: []const []const u8 = switch (schema) {
        1 => &receipt_keys,
        2 => &receipt_keys_v2,
        else => return fail(gpa, &parsed, &alive, "schema"),
    };
    if (!try keysMatch(gpa, o, expect)) return fail(gpa, &parsed, &alive, "schema");
    const nonce = o.get("nonce").?;
    if (nonce != .string or !isHex(nonce.string, 32)) return fail(gpa, &parsed, &alive, "nonce");
    const field_codes = [_][]const u8{
        if (text(o.get("cluster").?, max_text) == null) "text" else "",
        jobId(o.get("job_id").?),
        if (text(o.get("cpu_target").?, max_text) == null) "text" else "",
        jobStart(o.get("job_start").?),
        intOk(o.get("footprint_inodes").?, max_inodes),
        intOk(o.get("margin_inodes").?, max_inodes),
        absPath(o.get("prefix").?),
        checkArgv(o.get("argv").?),
    };
    for (field_codes) |code| if (code.len != 0) return fail(gpa, &parsed, &alive, code);
    const list_sha = o.get("list_sha256").?;
    if (list_sha != .string or !isHex(list_sha.string, 64)) return fail(gpa, &parsed, &alive, "hash");
    const sources_v = o.get("sources").?;
    if (sources_v != .array) return fail(gpa, &parsed, &alive, "sources");
    const sources = sources_v.array.items;
    if (sources.len == 0 or sources.len > max_sources) return fail(gpa, &parsed, &alive, "sources");
    const optional: []const std.json.Value = if (schema == 2)
        strList(o.get("optional_source_paths").?) orelse return fail(gpa, &parsed, &alive, "optional-sources")
    else
        &.{};
    var seen: std.ArrayList([]const u8) = .empty;
    defer seen.deinit(gpa);
    for (sources) |row| {
        if (row != .object) return fail(gpa, &parsed, &alive, "sources");
        if (!try keysMatch(gpa, row.object, &.{ "path", "sha256" })) return fail(gpa, &parsed, &alive, "sources");
        const p = row.object.get("path").?;
        const pc = absPath(p);
        if (pc.len != 0) return fail(gpa, &parsed, &alive, pc);
        const hash = row.object.get("sha256").?;
        if (hash == .null) {
            if (schema != 2 or !containsStr(optional, p.string)) return fail(gpa, &parsed, &alive, "sources");
        } else if (hash != .string or !isHex(hash.string, 64)) {
            return fail(gpa, &parsed, &alive, "hash");
        }
        try seen.append(gpa, p.string);
    }
    if (!try uniqueOwned(gpa, seen.items)) return fail(gpa, &parsed, &alive, "sources");
    if (schema == 2) {
        var vals: std.ArrayList(std.json.Value) = .empty;
        defer vals.deinit(gpa);
        for (seen.items) |s| try vals.append(gpa, .{ .string = s });
        const code = try checkSelection(gpa, o, vals.items);
        if (code.len != 0) return fail(gpa, &parsed, &alive, code);
    }
    const canon = switch (try canonical(gpa, parsed.value)) {
        .ok => |b| b,
        .err => |e| {
            alive = false;
            parsed.deinit();
            return .{ .err = e };
        },
    };
    defer gpa.free(canon);
    if (!std.mem.eql(u8, canon, data)) return fail(gpa, &parsed, &alive, "canonical");
    alive = false;
    return .{ .ok = parsed };
}

fn uniqueOwned(gpa: Allocator, items: []const []const u8) Allocator.Error!bool {
    var copy: std.ArrayList([]const u8) = .empty;
    defer copy.deinit(gpa);
    try copy.appendSlice(gpa, items);
    std.mem.sort([]const u8, copy.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    if (copy.items.len == 0) return true;
    var n: usize = 1;
    for (copy.items[1..]) |s| if (!std.mem.eql(u8, s, copy.items[n - 1])) {
        n += 1;
    };
    return n == items.len;
}

fn cmdlineDigest(gpa: Allocator, path: []const u8) Allocator.Error!Result([]u8) {
    const opened = try openLeaf(gpa, path);
    const fd = switch (opened) {
        .ok => |f| f,
        .err => |e| return .{ .err = e },
    };
    defer sys.close(fd);
    const st = fsx.fstat(fd) catch return .{ .err = try refuse(gpa, "open") };
    if (!st.isReg()) return .{ .err = try refuse(gpa, "type") };
    var blob: std.ArrayList(u8) = .empty;
    defer blob.deinit(gpa);
    var buf: [read_chunk]u8 = undefined;
    while (true) {
        if (blob.items.len > max_json) return .{ .err = try refuse(gpa, "size") };
        const room = @min(max_json + 1 - blob.items.len, read_chunk);
        const n = readSome(fd, buf[0..room]) catch return .{ .err = try refuse(gpa, "read") };
        if (n == 0) break;
        try blob.appendSlice(gpa, buf[0..n]);
        if (blob.items.len > max_json) return .{ .err = try refuse(gpa, "size") };
    }
    if (!std.unicode.utf8ValidateSlice(blob.items)) return .{ .err = try refuse(gpa, "cmdline") };
    var found: ?[]const u8 = null;
    var tok_start: usize = 0;
    var i: usize = 0;
    while (i <= blob.items.len) : (i += 1) {
        const boundary = i == blob.items.len or std.ascii.isWhitespace(blob.items[i]);
        if (!boundary) continue;
        if (i > tok_start) {
            const token = blob.items[tok_start..i];
            if (std.mem.startsWith(u8, token, "kb.admission=")) {
                if (found != null) return .{ .err = try refuse(gpa, "digest") };
                found = token["kb.admission=".len..];
            }
        }
        tok_start = i + 1;
    }
    const digest = found orelse return .{ .err = try refuse(gpa, "digest") };
    if (!isHex(digest, 64)) return .{ .err = try refuse(gpa, "hash") };
    return .{ .ok = try gpa.dupe(u8, digest) };
}

fn basenameOf(path: []const u8) []const u8 {
    if (std.mem.eql(u8, path, "/")) return "";
    const cut = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[cut + 1 ..];
}

fn dirnameOf(path: []const u8) []const u8 {
    if (std.mem.eql(u8, path, "/")) return "/";
    const cut = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "/";
    if (cut == 0) return "/";
    return path[0..cut];
}

fn validateViewBindings(gpa: Allocator, rows: []const std.json.Value) Allocator.Error!Result(void) {
    for (rows) |row| {
        const physical = row.object.get("physical").?.string;
        var current = try gpa.dupe(u8, physical);
        var current_live = true;
        errdefer if (current_live) gpa.free(current);
        var tail: std.ArrayList([]u8) = .empty;
        defer {
            for (tail.items) |t| gpa.free(t);
            tail.deinit(gpa);
        }
        while (true) {
            if (fsx.statAt(fsx.cwd, current, false)) |_| {
                const resolved = eb.realpathAlloc(gpa, current) catch {
                    const msg = try refuse(gpa, "binding-parent");
                    current_live = false;
                    gpa.free(current);
                    return .{ .err = msg };
                };
                defer gpa.free(resolved);
                if (tail.items.len != 0) {
                    const st = fsx.statAt(fsx.cwd, resolved, false) catch {
                        const msg = try refuse(gpa, "binding-parent");
                        current_live = false;
                        gpa.free(current);
                        return .{ .err = msg };
                    };
                    if (!st.isDir()) {
                        const msg = try refuse(gpa, "binding-parent");
                        current_live = false;
                        gpa.free(current);
                        return .{ .err = msg };
                    }
                }
                var full = try gpa.dupe(u8, resolved);
                var i = tail.items.len;
                while (i > 0) {
                    i -= 1;
                    const next = if (std.mem.eql(u8, full, "/"))
                        try std.fmt.allocPrint(gpa, "/{s}", .{tail.items[i]})
                    else
                        try std.fmt.allocPrint(gpa, "{s}/{s}", .{ full, tail.items[i] });
                    gpa.free(full);
                    full = next;
                }
                const same = std.mem.eql(u8, full, physical);
                gpa.free(full);
                current_live = false;
                gpa.free(current);
                if (!same) return .{ .err = try refuse(gpa, "stale-binding") };
                break;
            } else |e| switch (e) {
                error.NotFound => {
                    if (std.mem.eql(u8, current, "/")) {
                        const msg = try refuse(gpa, "binding-parent");
                        current_live = false;
                        gpa.free(current);
                        return .{ .err = msg };
                    }
                    try tail.append(gpa, try gpa.dupe(u8, basenameOf(current)));
                    const parent = dirnameOf(current);
                    const next = try gpa.dupe(u8, parent);
                    gpa.free(current);
                    current = next;
                },
                else => {
                    const msg = try refuse(gpa, "binding-parent");
                    current_live = false;
                    gpa.free(current);
                    return .{ .err = msg };
                },
            }
        }
    }
    return .{ .ok = {} };
}

/// Check the receipt at `path` against the digest on `cmdline` and against `context`.
pub fn validate(gpa: Allocator, path: []const u8, context: std.json.Value, cmdline: []const u8) Allocator.Error!Result(Document) {
    const raw = switch (try readRegular(gpa, path, max_json, true)) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    };
    defer gpa.free(raw);
    const file_hex = sha256Hex(raw);
    const want = switch (try cmdlineDigest(gpa, cmdline)) {
        .ok => |d| d,
        .err => |e| return .{ .err = e },
    };
    defer gpa.free(want);
    if (!std.mem.eql(u8, &file_hex, want)) return .{ .err = try refuse(gpa, "stale-digest") };

    var parsed = switch (try parseReceipt(gpa, raw)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    var alive = true;
    errdefer if (alive) parsed.deinit();
    const fail = struct {
        fn go(g: Allocator, p: *std.json.Parsed(std.json.Value), live: *bool, code: []const u8) Allocator.Error!Result(Document) {
            const msg = try refuse(g, code);
            live.* = false;
            p.deinit();
            return .{ .err = msg };
        }
    }.go;

    const ctx_bad = try checkContext(gpa, context);
    if (ctx_bad.len != 0) return fail(gpa, &parsed, &alive, ctx_bad);
    const o = parsed.value.object;
    const c = context.object;
    for ([_][]const u8{
        "argv",
        "cluster",
        "cpu_target",
        "footprint_inodes",
        "job_id",
        "job_start",
        "margin_inodes",
        "prefix",
    }) |k| {
        if (!jsonEq(objectGet(o, k), objectGet(c, k))) {
            const msg = try std.fmt.allocPrint(gpa, "stale-{s}", .{k});
            alive = false;
            parsed.deinit();
            return .{ .err = msg };
        }
    }
    const sources = c.get("source_paths").?.array.items;
    const rows = o.get("sources").?.array.items;
    if (rows.len != sources.len) return fail(gpa, &parsed, &alive, "stale-sources");
    for (rows, sources) |row, src| {
        if (!std.mem.eql(u8, row.object.get("path").?.string, src.string)) {
            return fail(gpa, &parsed, &alive, "stale-sources");
        }
    }
    const v2 = c.get("optional_source_paths") != null;
    const schema_i = asI64(o.get("schema").?) orelse -1;
    const want_schema: i64 = if (v2) 2 else 1;
    if (schema_i != want_schema) return fail(gpa, &parsed, &alive, "stale-schema");
    var optional: []const std.json.Value = &.{};
    if (v2) {
        for (selection_keys) |k| {
            if (!jsonEq(objectGet(o, k), objectGet(c, k))) {
                const msg = try std.fmt.allocPrint(gpa, "stale-{s}", .{k});
                alive = false;
                parsed.deinit();
                return .{ .err = msg };
            }
        }
        switch (try validateViewBindings(gpa, o.get("source_bindings").?.array.items)) {
            .ok => {},
            .err => |e| {
                alive = false;
                parsed.deinit();
                return .{ .err = e };
            },
        }
        optional = o.get("optional_source_paths").?.array.items;
    }
    const list_path = c.get("list_path").?.string;
    const list_hash = switch (try hashFile(gpa, list_path)) {
        .ok => |h| h,
        .err => |e| {
            alive = false;
            parsed.deinit();
            return .{ .err = e };
        },
    };
    const sealed = o.get("list_sha256").?.string;
    if (!std.mem.eql(u8, sealed, &list_hash)) return fail(gpa, &parsed, &alive, "stale-list");
    for (rows) |row| {
        const p = row.object.get("path").?.string;
        var opt = false;
        for (optional) |item| if (std.mem.eql(u8, item.string, p)) {
            opt = true;
        };
        const hashed = switch (try sourceHash(gpa, p, opt)) {
            .ok => |h| h,
            .err => |e| {
                alive = false;
                parsed.deinit();
                return .{ .err = e };
            },
        };
        const sealed_hash = row.object.get("sha256").?;
        const match = switch (hashed) {
            .none => sealed_hash == .null,
            .some => |h| sealed_hash == .string and std.mem.eql(u8, sealed_hash.string, &h),
        };
        if (!match) return fail(gpa, &parsed, &alive, "stale-source");
    }
    alive = false;
    return .{ .ok = .{ .parsed = parsed } };
}

/// Read and check a context file.
pub fn readContext(gpa: Allocator, path: []const u8) Allocator.Error!Result(Document) {
    const blob = switch (try readRegular(gpa, path, max_json, false)) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    };
    defer gpa.free(blob);
    if (blob.len == 0) return .{ .err = try refuse(gpa, "context") };
    var parsed = switch (try loads(gpa, blob, "context")) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    const code = try checkContext(gpa, parsed.value);
    if (code.len != 0) {
        parsed.deinit();
        return .{ .err = try refuse(gpa, code) };
    }
    return .{ .ok = .{ .parsed = parsed } };
}

/// `env` returns the value of a process variable, or null when it is unset.
pub const EnvLookup = *const fn (key: []const u8) ?[]const u8;

/// The receipt for the phase this process is about to run.
pub fn validateRunning(
    gpa: Allocator,
    receipt: []const u8,
    context_path: []const u8,
    cmdline: []const u8,
    list: []const u8,
    footprint: u64,
    argv: []const []const u8,
    env: EnvLookup,
) Allocator.Error!Result(Document) {
    var doc = switch (try readContext(gpa, context_path)) {
        .ok => |d| d,
        .err => |e| return .{ .err = e },
    };
    var alive = true;
    errdefer if (alive) doc.deinit();
    if (footprint > max_inodes) {
        const msg = try refuse(gpa, "int");
        alive = false;
        doc.deinit();
        return .{ .err = msg };
    }
    const start_text = env("SLURM_JOB_START_TIME") orelse {
        const msg = try refuse(gpa, "running-job_start");
        alive = false;
        doc.deinit();
        return .{ .err = msg };
    };
    const trimmed = std.mem.trim(u8, start_text, " \t\r\n");
    const start = std.fmt.parseInt(i64, trimmed, 10) catch {
        const msg = try refuse(gpa, "running-job_start");
        alive = false;
        doc.deinit();
        return .{ .err = msg };
    };
    const c = doc.value().object;
    if (!argvEqual(objectGet(c, "argv"), argv)) {
        const msg = try refuse(gpa, "running-argv");
        alive = false;
        doc.deinit();
        return .{ .err = msg };
    }
    const pairs = [_]struct { []const u8, []const u8 }{
        .{ "cluster", "SLURM_CLUSTER_NAME" },
        .{ "cpu_target", "EESSI_SOFTWARE_SUBDIR_OVERRIDE" },
        .{ "job_id", "SLURM_JOB_ID" },
        .{ "prefix", "EESSI_SITE_SOFTWARE_PREFIX" },
    };
    for (pairs) |pair| {
        const have = objectGet(c, pair[0]);
        if (env(pair[1])) |val| {
            if (have != .string or !std.mem.eql(u8, have.string, val)) {
                const msg = try std.fmt.allocPrint(gpa, "running-{s}", .{pair[0]});
                alive = false;
                doc.deinit();
                return .{ .err = msg };
            }
        } else if (have != .null) {
            const msg = try std.fmt.allocPrint(gpa, "running-{s}", .{pair[0]});
            alive = false;
            doc.deinit();
            return .{ .err = msg };
        }
    }
    const fp = objectGet(c, "footprint_inodes");
    if (asU64(fp) != footprint) {
        const msg = try refuse(gpa, "running-footprint_inodes");
        alive = false;
        doc.deinit();
        return .{ .err = msg };
    }
    const js = objectGet(c, "job_start");
    if (asI64(js) != start and asU64(js) != @as(u64, @intCast(start))) {
        const msg = try refuse(gpa, "running-job_start");
        alive = false;
        doc.deinit();
        return .{ .err = msg };
    }
    const list_v = objectGet(c, "list_path");
    if (list_v != .string or !std.mem.eql(u8, list_v.string, list)) {
        const msg = try refuse(gpa, "running-list_path");
        alive = false;
        doc.deinit();
        return .{ .err = msg };
    }
    alive = false;
    const ctx = doc.value();
    // `validate` does not retain `doc`; keep it alive across the call.
    const checked = try validate(gpa, receipt, ctx, cmdline);
    doc.deinit();
    return checked;
}

fn argvEqual(v: std.json.Value, argv: []const []const u8) bool {
    if (v != .array or v.array.items.len != argv.len) return false;
    for (v.array.items, argv) |item, arg| {
        if (item != .string or !std.mem.eql(u8, item.string, arg)) return false;
    }
    return true;
}

fn lookupEnviron(key: []const u8) ?[]const u8 {
    return zc.env.Env.fromEnvp(std.c.environ).get(key);
}

fn execArgv(gpa: Allocator, argv: []const std.json.Value) Allocator.Error!i32 {
    const zargv = try gpa.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, 0..) |arg, i| {
        const z = try gpa.allocSentinel(u8, arg.string.len, 0);
        @memcpy(z[0..arg.string.len], arg.string);
        zargv[i] = z.ptr;
    }
    const envp = zc.env.Env.fromEnvp(std.c.environ);
    var builder = try zc.env.Builder.fromEnv(gpa, envp);
    defer builder.deinit();
    const child_env = builder.envp() catch {
        eb.logPrint("receipt: exec {s}: invalid environment", .{argv[0].string});
        return 2;
    };
    const rc = linux.execve(zargv[0].?, zargv.ptr, child_env);
    const err = linux.errno(rc);
    const msg = eb.formatErrno(gpa, err) catch {
        eb.logPrint("receipt: exec {s}: errno {d}", .{ argv[0].string, @backingInt(err) });
        return 2;
    };
    defer gpa.free(msg);
    eb.logPrint("receipt: exec {s}: {s}", .{ argv[0].string, msg });
    return 2;
}

/// `exec receipt`: `freeze`, `check`, `verify`, or `check-running`.
/// Status 2 prints `receipt: CODE` on stderr.
///
/// Argument order for `check-running` is
/// `receipt cmdline context list footprint argv...`.
pub fn main(gpa: Allocator, args: []const []const u8) i32 {
    const outcome = dispatch(gpa, args) catch |e| {
        eb.logPrint("receipt: {s}", .{@errorName(e)});
        return 2;
    };
    switch (outcome) {
        .ok => |rc| return rc,
        .err => |code| {
            defer gpa.free(code);
            eb.logPrint("receipt: {s}", .{code});
            return 2;
        },
    }
}

fn dispatch(gpa: Allocator, args: []const []const u8) Allocator.Error!Result(i32) {
    if (args.len >= 1 and std.mem.eql(u8, args[0], "check-running")) {
        if (args.len < 7) return .{ .err = try refuse(gpa, "usage") };
        const footprint = std.fmt.parseInt(u64, args[5], 10) catch return .{ .err = try refuse(gpa, "footprint") };
        const argv = args[6..];
        if (argv.len == 0) return .{ .err = try refuse(gpa, "usage") };
        switch (try validateRunning(gpa, args[1], args[3], args[2], args[4], footprint, argv, lookupEnviron)) {
            .ok => |*doc| {
                var d = doc.*;
                d.deinit();
                return .{ .ok = 0 };
            },
            .err => |e| return .{ .err = e },
        }
    }
    if (args.len == 3 and std.mem.eql(u8, args[0], "freeze")) {
        var doc = switch (try readContext(gpa, args[2])) {
            .ok => |d| d,
            .err => |e| return .{ .err = e },
        };
        defer doc.deinit();
        const digest = switch (try freeze(gpa, args[1], doc.value())) {
            .ok => |h| h,
            .err => |e| return .{ .err = e },
        };
        var line: [65]u8 = undefined;
        @memcpy(line[0..64], &digest);
        line[64] = '\n';
        if (try eb.writeStdoutChecked(gpa, &line)) |msg| {
            gpa.free(msg);
            return .{ .err = try refuse(gpa, "write") };
        }
        return .{ .ok = 0 };
    }
    if (args.len == 4 and std.mem.eql(u8, args[0], "check")) {
        var doc = switch (try readContext(gpa, args[3])) {
            .ok => |d| d,
            .err => |e| return .{ .err = e },
        };
        defer doc.deinit();
        switch (try validate(gpa, args[1], doc.value(), args[2])) {
            .ok => |*out| {
                var d = out.*;
                d.deinit();
                return .{ .ok = 0 };
            },
            .err => |e| return .{ .err = e },
        }
    }
    if (args.len == 4 and std.mem.eql(u8, args[0], "verify")) {
        var doc = switch (try readContext(gpa, args[3])) {
            .ok => |d| d,
            .err => |e| return .{ .err = e },
        };
        defer doc.deinit();
        var sealed = switch (try validate(gpa, args[1], doc.value(), args[2])) {
            .ok => |d| d,
            .err => |e| return .{ .err = e },
        };
        defer sealed.deinit();
        const argv_v = sealed.value().object.get("argv") orelse return .{ .err = try refuse(gpa, "argv") };
        const code = checkArgv(argv_v);
        if (code.len != 0) return .{ .err = try refuse(gpa, code) };
        return .{ .ok = try execArgv(gpa, argv_v.array.items) };
    }
    return .{ .err = try refuse(gpa, "usage") };
}

test "canonical json matches pythons sorted compact ascii form" {
    const gpa = std.testing.allocator;
    const src = "{\"b\":[1,\"é\",\"\u{1f600}\"],\"a\":{\"z\":null,\"y\":true},\"c\":\"q\\\"\\\\\\n\\u0001/\"}";
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, src, .{});
    defer parsed.deinit();
    const got = try canonical(gpa, parsed.value);
    switch (got) {
        .ok => |bytes| {
            defer gpa.free(bytes);
            const expect = "{\"a\":{\"y\":true,\"z\":null},\"b\":[1,\"\\u00e9\",\"\\ud83d\\ude00\"],\"c\":\"q\\\"\\\\\\n\\u0001/\"}\n";
            try std.testing.expectEqualStrings(expect, bytes);
        },
        .err => |e| {
            defer gpa.free(e);
            return error.UnexpectedError;
        },
    }
    var flo = try std.json.parseFromSlice(std.json.Value, gpa, "1.5", .{});
    defer flo.deinit();
    const bad = try canonical(gpa, flo.value);
    switch (bad) {
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expectEqualStrings("float", e);
        },
        .ok => |b| {
            gpa.free(b);
            return error.UnexpectedSuccess;
        },
    }
}

test "a duplicate key is refused" {
    const gpa = std.testing.allocator;
    const a = try loads(gpa, "{\"a\":1,\"a\":2}", "x");
    switch (a) {
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expectEqualStrings("duplicate", e);
        },
        .ok => |p| {
            var d = p;
            d.deinit();
            return error.UnexpectedSuccess;
        },
    }
    const b = try loads(gpa, "{\"a\":{\"b\":1,\"b\":1}}", "x");
    switch (b) {
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expectEqualStrings("duplicate", e);
        },
        .ok => |p| {
            var d = p;
            d.deinit();
            return error.UnexpectedSuccess;
        },
    }
    const c = try loads(gpa, "{", "x");
    switch (c) {
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expectEqualStrings("x", e);
        },
        .ok => |p| {
            var d = p;
            d.deinit();
            return error.UnexpectedSuccess;
        },
    }
    const d = try loads(gpa, "{\"a\":[1,{\"b\":2}]}", "x");
    switch (d) {
        .ok => |p| {
            var doc = p;
            doc.deinit();
        },
        .err => |e| {
            defer gpa.free(e);
            return error.UnexpectedError;
        },
    }
}

test "a path is absolute and already normal" {
    for ([_][]const u8{ "/", "/a", "/a/b", "//a/b" }) |ok| {
        try std.testing.expect(normalAbsolute(ok));
    }
    for ([_][]const u8{ "", "a", "/a/", "/a//b", "/a/./b", "/a/../b", "///a", "/." }) |no| {
        try std.testing.expect(!normalAbsolute(no));
    }
}

fn scratchDir(gpa: Allocator, tag: []const u8) ![]u8 {
    var n: usize = 0;
    while (n < 32) : (n += 1) {
        var rnd: [4]u8 = undefined;
        try randomBytes(&rnd);
        const path = try std.fmt.allocPrint(gpa, "/tmp/eb-{s}-{d}-{x}", .{ tag, linux.getpid(), std.mem.readInt(u32, &rnd, .little) });
        errdefer gpa.free(path);
        var zb: [sys.path_max:0]u8 = undefined;
        if (sys.call(linux.mkdirat, .{ fsx.cwd, (try sys.z(&zb, path)).ptr, @as(linux.mode_t, 0o700) })) |_| {
            const real = try eb.realpathAlloc(gpa, path);
            gpa.free(path);
            return real;
        } else |e| switch (e) {
            error.Exists => {
                gpa.free(path);
                continue;
            },
            else => return e,
        }
    }
    return error.Unexpected;
}

fn writeFile(path: []const u8, bytes: []const u8) !void {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, bytes);
}

fn joinName(gpa: Allocator, dir: []const u8, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, name });
}

test "a fifo leaf or parent refuses without waiting for a writer" {
    const gpa = std.testing.allocator;
    const dir = try scratchDir(gpa, "fifo");
    defer {
        eb.removeTree(gpa, dir);
        gpa.free(dir);
    }
    const fifo = try joinName(gpa, dir, "pipe");
    defer gpa.free(fifo);
    var zb: [sys.path_max:0]u8 = undefined;
    const z = try sys.z(&zb, fifo);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknod(z.ptr, linux.S.IFIFO | 0o600, 0)));
    const hashed = try hashFile(gpa, fifo);
    switch (hashed) {
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expectEqualStrings("type", e);
        },
        .ok => return error.UnexpectedSuccess,
    }
    const child = try joinName(gpa, fifo, "child");
    defer gpa.free(child);
    const nested = try hashFile(gpa, child);
    switch (nested) {
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expectEqualStrings("path", e);
        },
        .ok => return error.UnexpectedSuccess,
    }
}

test "the kernel command line is read to its end whatever its size says" {
    const gpa = std.testing.allocator;
    const proc = try cmdlineDigest(gpa, "/proc/cmdline");
    switch (proc) {
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expectEqualStrings("digest", e);
        },
        .ok => |d| {
            gpa.free(d);
            return error.UnexpectedSuccess;
        },
    }
    const dir = try scratchDir(gpa, "cmd");
    defer {
        eb.removeTree(gpa, dir);
        gpa.free(dir);
    }
    const long = try joinName(gpa, dir, "long");
    defer gpa.free(long);
    const big = try gpa.alloc(u8, max_json + 1);
    defer gpa.free(big);
    @memset(big, 'x');
    try writeFile(long, big);
    const sized = try cmdlineDigest(gpa, long);
    switch (sized) {
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expectEqualStrings("size", e);
        },
        .ok => |d| {
            gpa.free(d);
            return error.UnexpectedSuccess;
        },
    }
    const two = try joinName(gpa, dir, "two");
    defer gpa.free(two);
    const digest = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const text_two = try std.fmt.allocPrint(gpa, "kb.admission={s} kb.admission={s}", .{ digest, digest });
    defer gpa.free(text_two);
    try writeFile(two, text_two);
    const duped = try cmdlineDigest(gpa, two);
    switch (duped) {
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expectEqualStrings("digest", e);
        },
        .ok => |d| {
            gpa.free(d);
            return error.UnexpectedSuccess;
        },
    }
}

fn contextJson(gpa: Allocator, dir: []const u8) ![]u8 {
    const list = try joinName(gpa, dir, "list");
    defer gpa.free(list);
    const src = try joinName(gpa, dir, "src");
    defer gpa.free(src);
    const absent = try joinName(gpa, dir, "absent");
    defer gpa.free(absent);
    try writeFile(list, "x.eb\n");
    try writeFile(src, "source\n");
    return std.fmt.allocPrint(gpa,
        \\{{"argv":["/bin/true","--list=x"],"cluster":"example","cpu_target":"x86_64/intel/icelake","footprint_inodes":120000,"job_id":"29050001","job_start":1762732800,"list_path":"{s}","margin_inodes":100000,"prefix":"/sw/2026","source_paths":["{s}","{s}"],"optional_source_paths":["{s}"],"source_bindings":[]}}
    , .{ list, src, absent, absent });
}

fn testEnv(key: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, key, "SLURM_JOB_START_TIME")) return "1762732800";
    if (std.mem.eql(u8, key, "SLURM_CLUSTER_NAME")) return "example";
    if (std.mem.eql(u8, key, "EESSI_SOFTWARE_SUBDIR_OVERRIDE")) return "x86_64/intel/icelake";
    if (std.mem.eql(u8, key, "SLURM_JOB_ID")) return "29050001";
    if (std.mem.eql(u8, key, "EESSI_SITE_SOFTWARE_PREFIX")) return "/sw/2026";
    return null;
}

test "a frozen receipt validates until an input changes" {
    const gpa = std.testing.allocator;
    const dir = try scratchDir(gpa, "frz");
    defer {
        eb.removeTree(gpa, dir);
        gpa.free(dir);
    }
    const body = try contextJson(gpa, dir);
    defer gpa.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer parsed.deinit();
    const receipt = try joinName(gpa, dir, "receipt.json");
    defer gpa.free(receipt);
    const digest = switch (try freeze(gpa, receipt, parsed.value)) {
        .ok => |h| h,
        .err => |e| {
            std.debug.print("freeze {s}\n", .{e});
            gpa.free(e);
            return error.Freeze;
        },
    };
    const st = try fsx.statAt(fsx.cwd, receipt, false);
    try std.testing.expectEqual(@as(u32, 0o600), st.perm());
    const cmd = try joinName(gpa, dir, "cmdline");
    defer gpa.free(cmd);
    const cmd_text = try std.fmt.allocPrint(gpa, "console=ttyS0 kb.admission={s}\n", .{digest});
    defer gpa.free(cmd_text);
    try writeFile(cmd, cmd_text);
    var doc = switch (try validate(gpa, receipt, parsed.value, cmd)) {
        .ok => |d| d,
        .err => |e| {
            std.debug.print("validate {s}\n", .{e});
            gpa.free(e);
            return error.Validate;
        },
    };
    defer doc.deinit();
    try std.testing.expect(jsonEq(doc.value().object.get("schema").?, .{ .integer = 2 }));
    try std.testing.expect(doc.value().object.get("sources").?.array.items[1].object.get("sha256").? == .null);

    const src = try joinName(gpa, dir, "src");
    defer gpa.free(src);
    try writeFile(src, "changed\n");
    const stale = try validate(gpa, receipt, parsed.value, cmd);
    switch (stale) {
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expectEqualStrings("stale-source", e);
        },
        .ok => |*d| {
            var x = d.*;
            x.deinit();
            return error.UnexpectedSuccess;
        },
    }
}

test "the running phase must be the sealed one" {
    const gpa = std.testing.allocator;
    const dir = try scratchDir(gpa, "run");
    defer {
        eb.removeTree(gpa, dir);
        gpa.free(dir);
    }
    const body = try contextJson(gpa, dir);
    defer gpa.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer parsed.deinit();
    const ctx = try joinName(gpa, dir, "context.json");
    defer gpa.free(ctx);
    try writeFile(ctx, body);
    const receipt = try joinName(gpa, dir, "receipt.json");
    defer gpa.free(receipt);
    const digest = switch (try freeze(gpa, receipt, parsed.value)) {
        .ok => |h| h,
        .err => |e| {
            gpa.free(e);
            return error.Freeze;
        },
    };
    const cmd = try joinName(gpa, dir, "cmdline");
    defer gpa.free(cmd);
    const cmd_text = try std.fmt.allocPrint(gpa, "kb.admission={s}", .{digest});
    defer gpa.free(cmd_text);
    try writeFile(cmd, cmd_text);
    const list = try joinName(gpa, dir, "list");
    defer gpa.free(list);
    const argv = [_][]const u8{ "/bin/true", "--list=x" };
    const ok = try validateRunning(gpa, receipt, ctx, cmd, list, 120000, &argv, testEnv);
    switch (ok) {
        .ok => |*d| {
            var x = d.*;
            x.deinit();
        },
        .err => |e| {
            std.debug.print("running {s}\n", .{e});
            gpa.free(e);
            return error.Running;
        },
    }
    const short = [_][]const u8{"/bin/true"};
    const bad_argv = try validateRunning(gpa, receipt, ctx, cmd, list, 120000, &short, testEnv);
    switch (bad_argv) {
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expectEqualStrings("running-argv", e);
        },
        .ok => |*d| {
            var x = d.*;
            x.deinit();
            return error.UnexpectedSuccess;
        },
    }
    const bad_fp = try validateRunning(gpa, receipt, ctx, cmd, list, 1, &argv, testEnv);
    switch (bad_fp) {
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expectEqualStrings("running-footprint_inodes", e);
        },
        .ok => |*d| {
            var x = d.*;
            x.deinit();
            return error.UnexpectedSuccess;
        },
    }
}

test "a receipt that is not canonical or private is refused" {
    const gpa = std.testing.allocator;
    const dir = try scratchDir(gpa, "can");
    defer {
        eb.removeTree(gpa, dir);
        gpa.free(dir);
    }
    const body = try contextJson(gpa, dir);
    defer gpa.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer parsed.deinit();
    const receipt = try joinName(gpa, dir, "receipt.json");
    defer gpa.free(receipt);
    const digest = switch (try freeze(gpa, receipt, parsed.value)) {
        .ok => |h| h,
        .err => |e| {
            gpa.free(e);
            return error.Freeze;
        },
    };
    const data = switch (try readRegular(gpa, receipt, max_json, true)) {
        .ok => |b| b,
        .err => |e| {
            gpa.free(e);
            return error.Read;
        },
    };
    defer gpa.free(data);
    try std.testing.expectEqualStrings(&digest, &sha256Hex(data));
    var spaced = try gpa.dupe(u8, data);
    defer gpa.free(spaced);
    if (std.mem.indexOfScalar(u8, spaced, ',')) |at| {
        const bigger = try gpa.alloc(u8, spaced.len + 1);
        @memcpy(bigger[0..at], spaced[0..at]);
        bigger[at] = ',';
        bigger[at + 1] = ' ';
        @memcpy(bigger[at + 2 ..], spaced[at + 1 ..]);
        gpa.free(spaced);
        spaced = bigger;
    }
    const parsed_bad = try parseReceipt(gpa, spaced);
    switch (parsed_bad) {
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expectEqualStrings("canonical", e);
        },
        .ok => |p| {
            var d = p;
            d.deinit();
            return error.UnexpectedSuccess;
        },
    }
    var zb: [sys.path_max:0]u8 = undefined;
    const z = try sys.z(&zb, receipt);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(z.ptr, 0o644)));
    const mode = try readRegular(gpa, receipt, max_json, true);
    switch (mode) {
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expectEqualStrings("mode", e);
        },
        .ok => |b| {
            gpa.free(b);
            return error.UnexpectedSuccess;
        },
    }
    const link = try joinName(gpa, dir, "link.json");
    defer gpa.free(link);
    var lz: [sys.path_max:0]u8 = undefined;
    var tz: [sys.path_max:0]u8 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlink((try sys.z(&tz, receipt)).ptr, (try sys.z(&lz, link)).ptr)));
    const linked = try readRegular(gpa, link, max_json, false);
    switch (linked) {
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expectEqualStrings("symlink", e);
        },
        .ok => |b| {
            gpa.free(b);
            return error.UnexpectedSuccess;
        },
    }
}
