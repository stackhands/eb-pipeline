//! `check --built-sources`: a source tarball rebuilt from `HEAD` and compared
//! with the committed tarball and with the SHA-256 each recipe declares.
//!
//! The archive is a property of the content only. `headTree` reads
//! `git archive --format=tar`. `archive` then writes GNU tar (magic
//! `ustar  \0`), mode 0644 or 0755, directories 0755, uid/gid 0, empty
//! uname/gname, one mtime, members sorted by name within each directory,
//! padded to 10240-byte records. Those are the bytes
//! `tar --format=gnu --sort=name --owner=0 --group=0 --numeric-owner --mtime=@T`
//! writes. There is no gzip step: `built_source.rs` hashes this tar directly.
//!
//! Port of `src/built_source.rs`.

const std = @import("std");
const zc = @import("zig_common");
const eb = @import("eb_common");
const list_mod = @import("list");
const schema = @import("schema.zig");

const Allocator = std.mem.Allocator;
const fsx = zc.fsx;
const sys = zc.sys;

const block: usize = 512;
const record: usize = 10240;

pub const HeaderResult = union(enum) {
    ok: [block]u8,
    err: []u8,
};

pub const Tree = struct {
    files: std.StringHashMapUnmanaged(Body) = .empty,
    dirs: std.StringHashMapUnmanaged(void) = .empty,

    pub const Body = struct {
        exec: bool,
        bytes: []u8,
    };

    pub fn deinit(self: *Tree, gpa: Allocator) void {
        var fit = self.files.iterator();
        while (fit.next()) |e| {
            gpa.free(e.key_ptr.*);
            gpa.free(e.value_ptr.bytes);
        }
        self.files.deinit(gpa);
        var dit = self.dirs.iterator();
        while (dit.next()) |e| gpa.free(e.key_ptr.*);
        self.dirs.deinit(gpa);
        self.* = .{};
    }

    pub fn addFile(self: *Tree, gpa: Allocator, path: []const u8, exec: bool, bytes: []const u8) Allocator.Error!void {
        const key = try gpa.dupe(u8, path);
        const body = try gpa.dupe(u8, bytes);
        const slot = self.files.getOrPut(gpa, key) catch |e| {
            gpa.free(key);
            gpa.free(body);
            return e;
        };
        if (slot.found_existing) {
            gpa.free(key);
            gpa.free(slot.value_ptr.bytes);
        }
        slot.value_ptr.* = .{ .exec = exec, .bytes = body };
    }

    pub fn addDir(self: *Tree, gpa: Allocator, path: []const u8) Allocator.Error!void {
        const key = try gpa.dupe(u8, path);
        const slot = self.dirs.getOrPut(gpa, key) catch |e| {
            gpa.free(key);
            return e;
        };
        if (slot.found_existing) gpa.free(key);
    }
};

pub const Declared = struct {
    recipes: [][]u8,
    digests: [][]u8,

    pub fn deinit(self: *Declared, gpa: Allocator) void {
        for (self.recipes) |s| gpa.free(s);
        gpa.free(self.recipes);
        for (self.digests) |s| gpa.free(s);
        gpa.free(self.digests);
        self.recipes = &.{};
        self.digests = &.{};
    }
};

pub const Outcome = struct {
    digest: []u8,
    problems: [][]u8,
    notes: [][]u8,

    pub fn deinit(self: *Outcome, gpa: Allocator) void {
        gpa.free(self.digest);
        for (self.problems) |s| gpa.free(s);
        gpa.free(self.problems);
        for (self.notes) |s| gpa.free(s);
        gpa.free(self.notes);
        self.* = .{ .digest = &.{}, .problems = &.{}, .notes = &.{} };
    }
};

pub const BytesResult = union(enum) {
    ok: []u8,
    err: []u8,
};

pub const TreeResult = union(enum) {
    ok: Tree,
    err: []u8,
};

pub const DeclaredResult = union(enum) {
    ok: Declared,
    err: []u8,
};

pub const RunResult = union(enum) {
    ok: Outcome,
    err: []u8,
};

fn writePaddedOctal(dst: []u8, value: u64) bool {
    if (dst.len == 0) return false;
    const digits = dst.len - 1;
    var v = value;
    var i: usize = digits;
    while (i > 0) {
        i -= 1;
        dst[i] = '0' + @as(u8, @intCast(v & 7));
        v >>= 3;
    }
    dst[digits] = 0;
    return v == 0;
}

fn repoRelOk(rel: []const u8) bool {
    if (rel.len == 0 or rel[0] == '/' or std.mem.indexOfScalar(u8, rel, 0) != null) return false;
    var any = false;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
        any = true;
    }
    return any;
}

fn tarMemberSafe(name: []const u8) bool {
    if (name.len == 0 or name[0] == '/' or name[0] == '\\') return false;
    if (std.mem.indexOfScalar(u8, name, 0) != null) return false;
    var start: usize = 0;
    var i: usize = 0;
    var saw = false;
    while (i <= name.len) : (i += 1) {
        if (i != name.len and name[i] != '/') continue;
        const seg = name[start..i];
        if (seg.len == 0) {
            if (i != name.len or !saw) return false;
        } else if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            return false;
        } else saw = true;
        if (i == name.len) break;
        start = i + 1;
    }
    return saw;
}

/// One GNU tar header block. Names longer than 99 bytes are refused: the
/// Rust writer does not emit a GNU long-name entry.
pub fn header(gpa: Allocator, name: []const u8, mode: u32, size: u64, mtime: u64, kind: u8) Allocator.Error!HeaderResult {
    if (!tarMemberSafe(name)) {
        return .{ .err = try std.fmt.allocPrint(gpa, "`{s}` is not a safe archive member name", .{name}) };
    }
    if (name.len > 99) {
        return .{ .err = try std.fmt.allocPrint(gpa, "`{s}`: longer than 99 bytes, which needs a GNU long-name entry", .{name}) };
    }
    var h: [block]u8 = @splat(0);
    @memcpy(h[0..name.len], name);
    if (!writePaddedOctal(h[100..108], mode)) {
        return .{ .err = try gpa.dupe(u8, "mode does not fit a tar header") };
    }
    @memcpy(h[108..116], "0000000\x00");
    @memcpy(h[116..124], "0000000\x00");
    if (!writePaddedOctal(h[124..136], size)) {
        return .{ .err = try gpa.dupe(u8, "size does not fit a tar header") };
    }
    if (!writePaddedOctal(h[136..148], mtime)) {
        return .{ .err = try gpa.dupe(u8, "mtime does not fit a tar header") };
    }
    @memset(h[148..156], ' ');
    h[156] = kind;
    @memcpy(h[257..265], "ustar  \x00");
    var sum: u32 = 0;
    for (h) |b| sum += b;
    var digits: [6]u8 = undefined;
    var v: u32 = sum;
    var i: usize = 6;
    while (i > 0) {
        i -= 1;
        digits[i] = '0' + @as(u8, @intCast(v & 7));
        v >>= 3;
    }
    if (v != 0) return .{ .err = try gpa.dupe(u8, "checksum does not fit a tar header") };
    @memcpy(h[148..154], &digits);
    h[154] = 0;
    h[155] = ' ';
    return .{ .ok = h };
}

fn sortStrings(slice: [][]u8) void {
    std.mem.sort([]u8, slice, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
}

fn considerChild(
    gpa: Allocator,
    list: *std.ArrayList([]u8),
    seen: *std.StringHashMapUnmanaged(void),
    key: []const u8,
    under: ?[]const u8,
) Allocator.Error!void {
    const rest = if (under) |u| blk: {
        if (!std.mem.startsWith(u8, key, u)) return;
        break :blk key[u.len..];
    } else key;
    if (rest.len == 0) return;
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const comp = rest[0..slash];
    if (comp.len == 0 or seen.contains(comp)) return;
    const d = try gpa.dupe(u8, comp);
    list.append(gpa, d) catch |e| {
        gpa.free(d);
        return e;
    };
    seen.put(gpa, d, {}) catch |e| return e;
}

fn childrenOf(gpa: Allocator, tree: *const Tree, rel: []const u8) Allocator.Error![][]u8 {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |s| gpa.free(s);
        list.deinit(gpa);
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    const under = if (rel.len == 0) null else try std.fmt.allocPrint(gpa, "{s}/", .{rel});
    defer if (under) |u| gpa.free(u);

    var fit = tree.files.iterator();
    while (fit.next()) |e| try considerChild(gpa, &list, &seen, e.key_ptr.*, under);
    var dit = tree.dirs.iterator();
    while (dit.next()) |e| try considerChild(gpa, &list, &seen, e.key_ptr.*, under);
    sortStrings(list.items);
    return try list.toOwnedSlice(gpa);
}

fn appendHeader(gpa: Allocator, out: *std.ArrayList(u8), name: []const u8, mode: u32, size: u64, mtime: u64, kind: u8) Allocator.Error!?[]u8 {
    switch (try header(gpa, name, mode, size, mtime, kind)) {
        .ok => |h| {
            try out.appendSlice(gpa, &h);
            return null;
        },
        .err => |e| return e,
    }
}

fn padTo(out: *std.ArrayList(u8), gpa: Allocator, new_len: usize) Allocator.Error!void {
    if (out.items.len >= new_len) return;
    try out.appendNTimes(gpa, 0, new_len - out.items.len);
}

fn writeMembers(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    tree: *const Tree,
    prefix: []const u8,
    rel: []const u8,
    mtime: u64,
) Allocator.Error!?[]u8 {
    const kids = try childrenOf(gpa, tree, rel);
    defer {
        for (kids) |k| gpa.free(k);
        gpa.free(kids);
    }
    for (kids) |child| {
        const path = if (rel.len == 0)
            try gpa.dupe(u8, child)
        else
            try std.fmt.allocPrint(gpa, "{s}/{s}", .{ rel, child });
        defer gpa.free(path);
        if (tree.files.get(path)) |body| {
            const name = try std.fmt.allocPrint(gpa, "{s}{s}", .{ prefix, path });
            defer gpa.free(name);
            const mode: u32 = if (body.exec) 0o755 else 0o644;
            if (try appendHeader(gpa, out, name, mode, body.bytes.len, mtime, '0')) |e| return e;
            try out.appendSlice(gpa, body.bytes);
            try padTo(out, gpa, std.mem.alignForward(usize, out.items.len, block));
        } else {
            const name = try std.fmt.allocPrint(gpa, "{s}{s}/", .{ prefix, path });
            defer gpa.free(name);
            if (try appendHeader(gpa, out, name, 0o755, 0, mtime, '5')) |e| return e;
            if (try writeMembers(gpa, out, tree, prefix, path, mtime)) |e| return e;
        }
    }
    return null;
}

/// The archive of `tree` under the top directory `top`.
pub fn archive(gpa: Allocator, top: []const u8, mtime: u64, tree: *const Tree) Allocator.Error!BytesResult {
    var out: std.ArrayList(u8) = .empty;
    const top_name = try std.fmt.allocPrint(gpa, "{s}/", .{top});
    defer gpa.free(top_name);
    if (try appendHeader(gpa, &out, top_name, 0o755, 0, mtime, '5')) |e| {
        out.deinit(gpa);
        return .{ .err = e };
    }
    const prefix = top_name;
    if (try writeMembers(gpa, &out, tree, prefix, "", mtime)) |e| {
        out.deinit(gpa);
        return .{ .err = e };
    }
    try out.appendNTimes(gpa, 0, 2 * block);
    const rem = out.items.len % record;
    const padded = if (rem == 0) out.items.len else out.items.len + (record - rem);
    try padTo(&out, gpa, padded);
    return .{ .ok = try out.toOwnedSlice(gpa) };
}

fn cstr(buf: []const u8) []const u8 {
    const n = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
    return buf[0..n];
}

fn parseOctal(field: []const u8) ?u64 {
    const cut = std.mem.indexOfScalar(u8, field, 0) orelse field.len;
    const text = list_mod.trimUnicode(field[0..cut]);
    if (text.len == 0) return null;
    return std.fmt.parseInt(u64, text, 8) catch null;
}

fn parseNum(field: []const u8) ?u64 {
    if (field.len == 0) return null;
    if (field[0] & 0x80 != 0) {
        var dst: u64 = 0;
        var skip: usize = 1;
        if (field.len == 8) {
            dst = field[0] ^ 0x80;
        } else if (field.len > 8) {
            skip = field.len - 8;
        }
        for (field[skip..]) |byte| {
            dst = (dst << 8) | byte;
        }
        return dst;
    }
    return parseOctal(field);
}

fn checksumOk(h: *const [block]u8) bool {
    const want = parseNum(h[148..156]) orelse return false;
    var sum: u64 = 8 * 32;
    for (h[0..148]) |b| sum += b;
    for (h[156..]) |b| sum += b;
    if (sum == want) return true;
    var signed: i64 = 8 * 32;
    for (h[0..148]) |b| signed += @as(i8, @bitCast(b));
    for (h[156..]) |b| signed += @as(i8, @bitCast(b));
    return signed == @as(i64, @intCast(want));
}

fn headerPath(gpa: Allocator, h: *const [block]u8) Allocator.Error![]u8 {
    const name = cstr(h[0..100]);
    if (std.mem.eql(u8, h[257..263], "ustar\x00") and std.mem.eql(u8, h[263..265], "00")) {
        const pfx = cstr(h[345..500]);
        if (pfx.len != 0) return std.fmt.allocPrint(gpa, "{s}/{s}", .{ pfx, name });
    }
    return gpa.dupe(u8, name);
}

fn entryTypeName(gpa: Allocator, kind: u8) Allocator.Error![]u8 {
    const known: ?[]const u8 = switch (kind) {
        0, '0' => "Regular",
        '1' => "Link",
        '2' => "Symlink",
        '3' => "Char",
        '4' => "Block",
        '5' => "Directory",
        '6' => "Fifo",
        '7' => "Continuous",
        'x' => "XHeader",
        'g' => "XGlobalHeader",
        'L' => "GNULongName",
        'K' => "GNULongLink",
        'S' => "GNUSparse",
        else => null,
    };
    if (known) |n| return gpa.dupe(u8, n);
    return std.fmt.allocPrint(gpa, "__Nonexhaustive({d})", .{kind});
}

fn paxField(data: []const u8, key: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < data.len) {
        var j = i;
        while (j < data.len and data[j] >= '0' and data[j] <= '9') j += 1;
        if (j == i or j >= data.len or data[j] != ' ') return null;
        const len = std.fmt.parseInt(usize, data[i..j], 10) catch return null;
        if (len < 4 or i + len > data.len) return null;
        const body = data[j + 1 .. i + len];
        if (std.mem.startsWith(u8, body, key) and body.len > key.len and body[key.len] == '=') {
            var val = body[key.len + 1 ..];
            if (val.len > 0 and val[val.len - 1] == '\n') val = val[0 .. val.len - 1];
            return val;
        }
        i += len;
    }
    return null;
}

fn gitArchiveError(gpa: Allocator, msg: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(gpa, "git archive output: {s}", .{msg});
}

fn ingestArchive(gpa: Allocator, bytes: []const u8, dir: []const u8) Allocator.Error!TreeResult {
    var tree: Tree = .{};
    const trimmed = std.mem.trimEnd(u8, dir, "/");
    const base = try std.fmt.allocPrint(gpa, "{s}/", .{trimmed});
    defer gpa.free(base);

    var gnu_name: ?[]u8 = null;
    var gnu_link = false;
    var pax: ?[]u8 = null;
    defer if (gnu_name) |n| gpa.free(n);
    defer if (pax) |p| gpa.free(p);

    var off: usize = 0;
    while (true) {
        if (off == bytes.len) {
            if (gnu_name != null or gnu_link or pax != null) {
                tree.deinit(gpa);
                return .{ .err = try gitArchiveError(gpa, "members found describing a future member but no future member found") };
            }
            break;
        }
        if (off + block > bytes.len) {
            tree.deinit(gpa);
            return .{ .err = try gitArchiveError(gpa, "failed to read entire block") };
        }
        var hdr: [block]u8 = undefined;
        @memcpy(&hdr, bytes[off..][0..block]);
        if (std.mem.allEqual(u8, &hdr, 0)) {
            if (gnu_name != null or gnu_link or pax != null) {
                tree.deinit(gpa);
                return .{ .err = try gitArchiveError(gpa, "members found describing a future member but no future member found") };
            }
            break;
        }
        if (!checksumOk(&hdr)) {
            tree.deinit(gpa);
            return .{ .err = try gitArchiveError(gpa, "archive header checksum mismatch") };
        }
        const kind = hdr[156];
        var size = parseNum(hdr[124..136]) orelse {
            tree.deinit(gpa);
            return .{ .err = try gitArchiveError(gpa, "numeric field was not a number") };
        };
        const is_ext = kind == 'L' or kind == 'K' or kind == 'x' or kind == 'g';
        if (!is_ext) if (pax) |p| if (paxField(p, "size")) |text| {
            size = std.fmt.parseInt(u64, text, 10) catch size;
        };
        const size_usize: usize = std.math.cast(usize, size) orelse {
            tree.deinit(gpa);
            return .{ .err = try gitArchiveError(gpa, "failed to read entire block") };
        };
        const padded = std.mem.alignForward(usize, size_usize, block);
        if (off + block + size_usize > bytes.len or off + block + padded > bytes.len) {
            tree.deinit(gpa);
            return .{ .err = try gitArchiveError(gpa, "failed to read entire block") };
        }
        const data = bytes[off + block .. off + block + size_usize];
        off += block + padded;

        if (kind == 'L') {
            if (gnu_name != null) {
                tree.deinit(gpa);
                return .{ .err = try gitArchiveError(gpa, "two long name entries describing the same member") };
            }
            const n = if (data.len > 0 and data[data.len - 1] == 0) data.len - 1 else data.len;
            gnu_name = try gpa.dupe(u8, data[0..n]);
            continue;
        }
        if (kind == 'K') {
            if (gnu_link) {
                tree.deinit(gpa);
                return .{ .err = try gitArchiveError(gpa, "two long name entries describing the same member") };
            }
            gnu_link = true;
            continue;
        }
        if (kind == 'x') {
            if (pax != null) {
                tree.deinit(gpa);
                return .{ .err = try gitArchiveError(gpa, "two pax extensions entries describing the same member") };
            }
            pax = try gpa.dupe(u8, data);
            continue;
        }

        const path = if (gnu_name) |n| blk: {
            const copy = try gpa.dupe(u8, n);
            gpa.free(n);
            gnu_name = null;
            break :blk copy;
        } else if (pax) |p| blk: {
            if (paxField(p, "path")) |v| {
                const copy = try gpa.dupe(u8, v);
                gpa.free(p);
                pax = null;
                gnu_link = false;
                break :blk copy;
            }
            gpa.free(p);
            pax = null;
            break :blk try headerPath(gpa, &hdr);
        } else try headerPath(gpa, &hdr);
        gnu_link = false;
        defer gpa.free(path);

        const lossy = path;
        if (!(kind == 0 or kind == '0' or kind == '5')) {
            const ty = try entryTypeName(gpa, kind);
            defer gpa.free(ty);
            const msg = try std.fmt.allocPrint(gpa, "{s}: a {s} entry, which the archive cannot hold", .{ lossy, ty });
            tree.deinit(gpa);
            return .{ .err = msg };
        }
        if (!std.mem.startsWith(u8, path, base)) continue;
        var rel = path[base.len..];
        while (rel.len > 0 and rel[rel.len - 1] == '/') rel = rel[0 .. rel.len - 1];
        if (rel.len == 0) continue;
        if (kind == '5') {
            try tree.addDir(gpa, rel);
        } else {
            const mode = parseOctal(hdr[100..108]) orelse 0;
            const exec = (mode & 0o111) != 0;
            try tree.addFile(gpa, rel, exec, data);
        }
    }
    return .{ .ok = tree };
}

const Resolved = struct { path: []const u8, owned: ?[]u8 };

fn resolveExe(gpa: Allocator, exe: []const u8, envp: zc.proc.Envp) Allocator.Error!?Resolved {
    if (exe.len > 0 and exe[0] == '/') return .{ .path = exe, .owned = null };
    const env = zc.env.Env.fromEnvp(envp);
    const found = try zc.proc.resolveExecutable(gpa, exe, env.get("PATH"));
    return if (found) |p| .{ .path = p, .owned = p } else null;
}

fn archiveEnv(gpa: Allocator, base: zc.proc.Envp) (Allocator.Error || error{InvalidArgument})!zc.env.Builder {
    var b = try zc.env.Builder.fromEnv(gpa, zc.env.Env.fromEnvp(base));
    errdefer b.deinit();
    try b.set("GIT_CONFIG_NOSYSTEM", "1");
    try b.set("GIT_CONFIG_GLOBAL", "/dev/null");
    try b.set("GIT_TERMINAL_PROMPT", "0");
    try b.set("LC_ALL", "C");
    try b.set("GIT_NO_REPLACE_OBJECTS", "1");
    const drop = [_][]const u8{
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_INDEX_FILE",
        "GIT_COMMON_DIR",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_EXEC_PATH",
        "GIT_CONFIG_COUNT",
        "GIT_CONFIG_PARAMETERS",
        "GIT_CONFIG_SYSTEM",
        "GIT_NAMESPACE",
        "GIT_REPLACE_REF_BASE",
    };
    for (drop) |n| b.unset(n);
    return b;
}

fn osDetail(gpa: Allocator, err: anyerror) Allocator.Error![]u8 {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (sys.asError(err)) |se| return eb.formatOsError(gpa, errSe(se));
    return gpa.dupe(u8, @errorName(err));
}

fn errSe(se: sys.Error) sys.Error {
    return se;
}

/// The tree `dir` of `repo`'s `HEAD`, read from `git archive`.
pub fn headTree(gpa: Allocator, git: []const u8, repo: []const u8, dir: []const u8, envp: zc.proc.Envp) (Allocator.Error)!TreeResult {
    const argv = [_][]const u8{ git, "--no-replace-objects", "-C", repo, "-c", "tar.umask=0022", "archive", "--format=tar", "HEAD", "--", dir };
    const resolved = (try resolveExe(gpa, git, envp)) orelse {
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot start {s}: No such file or directory (os error 2)", .{git}) };
    };
    defer if (resolved.owned) |p| gpa.free(p);
    var env_b = archiveEnv(gpa, envp) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .err = try std.fmt.allocPrint(gpa, "cannot start {s}: {s}", .{ git, @errorName(e) }) },
    };
    defer env_b.deinit();
    const child_env = env_b.envp() catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .err = try std.fmt.allocPrint(gpa, "cannot start {s}: {s}", .{ git, @errorName(e) }) },
    };
    const ran = zc.proc.run(gpa, resolved.path, &argv, child_env, .{
        .stdin = null,
        .stdout_limit = 1 << 30,
        .stderr_limit = 8 << 20,
        .timeout_ms = null,
        .new_session = true,
        .exec_error = true,
    }) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        const detail = try osDetail(gpa, e);
        defer gpa.free(detail);
        const prefix: []const u8 = if (e == error.StreamTooLong) "cannot read git archive" else "cannot start";
        if (e == error.StreamTooLong) {
            return .{ .err = try std.fmt.allocPrint(gpa, "cannot read git archive: {s}", .{detail}) };
        }
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} {s}: {s}", .{ prefix, git, detail }) };
    };
    defer ran.deinit(gpa);
    switch (ran.term) {
        .exited => |c| if (c != 0) {
            const err_txt = try lossyTrim(gpa, ran.stderr);
            defer gpa.free(err_txt);
            return .{ .err = try std.fmt.allocPrint(gpa, "git archive HEAD {s} in {s}: {s}", .{ dir, repo, err_txt }) };
        },
        .signaled => {
            const err_txt = try lossyTrim(gpa, ran.stderr);
            defer gpa.free(err_txt);
            return .{ .err = try std.fmt.allocPrint(gpa, "git archive HEAD {s} in {s}: {s}", .{ dir, repo, err_txt }) };
        },
    }
    var tree = switch (try ingestArchive(gpa, ran.stdout, dir)) {
        .ok => |t| t,
        .err => |e| return .{ .err = e },
    };
    if (tree.files.count() == 0) {
        tree.deinit(gpa);
        return .{ .err = try std.fmt.allocPrint(gpa, "{s} is not in HEAD of {s}, so there is nothing to archive", .{ dir, repo }) };
    }
    return .{ .ok = tree };
}

fn lossyTrim(gpa: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return gpa.dupe(u8, list_mod.trimUnicode(bytes));
    return gpa.dupe(u8, "");
}

fn rustExtension(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "..") or name.len < 2) return null;
    const dot = std.mem.lastIndexOfScalar(u8, name[1..], '.') orelse return null;
    return name[dot + 2 ..];
}

fn isLowerHex(c: u8) bool {
    return std.ascii.isDigit(c) or (c >= 'a' and c <= 'f');
}

fn firstHex(s: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const q = s[i];
        if (q != '\'' and q != '"') continue;
        if (i + 65 >= s.len) continue;
        if (s[i + 65] != q) continue;
        const w = s[i + 1 .. i + 65];
        var ok = true;
        for (w) |c| if (!isLowerHex(c)) {
            ok = false;
            break;
        };
        if (ok) return w;
    }
    return null;
}

fn rustLines(text: []const u8, i: *usize) ?[]const u8 {
    if (i.* >= text.len) return null;
    const start = i.*;
    const nl = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
    var end = nl;
    if (end > start and text[end - 1] == '\r') end -= 1;
    i.* = if (nl < text.len) nl + 1 else text.len;
    return text[start..end];
}

fn ioPrefix(gpa: Allocator, path: []const u8, err: anyerror) Allocator.Error![]u8 {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (err == error.InvalidUtf8) return std.fmt.allocPrint(gpa, "{s}: stream did not contain valid UTF-8", .{path});
    if (err == error.StreamTooLong) return std.fmt.allocPrint(gpa, "{s}: stream too long", .{path});
    const raw = if (sys.asError(err)) |se| try eb.formatOsError(gpa, se) else try gpa.dupe(u8, @errorName(err));
    defer gpa.free(raw);
    return std.fmt.allocPrint(gpa, "{s}: {s}", .{ path, raw });
}

fn nameKeyAt(line: []const u8, name: []const u8) ?usize {
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const q = line[i];
        if (q != '\'' and q != '"') continue;
        if (i + 1 + name.len >= line.len or line[i + 1 + name.len] != q) continue;
        if (!std.mem.eql(u8, line[i + 1 .. i + 1 + name.len], name)) continue;
        return i;
    }
    return null;
}

fn digestOnLine(line: []const u8, name: []const u8) ?[64]u8 {
    const at = nameKeyAt(line, name) orelse return null;
    var j = at + name.len + 2;
    while (j < line.len and (line[j] == ' ' or line[j] == '\t')) j += 1;
    if (j >= line.len or line[j] != ':') return null;
    j += 1;
    if (firstHex(line[j..])) |hex| return hex64(hex);
    return hex64(line[j..]);
}

fn listBody(text: []const u8, key: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i + key.len <= text.len) : (i += 1) {
        if (!std.mem.eql(u8, text[i..][0..key.len], key)) continue;
        if (i > 0 and (std.ascii.isAlphanumeric(text[i - 1]) or text[i - 1] == '_')) continue;
        var j = i + key.len;
        while (j < text.len and (text[j] == ' ' or text[j] == '\t')) j += 1;
        if (j >= text.len or text[j] != '=') continue;
        j += 1;
        while (j < text.len and (text[j] == ' ' or text[j] == '\t' or text[j] == '\n' or text[j] == '\r')) j += 1;
        if (j >= text.len or text[j] != '[') continue;
        var depth: usize = 1;
        var k = j + 1;
        while (k < text.len and depth > 0) : (k += 1) {
            if (text[k] == '[') depth += 1 else if (text[k] == ']') depth -= 1;
        }
        if (depth != 0) return null;
        return text[j + 1 .. k - 1];
    }
    return null;
}

fn nextPyString(s: []const u8, i: *usize) ?[]const u8 {
    while (i.* < s.len) {
        const q = s[i.*];
        if (q != '\'' and q != '"') {
            i.* += 1;
            continue;
        }
        var j = i.* + 1;
        while (j < s.len and s[j] != q) {
            if (s[j] == '\\' and j + 1 < s.len) {
                j += 2;
                continue;
            }
            j += 1;
        }
        if (j >= s.len) return null;
        const v = s[i.* + 1 .. j];
        i.* = j + 1;
        return v;
    }
    return null;
}

fn quotesName(text: []const u8, name: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const q = text[i];
        if (q != '\'' and q != '"') continue;
        if (i + 1 + name.len >= text.len) continue;
        if (text[i + 1 + name.len] != q) continue;
        if (std.mem.eql(u8, text[i + 1 .. i + 1 + name.len], name)) return true;
    }
    return false;
}

fn hex64(s: []const u8) ?[64]u8 {
    const t = std.mem.trim(u8, s, " \t\r");
    if (t.len != 64) return null;
    var out: [64]u8 = undefined;
    for (t, 0..) |c, n| {
        if (std.ascii.isDigit(c) or (c >= 'a' and c <= 'f')) {
            out[n] = c;
        } else if (c >= 'A' and c <= 'F') {
            out[n] = c - 'A' + 'a';
        } else return null;
    }
    return out;
}

fn rememberDigest(
    gpa: Allocator,
    digests: *std.ArrayList([]u8),
    seen: *std.StringHashMapUnmanaged(void),
    hex: []const u8,
) Allocator.Error!void {
    if (hex.len != 64) return;
    if (seen.contains(hex)) return;
    const owned = try gpa.dupe(u8, hex);
    digests.append(gpa, owned) catch |e| {
        gpa.free(owned);
        return e;
    };
    seen.put(gpa, owned, {}) catch |e| return e;
}

/// The SHA-256 values the recipes in `dir` declare for the file `name`.
pub fn declared(gpa: Allocator, dir: []const u8, name: []const u8) (Allocator.Error)!DeclaredResult {
    const names = eb.listDirNames(gpa, dir) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return .{ .err = try ioPrefix(gpa, dir, e) };
    };
    defer {
        for (names) |n| gpa.free(n);
        gpa.free(names);
    }
    sortStrings(names);

    var recipes: std.ArrayList([]u8) = .empty;
    errdefer {
        for (recipes.items) |s| gpa.free(s);
        recipes.deinit(gpa);
    }
    var digests: std.ArrayList([]u8) = .empty;
    errdefer {
        for (digests.items) |s| gpa.free(s);
        digests.deinit(gpa);
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);

    for (names) |n| {
        if (rustExtension(n) == null or !std.mem.eql(u8, rustExtension(n).?, "eb")) continue;
        const path = try std.fs.path.join(gpa, &.{ dir, n });
        defer gpa.free(path);
        const opened = fsx.openRegular(fsx.cwd, path, false) catch |e| {
            if (e == error.NotFound) continue;
            const msg = try ioPrefix(gpa, path, e);
            for (recipes.items) |s| gpa.free(s);
            recipes.deinit(gpa);
            for (digests.items) |s| gpa.free(s);
            digests.deinit(gpa);
            return .{ .err = msg };
        };
        defer zc.sys.close(opened.fd);
        if (!opened.stat.isReg()) continue;
        const bytes = fsx.readAll(gpa, opened.fd, 1 << 30) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            const msg = try ioPrefix(gpa, path, e);
            for (recipes.items) |s| gpa.free(s);
            recipes.deinit(gpa);
            for (digests.items) |s| gpa.free(s);
            digests.deinit(gpa);
            return .{ .err = msg };
        };
        defer gpa.free(bytes);
        if (!std.unicode.utf8ValidateSlice(bytes)) {
            const msg = try std.fmt.allocPrint(gpa, "{s}: stream did not contain valid UTF-8", .{path});
            for (recipes.items) |s| gpa.free(s);
            recipes.deinit(gpa);
            for (digests.items) |s| gpa.free(s);
            digests.deinit(gpa);
            return .{ .err = msg };
        }
        const text = bytes;
        if (!quotesName(text, name)) continue;
        try recipes.append(gpa, try gpa.dupe(u8, n));
        var li: usize = 0;
        var lines_buf: std.ArrayList([]const u8) = .empty;
        defer lines_buf.deinit(gpa);
        while (rustLines(text, &li)) |line| {
            try lines_buf.append(gpa, line);
        }
        for (lines_buf.items, 0..) |line, line_i| {
            if (digestOnLine(line, name)) |h| {
                try rememberDigest(gpa, &digests, &seen, &h);
                continue;
            }
            if (nameKeyAt(line, name) != null) {
                const next = if (line_i + 1 < lines_buf.items.len) lines_buf.items[line_i + 1] else "";
                if (firstHex(next)) |hex| {
                    if (hex64(hex)) |h| try rememberDigest(gpa, &digests, &seen, &h);
                }
            }
        }
        if (listBody(text, "sources")) |src_body| {
            if (listBody(text, "checksums")) |sum_body| {
                var si: usize = 0;
                var ci: usize = 0;
                while (nextPyString(src_body, &si)) |src| {
                    const sum = nextPyString(sum_body, &ci) orelse break;
                    if (!std.mem.eql(u8, src, name)) continue;
                    if (hex64(sum)) |h| try rememberDigest(gpa, &digests, &seen, &h);
                }
            }
        }
    }
    sortStrings(digests.items);
    return .{ .ok = .{
        .recipes = try recipes.toOwnedSlice(gpa),
        .digests = try digests.toOwnedSlice(gpa),
    } };
}

fn push(gpa: Allocator, list: *std.ArrayList([]u8), text: []u8) Allocator.Error!void {
    list.append(gpa, text) catch |e| {
        gpa.free(text);
        return e;
    };
}

fn dropMsgs(gpa: Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |s| gpa.free(s);
    list.deinit(gpa);
    list.* = .empty;
}

fn freeMsgs(gpa: Allocator, lines: [][]u8) void {
    for (lines) |s| gpa.free(s);
    gpa.free(lines);
}

/// Rebuild `b` from `HEAD` of `repo`. With `write`, replace the tarball.
pub fn run(gpa: Allocator, b: *const schema.BuiltSource, repo: []const u8, write: bool, envp: zc.proc.Envp) (Allocator.Error)!RunResult {
    if (!repoRelOk(b.tarball) or !repoRelOk(b.recipes) or !repoRelOk(b.tree) or !tarMemberSafe(b.top)) {
        return .{ .err = try gpa.dupe(u8, "built source paths must stay inside the repository") };
    }
    var tree = switch (try headTree(gpa, b.git, repo, b.tree, envp)) {
        .ok => |t| t,
        .err => |e| return .{ .err = e },
    };
    defer tree.deinit(gpa);
    const bytes = switch (try archive(gpa, b.top, b.mtime, &tree)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    defer gpa.free(bytes);
    const hex = eb.sha256Hex(bytes);
    var problems: std.ArrayList([]u8) = .empty;
    var notes: std.ArrayList([]u8) = .empty;
    errdefer {
        for (problems.items) |s| gpa.free(s);
        problems.deinit(gpa);
        for (notes.items) |s| gpa.free(s);
        notes.deinit(gpa);
    }
    const tarball = try std.fs.path.join(gpa, &.{ repo, b.tarball });
    defer gpa.free(tarball);
    const file_name = std.fs.path.basename(tarball);
    const recipes_dir = try std.fs.path.join(gpa, &.{ repo, b.recipes });
    defer gpa.free(recipes_dir);
    var found = switch (try declared(gpa, recipes_dir, file_name)) {
        .ok => |d| d,
        .err => |e| {
            dropMsgs(gpa, &problems);
            dropMsgs(gpa, &notes);
            return .{ .err = e };
        },
    };
    defer found.deinit(gpa);

    if (found.recipes.len == 0) {
        try push(gpa, &problems, try std.fmt.allocPrint(gpa, "{s}: no recipe in {s} names {s}, so the check certifies a file nothing installs; remove the tarball and {s} or restore the recipe's reference", .{ b.tarball, b.recipes, file_name, b.tree }));
    } else if (found.digests.len == 0) {
        try push(gpa, &problems, try std.fmt.allocPrint(gpa, "{d} recipe(s) in {s} name {s} and none declares a SHA-256 for it", .{ found.recipes.len, b.recipes, file_name }));
    }
    const digest = try gpa.dupe(u8, &hex);
    errdefer gpa.free(digest);
    if (write) {
        if (try eb.writeAtomic(gpa, tarball, bytes)) |msg| {
            defer gpa.free(msg);
            const err_msg = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ tarball, msg });
            gpa.free(digest);
            dropMsgs(gpa, &problems);
            dropMsgs(gpa, &notes);
            return .{ .err = err_msg };
        }
        try push(gpa, &notes, try std.fmt.allocPrint(gpa, "wrote {s} ({s})", .{ b.tarball, digest }));
        for (found.digests) |d| if (!std.mem.eql(u8, d, digest)) {
            try push(gpa, &notes, try std.fmt.allocPrint(gpa, "a recipe in {s} still declares {s}; update it to {s}", .{ b.recipes, d, digest }));
        };
        const problem_slice = try problems.toOwnedSlice(gpa);
        errdefer freeMsgs(gpa, problem_slice);
        return .{ .ok = .{
            .digest = digest,
            .problems = problem_slice,
            .notes = try notes.toOwnedSlice(gpa),
        } };
    }
    const on_disk = eb.readRegularFile(gpa, tarball, 1 << 30) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        const err_msg = try ioPrefix(gpa, tarball, e);
        gpa.free(digest);
        dropMsgs(gpa, &problems);
        dropMsgs(gpa, &notes);
        return .{ .err = err_msg };
    };
    defer gpa.free(on_disk);
    const disk_hex = eb.sha256Hex(on_disk);
    if (!std.mem.eql(u8, &disk_hex, &hex)) {
        try push(gpa, &problems, try std.fmt.allocPrint(gpa, "{s} is {s}, but HEAD's {s} archives to {s}: something untracked is inside it, or a tracked file changed without the tarball being rebuilt", .{ b.tarball, &disk_hex, b.tree, digest }));
    }
    for (found.digests) |d| if (!std.mem.eql(u8, d, digest)) {
        try push(gpa, &problems, try std.fmt.allocPrint(gpa, "a recipe in {s} declares {s} for {s}, which is not what HEAD's {s} archives to ({s})", .{ b.recipes, d, file_name, b.tree, digest }));
    };
    const problem_slice = try problems.toOwnedSlice(gpa);
    errdefer freeMsgs(gpa, problem_slice);
    return .{ .ok = .{
        .digest = digest,
        .problems = problem_slice,
        .notes = try notes.toOwnedSlice(gpa),
    } };
}

fn readMember(bytes: []const u8, off: *usize) ?struct { name: []const u8, mode: u32, size: usize } {
    if (off.* + block > bytes.len) return null;
    const hdr = bytes[off.*..][0..block];
    if (std.mem.allEqual(u8, hdr, 0)) return null;
    const name = cstr(hdr[0..100]);
    const mode: u32 = @intCast(parseOctal(hdr[100..108]) orelse 0);
    const size: usize = @intCast(parseNum(hdr[124..136]) orelse 0);
    off.* += block + std.mem.alignForward(usize, size, block);
    return .{ .name = name, .mode = mode, .size = size };
}

test "a directory header is the bytes gnu tar writes" {
    const gpa = std.testing.allocator;
    const h = switch (try header(gpa, "hpc-utils/", 0o755, 0, 1_577_836_800, '5')) {
        .ok => |b| b,
        .err => |e| {
            gpa.free(e);
            return error.TestUnexpectedResult;
        },
    };
    try std.testing.expectEqualStrings("007652\x00 ", h[148..156]);
    try std.testing.expectEqualStrings("0000755\x00", h[100..108]);
    try std.testing.expectEqualStrings("13602760400\x00", h[136..148]);
    try std.testing.expectEqualStrings("ustar  \x00", h[257..265]);
    var long: [100]u8 = undefined;
    @memset(&long, 'x');
    switch (try header(gpa, &long, 0o644, 0, 0, '0')) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| gpa.free(e),
    }
}

test "members are sorted within each directory" {
    const gpa = std.testing.allocator;
    var tree: Tree = .{};
    defer tree.deinit(gpa);
    try tree.addFile(gpa, "b.py", true, "print()\n");
    try tree.addFile(gpa, "a/z.md", false, "z");
    try tree.addFile(gpa, "README.md", false, "r");
    try tree.addDir(gpa, "a");
    const bytes = switch (try archive(gpa, "top", 0, &tree)) {
        .ok => |b| b,
        .err => |e| {
            gpa.free(e);
            return error.TestUnexpectedResult;
        },
    };
    defer gpa.free(bytes);
    try std.testing.expectEqual(@as(usize, 0), bytes.len % record);
    const expect = [_]struct { []const u8, u32 }{
        .{ "top/", 0o755 },
        .{ "top/README.md", 0o644 },
        .{ "top/a/", 0o755 },
        .{ "top/a/z.md", 0o644 },
        .{ "top/b.py", 0o755 },
    };
    var off: usize = 0;
    for (expect) |row| {
        const got = readMember(bytes, &off) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(row[0], got.name);
        try std.testing.expectEqual(row[1], got.mode);
    }
    try std.testing.expect(readMember(bytes, &off) == null);
}

test "declared digests are read beside the file name" {
    const gpa = std.testing.allocator;
    const dir = switch (try eb.privateDirIn(gpa, "/tmp", "ebp-built")) {
        .ok => |p| p,
        .err => |e| {
            gpa.free(e);
            return error.TestUnexpectedResult;
        },
    };
    defer {
        eb.removeTree(gpa, dir);
        gpa.free(dir);
    }
    var hex: [64]u8 = undefined;
    for (0..32) |i| {
        hex[i * 2] = 'a';
        hex[i * 2 + 1] = 'b';
    }
    const body = try std.fmt.allocPrint(gpa, "sources = ['t.tar']\nchecksums = [\n    {{'t.tar':\n     '{s}'}},\n]\n", .{&hex});
    defer gpa.free(body);
    const x = try std.fs.path.join(gpa, &.{ dir, "X-1.eb" });
    defer gpa.free(x);
    const y = try std.fs.path.join(gpa, &.{ dir, "Y-1.eb" });
    defer gpa.free(y);
    if (try eb.writeAtomic(gpa, x, body)) |msg| {
        gpa.free(msg);
        return error.TestUnexpectedResult;
    }
    if (try eb.writeAtomic(gpa, y, "name = 'Y'\n")) |msg| {
        gpa.free(msg);
        return error.TestUnexpectedResult;
    }
    var found = switch (try declared(gpa, dir, "t.tar")) {
        .ok => |d| d,
        .err => |e| {
            gpa.free(e);
            return error.TestUnexpectedResult;
        },
    };
    defer found.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), found.recipes.len);
    try std.testing.expectEqualStrings("X-1.eb", found.recipes[0]);
    try std.testing.expectEqual(@as(usize, 1), found.digests.len);
    try std.testing.expectEqualStrings(&hex, found.digests[0]);
}
