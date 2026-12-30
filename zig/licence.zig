//! `exec licence-apply`: the licence permissions of what one build-list line
//! installed. Groups are numeric ids from the site file. Version directories
//! are read through links; package directories and logs are not. Nothing
//! here starts a shell.

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");
const exec_mod = @import("exec.zig");

const Allocator = std.mem.Allocator;
const sys = zc.sys;
const fsx = zc.fsx;

const keep_uid: linux.uid_t = std.math.maxInt(linux.uid_t);
const ws = " \t\r\n";
const file_limit: usize = 64 * 1024 * 1024;
const key_check_all = [_][]const u8{ "-DLICENSE", "-DREVOKED_KEYS_PATH" };
const key_check_any = [_][]const u8{ "-lcrypto", "-lssl" };

/// A Unix group: its name, for messages, and its id, which is what is set.
pub const Group = struct {
    name: []const u8,
    gid: u32,
};

/// The site's licence configuration, as the step receives it.
/// Map keys and `licensed` are borrowed. `deinit` frees only the tables.
pub const Config = struct {
    licensed: []const []const u8 = &.{},
    groups: std.StringHashMapUnmanaged(Group) = .empty,
    below: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn deinit(self: *Config, gpa: Allocator) void {
        self.groups.deinit(gpa);
        self.below.deinit(gpa);
        self.* = .{};
    }
};

/// What the site's configuration says about one package at one version.
/// `untouched` and `group.name` borrow from `Config`.
pub const Decision = union(enum) {
    not_licensed,
    untouched: []const u8,
    group: Group,
    refuse,
};

pub fn versionOfInstall(verstr: []const u8) []const u8 {
    const i = std.mem.findScalar(u8, verstr, '-') orelse return verstr;
    return verstr[0..i];
}

pub fn decide(cfg: *const Config, name: []const u8, verstr: []const u8) Decision {
    var licensed = false;
    for (cfg.licensed) |n| if (std.mem.eql(u8, n, name)) {
        licensed = true;
        break;
    };
    if (!licensed) return .not_licensed;
    if (cfg.below.get(name)) |t| {
        if (!groupApplies(versionOfInstall(verstr), t)) return .{ .untouched = t };
    }
    if (cfg.groups.get(name)) |g| return .{ .group = g };
    return .refuse;
}

pub fn groupApplies(version: []const u8, threshold: []const u8) bool {
    return threshold.len == 0 or version.len == 0 or !plainVersion(version) or !plainVersion(threshold) or versionLt(version, threshold);
}

fn digits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn splitPl(v: []const u8) struct { body: []const u8, pl: ?[]const u8 } {
    if (std.mem.findLast(u8, v, ".pl")) |i| {
        const n = v[i + 3 ..];
        if (digits(n)) return .{ .body = v[0..i], .pl = n };
    }
    return .{ .body = v, .pl = null };
}

/// `^(0|[1-9][0-9]*)([.](0|[1-9][0-9]*))*([.]pl[0-9]+)?$`
pub fn plainVersion(v: []const u8) bool {
    const sp = splitPl(v);
    var it = std.mem.splitScalar(u8, sp.body, '.');
    while (it.next()) |c| {
        if (!digits(c)) return false;
        if (!(std.mem.eql(u8, c, "0") or c[0] != '0')) return false;
    }
    return true;
}

fn trimZeros(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and s[i] == '0') i += 1;
    return s[i..];
}

fn cmpNumber(a: []const u8, b: []const u8) std.math.Order {
    const ta = trimZeros(a);
    const tb = trimZeros(b);
    if (ta.len != tb.len) return if (ta.len < tb.len) .lt else .gt;
    return std.mem.order(u8, ta, tb);
}

/// Whether `a` sorts before `b` as GNU `sort -V` orders two plain versions.
pub fn versionLt(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return false;
    const pa = splitPl(a);
    const pb = splitPl(b);
    var ia = std.mem.splitScalar(u8, pa.body, '.');
    var ib = std.mem.splitScalar(u8, pb.body, '.');
    var len_a: usize = 0;
    var len_b: usize = 0;
    var decided: ?bool = null;
    while (true) {
        const xa = ia.next();
        const yb = ib.next();
        if (xa == null and yb == null) break;
        if (xa != null) len_a += 1;
        if (yb != null) len_b += 1;
        if (decided != null) continue;
        if (xa == null or yb == null) continue;
        switch (cmpNumber(xa.?, yb.?)) {
            .lt => decided = true,
            .gt => decided = false,
            .eq => {},
        }
    }
    if (decided) |d| return d;
    if (len_a != len_b) return len_a < len_b;
    if (pa.pl) |x| {
        return if (pb.pl) |y| switch (cmpNumber(x, y)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.order(u8, a, b) == .lt,
        } else false;
    } else {
        return pb.pl != null or std.mem.order(u8, a, b) == .lt;
    }
}

fn hasDigit(s: []const u8) bool {
    for (s) |c| if (std.ascii.isDigit(c)) return true;
    return false;
}

fn wordTail(words: []const []const u8, k: usize) []const []const u8 {
    if (k >= words.len) return &.{};
    return words[k..];
}

fn joinDash(gpa: Allocator, parts: []const []const u8) Allocator.Error![]u8 {
    if (parts.len == 0) return gpa.dupe(u8, "");
    var n: usize = parts.len - 1;
    for (parts) |p| n += p.len;
    const out = try gpa.alloc(u8, n);
    var i: usize = 0;
    for (parts, 0..) |p, k| {
        if (k > 0) {
            out[i] = '-';
            i += 1;
        }
        @memcpy(out[i..][0..p.len], p);
        i += p.len;
    }
    return out;
}

pub const FileName = struct {
    name: []u8,
    version: []u8,

    pub fn deinit(self: FileName, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.version);
    }
};

pub fn splitFileName(gpa: Allocator, base: []const u8) Allocator.Error!FileName {
    const full = if (std.mem.endsWith(u8, base, ".eb")) base[0 .. base.len - 3] else base;
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);
    var it = std.mem.splitScalar(u8, full, '-');
    while (it.next()) |p| try parts.append(gpa, p);
    if (parts.items.len > 1 and parts.items[parts.items.len - 1].len == 0) _ = parts.pop();
    if (parts.items.len == 0) {
        return .{ .name = try gpa.dupe(u8, ""), .version = try gpa.dupe(u8, "") };
    }
    if (parts.items.len == 2) {
        return .{
            .name = try gpa.dupe(u8, parts.items[0]),
            .version = try gpa.dupe(u8, parts.items[1]),
        };
    }
    var words: std.ArrayList([]const u8) = .empty;
    defer words.deinit(gpa);
    for (parts.items) |p| if (p.len != 0) try words.append(gpa, p);
    var name = try gpa.dupe(u8, parts.items[0]);
    // `k` indexes `parts` (empties kept). `wi` indexes `words` (empties dropped).
    var wi: usize = if (parts.items[0].len != 0) 1 else 0;
    var k: usize = 1;
    while (k < parts.items.len) : (k += 1) {
        const e = parts.items[k];
        if (e.len == 0) continue;
        if (hasDigit(e)) {
            const tail = if (wi > words.items.len) words.items[words.items.len..] else words.items[wi..];
            const version = joinDash(gpa, tail) catch |err| {
                gpa.free(name);
                return err;
            };
            return .{ .name = name, .version = version };
        }
        wi += 1;
        const grown = std.fmt.allocPrint(gpa, "{s}-{s}", .{ name, e }) catch |err| {
            gpa.free(name);
            return err;
        };
        gpa.free(name);
        name = grown;
    }
    const version = joinDash(gpa, wordTail(words.items, 1)) catch |err| {
        gpa.free(name);
        return err;
    };
    const first = gpa.dupe(u8, parts.items[0]) catch |err| {
        gpa.free(version);
        gpa.free(name);
        return err;
    };
    gpa.free(name);
    return .{ .name = first, .version = version };
}

pub fn isPlainName(n: []const u8) bool {
    if (n.len == 0 or !std.ascii.isAlphanumeric(n[0])) return false;
    if (std.mem.eql(u8, n, ".") or std.mem.eql(u8, n, "..")) return false;
    for (n[1..]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '+' or c == '-')) return false;
    }
    return true;
}

fn stripCr(line: []const u8) []const u8 {
    if (line.len > 0 and line[line.len - 1] == '\r') return line[0 .. line.len - 1];
    return line;
}

fn stripPrefix(s: []const u8, p: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, s, p)) return null;
    return s[p.len..];
}

fn quotedAssign(line: []const u8, key: []const u8) ?struct { value: []const u8, after: []const u8 } {
    var rest = stripPrefix(line, key) orelse return null;
    rest = std.mem.trimStart(u8, rest, ws);
    rest = stripPrefix(rest, "=") orelse return null;
    rest = std.mem.trimStart(u8, rest, ws);
    if (rest.len == 0 or (rest[0] != '\'' and rest[0] != '"')) return null;
    const body = rest[1..];
    const end = std.mem.findAny(u8, body, "'\"") orelse return null;
    return .{ .value = body[0..end], .after = body[end + 1 ..] };
}

fn assigns(line: []const u8, key: []const u8) bool {
    const rest = stripPrefix(line, key) orelse return false;
    const t = std.mem.trimStart(u8, rest, ws);
    return t.len > 0 and t[0] == '=';
}

fn literalAssign(line: []const u8, key: []const u8) ?[]const u8 {
    const q = quotedAssign(line, key) orelse return null;
    const after = std.mem.trimStart(u8, q.after, ws);
    if (after.len == 0 or after[0] == '#') return q.value;
    return null;
}

pub fn declaredName(text: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        if (quotedAssign(stripCr(raw), "name")) |q| found = q.value;
    }
    const name = found orelse return null;
    if (name.len == 0) return null;
    return name;
}

fn dictValue(line: []const u8, key: []const u8) ?[]const u8 {
    var pat_buf: [160]u8 = undefined;
    if (key.len + 2 > pat_buf.len) return null;
    pat_buf[0] = '\'';
    @memcpy(pat_buf[1..][0..key.len], key);
    pat_buf[key.len + 1] = '\'';
    const pat = pat_buf[0 .. key.len + 2];
    var from: usize = 0;
    while (from < line.len) {
        const i = std.mem.findPos(u8, line, from, pat) orelse return null;
        const after = std.mem.trimStart(u8, line[i + pat.len ..], ws);
        if (stripPrefix(after, ":")) |r0| {
            const r1 = std.mem.trimStart(u8, r0, ws);
            if (r1.len > 0 and (r1[0] == '\'' or r1[0] == '"')) {
                const body = r1[1..];
                if (std.mem.findAny(u8, body, "'\"")) |end| return body[0..end];
            }
        }
        from = i + pat.len;
    }
    return null;
}

fn systemToolchain(line: []const u8) bool {
    var rest = std.mem.trimStart(u8, stripPrefix(line, "toolchain") orelse return false, ws);
    rest = std.mem.trimStart(u8, stripPrefix(rest, "=") orelse return false, ws);
    const tail = if (stripPrefix(rest, "SYSTEM")) |r|
        r
    else if (stripPrefix(rest, "EASYCONFIG_CONSTANTS[")) |r| blk: {
        if (r.len == 0) return false;
        const n1 = std.unicode.utf8ByteSequenceLength(r[0]) catch return false;
        if (n1 > r.len) return false;
        const after1 = stripPrefix(r[n1..], "SYSTEM") orelse return false;
        if (after1.len == 0) return false;
        const n2 = std.unicode.utf8ByteSequenceLength(after1[0]) catch return false;
        if (n2 > after1.len) return false;
        break :blk stripPrefix(after1[n2..], "]") orelse return false;
    } else return false;
    const t = std.mem.trimStart(u8, tail, ws);
    return t.len == 0 or t[0] == '#';
}

fn replaceAll(gpa: Allocator, hay: []const u8, needle: []const u8, rep: []const u8) Allocator.Error![]u8 {
    if (needle.len == 0) return gpa.dupe(u8, hay);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (std.mem.findPos(u8, hay, i, needle)) |p| {
        try out.appendSlice(gpa, hay[i..p]);
        try out.appendSlice(gpa, rep);
        i = p + needle.len;
    }
    try out.appendSlice(gpa, hay[i..]);
    return out.toOwnedSlice(gpa);
}

fn asciiLower(gpa: Allocator, s: []const u8) Allocator.Error![]u8 {
    const o = try gpa.dupe(u8, s);
    for (o) |*c| c.* = std.ascii.toLower(c.*);
    return o;
}

/// Replace `needle` in an owned string. Frees `hay` on both success and failure.
fn replaceOwned(gpa: Allocator, hay: []u8, needle: []const u8, rep: []const u8) Allocator.Error![]u8 {
    const next = replaceAll(gpa, hay, needle, rep) catch |err| {
        gpa.free(hay);
        return err;
    };
    gpa.free(hay);
    return next;
}

pub fn composedInstallDir(gpa: Allocator, text: []const u8) Allocator.Error!?[]u8 {
    var any_lit = false;
    var version: ?[]const u8 = null;
    var suffix_assigned = false;
    var suffix_lit: ?[]const u8 = null;
    var tc_lines: std.ArrayList([]const u8) = .empty;
    defer tc_lines.deinit(gpa);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const l = stripCr(raw);
        if (assigns(l, "version")) {
            any_lit = literalAssign(l, "version") != null;
            version = if (quotedAssign(l, "version")) |q| q.value else null;
        }
        if (assigns(l, "versionsuffix")) {
            suffix_assigned = true;
            suffix_lit = literalAssign(l, "versionsuffix");
        }
        if (assigns(l, "toolchain")) try tc_lines.append(gpa, l);
    }
    if (!any_lit) return null;
    const ver = version orelse return null;
    if (ver.len == 0) return null;
    if (suffix_assigned and suffix_lit == null) return null;
    const raw_suffix = suffix_lit orelse "";
    var tc: ?struct { n: []const u8, v: []const u8 } = null;
    if (tc_lines.items.len != 0) {
        const l = tc_lines.items[tc_lines.items.len - 1];
        if (!systemToolchain(l)) {
            const tc_name = dictValue(l, "name") orelse "";
            const tc_ver = dictValue(l, "version") orelse "";
            if (std.mem.eql(u8, tc_name, "system") or std.mem.eql(u8, tc_name, "dummy") or std.mem.eql(u8, tc_name, "SYSTEM") or std.mem.eql(u8, tc_name, "DUMMY")) {
                tc = null;
            } else if (tc_name.len == 0 or tc_ver.len == 0) {
                return null;
            } else tc = .{ .n = tc_name, .v = tc_ver };
        }
    }
    var suffix = try replaceAll(gpa, raw_suffix, "%(version)s", ver);
    if (declaredName(text)) |d| {
        suffix = try replaceOwned(gpa, suffix, "%(name)s", d);
        const lower = asciiLower(gpa, d) catch |err| {
            gpa.free(suffix);
            return err;
        };
        defer gpa.free(lower);
        suffix = try replaceOwned(gpa, suffix, "%(namelower)s", lower);
    }
    const whole = if (tc) |t|
        std.fmt.allocPrint(gpa, "{s}-{s}-{s}{s}", .{ ver, t.n, t.v, suffix }) catch |err| {
            gpa.free(suffix);
            return err;
        }
    else
        std.fmt.allocPrint(gpa, "{s}{s}", .{ ver, suffix }) catch |err| {
            gpa.free(suffix);
            return err;
        };
    gpa.free(suffix);
    if (std.mem.findAny(u8, whole, "%{}") != null) {
        gpa.free(whole);
        return null;
    }
    return whole;
}

fn boundaryAssign(line: []const u8, key: []const u8) bool {
    if (!std.mem.startsWith(u8, line, key) or line.len == key.len) return false;
    const c = line[key.len];
    if (c != '=' and c != ' ' and c != '\t') return false;
    const t = std.mem.trimStart(u8, line[key.len..], ws);
    return t.len > 0 and t[0] == '=';
}

const LiteralParam = union(enum) { absent, unknown, literal: []const u8 };

fn lastLiteral(text: []const u8, key: []const u8) LiteralParam {
    var state: LiteralParam = .absent;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const l = stripCr(raw);
        if (!boundaryAssign(l, key)) continue;
        if (literalAssign(l, key)) |v| {
            state = .{ .literal = v };
        } else state = .unknown;
    }
    return state;
}

fn oneComponent(s: []const u8) bool {
    if (s.len == 0 or s[0] == '.') return false;
    return std.mem.findAny(u8, s, "/\x00") == null;
}

/// Installation directory under the software root: `<name>/<versionprefix><version>[-<toolchain>]<versionsuffix>`.
/// EasyBuild's module name can use `modaltsoftname` instead of `name`, so this directory can differ from `software_root` plus the module path taken from the easyconfig file name.
/// Returns null when the recipe does not give a literal directory.
pub fn installSubdir(gpa: Allocator, text: []const u8) Allocator.Error!?[]u8 {
    const version = try composedInstallDir(gpa, text) orelse return null;
    const name = declaredName(text) orelse {
        gpa.free(version);
        return null;
    };
    const prefix: []const u8 = switch (lastLiteral(text, "versionprefix")) {
        .absent => "",
        .literal => |v| v,
        .unknown => {
            gpa.free(version);
            return null;
        },
    };
    if (std.mem.findAny(u8, prefix, "%{}") != null or !oneComponent(name)) {
        gpa.free(version);
        return null;
    }
    const full = std.fmt.allocPrint(gpa, "{s}{s}", .{ prefix, version }) catch |err| {
        gpa.free(version);
        return err;
    };
    gpa.free(version);
    if (!oneComponent(full)) {
        gpa.free(full);
        return null;
    }
    const sub = std.fmt.allocPrint(gpa, "{s}/{s}", .{ name, full }) catch |err| {
        gpa.free(full);
        return err;
    };
    gpa.free(full);
    return sub;
}

pub const NotThisSoftware = error{NotThisSoftware};

fn holds(gpa: Allocator, root: []const u8, n: []const u8, version: []const u8) Allocator.Error!bool {
    const parent = try std.fs.path.join(gpa, &.{ root, n });
    defer gpa.free(parent);
    if (version.len == 0) return fsx.isDir(fsx.cwd, parent, true);
    const full = try std.fs.path.join(gpa, &.{ parent, version });
    defer gpa.free(full);
    return fsx.isDir(fsx.cwd, full, true);
}

fn groupGid(cfg: *const Config, name: []const u8) ?u32 {
    const g = cfg.groups.get(name) orelse return null;
    return g.gid;
}

pub fn installDirName(
    gpa: Allocator,
    cfg: *const Config,
    ec_name: []const u8,
    declared: ?[]const u8,
    root: []const u8,
    version: []const u8,
) (NotThisSoftware || Allocator.Error)!?[]const u8 {
    if (declared) |d| {
        if (!isPlainName(d)) return error.NotThisSoftware;
        if (!std.mem.eql(u8, d, ec_name) and groupGid(cfg, d) != groupGid(cfg, ec_name)) return error.NotThisSoftware;
        return d;
    }
    if (ec_name.len != 0 and !isPlainName(ec_name)) return error.NotThisSoftware;
    if (ec_name.len != 0 and try holds(gpa, root, ec_name, version)) return ec_name;
    return null;
}

pub fn chgrp(path: []const u8, gid: u32) sys.Error!void {
    try lchgrp(path, gid);
}

fn lchgrp(path: []const u8, gid: u32) sys.Error!void {
    var buf: [sys.path_max:0]u8 = undefined;
    const z = try sys.z(&buf, path);
    _ = try sys.call(linux.lchown, .{ z.ptr, keep_uid, gid });
}

fn freePaths(gpa: Allocator, paths: [][]u8) void {
    for (paths) |p| gpa.free(p);
    gpa.free(paths);
}

fn sortedChildren(gpa: Allocator, path: []const u8) (sys.Error || Allocator.Error)![][]u8 {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
    defer sys.close(fd);
    var it = try fsx.DirIter.init(gpa, fd);
    defer it.deinit(gpa);
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    while (try it.next()) |ent| {
        if (ent.name.len == 0 or std.mem.eql(u8, ent.name, ".") or std.mem.eql(u8, ent.name, "..")) continue;
        try names.append(gpa, try std.fs.path.join(gpa, &.{ path, ent.name }));
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return names.toOwnedSlice(gpa);
}

pub fn chgrpTree(gpa: Allocator, path: []const u8, gid: u32) (sys.Error || Allocator.Error || error{Symlink})!void {
    try chgrpWithin(gpa, path, gid, path, true);
}

fn chgrpWithin(gpa: Allocator, path: []const u8, gid: u32, boundary: []const u8, top: bool) (sys.Error || Allocator.Error || error{Symlink})!void {
    const st = try fsx.statAt(fsx.cwd, path, false);
    if (st.isLink()) {
        if (top or try symlinkEscapes(gpa, boundary, path)) return error.Symlink;
        return;
    }
    try lchgrp(path, gid);
    if (!st.isDir()) return;
    const kids = try sortedChildren(gpa, path);
    defer freePaths(gpa, kids);
    var first: ?(sys.Error || Allocator.Error || error{Symlink}) = null;
    for (kids) |p| chgrpWithin(gpa, p, gid, boundary, false) catch |err| {
        if (first == null) first = err;
    };
    if (first) |e| return e;
}

pub fn chmodOther(path: []const u8, clear: u32, set: u32) (sys.Error || error{Symlink})!void {
    const st = try fsx.statAt(fsx.cwd, path, false);
    if (st.isLink()) return error.Symlink;
    const mode: u32 = (st.perm() & ~clear) | set;
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    _ = try sys.call(linux.fchmod, .{ fd, mode });
}

fn closeBelow(gpa: Allocator, dir: []const u8, boundary: []const u8) (sys.Error || Allocator.Error || error{Symlink})!void {
    const kids = try sortedChildren(gpa, dir);
    defer freePaths(gpa, kids);
    var first: ?(sys.Error || Allocator.Error || error{Symlink}) = null;
    for (kids) |p| {
        const st = fsx.statAt(fsx.cwd, p, false) catch |err| {
            if (first == null) first = err;
            continue;
        };
        if (st.isLink()) {
            const escapes = symlinkEscapes(gpa, boundary, p) catch |err| {
                if (first == null) first = err;
                continue;
            };
            if (escapes and first == null) first = error.Symlink;
            continue;
        }
        if (chmodOther(p, 0o007, 0)) |_| {} else |err| {
            if (first == null) first = err;
            continue;
        }
        if (st.isDir()) closeBelow(gpa, p, boundary) catch |err| {
            if (first == null) first = err;
        };
    }
    if (first) |e| return e;
}

pub fn closeTree(gpa: Allocator, path: []const u8) (sys.Error || Allocator.Error || error{Symlink})!void {
    const st = try fsx.statAt(fsx.cwd, path, false);
    if (st.isLink()) return error.Symlink;
    try chmodOther(path, 0o007, 0);
    if (st.isDir()) try closeBelow(gpa, path, path);
}

pub fn otherBits(path: []const u8) ?u32 {
    const st = fsx.statAt(fsx.cwd, path, false) catch return null;
    if (st.isLink()) return 0o7;
    return st.perm() & 0o7;
}

fn groupOf(path: []const u8) ?u32 {
    const st = fsx.statAt(fsx.cwd, path, false) catch return null;
    return st.gid;
}

fn dirsUnder(gpa: Allocator, path: []const u8) Allocator.Error![][]u8 {
    const kids = sortedChildren(gpa, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return gpa.alloc([]u8, 0),
    };
    var kept: std.ArrayList([]u8) = .empty;
    errdefer {
        for (kept.items) |p| gpa.free(p);
        kept.deinit(gpa);
    }
    for (kids) |p| {
        const base = std.fs.path.basename(p);
        if (base.len > 0 and base[0] != '.' and fsx.isDir(fsx.cwd, p, true)) {
            kept.append(gpa, p) catch |err| {
                gpa.free(p);
                return err;
            };
        } else gpa.free(p);
    }
    gpa.free(kids);
    return kept.toOwnedSlice(gpa);
}

pub const Line = struct {
    easyconfig: []const u8,
    recipe: ?[]const u8 = null,
    success: bool = false,
    root: ?[]const u8 = null,
    log_dir: []const u8,
    stem: []const u8,
};

pub const Report = struct {
    out: std.ArrayList([]u8) = .empty,
    failures: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *Report, gpa: Allocator) void {
        for (self.out.items) |s| gpa.free(s);
        self.out.deinit(gpa);
        for (self.failures.items) |s| gpa.free(s);
        self.failures.deinit(gpa);
        self.* = .{};
    }
};

fn say(gpa: Allocator, r: *Report, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    const s = try std.fmt.allocPrint(gpa, fmt, args);
    errdefer gpa.free(s);
    try r.out.append(gpa, s);
}

fn fail(gpa: Allocator, r: *Report, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    const s = try std.fmt.allocPrint(gpa, fmt, args);
    errdefer gpa.free(s);
    try r.failures.append(gpa, s);
}

fn fsText(gpa: Allocator, path: []const u8, err: anyerror) Allocator.Error![]u8 {
    if (std.mem.findScalar(u8, path, 0) != null) return gpa.dupe(u8, "a NUL in the path");
    if (sys.asError(err)) |se| return eb.formatOsError(gpa, se);
    return gpa.dupe(u8, @errorName(err));
}

fn lastSlash(p: []const u8) []const u8 {
    const i = std.mem.findScalarLast(u8, p, '/') orelse return p;
    return p[i + 1 ..];
}

fn closeBuildLogs(gpa: Allocator, dir: []const u8, r: *Report) Allocator.Error!void {
    const e = try std.fs.path.join(gpa, &.{ dir, "easybuild" });
    defer gpa.free(e);
    const st = fsx.statAt(fsx.cwd, e, false) catch return;
    if (st.isLink()) {
        try say(gpa, r, "ERROR: {s} is a symlink. Refusing to follow a log directory.", .{e});
        try fail(gpa, r, "FAILED: build log left readable in a licensed install", .{});
        return;
    }
    if (!st.isDir()) return;
    try say(gpa, r, "Closing {s} to others: a licensed build's log carries the licence number on every compile line.", .{e});
    closeTree(gpa, e) catch |err| {
        const text = try fsText(gpa, e, err);
        defer gpa.free(text);
        try say(gpa, r, "ERROR: could not close {s}, so the licence number is readable by anyone who can reach this installation: {s}", .{ e, text });
        try fail(gpa, r, "FAILED: build log left readable in a licensed install", .{});
    };
}

fn closeLineLogs(gpa: Allocator, line: *const Line, r: *Report) Allocator.Error!void {
    if (!isPlainName(line.stem)) {
        try say(gpa, r, "ERROR: log stem '{s}' is not a single path segment. Refusing to chmod it.", .{line.stem});
        try fail(gpa, r, "FAILED: log stem is not a plain name", .{});
        return;
    }
    const kids: ?[][]u8 = sortedChildren(gpa, line.log_dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => blk: {
            const text = try fsText(gpa, line.log_dir, err);
            defer gpa.free(text);
            try say(gpa, r, "ERROR: could not list {s}, so licensed build logs there may still be readable: {s}", .{ line.log_dir, text });
            try fail(gpa, r, "FAILED: could not list the log directory", .{});
            break :blk null;
        },
    };
    defer if (kids) |k| freePaths(gpa, k);
    const prefix = try std.fmt.allocPrint(gpa, "{s}.", .{line.stem});
    defer gpa.free(prefix);
    if (kids) |list| for (list) |p| {
        const base = std.fs.path.basename(p);
        if (!std.mem.startsWith(u8, base, prefix)) continue;
        const st = fsx.statAt(fsx.cwd, p, false) catch |err| {
            const text = try fsText(gpa, p, err);
            defer gpa.free(text);
            try say(gpa, r, "ERROR: could not stat {s}: {s}", .{ p, text });
            try fail(gpa, r, "FAILED: licensed build log left readable in the log directory", .{});
            continue;
        };
        if (st.isLink()) {
            try say(gpa, r, "ERROR: {s} is a symlink. Refusing to follow a build log.", .{p});
            try fail(gpa, r, "FAILED: licensed build log left readable in the log directory", .{});
            continue;
        }
        if (!st.isReg()) continue;
        closeTree(gpa, p) catch |err| {
            const text = try fsText(gpa, p, err);
            defer gpa.free(text);
            try say(gpa, r, "ERROR: could not close {s} to others; it carries a licensed build's compile lines: {s}", .{ p, text });
            try fail(gpa, r, "FAILED: licensed build log left readable in the log directory", .{});
        };
    };
    const keep = try std.fs.path.join(gpa, &.{ line.log_dir, "easybuild-logs", line.stem });
    defer gpa.free(keep);
    if (fsx.statAt(fsx.cwd, keep, false)) |_| {
        closeTree(gpa, keep) catch |err| {
            const text = try fsText(gpa, keep, err);
            defer gpa.free(text);
            try say(gpa, r, "ERROR: could not close {s} to others; it carries a licensed build's compile lines: {s}", .{ keep, text });
            try fail(gpa, r, "FAILED: licensed build log left readable in the log directory", .{});
        };
    } else |_| {}
}

fn pathUnder(boundary: []const u8, child: []const u8) bool {
    if (boundary.len == 0 or child.len <= boundary.len) return false;
    if (!std.mem.startsWith(u8, child, boundary)) return false;
    if (boundary[boundary.len - 1] == '/') return true;
    return child[boundary.len] == '/';
}

fn normalizeLex(gpa: Allocator, path: []const u8) Allocator.Error![]u8 {
    const abs = path.len > 0 and path[0] == '/';
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |c| {
        if (c.len == 0 or std.mem.eql(u8, c, ".")) continue;
        if (std.mem.eql(u8, c, "..")) {
            if (parts.items.len > 0) _ = parts.pop();
            continue;
        }
        try parts.append(gpa, c);
    }
    if (parts.items.len == 0) return gpa.dupe(u8, if (abs) "/" else "");
    var n: usize = 0;
    for (parts.items, 0..) |p, i| {
        if (i > 0 or abs) n += 1;
        n += p.len;
    }
    const out = try gpa.alloc(u8, n);
    var i: usize = 0;
    for (parts.items, 0..) |p, k| {
        if (k > 0 or abs) {
            out[i] = '/';
            i += 1;
        }
        @memcpy(out[i..][0..p.len], p);
        i += p.len;
    }
    return out;
}

fn readLinkInto(path: []const u8, buf: []u8) sys.Error!usize {
    var zbuf: [sys.path_max:0]u8 = undefined;
    const z = try sys.z(&zbuf, path);
    return try sys.call(linux.readlink, .{ z.ptr, buf.ptr, buf.len });
}

/// One-hop lexical target of `link_path`. Null when the link cannot be read,
/// is truncated, or resolves outside `boundary`.
fn resolveUnder(gpa: Allocator, boundary: []const u8, link_path: []const u8) Allocator.Error!?[]u8 {
    var buf: [sys.path_max]u8 = undefined;
    const n = readLinkInto(link_path, &buf) catch return null;
    if (n == 0 or n >= buf.len) return null;
    const target = buf[0..n];
    const dir = std.fs.path.dirname(link_path) orelse boundary;
    const joined = if (target[0] == '/')
        try gpa.dupe(u8, target)
    else
        try std.fs.path.join(gpa, &.{ dir, target });
    const norm = normalizeLex(gpa, joined) catch |err| {
        gpa.free(joined);
        return err;
    };
    gpa.free(joined);
    if (!pathUnder(boundary, norm)) {
        gpa.free(norm);
        return null;
    }
    return norm;
}

fn symlinkEscapes(gpa: Allocator, boundary: []const u8, link_path: []const u8) Allocator.Error!bool {
    const resolved = (try resolveUnder(gpa, boundary, link_path)) orelse return true;
    gpa.free(resolved);
    return false;
}

fn chmodReport(gpa: Allocator, r: *Report, path: []const u8, clear: u32, set: u32) Allocator.Error!void {
    chmodOther(path, clear, set) catch |err| {
        const text = try fsText(gpa, path, err);
        defer gpa.free(text);
        try say(gpa, r, "ERROR: could not set other-bits on {s}: {s}", .{ path, text });
        try fail(gpa, r, "FAILED: chmod failed on {s}", .{path});
    };
}

fn closeSkippedEntries(gpa: Allocator, r: *Report, parent: []const u8, gid: ?u32) Allocator.Error!void {
    const pst = fsx.statAt(fsx.cwd, parent, false) catch return;
    if (pst.isLink() or !pst.isDir()) return;
    const kids = sortedChildren(gpa, parent) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const text = try fsText(gpa, parent, err);
            defer gpa.free(text);
            try say(gpa, r, "ERROR: could not list {s}: {s}", .{ parent, text });
            try fail(gpa, r, "FAILED: could not list package directory", .{});
            return;
        },
    };
    defer freePaths(gpa, kids);
    for (kids) |p| {
        const base = std.fs.path.basename(p);
        if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) continue;
        const hidden = base[0] == '.';
        const st = fsx.statAt(fsx.cwd, p, false) catch |err| {
            const text = try fsText(gpa, p, err);
            defer gpa.free(text);
            try say(gpa, r, "ERROR: could not stat {s}: {s}", .{ p, text });
            try fail(gpa, r, "FAILED: could not close {s}", .{base});
            continue;
        };
        if (!hidden and st.isDir()) continue;
        if (st.isLink()) {
            try say(gpa, r, "ERROR: {s} is a symlink. Refusing to follow it.", .{p});
            try fail(gpa, r, "FAILED: package entry is a symlink", .{});
            continue;
        }
        if (gid) |g| lchgrp(p, g) catch |err| {
            const text = try fsText(gpa, p, err);
            defer gpa.free(text);
            try say(gpa, r, "ERROR: chgrp failed on {s}: {s}", .{ p, text });
            try fail(gpa, r, "FAILED: chgrp failed on {s}", .{base});
        };
        closeTree(gpa, p) catch |err| {
            const text = try fsText(gpa, p, err);
            defer gpa.free(text);
            try say(gpa, r, "ERROR: o-rwx failed on {s}: {s}", .{ p, text });
            try fail(gpa, r, "FAILED: chmod o-rwx failed on {s}", .{base});
        };
    }
}

fn closeOneInstallLogs(gpa: Allocator, r: *Report, parent: []const u8, dir: []const u8) Allocator.Error!void {
    const st = fsx.statAt(fsx.cwd, dir, false) catch |err| {
        const text = try fsText(gpa, dir, err);
        defer gpa.free(text);
        try say(gpa, r, "ERROR: could not inspect {s}: {s}", .{ dir, text });
        try fail(gpa, r, "FAILED: build log left readable in a licensed install", .{});
        return;
    };
    if (!st.isLink()) {
        if (st.isDir()) try closeBuildLogs(gpa, dir, r);
        return;
    }
    const resolved = try resolveUnder(gpa, parent, dir);
    defer if (resolved) |p| gpa.free(p);
    if (resolved) |p| {
        const rst = fsx.statAt(fsx.cwd, p, false) catch return;
        if (rst.isLink() or !rst.isDir()) {
            try say(gpa, r, "ERROR: {s} is a symlink that does not stay a directory under {s}.", .{ dir, parent });
            try fail(gpa, r, "FAILED: build log left readable in a licensed install", .{});
            return;
        }
        try closeBuildLogs(gpa, p, r);
    } else {
        try say(gpa, r, "ERROR: {s} is a symlink that leaves {s}. Refusing to follow it.", .{ dir, parent });
        try fail(gpa, r, "FAILED: version directory symlink leaves the package", .{});
    }
}

const VersionTarget = struct {
    path: []const u8,
    owned: ?[]u8 = null,
    escaped: bool = false,

    fn deinit(self: VersionTarget, gpa: Allocator) void {
        if (self.owned) |p| gpa.free(p);
    }
};

fn versionTarget(gpa: Allocator, parent: []const u8, path: []const u8) (sys.Error || Allocator.Error)!VersionTarget {
    const st = try fsx.statAt(fsx.cwd, path, false);
    if (!st.isLink()) return .{ .path = path };
    const resolved = try resolveUnder(gpa, parent, path);
    const owned = resolved orelse return .{ .path = path, .escaped = true };
    const rst = fsx.statAt(fsx.cwd, owned, false) catch {
        gpa.free(owned);
        return .{ .path = path, .escaped = true };
    };
    if (rst.isLink() or !rst.isDir()) {
        gpa.free(owned);
        return .{ .path = path, .escaped = true };
    }
    return .{ .path = owned, .owned = owned };
}

fn permissions(
    gpa: Allocator,
    cfg: *const Config,
    line: *const Line,
    r: *Report,
    root: []const u8,
    name: []const u8,
    verstr: []const u8,
    shown: []const u8,
    recipe: ?[]const u8,
    group: ?Group,
    untouched: bool,
) Allocator.Error!void {
    if (!line.success and !untouched) {
        try say(gpa, r, "{s} did not install cleanly, but it is licensed and EasyBuild leaves a failed build's install directory in place. Applying the Unix group to whatever is there.", .{shown});
    }
    const declared = if (recipe) |t| declaredName(t) else null;
    const chosen = installDirName(gpa, cfg, name, declared, root, verstr) catch |err| switch (err) {
        error.NotThisSoftware => {
            try say(gpa, r, "ERROR: {s} declares a name that is not keyed to the same Unix group as '{s}', or is not a plain directory name at all. Refusing to touch anything. Fix the recipe's name parameter or its filename.", .{ shown, name });
            try fail(gpa, r, "FAILED: declared name is not this software's directory", .{});
            return;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    const install_name = chosen orelse name;
    if (chosen) |d| if (!std.mem.eql(u8, d, name)) {
        try say(gpa, r, "{s} installs into {s}/{s} rather than under '{s}'; the permissions apply there.", .{ shown, root, d, name });
    };
    const parent = try std.fs.path.join(gpa, &.{ root, install_name });
    defer gpa.free(parent);

    if (untouched) {
        try say(gpa, r, "{s}/{s} enforces its own licence: that version directory is left unchanged. Hidden entries and loose files are closed.", .{ name, verstr });
        const pst = fsx.statAt(fsx.cwd, parent, false) catch null;
        if (pst) |st| if (st.isLink()) {
            try say(gpa, r, "ERROR: {s} is a symlink. Refusing to follow it.", .{parent});
            try fail(gpa, r, "FAILED: package directory is a symlink", .{});
            return;
        };
        const stray_gid: ?u32 = if (cfg.groups.get(name)) |sg| sg.gid else null;
        try closeSkippedEntries(gpa, r, parent, stray_gid);
        const dirs = try dirsUnder(gpa, parent);
        defer freePaths(gpa, dirs);
        for (dirs) |d| try closeOneInstallLogs(gpa, r, parent, d);
        if (line.success) if (pst) |st| if (st.isDir()) {
            try say(gpa, r, "Keeping only traversal for others on {s} so this installation can be reached without the Unix group.", .{parent});
            try chmodReport(gpa, r, parent, 0o006, 0o001);
        };
        return;
    }
    const g = group orelse return;
    if (fsx.statAt(fsx.cwd, parent, false)) |pst0| {
        if (pst0.isLink()) {
            try say(gpa, r, "ERROR: {s} is a symlink. Refusing to follow it, so the Unix group '{s}' was not applied to {s}.", .{ parent, g.name, shown });
            try fail(gpa, r, "FAILED: package directory is a symlink", .{});
            return;
        }
    } else |_| {}
    {
        const dirs = try dirsUnder(gpa, parent);
        defer freePaths(gpa, dirs);
        for (dirs) |d| try closeOneInstallLogs(gpa, r, parent, d);
    }
    const threshold = cfg.below.get(name);
    var exempt_sibling = false;
    if (threshold != null) {
        const dirs = try dirsUnder(gpa, parent);
        defer freePaths(gpa, dirs);
        for (dirs) |d| switch (decide(cfg, name, std.fs.path.basename(d))) {
            .untouched => exempt_sibling = true,
            else => {},
        };
    }
    if (fsx.statAt(fsx.cwd, parent, false)) |pst| {
        if (pst.isLink() or !pst.isDir()) {
            try say(gpa, r, "ERROR: {s} is a symlink or not a directory. Refusing to follow it, so the Unix group '{s}' was not applied to {s}.", .{ parent, g.name, shown });
            try fail(gpa, r, "FAILED: package directory is a symlink", .{});
            return;
        }
        try say(gpa, r, "Changing group ownership for directory {s}", .{parent});
        chgrp(parent, g.gid) catch |err| {
            const text = try fsText(gpa, parent, err);
            defer gpa.free(text);
            try say(gpa, r, "ERROR: chgrp {s} ({d}) failed on the {s} directory: {s}", .{ g.name, g.gid, install_name, text });
            try fail(gpa, r, "FAILED: chgrp to {s} failed on the parent", .{g.name});
        };
        if (exempt_sibling) {
            try say(gpa, r, "{s} has an installation at or above {s} that is not group-managed; keeping traversal on the parent (o-rw, o+x) so it stays reachable, and no read so others cannot list it.", .{ name, threshold orelse "" });
            try chmodReport(gpa, r, parent, 0o006, 0o001);
        } else try chmodReport(gpa, r, parent, 0o007, 0);
    } else |_| {
        try say(gpa, r, "ERROR: {s} does not exist, so the Unix group '{s}' could not be applied to {s}.", .{ parent, g.name, shown });
        try fail(gpa, r, "FAILED: licensed, group could not be applied", .{});
    }
    try closeSkippedEntries(gpa, r, parent, g.gid);

    const line_version = versionOfInstall(verstr);
    const composed = if (recipe) |t| try composedInstallDir(gpa, t) else null;
    defer if (composed) |c| gpa.free(c);
    var count: usize = 0;
    var seen = false;
    const dirs = try dirsUnder(gpa, parent);
    defer freePaths(gpa, dirs);
    for (dirs) |d| {
        const base = std.fs.path.basename(d);
        const dd = decide(cfg, name, base);
        switch (dd) {
            .group => {},
            .untouched => |t| {
                try say(gpa, r, "Leaving {s} alone (at or above {s}).", .{ base, t });
                continue;
            },
            .not_licensed => {
                try say(gpa, r, "Leaving {s} alone (not licensed).", .{base});
                continue;
            },
            .refuse => {
                try say(gpa, r, "Leaving {s} alone (no group).", .{base});
                continue;
            },
        }
        count += 1;
        if (composed) |c| seen = seen or std.mem.eql(u8, base, c) else seen = seen or std.mem.eql(u8, versionOfInstall(base), line_version);
        const inspected = versionTarget(gpa, parent, d) catch |err| {
            const text = try fsText(gpa, d, err);
            defer gpa.free(text);
            try say(gpa, r, "ERROR: could not inspect {s}: {s}. The installation is licensed and is not in the group that restricts it.", .{ d, text });
            try fail(gpa, r, "FAILED: chgrp to {s} failed on {s}", .{ g.name, base });
            continue;
        };
        defer inspected.deinit(gpa);
        if (inspected.escaped) {
            try say(gpa, r, "ERROR: {s} is a symlink that leaves {s}. Refusing to follow it.", .{ d, parent });
            try fail(gpa, r, "FAILED: version directory symlink leaves the package", .{});
            continue;
        }
        const target = inspected.path;
        if (groupOf(target) == @as(?u32, g.gid)) {
            try say(gpa, r, "Directory {s} already has group {s} set; checking children.", .{ target, g.name });
        } else {
            try say(gpa, r, "Changing group ownership for directory {s} (to {s}).", .{ target, g.name });
        }
        chgrpTree(gpa, target, g.gid) catch |err| {
            const text = try fsText(gpa, target, err);
            defer gpa.free(text);
            try say(gpa, r, "ERROR: chgrp {s} ({d}) failed on {s}: {s}. The installation is licensed and is not in the group that restricts it.", .{ g.name, g.gid, target, text });
            try fail(gpa, r, "FAILED: chgrp to {s} failed on {s}", .{ g.name, base });
        };
        if (otherBits(target) == @as(?u32, 0)) {
            try say(gpa, r, "Directory {s} has no other-bits; checking children.", .{target});
        } else {
            try say(gpa, r, "Closing {s} to others (o-rwx).", .{target});
        }
        closeTree(gpa, target) catch |err| {
            const text = try fsText(gpa, target, err);
            defer gpa.free(text);
            try say(gpa, r, "ERROR: o-rwx failed on {s}, so a licensed installation is still readable by others: {s}", .{ target, text });
            try fail(gpa, r, "FAILED: chmod o-rwx failed on {s}", .{base});
        };
    }
    if (!line.success) {
        if (count == 0) try say(gpa, r, "Nothing under {s} was group-managed, which is expected: {s} did not install.", .{ install_name, shown });
        return;
    }
    if (count == 0) {
        try say(gpa, r, "ERROR: nothing under {s} was group-managed, so the Unix group was applied to no installation at all for {s}.", .{ parent, shown });
        try fail(gpa, r, "FAILED: licensed, nothing under {s} was restricted", .{install_name});
        return;
    }
    if (!seen) {
        var owned: ?[]u8 = null;
        defer if (owned) |w| gpa.free(w);
        const wanted: []const u8 = if (composed) |c| c else blk: {
            const w = try std.fmt.allocPrint(gpa, "version {s}", .{line_version});
            owned = w;
            break :blk w;
        };
        try say(gpa, r, "ERROR: nothing under {s} matches {s}, so the {d} directory(ies) restricted there are other builds and not the one {s} installed.", .{ parent, wanted, count, shown });
        try fail(gpa, r, "FAILED: licensed, {s} not found under {s}", .{ wanted, install_name });
        return;
    }
    if (composed == null) {
        const exact = try std.fs.path.join(gpa, &.{ parent, verstr });
        defer gpa.free(exact);
        if (!fsx.isDir(fsx.cwd, exact, true)) {
            try say(gpa, r, "Note: no directory named exactly {s} under {s}, but version {s} is there and was group-managed.", .{ verstr, install_name, line_version });
        }
    }
}

pub fn apply(gpa: Allocator, cfg: *const Config, line: *const Line) Allocator.Error!Report {
    var r = Report{};
    errdefer r.deinit(gpa);
    const base = lastSlash(line.easyconfig);
    const split = try splitFileName(gpa, base);
    defer split.deinit(gpa);
    if (!isPlainName(split.name)) {
        try say(gpa, &r, "ERROR: '{s}' is not a plain software name. Refusing to touch anything.", .{split.name});
        try fail(gpa, &r, "FAILED: easyconfig name is not a plain directory name", .{});
        try closeLineLogs(gpa, line, &r);
        return r;
    }
    const name = split.name;
    const verstr = split.version;
    const recipe_text: ?[]u8 = if (line.recipe) |p| eb.readTextFile(gpa, p, file_limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    } else null;
    defer if (recipe_text) |t| gpa.free(t);
    const shown = line.recipe orelse line.easyconfig;
    const decision = decide(cfg, name, verstr);
    var group: ?Group = null;
    var untouched = false;
    switch (decision) {
        .not_licensed => try say(gpa, &r, "{s} is not licensed software. No Unix group will be set for this software.", .{name}),
        .untouched => |t| {
            untouched = true;
            try say(gpa, &r, "{s}/{s} is at or above {s}, which enforces its own licence. Leaving its group and permissions alone.", .{ name, verstr, t });
        },
        .group => |g| {
            group = g;
            try say(gpa, &r, "{s} is licensed software. Unix group '{s}' (gid {d}) will be set for {s}/{s}", .{ name, g.name, g.gid, name, verstr });
        },
        .refuse => {
            try say(gpa, &r, "ERROR: {s} is licensed and {s} is below the version that enforces its own licence, but no group is set for '{s}'. Refusing to install licensed software with nothing restricting access to it.", .{ name, verstr, name });
            try fail(gpa, &r, "REFUSED: licensed software with nothing restricting it", .{});
            try closeLineLogs(gpa, line, &r);
            return r;
        },
    }
    if (group != null or untouched) {
        if (line.root) |root| {
            try permissions(gpa, cfg, line, &r, root, name, verstr, shown, recipe_text, group, untouched);
        } else if (group != null) {
            try say(gpa, &r, "ERROR: cannot tell which directory to restrict for {s}: the line names no software root. Refusing to change any group or permissions rather than guessing.", .{shown});
            try fail(gpa, &r, "FAILED: licensed, could not tell which directory to restrict", .{});
        }
    }
    switch (decision) {
        .not_licensed => {},
        else => try closeLineLogs(gpa, line, &r),
    }
    return r;
}

fn trimSlash(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, "/");
}

pub fn softwareRoot(
    gpa: Allocator,
    options: []const []const u8,
    lookup: *const fn (?*anyopaque, []const u8) ?[]const u8,
    ctx: ?*anyopaque,
) Allocator.Error!?[]u8 {
    var i = options.len;
    while (i > 0) {
        i -= 1;
        const prefix = "--installpath-software=";
        if (!std.mem.startsWith(u8, options[i], prefix)) continue;
        const v = options[i][prefix.len..];
        if (v.len == 0) continue;
        const root = trimSlash(v);
        if (root.len == 0) return null;
        return try gpa.dupe(u8, root);
    }
    if (lookup(ctx, "EASYBUILD_INSTALLPATH_SOFTWARE")) |v| if (v.len != 0) {
        const root = trimSlash(v);
        if (root.len == 0) return null;
        return try gpa.dupe(u8, root);
    };
    const install = lookup(ctx, "EASYBUILD_INSTALLPATH") orelse return null;
    if (install.len == 0) return null;
    const made = try std.fmt.allocPrint(gpa, "{s}/software", .{trimSlash(install)});
    const final = trimSlash(made);
    if (final.len == 0) {
        gpa.free(made);
        return null;
    }
    if (final.len == made.len) return made;
    defer gpa.free(made);
    return try gpa.dupe(u8, final);
}

fn firstLower(name: []const u8, buf: *[4]u8) ?[]const u8 {
    if (name.len == 0) return null;
    const c = name[0];
    if (c < 0x80) {
        buf[0] = std.ascii.toLower(c);
        return buf[0..1];
    }
    const len = std.unicode.utf8ByteSequenceLength(c) catch return null;
    if (len > name.len or len > buf.len) return null;
    @memcpy(buf[0..len], name[0..len]);
    return buf[0..len];
}

fn search(gpa: Allocator, dir: []const u8, file: []const u8) Allocator.Error!?[]u8 {
    const kids = sortedChildren(gpa, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var entries: std.ArrayList([]u8) = .empty;
    errdefer {
        for (entries.items) |p| gpa.free(p);
        entries.deinit(gpa);
    }
    var ki: usize = 0;
    while (ki < kids.len) : (ki += 1) {
        const p = kids[ki];
        const base = std.fs.path.basename(p);
        if (base.len > 0 and base[0] == '.') {
            gpa.free(p);
            continue;
        }
        entries.append(gpa, p) catch |err| {
            gpa.free(p);
            ki += 1;
            while (ki < kids.len) : (ki += 1) gpa.free(kids[ki]);
            gpa.free(kids);
            return err;
        };
    }
    gpa.free(kids);
    for (entries.items) |p| {
        const st = fsx.statAt(fsx.cwd, p, false) catch {
            for (entries.items) |q| gpa.free(q);
            entries.deinit(gpa);
            return null;
        };
        if (st.isReg() and std.mem.eql(u8, std.fs.path.basename(p), file)) {
            const found = try gpa.dupe(u8, p);
            for (entries.items) |q| gpa.free(q);
            entries.deinit(gpa);
            return found;
        }
    }
    for (entries.items) |p| {
        const st = fsx.statAt(fsx.cwd, p, false) catch continue;
        if (!st.isDir()) continue;
        if (try search(gpa, p, file)) |found| {
            for (entries.items) |q| gpa.free(q);
            entries.deinit(gpa);
            return found;
        }
    }
    for (entries.items) |q| gpa.free(q);
    entries.deinit(gpa);
    return null;
}

pub fn findRecipe(gpa: Allocator, file: []const u8, roots: []const []const u8) Allocator.Error!?[]u8 {
    if (std.mem.findScalar(u8, file, '/') != null) {
        if (fsx.isFile(fsx.cwd, file, true)) return try gpa.dupe(u8, file);
        return null;
    }
    const split = try splitFileName(gpa, file);
    defer split.deinit(gpa);
    var lbuf: [4]u8 = undefined;
    const letter = firstLower(split.name, &lbuf) orelse return null;
    for (roots) |root| {
        const c1 = try std.fs.path.join(gpa, &.{ root, file });
        defer gpa.free(c1);
        if (fsx.isFile(fsx.cwd, c1, true)) return try gpa.dupe(u8, c1);
        const c2 = try std.fs.path.join(gpa, &.{ root, letter, split.name, file });
        defer gpa.free(c2);
        if (fsx.isFile(fsx.cwd, c2, true)) return try gpa.dupe(u8, c2);
        const c3 = try std.fs.path.join(gpa, &.{ root, split.name, file });
        defer gpa.free(c3);
        if (fsx.isFile(fsx.cwd, c3, true)) return try gpa.dupe(u8, c3);
    }
    for (roots) |root| if (try search(gpa, root, file)) |p| return p;
    return null;
}

pub const InstalledCheck = struct {
    problems: [][]u8 = &.{},
    notes: [][]u8 = &.{},
    ok: [][]u8 = &.{},
    checked: usize = 0,

    pub fn deinit(self: *InstalledCheck, gpa: Allocator) void {
        freePaths(gpa, self.problems);
        freePaths(gpa, self.notes);
        freePaths(gpa, self.ok);
        self.* = .{};
    }
};

fn rwx(bits: u32) [3]u8 {
    return .{
        if (bits & 4 != 0) 'r' else '-',
        if (bits & 2 != 0) 'w' else '-',
        if (bits & 1 != 0) 'x' else '-',
    };
}

pub fn fileContains(gpa: Allocator, path: []const u8, needle: []const u8) (sys.Error || Allocator.Error)!bool {
    if (needle.len == 0) return false;
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    defer sys.close(fd);
    const buf = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(buf);
    const keep = needle.len - 1;
    var have: usize = 0;
    while (true) {
        if (have >= buf.len) return false;
        const n = try sys.read(fd, buf[have..]);
        if (n == 0) return false;
        have += n;
        if (needle.len <= have and std.mem.find(u8, buf[0..have], needle) != null) return true;
        if (keep >= have) continue;
        const from = have - keep;
        std.mem.copyForwards(u8, buf[0 .. have - from], buf[from..have]);
        have -= from;
    }
}

fn staysWithin(gpa: Allocator, root: []const u8, path: []const u8) Allocator.Error!?bool {
    const rr = eb.realpathAlloc(gpa, root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer gpa.free(rr);
    const rp = eb.realpathAlloc(gpa, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer gpa.free(rp);
    if (std.mem.eql(u8, rr, "/")) return rp.len > 1 and rp[0] == '/';
    if (rp.len <= rr.len or !std.mem.startsWith(u8, rp, rr)) return false;
    return rp[rr.len] == '/';
}

fn isElfFile(path: []const u8) sys.Error!bool {
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDONLY }, 0);
    defer sys.close(fd);
    var mag: [4]u8 = undefined;
    const n = try sys.read(fd, &mag);
    return n >= 4 and mag[0] == 0x7f and mag[1] == 'E' and mag[2] == 'L' and mag[3] == 'F';
}

const BinScan = enum { enforced, absent, no_binary };

fn scanBinEvidence(gpa: Allocator, dir: []const u8, needle: []const u8) (sys.Error || Allocator.Error)!BinScan {
    if (needle.len == 0) return .absent;
    const kids = try sortedChildren(gpa, dir);
    defer freePaths(gpa, kids);
    var saw = false;
    var miss = false;
    for (kids) |p| {
        const st = try fsx.statAt(fsx.cwd, p, false);
        if (st.isLink()) continue;
        if (st.isDir()) {
            switch (try scanBinEvidence(gpa, p, needle)) {
                .enforced => saw = true,
                .absent => {
                    saw = true;
                    miss = true;
                },
                .no_binary => {},
            }
            continue;
        }
        if (!st.isReg() or !try isElfFile(p)) continue;
        saw = true;
        if (!try fileContains(gpa, p, needle)) miss = true;
    }
    if (!saw) return .no_binary;
    if (miss) return .absent;
    return .enforced;
}

fn versionTreeClosed(gpa: Allocator, root: []const u8, dir: []const u8, gid: u32) (sys.Error || Allocator.Error)!bool {
    const st = try fsx.statAt(fsx.cwd, dir, true);
    if (!st.isDir() or st.gid != gid or st.perm() & 0o7 != 0) return false;
    const kids = try sortedChildren(gpa, dir);
    defer freePaths(gpa, kids);
    for (kids) |p| {
        const cs = try fsx.statAt(fsx.cwd, p, false);
        if (cs.isLink()) {
            if (try staysWithin(gpa, root, p) != true) return false;
            continue;
        }
        if (cs.isDir()) {
            if (std.mem.eql(u8, dir, root) and std.mem.eql(u8, std.fs.path.basename(p), "easybuild")) continue;
            if (!try versionTreeClosed(gpa, root, p, gid)) return false;
            continue;
        }
        if (cs.gid != gid or cs.perm() & 0o7 != 0) return false;
    }
    return true;
}

fn auditEasybuild(
    gpa: Allocator,
    root: []const u8,
    dir: []const u8,
    problems: *std.ArrayList([]u8),
    name: []const u8,
    verstr: []const u8,
) (sys.Error || Allocator.Error)!void {
    const kids = try sortedChildren(gpa, dir);
    defer freePaths(gpa, kids);
    for (kids) |p| {
        const st = try fsx.statAt(fsx.cwd, p, false);
        if (st.isLink()) {
            if (try staysWithin(gpa, root, p) != true) {
                try problems.append(gpa, try std.fmt.allocPrint(gpa, "logs {s} {s}: symlink leaves the install tree {s}", .{ name, verstr, p }));
            }
            continue;
        }
        if (st.isDir()) {
            if (st.perm() & 0o7 != 0) {
                const bits = rwx(st.perm() & 0o7);
                try problems.append(gpa, try std.fmt.allocPrint(gpa, "logs {s} {s}: other={s} (want ---) {s}", .{ name, verstr, &bits, p }));
            }
            try auditEasybuild(gpa, root, p, problems, name, verstr);
            continue;
        }
        if (!st.isReg() or st.perm() & 0o7 == 0) continue;
        const hit = fileContains(gpa, p, "-DLICENSE=") catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try problems.append(gpa, try std.fmt.allocPrint(gpa, "logs {s} {s}: other-readable file cannot be read {s}", .{ name, verstr, p }));
                continue;
            },
        };
        if (!hit) continue;
        const bits = rwx(st.perm() & 0o7);
        try problems.append(gpa, try std.fmt.allocPrint(gpa, "logs {s} {s}: other={s} (want ---) carries a licence number {s}", .{ name, verstr, &bits, p }));
    }
}

fn filesBelow(gpa: Allocator, dir: []const u8, out: *std.ArrayList([]u8)) Allocator.Error!void {
    const kids = sortedChildren(gpa, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    for (kids, 0..) |p, i| {
        const st = fsx.statAt(fsx.cwd, p, false) catch {
            gpa.free(p);
            continue;
        };
        if (st.isDir()) {
            filesBelow(gpa, p, out) catch |err| {
                gpa.free(p);
                for (kids[i + 1 ..]) |q| gpa.free(q);
                gpa.free(kids);
                return err;
            };
            gpa.free(p);
        } else if (st.isReg()) {
            out.append(gpa, p) catch |err| {
                gpa.free(p);
                for (kids[i + 1 ..]) |q| gpa.free(q);
                gpa.free(kids);
                return err;
            };
        } else gpa.free(p);
    }
    gpa.free(kids);
}

fn wildcard(pat: []const u8, name: []const u8) bool {
    if (pat.len == 0) return name.len == 0;
    if (pat[0] == '*') {
        var i: usize = 0;
        while (i <= name.len) : (i += 1) if (wildcard(pat[1..], name[i..])) return true;
        return false;
    }
    if (name.len == 0 or name[0] != pat[0]) return false;
    return wildcard(pat[1..], name[1..]);
}

pub fn expandRoot(gpa: Allocator, pattern: []const u8) Allocator.Error![][]u8 {
    var found: std.ArrayList([]u8) = .empty;
    errdefer {
        for (found.items) |p| gpa.free(p);
        found.deinit(gpa);
    }
    try found.append(gpa, try gpa.dupe(u8, "/"));
    var it = std.mem.splitScalar(u8, pattern, '/');
    while (it.next()) |comp| {
        if (comp.len == 0) continue;
        var next: std.ArrayList([]u8) = .empty;
        errdefer {
            for (next.items) |p| gpa.free(p);
            next.deinit(gpa);
        }
        if (std.mem.findScalar(u8, comp, '*') == null) {
            for (found.items) |base| {
                const joined = try std.fs.path.join(gpa, &.{ base, comp });
                next.append(gpa, joined) catch |err| {
                    gpa.free(joined);
                    return err;
                };
            }
        } else for (found.items) |base| {
            const entries = sortedChildren(gpa, base) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer freePaths(gpa, entries);
            for (entries) |p| {
                const n = std.fs.path.basename(p);
                if (n.len == 0 or n[0] == '.' or !wildcard(comp, n)) continue;
                const copy = try gpa.dupe(u8, p);
                next.append(gpa, copy) catch |err| {
                    gpa.free(copy);
                    return err;
                };
            }
        }
        for (found.items) |p| gpa.free(p);
        found.deinit(gpa);
        found = next;
    }
    var kept: std.ArrayList([]u8) = .empty;
    errdefer {
        for (kept.items) |p| gpa.free(p);
        kept.deinit(gpa);
    }
    for (found.items, 0..) |p, i| {
        if (fsx.isDir(fsx.cwd, p, true)) {
            try kept.append(gpa, p);
        } else gpa.free(p);
        found.items[i] = p[0..0];
    }
    const out = try kept.toOwnedSlice(gpa);
    found.shrinkRetainingCapacity(0);
    found.deinit(gpa);
    found = .empty;
    return out;
}

fn gnameOf(map: *const std.AutoHashMapUnmanaged(u32, []const u8), gid: u32, buf: *[16]u8) []const u8 {
    if (map.get(gid)) |n| return n;
    return std.fmt.bufPrint(buf, "{d}", .{gid}) catch "0";
}

fn withFileName(gpa: Allocator, path: []const u8, name: []const u8) Allocator.Error![]u8 {
    const dir = std.fs.path.dirname(path) orelse return gpa.dupe(u8, name);
    if (std.mem.eql(u8, dir, "/")) return std.fmt.allocPrint(gpa, "/{s}", .{name});
    return std.fs.path.join(gpa, &.{ dir, name });
}

fn dirEmpty(gpa: Allocator, path: []const u8) Allocator.Error!?bool {
    const kids = sortedChildren(gpa, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer freePaths(gpa, kids);
    return kids.len == 0;
}

pub fn checkInstalled(
    gpa: Allocator,
    cfg: *const Config,
    evidence: *const std.StringHashMapUnmanaged([]const u8),
    group_names: *const std.AutoHashMapUnmanaged(u32, []const u8),
    roots: []const []const u8,
) Allocator.Error!InstalledCheck {
    var problems: std.ArrayList([]u8) = .empty;
    var notes: std.ArrayList([]u8) = .empty;
    var ok: std.ArrayList([]u8) = .empty;
    errdefer {
        for (problems.items) |s| gpa.free(s);
        problems.deinit(gpa);
        for (notes.items) |s| gpa.free(s);
        notes.deinit(gpa);
        for (ok.items) |s| gpa.free(s);
        ok.deinit(gpa);
    }
    var checked: usize = 0;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    var trees: std.ArrayList([]u8) = .empty;
    defer {
        for (trees.items) |t| gpa.free(t);
        trees.deinit(gpa);
    }
    for (roots) |r| {
        const real = eb.realpathAlloc(gpa, r) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try gpa.dupe(u8, r),
        };
        if (!fsx.isDir(fsx.cwd, real, true)) {
            gpa.free(real);
            continue;
        }
        const gop = try seen.getOrPut(gpa, real);
        if (gop.found_existing) {
            gpa.free(real);
            continue;
        }
        try trees.append(gpa, real);
    }
    var keys: std.ArrayList([]const u8) = .empty;
    defer keys.deinit(gpa);
    var git = cfg.groups.iterator();
    while (git.next()) |ent| try keys.append(gpa, ent.key_ptr.*);
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    for (trees.items) |root| {
        for (keys.items) |name| {
            const want = cfg.groups.get(name).?;
            const parent = try std.fs.path.join(gpa, &.{ root, name });
            defer gpa.free(parent);
            const pm = fsx.statAt(fsx.cwd, parent, false) catch continue;
            if (!pm.isDir()) continue;
            const threshold = cfg.below.get(name) orelse "";
            const versions = try dirsUnder(gpa, parent);
            defer freePaths(gpa, versions);
            var want_parent: u32 = 0;
            for (versions) |d| {
                const ver = std.fs.path.basename(d);
                if (threshold.len != 0 and !groupApplies(versionOfInstall(ver), threshold)) want_parent = 0o1;
            }
            if (pm.gid != want.gid or pm.perm() & 0o7 != want_parent) {
                var abuf: [16]u8 = undefined;
                const got_rwx = rwx(pm.perm() & 0o7);
                const want_rwx = rwx(want_parent);
                try problems.append(gpa, try std.fmt.allocPrint(gpa, "parent {s}: group={s} other={s} (want group={s} other={s}) {s}", .{
                    name,
                    gnameOf(group_names, pm.gid, &abuf),
                    &got_rwx,
                    want.name,
                    &want_rwx,
                    parent,
                }));
            }
            for (versions) |d| {
                checked += 1;
                const verstr = std.fs.path.basename(d);
                const m = fsx.statAt(fsx.cwd, d, false) catch continue;
                if (m.isLink() or !m.isDir()) {
                    try problems.append(gpa, try std.fmt.allocPrint(gpa, "group {s} {s}: version path is not a real directory {s}", .{ name, verstr, d }));
                    continue;
                }
                const gid = m.gid;
                const other = m.perm() & 0o7;
                const logs = try std.fs.path.join(gpa, &.{ d, "easybuild" });
                defer gpa.free(logs);
                if (fsx.statAt(fsx.cwd, logs, false)) |lm| {
                    if (lm.isLink()) {
                        try problems.append(gpa, try std.fmt.allocPrint(gpa, "logs {s} {s}: easybuild/ is a symlink {s}", .{ name, verstr, logs }));
                    } else if (lm.isDir()) {
                        if (lm.perm() & 0o7 != 0) {
                            const bits = rwx(lm.perm() & 0o7);
                            try problems.append(gpa, try std.fmt.allocPrint(gpa, "logs {s} {s}: easybuild/ other={s} (want ---) {s}", .{ name, verstr, &bits, logs }));
                        }
                        auditEasybuild(gpa, d, logs, &problems, name, verstr) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => try problems.append(gpa, try std.fmt.allocPrint(gpa, "logs {s} {s}: cannot inspect {s}: {s}", .{ name, verstr, logs, @errorName(err) })),
                        };
                    }
                } else |_| {}
                const exempt = threshold.len != 0 and !groupApplies(versionOfInstall(verstr), threshold);
                var nbuf: [16]u8 = undefined;
                const gn = gnameOf(group_names, gid, &nbuf);
                const ob = rwx(other);
                if (exempt) {
                    const ev = evidence.get(name) orelse {
                        try problems.append(gpa, try std.fmt.allocPrint(gpa, "exempt {s} {s}: group={s} other={s}, at or above {s} with no licences.evidence for {s}, so nothing can tell whether it enforces its own licence; add the evidence, or remove the threshold so the group applies {s}", .{ name, verstr, gn, &ob, threshold, name, d }));
                        continue;
                    };
                    if (try dirEmpty(gpa, d)) |empty| if (empty) {
                        try notes.append(gpa, try std.fmt.allocPrint(gpa, "{s} {s}: nothing installed here; stale build directory", .{ name, verstr }));
                        continue;
                    };
                    const bin = try std.fs.path.join(gpa, &.{ d, "bin" });
                    defer gpa.free(bin);
                    if (!fsx.isDir(fsx.cwd, bin, true)) {
                        try problems.append(gpa, try std.fmt.allocPrint(gpa, "exempt {s} {s}: no bin/ to check for licence enforcement {s}", .{ name, verstr, d }));
                        continue;
                    }
                    const scan = scanBinEvidence(gpa, bin, ev) catch |err| {
                        if (err == error.OutOfMemory) return error.OutOfMemory;
                        try notes.append(gpa, try std.fmt.allocPrint(gpa, "{s} {s}: cannot read bin/ to check licence enforcement", .{ name, verstr }));
                        continue;
                    };
                    switch (scan) {
                        .enforced => try ok.append(gpa, try std.fmt.allocPrint(gpa, "exempt {s} {s}: group={s} other={s} (enforces its own licence)", .{ name, verstr, gn, &ob })),
                        .absent, .no_binary => try problems.append(gpa, try std.fmt.allocPrint(gpa, "exempt {s} {s}: group={s} other={s} NO LICENCE ENFORCEMENT: at or above the {s} threshold {s}, so no group is applied, and its binaries do not carry the vendor's licence check; restrict it under the group or remove it {s}", .{ name, verstr, gn, &ob, name, threshold, d })),
                    }
                    continue;
                }
                const version = versionOfInstall(verstr);
                if (threshold.len != 0 and !plainVersion(version)) {
                    try notes.append(gpa, try std.fmt.allocPrint(gpa, "{s} {s}: version cannot be compared with {s}; treated as group-managed", .{ name, verstr, threshold }));
                }
                const closed = versionTreeClosed(gpa, d, d, want.gid) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    try notes.append(gpa, try std.fmt.allocPrint(gpa, "{s} {s}: cannot walk {s} to check the group", .{ name, verstr, d }));
                    continue;
                };
                if (closed) {
                    try ok.append(gpa, try std.fmt.allocPrint(gpa, "group {s} {s}: group={s} other=---", .{ name, verstr, want.name }));
                } else {
                    try problems.append(gpa, try std.fmt.allocPrint(gpa, "group {s} {s}: group={s} other={s} (want group={s} other=---) {s}", .{ name, verstr, gn, &ob, want.name, d }));
                }
            }
        }
        if (!std.mem.eql(u8, std.fs.path.basename(root), "software")) continue;
        const tree_logs = try withFileName(gpa, root, "logs");
        defer gpa.free(tree_logs);
        var files: std.ArrayList([]u8) = .empty;
        defer {
            for (files.items) |f| gpa.free(f);
            files.deinit(gpa);
        }
        try filesBelow(gpa, tree_logs, &files);
        for (files.items) |f| {
            const m = fsx.statAt(fsx.cwd, f, false) catch continue;
            if (m.perm() & 0o7 == 0) continue;
            const hit = fileContains(gpa, f, "-DLICENSE=") catch false;
            if (!hit) continue;
            const bits = rwx(m.perm() & 0o7);
            try problems.append(gpa, try std.fmt.allocPrint(gpa, "logs {s}: other={s} (want ---) carries a licence number {s}", .{ std.fs.path.basename(f), &bits, f }));
        }
    }
    return .{
        .problems = try problems.toOwnedSlice(gpa),
        .notes = try notes.toOwnedSlice(gpa),
        .ok = try ok.toOwnedSlice(gpa),
        .checked = checked,
    };
}

pub const RecipeCheck = struct {
    problems: [][]u8 = &.{},
    notes: [][]u8 = &.{},
    restricted: usize = 0,
    exempt: usize = 0,

    pub fn deinit(self: *RecipeCheck, gpa: Allocator) void {
        freePaths(gpa, self.problems);
        freePaths(gpa, self.notes);
        self.* = .{};
    }
};

fn quotedPatches(gpa: Allocator, s: []const u8) Allocator.Error![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |w| gpa.free(w);
        out.deinit(gpa);
    }
    var rest = s;
    while (std.mem.findAny(u8, rest, "'\"")) |i| {
        const q = rest[i];
        const after = rest[i + 1 ..];
        const j = std.mem.findScalar(u8, after, q) orelse break;
        const word = after[0..j];
        if (std.mem.endsWith(u8, word, ".patch") and std.mem.findAny(u8, word, "'\"") == null) {
            try out.append(gpa, try gpa.dupe(u8, word));
        }
        rest = after[j + 1 ..];
    }
    return out.toOwnedSlice(gpa);
}

pub fn appliedPatches(gpa: Allocator, text: []const u8) Allocator.Error![][]u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    while (lines.next()) |raw| {
        const l = stripCr(raw);
        if (!assigns(l, "patches")) continue;
        const open = std.mem.findScalar(u8, l, '[') orelse break;
        const first_raw = l[open + 1 ..];
        const hash = std.mem.findScalar(u8, first_raw, '#');
        const first = if (hash) |h| first_raw[0..h] else first_raw;
        if (std.mem.findScalar(u8, first, ']')) |close| {
            try body.appendSlice(gpa, first[0..close]);
            break;
        }
        try body.appendSlice(gpa, first);
        try body.append(gpa, '\n');
        while (lines.next()) |raw2| {
            const l2 = stripCr(raw2);
            if (l2.len > 0 and l2[0] == ']') break;
            const cut = if (std.mem.findScalar(u8, l2, '#')) |h| l2[0..h] else l2;
            try body.appendSlice(gpa, cut);
            try body.append(gpa, '\n');
        }
        break;
    }
    return quotedPatches(gpa, body.items);
}

fn majorMinor(v: []const u8) []const u8 {
    var dots: usize = 0;
    for (v, 0..) |c, i| if (c == '.') {
        dots += 1;
        if (dots == 2) return v[0..i];
    };
    return v;
}

fn resolveTemplates(gpa: Allocator, patch: []const u8, text: []const u8) Allocator.Error![]u8 {
    var version: ?[]const u8 = null;
    var name: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const l = stripCr(raw);
        if (version == null) {
            if (literalAssign(l, "version")) |v| version = v;
        }
        if (name == null) {
            if (literalAssign(l, "name")) |v| name = v;
        }
    }
    var p = try gpa.dupe(u8, patch);
    if (version) |v| {
        p = try replaceOwned(gpa, p, "%(version)s", v);
        p = try replaceOwned(gpa, p, "%(version_major_minor)s", majorMinor(v));
    }
    if (name) |n| {
        p = try replaceOwned(gpa, p, "%(name)s", n);
        const lower = asciiLower(gpa, n) catch |err| {
            gpa.free(p);
            return err;
        };
        defer gpa.free(lower);
        p = try replaceOwned(gpa, p, "%(namelower)s", lower);
    }
    return p;
}

fn containsStr(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

fn sortOwned(items: [][]u8) void {
    std.mem.sort([]u8, items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
}

fn uniqueOwned(gpa: Allocator, items: *std.ArrayList([]u8)) void {
    if (items.items.len == 0) return;
    sortOwned(items.items);
    var w: usize = 1;
    for (items.items[1..]) |s| {
        if (std.mem.eql(u8, s, items.items[w - 1])) gpa.free(s) else {
            items.items[w] = s;
            w += 1;
        }
    }
    items.shrinkRetainingCapacity(w);
}

fn joinSep(gpa: Allocator, parts: []const []const u8, sep: []const u8) Allocator.Error![]u8 {
    if (parts.len == 0) return gpa.dupe(u8, "");
    var n: usize = sep.len * (parts.len - 1);
    for (parts) |p| n += p.len;
    const out = try gpa.alloc(u8, n);
    var i: usize = 0;
    for (parts, 0..) |p, k| {
        if (k > 0) {
            @memcpy(out[i..][0..sep.len], sep);
            i += sep.len;
        }
        @memcpy(out[i..][0..p.len], p);
        i += p.len;
    }
    return out;
}

fn orphanPatches(gpa: Allocator, text: []const u8, applied: []const []const u8) Allocator.Error![][]u8 {
    const mentioned = try quotedPatches(gpa, text);
    var resolved_m: std.ArrayList([]u8) = .empty;
    errdefer {
        for (resolved_m.items) |s| gpa.free(s);
        resolved_m.deinit(gpa);
    }
    for (mentioned) |p| try resolved_m.append(gpa, try resolveTemplates(gpa, p, text));
    freePaths(gpa, mentioned);
    uniqueOwned(gpa, &resolved_m);
    var resolved_a: std.ArrayList([]u8) = .empty;
    defer {
        for (resolved_a.items) |s| gpa.free(s);
        resolved_a.deinit(gpa);
    }
    for (applied) |p| try resolved_a.append(gpa, try resolveTemplates(gpa, p, text));
    uniqueOwned(gpa, &resolved_a);
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |s| gpa.free(s);
        out.deinit(gpa);
    }
    for (resolved_m.items) |s| {
        if (!containsStr(resolved_a.items, s)) try out.append(gpa, try gpa.dupe(u8, s));
    }
    for (resolved_m.items) |s| gpa.free(s);
    resolved_m.deinit(gpa);
    sortOwned(out.items);
    return out.toOwnedSlice(gpa);
}

fn withAppliedPatches(gpa: Allocator, recipe: []const u8, text: []const u8, applied: []const []const u8) Allocator.Error![]u8 {
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(gpa);
    try body.appendSlice(gpa, text);
    const dir = std.fs.path.dirname(recipe) orelse ".";
    for (applied) |p| {
        const resolved = try resolveTemplates(gpa, p, text);
        defer gpa.free(resolved);
        const names = [_][]const u8{ p, resolved };
        for (names) |name| {
            const full = try std.fs.path.join(gpa, &.{ dir, name });
            defer gpa.free(full);
            const t = eb.readTextFile(gpa, full, file_limit) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer gpa.free(t);
            try body.append(gpa, '\n');
            try body.appendSlice(gpa, t);
            break;
        }
    }
    return body.toOwnedSlice(gpa);
}

fn declaredNameProblem(gpa: Allocator, cfg: *const Config, name: []const u8, base: []const u8, text: []const u8, problems: *std.ArrayList([]u8), notes: *std.ArrayList([]u8)) Allocator.Error!void {
    const inner = declaredName(text) orelse return;
    if (std.mem.eql(u8, inner, name)) return;
    const own = if (cfg.groups.get(name)) |g| g.name else null;
    if (cfg.groups.get(inner)) |g| {
        const same = if (own) |o| std.mem.eql(u8, o, g.name) else false;
        if (!same) {
            try problems.append(gpa, try std.fmt.allocPrint(gpa, "{s}: the file name gives `{s}` (group {s}), but the recipe declares name = '{s}', whose group is {s}; that directory belongs to other licensed software, so fix the name or the file name", .{ base, name, own orelse "none", inner, g.name }));
        } else {
            try notes.append(gpa, try std.fmt.allocPrint(gpa, "{s}: declares name = '{s}' while its file name gives `{s}`; both have the same group, so the group lands on the right tree", .{ base, inner, name }));
        }
    } else {
        try problems.append(gpa, try std.fmt.allocPrint(gpa, "{s}: the group is looked up under `{s}`, from the file name, but the recipe declares name = '{s}', the directory it installs into, and `{s}` has no group; add `{s}` to licences.groups or rename the easyconfig", .{ base, name, inner, inner, inner }));
    }
}

pub fn checkRecipes(gpa: Allocator, cfg: *const Config, exempt: []const []const u8, repo: []const u8) (sys.Error || Allocator.Error || error{ StreamTooLong, InvalidUtf8 })!RecipeCheck {
    var by_name: std.StringHashMapUnmanaged(std.ArrayList([]u8)) = .empty;
    defer {
        var it = by_name.iterator();
        while (it.next()) |ent| {
            gpa.free(ent.key_ptr.*);
            for (ent.value_ptr.items) |p| gpa.free(p);
            ent.value_ptr.deinit(gpa);
        }
        by_name.deinit(gpa);
    }
    const letters = try sortedChildren(gpa, repo);
    defer freePaths(gpa, letters);
    for (letters) |letter| {
        const lname = std.fs.path.basename(letter);
        if (!(lname.len == 1 and std.ascii.isLower(lname[0])) or !fsx.isDir(fsx.cwd, letter, true)) continue;
        const dirs = try sortedChildren(gpa, letter);
        defer freePaths(gpa, dirs);
        for (dirs) |dir| {
            if (!fsx.isDir(fsx.cwd, dir, true)) continue;
            const files = try sortedChildren(gpa, dir);
            defer freePaths(gpa, files);
            for (files) |f| {
                const base = std.fs.path.basename(f);
                if (!std.unicode.utf8ValidateSlice(base) or !std.mem.endsWith(u8, base, ".eb")) continue;
                if (!fsx.isFile(fsx.cwd, f, true)) continue;
                const dash = std.mem.findScalar(u8, base, '-') orelse base.len;
                const name = base[0..dash];
                if (by_name.getPtr(name)) |list| {
                    const owned_path = try gpa.dupe(u8, f);
                    list.append(gpa, owned_path) catch |err| {
                        gpa.free(owned_path);
                        return err;
                    };
                } else {
                    const owned_name = try gpa.dupe(u8, name);
                    const owned_path = gpa.dupe(u8, f) catch |err| {
                        gpa.free(owned_name);
                        return err;
                    };
                    var list: std.ArrayList([]u8) = .empty;
                    list.append(gpa, owned_path) catch |err| {
                        gpa.free(owned_path);
                        gpa.free(owned_name);
                        return err;
                    };
                    by_name.put(gpa, owned_name, list) catch |err| {
                        gpa.free(owned_path);
                        list.deinit(gpa);
                        gpa.free(owned_name);
                        return err;
                    };
                }
            }
        }
    }
    var problems: std.ArrayList([]u8) = .empty;
    var notes: std.ArrayList([]u8) = .empty;
    errdefer {
        for (problems.items) |s| gpa.free(s);
        problems.deinit(gpa);
        for (notes.items) |s| gpa.free(s);
        notes.deinit(gpa);
    }
    var restricted: usize = 0;
    var exempt_n: usize = 0;
    const licensed = try gpa.alloc([]const u8, cfg.licensed.len);
    defer gpa.free(licensed);
    @memcpy(licensed, cfg.licensed);
    std.mem.sort([]const u8, licensed, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    var uniq: std.ArrayList([]const u8) = .empty;
    defer uniq.deinit(gpa);
    for (licensed) |n| {
        if (uniq.items.len == 0 or !std.mem.eql(u8, uniq.items[uniq.items.len - 1], n)) try uniq.append(gpa, n);
    }
    for (uniq.items) |name| {
        const files = by_name.get(name) orelse {
            try notes.append(gpa, try std.fmt.allocPrint(gpa, "{s} is licensed and has no easyconfig in the repository", .{name}));
            continue;
        };
        for (files.items) |f| {
            const base = std.fs.path.basename(f);
            const text = try eb.readTextFile(gpa, f, file_limit);
            defer gpa.free(text);
            try declaredNameProblem(gpa, cfg, name, base, text, &problems, &notes);
            const split = try splitFileName(gpa, base);
            defer split.deinit(gpa);
            switch (decide(cfg, name, split.version)) {
                .untouched => |t| {
                    exempt_n += 1;
                    const version = versionOfInstall(split.version);
                    const applied = try appliedPatches(gpa, text);
                    defer freePaths(gpa, applied);
                    const orphans = try orphanPatches(gpa, text, applied);
                    defer freePaths(gpa, orphans);
                    if (orphans.len != 0) {
                        const list = try joinSep(gpa, orphans, ", ");
                        defer gpa.free(list);
                        try problems.append(gpa, try std.fmt.allocPrint(gpa, "{s}: names {s} outside `patches`, so EasyBuild does not apply it; version {s} is at or above the {s} threshold {s}, so nothing else restricts it, and a licence patch dropped this way publishes an installation with no key check", .{ base, list, version, name, t }));
                    }
                    const body = try withAppliedPatches(gpa, f, text, applied);
                    defer gpa.free(body);
                    var missing: std.ArrayList([]const u8) = .empty;
                    defer missing.deinit(gpa);
                    for (key_check_all) |k| if (std.mem.find(u8, body, k) == null) try missing.append(gpa, k);
                    var any = false;
                    for (key_check_any) |k| if (std.mem.find(u8, body, k) != null) {
                        any = true;
                    };
                    if (!any) try missing.append(gpa, "-lcrypto or -lssl");
                    if (missing.items.len != 0) {
                        const list = try joinSep(gpa, missing.items, ", ");
                        defer gpa.free(list);
                        try problems.append(gpa, try std.fmt.allocPrint(gpa, "{s}: version {s} is at or above the {s} threshold {s}, so no group is applied, but the recipe and the patches it applies do not carry {s}; it either enforces its own licence or the threshold is wrong", .{ base, version, name, t, list }));
                    }
                },
                .group => restricted += 1,
                .refuse => if (containsStr(exempt, name)) {
                    try notes.append(gpa, try std.fmt.allocPrint(gpa, "{s}: {s} is exempt in licences.exempt and gets no group", .{ base, name }));
                } else {
                    try problems.append(gpa, try std.fmt.allocPrint(gpa, "{s}: {s} is licensed, {s} is below its threshold or it has none, and no group is set for it; nothing would restrict access to this installation", .{ base, name, versionOfInstall(split.version) }));
                },
                .not_licensed => {},
            }
        }
    }
    return .{
        .problems = try problems.toOwnedSlice(gpa),
        .notes = try notes.toOwnedSlice(gpa),
        .restricted = restricted,
        .exempt = exempt_n,
    };
}

pub const StepArgs = struct {
    easyconfig: []const u8 = "",
    recipe: ?[]const u8 = null,
    status: []const u8 = "",
    options: []const []const u8 = &.{},
    log_dir: []const u8 = "",
    stem: []const u8 = "",
    licensed: []const []const u8 = &.{},
    groups: []const []const u8 = &.{},
    below: []const []const u8 = &.{},
    robot_paths_from_eb: bool = false,
};

fn parseGroup(g: []const u8) ?struct { name: []const u8, gname: []const u8, gid: u32 } {
    const eq = std.mem.findScalar(u8, g, '=') orelse return null;
    const name = g[0..eq];
    const rest = g[eq + 1 ..];
    const colon = std.mem.findScalarLast(u8, rest, ':') orelse return null;
    const gname = rest[0..colon];
    if (name.len == 0 or gname.len == 0) return null;
    const gid = std.fmt.parseInt(u32, rest[colon + 1 ..], 10) catch return null;
    return .{ .name = name, .gname = gname, .gid = gid };
}

fn parseConfig(gpa: Allocator, a: *const StepArgs) Allocator.Error!union(enum) { ok: Config, err: []u8 } {
    var cfg = Config{ .licensed = a.licensed };
    errdefer cfg.deinit(gpa);
    for (a.groups) |g| {
        const parsed = parseGroup(g) orelse {
            return .{ .err = try std.fmt.allocPrint(gpa, "--group {s}: expected NAME=GROUP:GID", .{g}) };
        };
        try cfg.groups.put(gpa, parsed.name, .{ .name = parsed.gname, .gid = parsed.gid });
    }
    for (a.below) |b| {
        const eq = std.mem.findScalar(u8, b, '=') orelse {
            return .{ .err = try std.fmt.allocPrint(gpa, "--below {s}: expected NAME=VERSION", .{b}) };
        };
        const n = b[0..eq];
        const v = b[eq + 1 ..];
        if (n.len == 0 or v.len == 0) {
            return .{ .err = try std.fmt.allocPrint(gpa, "--below {s}: expected NAME=VERSION", .{b}) };
        }
        try cfg.below.put(gpa, n, v);
    }
    return .{ .ok = cfg };
}

fn processGetenv(_: ?*anyopaque, name: []const u8) ?[]const u8 {
    const envp: zc.proc.Envp = @ptrCast(std.c.environ);
    const v = zc.env.Env.fromEnvp(envp).get(name) orelse return null;
    if (!std.unicode.utf8ValidateSlice(v)) return null;
    return v;
}

fn stepInner(gpa: Allocator, a: *const StepArgs) Allocator.Error!i32 {
    const parsed = try parseConfig(gpa, a);
    var cfg = switch (parsed) {
        .err => |e| {
            defer gpa.free(e);
            zc.cli.print(2, "eb-pipeline: {s}\n", .{e});
            return @as(i32, eb.Exit.refused);
        },
        .ok => |c| c,
    };
    defer cfg.deinit(gpa);
    const base = lastSlash(a.easyconfig);
    var recipe_owned: ?[]u8 = null;
    defer if (recipe_owned) |p| gpa.free(p);
    var recipe: ?[]const u8 = null;
    if (a.recipe) |p| if (fsx.isFile(fsx.cwd, p, true)) {
        recipe = p;
    };
    if (recipe == null) if (try findRecipe(gpa, a.easyconfig, &.{})) |p| {
        recipe_owned = p;
        recipe = p;
    };
    if (recipe == null and a.robot_paths_from_eb) {
        if (exec_mod.ebRobotPaths(gpa)) |got| switch (got) {
            .ok => |roots| {
                defer {
                    for (roots) |r| gpa.free(r);
                    gpa.free(roots);
                }
                const view = try gpa.alloc([]const u8, roots.len);
                defer gpa.free(view);
                for (roots, 0..) |r, i| view[i] = r;
                if (try findRecipe(gpa, base, view)) |p| {
                    recipe_owned = p;
                    recipe = p;
                }
            },
            .err => |e| {
                defer gpa.free(e);
                zc.cli.out("note: {s}; the recipe's declared name is not read\n", .{e});
            },
        } else |err| {
            const detail = if (sys.asError(err)) |se| try eb.formatOsError(gpa, se) else try gpa.dupe(u8, @errorName(err));
            defer gpa.free(detail);
            zc.cli.out("note: {s}; the recipe's declared name is not read\n", .{detail});
        }
    }
    const root = try softwareRoot(gpa, a.options, processGetenv, null);
    defer if (root) |p| gpa.free(p);
    const line = Line{
        .easyconfig = a.easyconfig,
        .recipe = recipe,
        .success = std.mem.eql(u8, a.status, "success"),
        .root = root,
        .log_dir = a.log_dir,
        .stem = a.stem,
    };
    var report = try apply(gpa, &cfg, &line);
    defer report.deinit(gpa);
    for (report.out.items) |l| zc.cli.out("{s}\n", .{l});
    for (report.failures.items) |f| zc.cli.out("licence: {s}\n", .{f});
    return if (report.failures.items.len == 0) 0 else 1;
}

/// `exec licence-apply`: 0 when nothing counts against the line, 1 when
/// something does, 78 for arguments it cannot use.
pub fn step(gpa: Allocator, a: *const StepArgs) i32 {
    return stepInner(gpa, a) catch |err| {
        zc.cli.print(2, "eb-pipeline: {s}\n", .{@errorName(err)});
        return 1;
    };
}

fn mkdirAll(path: []const u8) sys.Error!void {
    if (path.len == 0 or path.len >= sys.path_max) return error.NameTooLong;
    var buf: [sys.path_max:0]u8 = undefined;
    @memcpy(buf[0..path.len], path);
    var i: usize = if (path[0] == '/') 1 else 0;
    while (i <= path.len) : (i += 1) {
        if (i == path.len or path[i] == '/') {
            if (i == 0) continue;
            buf[i] = 0;
            const rc = linux.mkdirat(linux.AT.FDCWD, buf[0..i :0].ptr, 0o755);
            const e = linux.errno(rc);
            if (e != .SUCCESS and e != .EXIST) return sys.failErrno(e);
            if (i < path.len) buf[i] = '/';
        }
    }
}

fn writeFile(path: []const u8, body: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| if (d.len != 0) try mkdirAll(d);
    const fd = try sys.openat(fsx.cwd, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, body);
}

fn setMode(path: []const u8, mode: u32) !void {
    var buf: [sys.path_max:0]u8 = undefined;
    const z = try sys.z(&buf, path);
    _ = try sys.call(linux.fchmodat, .{ linux.AT.FDCWD, z.ptr, mode });
}

fn writeRel(gpa: Allocator, root: []const u8, rel: []const u8, body: []const u8) !void {
    const full = try std.fs.path.join(gpa, &.{ root, rel });
    defer gpa.free(full);
    try writeFile(full, body);
}

fn modeRel(gpa: Allocator, root: []const u8, rel: []const u8, mode: u32) !void {
    const full = try std.fs.path.join(gpa, &.{ root, rel });
    defer gpa.free(full);
    try setMode(full, mode);
}

fn freeStrs(gpa: Allocator, items: [][]u8) void {
    freePaths(gpa, items);
}

fn recipeCfg(gpa: Allocator) !Config {
    var cfg = Config{ .licensed = &.{ "VASP6", "NBO7", "Stata" } };
    errdefer cfg.deinit(gpa);
    try cfg.groups.put(gpa, "VASP6", .{ .name = "vasp6", .gid = 10 });
    try cfg.groups.put(gpa, "NBO7", .{ .name = "nbo7", .gid = 11 });
    try cfg.groups.put(gpa, "NBO", .{ .name = "nbo7", .gid = 11 });
    try cfg.below.put(gpa, "VASP6", "6.6.1");
    return cfg;
}

fn installedCfg(gpa: Allocator, gid: u32) !Config {
    var cfg = Config{ .licensed = &.{"VASP6"} };
    errdefer cfg.deinit(gpa);
    try cfg.groups.put(gpa, "VASP6", .{ .name = "vasp6", .gid = gid });
    try cfg.below.put(gpa, "VASP6", "6.6.1");
    return cfg;
}

test "versions order as sort -V does" {
    const pairs = [_][2][]const u8{
        .{ "6.5.1", "6.6.1" },
        .{ "6.9.0", "6.10.0" },
        .{ "5.4.4", "5.4.4.pl2" },
        .{ "6.6.1", "6.6.1.pl2" },
        .{ "6.6.1.pl2", "6.6.1.1" },
        .{ "6.6.pl1", "6.6.1" },
        .{ "6.6.1.pl02", "6.6.1.pl2" },
    };
    for (pairs) |p| {
        try std.testing.expect(versionLt(p[0], p[1]));
        try std.testing.expect(!versionLt(p[1], p[0]));
    }
    try std.testing.expect(!versionLt("6.6.1", "6.6.1"));
}

test "only plain versions are ever exempt" {
    for ([_][]const u8{ "6.06.1", "2023a", "v1806", "git", "6.6.1rc1", "" }) |v| {
        try std.testing.expect(groupApplies(v, "6.6.1"));
    }
    try std.testing.expect(!groupApplies("6.6.1", "6.6.1"));
    try std.testing.expect(!groupApplies("6.6.1.pl2", "6.6.1"));
    try std.testing.expect(groupApplies("6.5.1", "6.6.1"));
    try std.testing.expect(groupApplies("6.6.1", "6.6.x"));
}

test "file names split as EasyBuild names them" {
    const gpa = std.testing.allocator;
    const rows = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "RELION-3.1.0-intelcuda-2020a.eb", "RELION", "3.1.0-intelcuda-2020a" },
        .{ "Gdk-Pixbuf-2.42.6-GCCcore-10.3.0.eb", "Gdk-Pixbuf", "2.42.6-GCCcore-10.3.0" },
        .{ "OpenFOAM-" ++ "v1806-foss-2018b.eb", "OpenFOAM", "v1806-foss-2018b" },
        .{ "remotevis-git.eb", "remotevis", "git" },
        .{ "foo-bar-baz.eb", "foo", "bar-baz" },
        .{ "VASP6-6.6.1.pl2-foss-2025a.eb", "VASP6", "6.6.1.pl2-foss-2025a" },
        .{ "foo.eb", "foo", "" },
    };
    for (rows) |row| {
        const got = try splitFileName(gpa, row[0]);
        defer got.deinit(gpa);
        try std.testing.expectEqualStrings(row[1], got.name);
        try std.testing.expectEqualStrings(row[2], got.version);
    }
}

test "plain names are one component" {
    for ([_][]const u8{ "NBO", "VASP6", "Gdk-Pixbuf", "a.b+c_d" }) |n| try std.testing.expect(isPlainName(n));
    for ([_][]const u8{ "", ".", "..", "-x", "a/b", "/abs", ".hidden", "a b" }) |n| try std.testing.expect(!isPlainName(n));
}

test "the composed directory follows the recipe" {
    const gpa = std.testing.allocator;
    const nbo = "name = 'NBO'\nversion = '7.0.10'\n\ntoolchain = {'name': 'GCC', 'version': '14.2.0'}\n";
    const a = (try composedInstallDir(gpa, nbo)).?;
    defer gpa.free(a);
    try std.testing.expectEqualStrings("7.0.10-GCC-14.2.0", a);
    try std.testing.expectEqualStrings("NBO", declaredName(nbo).?);
    const sfx = "name = 'VASP6'\nversion = '6.4.3'\nversionsuffix = '-VASPsol-VTST'\ntoolchain = {'name': 'foss', 'version': '2024a'}\n";
    const b = (try composedInstallDir(gpa, sfx)).?;
    defer gpa.free(b);
    try std.testing.expectEqualStrings("6.4.3-foss-2024a-VASPsol-VTST", b);
    const sys_tc = "name = 'X'\nversion = '1.0'  # c\ntoolchain = SYSTEM\nversionsuffix = '-%(namelower)s'\n";
    const c = (try composedInstallDir(gpa, sys_tc)).?;
    defer gpa.free(c);
    try std.testing.expectEqualStrings("1.0-x", c);
    const consts = "name = 'X'\nversion = '1.0'\ntoolchain = EASYCONFIG_CONSTANTS['SYSTEM']\n";
    const d = (try composedInstallDir(gpa, consts)).?;
    defer gpa.free(d);
    try std.testing.expectEqualStrings("1.0", d);
    try std.testing.expect((try composedInstallDir(gpa, "version = '1.0'\nversionsuffix = local_suffix\n")) == null);
    try std.testing.expect((try composedInstallDir(gpa, "version = local_v\n")) == null);
    try std.testing.expect((try composedInstallDir(gpa, "version = '1.0'\ntoolchain = {'name': 'foss'}\n")) == null);
    try std.testing.expect((try composedInstallDir(gpa, "version = '1.0'\nversionsuffix = '-%(pyshortver)s'\n")) == null);
}

test "the install directory follows the recipe rather than the easyconfig file name" {
    const gpa = std.testing.allocator;
    const openfoam =
        \\name = 'OpenFOAM'
        \\version = 'v1806'
        \\toolchain = {'name': 'foss', 'version': '2018b'}
    ;
    const a = (try installSubdir(gpa, openfoam)).?;
    defer gpa.free(a);
    try std.testing.expectEqualStrings("OpenFOAM/v1806-foss-2018b", a);
    const from_file = (try eb.moduleRel(gpa, "OpenFOAM-v1806-foss-2018b.eb")).?;
    defer gpa.free(from_file);
    try std.testing.expectEqualStrings("OpenFOAM-v1806-foss/2018b", from_file);

    const renamed =
        \\name = 'VASP6'
        \\version = '6.4.3'
        \\versionsuffix = '-VASPsol-VTST'
        \\toolchain = {'name': 'foss', 'version': '2024a'}
        \\modaltsoftname = 'VASP'
    ;
    const b = (try installSubdir(gpa, renamed)).?;
    defer gpa.free(b);
    try std.testing.expectEqualStrings("VASP6/6.4.3-foss-2024a-VASPsol-VTST", b);

    const prefixed =
        \\name = 'OpenFOAM'
        \\version = '1806'
        \\versionprefix = 'v'
        \\toolchain = {'name': 'foss', 'version': '2018b'}
    ;
    const c = (try installSubdir(gpa, prefixed)).?;
    defer gpa.free(c);
    try std.testing.expectEqualStrings("OpenFOAM/v1806-foss-2018b", c);

    const plain =
        \\name = 'Python'
        \\version = '3.11.5'
        \\toolchain = {'name': 'GCCcore', 'version': '13.2.0'}
    ;
    const d = (try installSubdir(gpa, plain)).?;
    defer gpa.free(d);
    try std.testing.expectEqualStrings("Python/3.11.5-GCCcore-13.2.0", d);
    const same = (try eb.moduleRel(gpa, "Python-3.11.5-GCCcore-13.2.0.eb")).?;
    defer gpa.free(same);
    try std.testing.expectEqualStrings(d, same);

    try std.testing.expect((try installSubdir(gpa, "name = 'X'\nversion = '1.0'\nversionprefix = local_prefix\n")) == null);
    try std.testing.expect((try installSubdir(gpa, "version = '1.0'\n")) == null);
}

test "the root is EasyBuild's" {
    const gpa = std.testing.allocator;
    const lookup = struct {
        fn get(_: ?*anyopaque, k: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, k, "EASYBUILD_INSTALLPATH")) return "/sw/x/";
            return null;
        }
    }.get;
    const a = (try softwareRoot(gpa, &.{}, lookup, null)).?;
    defer gpa.free(a);
    try std.testing.expectEqualStrings("/sw/x/software", a);
    const opts = [_][]const u8{ "--installpath-software=/a/", "--installpath-software=/b/" };
    const b = (try softwareRoot(gpa, &opts, lookup, null)).?;
    defer gpa.free(b);
    try std.testing.expectEqualStrings("/b", b);
    const none = struct {
        fn get(_: ?*anyopaque, _: []const u8) ?[]const u8 {
            return null;
        }
    }.get;
    try std.testing.expect((try softwareRoot(gpa, &.{}, none, null)) == null);
}

test "applied patches reads only the patches list" {
    const gpa = std.testing.allocator;
    const t1 = "patches = ['a.patch', ('b.patch', 1)]  # 'c.patch'\nchecksums = ['d.patch']\n";
    const a = try appliedPatches(gpa, t1);
    defer freeStrs(gpa, a);
    try std.testing.expectEqual(@as(usize, 2), a.len);
    try std.testing.expectEqualStrings("a.patch", a[0]);
    try std.testing.expectEqualStrings("b.patch", a[1]);
    const t2 = "patches = [\n    'a.patch',  # 'x.patch'\n    # 'b.patch',\n    {'name': 'c.patch'},\n]\n";
    const b = try appliedPatches(gpa, t2);
    defer freeStrs(gpa, b);
    try std.testing.expectEqual(@as(usize, 2), b.len);
    try std.testing.expectEqualStrings("a.patch", b[0]);
    try std.testing.expectEqualStrings("c.patch", b[1]);
    const c = try appliedPatches(gpa, "checksums = ['a.patch']\n");
    defer freeStrs(gpa, c);
    try std.testing.expectEqual(@as(usize, 0), c.len);
}

test "file contains finds a needle across reads" {
    const gpa = std.testing.allocator;
    const root = try fsx.mkdtemp(gpa, "/tmp", "ebp-lic-");
    defer gpa.free(root);
    defer fsx.deleteTree(gpa, fsx.cwd, root) catch {};
    const path = try std.fs.path.join(gpa, &.{ root, "big" });
    defer gpa.free(path);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendNTimes(gpa, 'a', (1 << 16) - 3);
    try body.appendSlice(gpa, "-DLICENSE=9");
    try writeFile(path, body.items);
    try std.testing.expect(try fileContains(gpa, path, "-DLICENSE="));
    try std.testing.expect(!try fileContains(gpa, path, "-DREVOKED"));
}

test "root patterns expand per component" {
    const gpa = std.testing.allocator;
    const root = try fsx.mkdtemp(gpa, "/tmp", "ebp-lic-");
    defer gpa.free(root);
    defer fsx.deleteTree(gpa, fsx.cwd, root) catch {};
    try writeRel(gpa, root, "arch/A/EB/2026/software/x", "");
    try writeRel(gpa, root, "arch/B/EB/2026/software/x", "");
    try writeRel(gpa, root, "arch/.hidden/EB/2026/software/x", "");
    try writeRel(gpa, root, "arch/C/EB/2025/software/x", "");
    const pat = try std.fmt.allocPrint(gpa, "{s}/arch/*/EB/2026/soft*", .{root});
    defer gpa.free(pat);
    const got = try expandRoot(gpa, pat);
    defer freeStrs(gpa, got);
    const e1 = try std.fs.path.join(gpa, &.{ root, "arch/A/EB/2026/software" });
    defer gpa.free(e1);
    const e2 = try std.fs.path.join(gpa, &.{ root, "arch/B/EB/2026/software" });
    defer gpa.free(e2);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings(e1, got[0]);
    try std.testing.expectEqualStrings(e2, got[1]);
    try std.testing.expect(wildcard("*a*b", "xaab"));
    try std.testing.expect(!wildcard("a*", "ba"));
}

test "installed trees are checked as the step leaves them" {
    const gpa = std.testing.allocator;
    const root = try fsx.mkdtemp(gpa, "/tmp", "ebp-lic-");
    defer gpa.free(root);
    defer fsx.deleteTree(gpa, fsx.cwd, root) catch {};
    try writeRel(gpa, root, "2026/software/VASP6/6.5.1-foss-2026.1/bin/vasp_std", "x");
    try writeRel(gpa, root, "2026/software/VASP6/6.5.1-foss-2026.1/easybuild/log", "x");
    try writeRel(gpa, root, "2026/software/VASP6/6.6.1-foss-2026.1/bin/vasp_std", "\x7fELF\x02\x01\x01\x00/srv/revoked.txt");
    try writeRel(gpa, root, "2026/software/VASP6/6.6.1.pl2-foss-2026.1/bin/vasp_std", "\x7fELF\x02\x01\x01\x00nothing");
    try writeRel(gpa, root, "2026/logs/eb-VASP6.log", "mpif90 -DLICENSE=1234");
    try writeRel(gpa, root, "2026/logs/eb-zlib.log", "gcc -O2");
    const empty = try std.fs.path.join(gpa, &.{ root, "2026/software/VASP6/6.7.0-empty" });
    defer gpa.free(empty);
    try mkdirAll(empty);
    try modeRel(gpa, root, "2026/software/VASP6/6.5.1-foss-2026.1", 0o750);
    try modeRel(gpa, root, "2026/software/VASP6/6.5.1-foss-2026.1/bin", 0o750);
    try modeRel(gpa, root, "2026/software/VASP6/6.5.1-foss-2026.1/bin/vasp_std", 0o640);
    try modeRel(gpa, root, "2026/software/VASP6/6.5.1-foss-2026.1/easybuild", 0o755);
    try modeRel(gpa, root, "2026/software/VASP6", 0o751);
    try modeRel(gpa, root, "2026/logs/eb-VASP6.log", 0o644);
    try modeRel(gpa, root, "2026/logs/eb-zlib.log", 0o644);
    const soft = try std.fs.path.join(gpa, &.{ root, "2026/software" });
    defer gpa.free(soft);
    const v = try std.fs.path.join(gpa, &.{ soft, "VASP6" });
    defer gpa.free(v);
    const own = (try fsx.statAt(fsx.cwd, v, true)).gid;
    var cfg = try installedCfg(gpa, own);
    defer cfg.deinit(gpa);
    var ev: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer ev.deinit(gpa);
    try ev.put(gpa, "VASP6", "/srv/revoked.txt");
    var names: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    defer names.deinit(gpa);
    try names.put(gpa, own, "mine");
    const dot = try std.fs.path.join(gpa, &.{ soft, "." });
    defer gpa.free(dot);
    const roots = [_][]const u8{ soft, dot };
    var got = try checkInstalled(gpa, &cfg, &ev, &names, &roots);
    defer got.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 4), got.checked);
    try std.testing.expectEqual(@as(usize, 3), got.problems.len);
    try std.testing.expect(std.mem.startsWith(u8, got.problems[0], "logs VASP6 6.5.1-foss-2026.1: easybuild/ other=r-x"));
    try std.testing.expect(std.mem.find(u8, got.problems[1], "6.6.1.pl2-foss-2026.1") != null and std.mem.find(u8, got.problems[1], "NO LICENCE ENFORCEMENT") != null);
    try std.testing.expect(std.mem.startsWith(u8, got.problems[2], "logs eb-VASP6.log: other=r--"));
    try std.testing.expectEqual(@as(usize, 2), got.ok.len);
    try std.testing.expect(std.mem.startsWith(u8, got.ok[0], "group VASP6 6.5.1-foss-2026.1: group=vasp6"));
    try std.testing.expect(std.mem.find(u8, got.ok[1], "enforces its own licence") != null);
    var stale = false;
    for (got.notes) |n| if (std.mem.find(u8, n, "stale build directory") != null) {
        stale = true;
    };
    try std.testing.expect(stale);
}

test "a wrong group or open parent is a problem" {
    const gpa = std.testing.allocator;
    const root = try fsx.mkdtemp(gpa, "/tmp", "ebp-lic-");
    defer gpa.free(root);
    defer fsx.deleteTree(gpa, fsx.cwd, root) catch {};
    try writeRel(gpa, root, "s/software/VASP6/6.5.1/bin/vasp", "x");
    const soft = try std.fs.path.join(gpa, &.{ root, "s/software" });
    defer gpa.free(soft);
    const own = (try fsx.statAt(fsx.cwd, soft, true)).gid;
    try modeRel(gpa, root, "s/software/VASP6/6.5.1", 0o755);
    try modeRel(gpa, root, "s/software/VASP6", 0o755);
    var cfg = try installedCfg(gpa, own +% 1);
    defer cfg.deinit(gpa);
    var ev: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer ev.deinit(gpa);
    var names: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    defer names.deinit(gpa);
    var got = try checkInstalled(gpa, &cfg, &ev, &names, &.{soft});
    defer got.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), got.problems.len);
    try std.testing.expect(std.mem.startsWith(u8, got.problems[0], "parent VASP6:") and std.mem.find(u8, got.problems[0], "(want group=vasp6 other=---)") != null);
    try std.testing.expect(std.mem.startsWith(u8, got.problems[1], "group VASP6 6.5.1:") and std.mem.find(u8, got.problems[1], "other=r-x") != null);
}

test "an exempt version without evidence is a problem" {
    const gpa = std.testing.allocator;
    const root = try fsx.mkdtemp(gpa, "/tmp", "ebp-lic-");
    defer gpa.free(root);
    defer fsx.deleteTree(gpa, fsx.cwd, root) catch {};
    try writeRel(gpa, root, "software/VASP6/6.6.1/bin/vasp", "x");
    const soft = try std.fs.path.join(gpa, &.{ root, "software" });
    defer gpa.free(soft);
    const own = (try fsx.statAt(fsx.cwd, soft, true)).gid;
    try modeRel(gpa, root, "software/VASP6", 0o751);
    var cfg = try installedCfg(gpa, own);
    defer cfg.deinit(gpa);
    var ev: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer ev.deinit(gpa);
    var names: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    defer names.deinit(gpa);
    var got = try checkInstalled(gpa, &cfg, &ev, &names, &.{soft});
    defer got.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), got.problems.len);
    try std.testing.expect(std.mem.find(u8, got.problems[0], "no licences.evidence for VASP6") != null);
}

const keyed = "name = 'VASP6'\nversion = '6.6.1'\npatches = ['VASP6-%(version)s_licence.patch']\nchecksums = ['VASP6-6.6.1_licence.patch']\n";
const licence_patch = "+CPP_OPTIONS += -DLICENSE -DREVOKED_KEYS_PATH\n+LLIBS += -lcrypto\n";

test "a covered repository has no problem" {
    const gpa = std.testing.allocator;
    const root = try fsx.mkdtemp(gpa, "/tmp", "ebp-lic-");
    defer gpa.free(root);
    defer fsx.deleteTree(gpa, fsx.cwd, root) catch {};
    try writeRel(gpa, root, "v/VASP6/VASP6-6.5.1-foss-2026.1.eb", "name = 'VASP6'\nversion = '6.5.1'\n");
    try writeRel(gpa, root, "v/VASP6/VASP6-6.6.1-foss-2026.1.eb", keyed);
    try writeRel(gpa, root, "v/VASP6/VASP6-6.6.1_licence.patch", licence_patch);
    try writeRel(gpa, root, "n/NBO/NBO7-7.0.10-GCC-15.2.0.eb", "name = 'NBO'\nversion = '7.0.10'\n");
    var cfg = try recipeCfg(gpa);
    defer cfg.deinit(gpa);
    var got = try checkRecipes(gpa, &cfg, &.{}, root);
    defer got.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), got.problems.len);
    try std.testing.expectEqual(@as(usize, 2), got.restricted);
    try std.testing.expectEqual(@as(usize, 1), got.exempt);
    var stata = false;
    var nbo = false;
    for (got.notes) |n| {
        if (std.mem.find(u8, n, "Stata") != null) stata = true;
        if (std.mem.find(u8, n, "name = 'NBO'") != null) nbo = true;
    }
    try std.testing.expect(stata and nbo);
}

test "an exempt version without the key check is a problem" {
    const gpa = std.testing.allocator;
    const root = try fsx.mkdtemp(gpa, "/tmp", "ebp-lic-");
    defer gpa.free(root);
    defer fsx.deleteTree(gpa, fsx.cwd, root) catch {};
    try writeRel(gpa, root, "v/VASP6/VASP6-6.6.1-foss-2026.1.eb", "name = 'VASP6'\nversion = '6.6.1'\n");
    var cfg = try recipeCfg(gpa);
    defer cfg.deinit(gpa);
    var got = try checkRecipes(gpa, &cfg, &.{}, root);
    defer got.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), got.problems.len);
    try std.testing.expect(std.mem.find(u8, got.problems[0], "-DLICENSE, -DREVOKED_KEYS_PATH, -lcrypto or -lssl") != null);
}

test "a patch named only in checksums is not applied" {
    const gpa = std.testing.allocator;
    const root = try fsx.mkdtemp(gpa, "/tmp", "ebp-lic-");
    defer gpa.free(root);
    defer fsx.deleteTree(gpa, fsx.cwd, root) catch {};
    const dropped = "name = 'VASP6'\nversion = '6.6.1'\npatches = [\n    # 'VASP6-%(version)s_licence.patch',\n]\nchecksums = ['VASP6-6.6.1_licence.patch']\n";
    try writeRel(gpa, root, "v/VASP6/VASP6-6.6.1-foss-2026.1.eb", dropped);
    try writeRel(gpa, root, "v/VASP6/VASP6-6.6.1_licence.patch", licence_patch);
    var cfg = try recipeCfg(gpa);
    defer cfg.deinit(gpa);
    var got = try checkRecipes(gpa, &cfg, &.{}, root);
    defer got.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), got.problems.len);
    try std.testing.expect(std.mem.find(u8, got.problems[0], "outside `patches`") != null);
    try std.testing.expect(std.mem.find(u8, got.problems[1], "do not carry") != null);
}

test "a declared name without the group is a problem" {
    const gpa = std.testing.allocator;
    const root = try fsx.mkdtemp(gpa, "/tmp", "ebp-lic-");
    defer gpa.free(root);
    defer fsx.deleteTree(gpa, fsx.cwd, root) catch {};
    try writeRel(gpa, root, "n/NBO/NBO7-7.0.10-GCC-15.2.0.eb", "name = 'NBO'\n");
    var cfg = try recipeCfg(gpa);
    defer cfg.deinit(gpa);
    _ = cfg.groups.remove("NBO");
    var got = try checkRecipes(gpa, &cfg, &.{}, root);
    defer got.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), got.problems.len);
    try std.testing.expect(std.mem.find(u8, got.problems[0], "`NBO` has no group") != null);
}

test "a licensed recipe below its threshold needs a group" {
    const gpa = std.testing.allocator;
    const root = try fsx.mkdtemp(gpa, "/tmp", "ebp-lic-");
    defer gpa.free(root);
    defer fsx.deleteTree(gpa, fsx.cwd, root) catch {};
    try writeRel(gpa, root, "v/VASP6/VASP6-6.5.1-foss-2026.1.eb", "name = 'VASP6'\n");
    try writeRel(gpa, root, "v/VASP6/VASP6-2023a.eb", "name = 'VASP6'\n");
    var cfg = try recipeCfg(gpa);
    defer cfg.deinit(gpa);
    _ = cfg.groups.remove("VASP6");
    var got = try checkRecipes(gpa, &cfg, &.{}, root);
    defer got.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), got.problems.len);
    var exempted = try checkRecipes(gpa, &cfg, &.{"VASP6"}, root);
    defer exempted.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), exempted.problems.len);
}
