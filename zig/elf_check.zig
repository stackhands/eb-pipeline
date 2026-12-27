//! `--verify-elf`: an ELF interpreter, DT_RPATH or DT_RUNPATH must lie under
//! the EESSI repository, the site's install prefix, or the module installation directory.

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const elfinfo = zc.elfinfo;
const eb = @import("eb_common");

const Allocator = std.mem.Allocator;

/// EESSI repository used when `EESSI_CVMFS_REPO` is unset or not an absolute path.
pub const default_root = "/cvmfs/software.eessi.io";

/// Interpreter and `DT_RPATH` or `DT_RUNPATH` entries from one ELF image.
pub const Image = struct {
    interp: ?[]const u8 = null,
    libs: []const []const u8 = &.{},
};

/// A non-ELF file, a malformed ELF image, or a parsed `Image`.
pub const Parsed = union(enum) {
    plain,
    malformed,
    elf: Image,
};

/// One interpreter or library path outside the allowed prefixes, or a malformed ELF image.
pub const Finding = struct {
    path: []const u8,
    kind: enum { malformed, interpreter, library },
    value: []const u8 = "",
};

fn hasDotDot(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return true;
    }
    return false;
}

/// Whether the absolute `path` is `root` or lies below it on a component boundary.
pub fn underRoot(path: []const u8, root: []const u8) bool {
    if (path.len == 0 or root.len == 0) return false;
    if (path[0] != '/' or root[0] != '/') return false;
    if (hasDotDot(path)) return false;
    const r = std.mem.trimEnd(u8, root, "/");
    if (r.len == 0) return true;
    if (!std.mem.startsWith(u8, path, r)) return false;
    return path.len == r.len or path[r.len] == '/';
}

fn underAny(path: []const u8, roots: []const []const u8) bool {
    for (roots) |r| {
        if (underRoot(path, r)) return true;
    }
    return false;
}

const max_components = 128;

fn pushPath(comps: *[max_components][]const u8, n: *usize, path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (n.* == 0) return false;
            n.* -= 1;
            continue;
        }
        if (n.* == comps.len) return false;
        comps[n.*] = seg;
        n.* += 1;
    }
    return true;
}

fn componentsUnder(comps: []const []const u8, root: []const u8) bool {
    var rc: [max_components][]const u8 = undefined;
    var rn: usize = 0;
    if (!pushPath(&rc, &rn, root)) return false;
    if (comps.len < rn) return false;
    for (rc[0..rn], comps[0..rn]) |want, got| {
        if (!std.mem.eql(u8, want, got)) return false;
    }
    return true;
}

fn normalizedUnder(path: []const u8, roots: []const []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    var comps: [max_components][]const u8 = undefined;
    var n: usize = 0;
    if (!pushPath(&comps, &n, path)) return false;
    for (roots) |r| if (componentsUnder(comps[0..n], r)) return true;
    return false;
}

/// An absolute path under one of `roots`.
/// A `..` component is accepted only when the normalized path stays under a root.
fn absoluteAllowed(path: []const u8, roots: []const []const u8) bool {
    if (underAny(path, roots)) return true;
    if (!hasDotDot(path)) return false;
    return normalizedUnder(path, roots);
}

fn originSuffix(lib: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, lib, "${ORIGIN}")) return lib["${ORIGIN}".len..];
    if (std.mem.startsWith(u8, lib, "$ORIGIN")) return lib["$ORIGIN".len..];
    return null;
}

/// Whether `lib` is `$ORIGIN` or `${ORIGIN}`, optionally followed by a path that stays below it.
pub fn originRelative(lib: []const u8) bool {
    const rest = originSuffix(lib) orelse return false;
    if (rest.len == 0) return true;
    if (rest[0] != '/') return false;
    return !hasDotDot(rest);
}

/// Whether `$ORIGIN` or `${ORIGIN}` in `lib`, including `..`, resolves under one of `roots`
/// from the directory that contains the absolute path `file`.
pub fn originResolvesUnder(lib: []const u8, file: []const u8, roots: []const []const u8) bool {
    const rest = originSuffix(lib) orelse return false;
    if (rest.len != 0 and rest[0] != '/') return false;
    if (file.len == 0 or file[0] != '/') return false;
    const dir = std.fs.path.dirname(file) orelse "/";
    var comps: [max_components][]const u8 = undefined;
    var n: usize = 0;
    if (!pushPath(&comps, &n, dir)) return false;
    if (!pushPath(&comps, &n, rest)) return false;
    for (roots) |r| if (componentsUnder(comps[0..n], r)) return true;
    return false;
}

/// Whether `interp` is an absolute path under one of `roots` after `..` is normalized.
pub fn interpreterAllowed(interp: []const u8, roots: []const []const u8) bool {
    return absoluteAllowed(interp, roots);
}

/// Whether `lib` is `$ORIGIN` or `${ORIGIN}`, optionally followed by a path that stays below it.
/// An absolute path under one of `roots` is also allowed.
/// A `..` component in that absolute path is allowed only when the normalized path stays under that root.
pub fn libraryAllowed(lib: []const u8, roots: []const []const u8) bool {
    if (originRelative(lib)) return true;
    return absoluteAllowed(lib, roots);
}

fn lastModule(mods: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, mods, " \t\r\n");
    var last: ?[]const u8 = null;
    while (it.next()) |m| last = m;
    return last;
}

/// `EBROOT` plus EasyBuild `convert_name` of the module name: `+` becomes `PLUS`, `-` becomes `MIN`, `.` is dropped, then the name is upper case.
/// `filetools.convert_name` maps those characters, and `get_software_root_env_var_name` prefixes `EBROOT`.
pub fn ebRootName(a: Allocator, module: []const u8) Allocator.Error![]u8 {
    const name = if (std.mem.indexOfScalar(u8, module, '/')) |i| module[0..i] else module;
    var n: usize = "EBROOT".len;
    for (name) |c| {
        n += switch (c) {
            '+' => 4,
            '-' => 3,
            '.' => 0,
            else => 1,
        };
    }
    const out = try a.alloc(u8, n);
    @memcpy(out[0.."EBROOT".len], "EBROOT");
    var i: usize = "EBROOT".len;
    for (name) |c| {
        switch (c) {
            '+' => {
                @memcpy(out[i..][0..4], "PLUS");
                i += 4;
            },
            '-' => {
                @memcpy(out[i..][0..3], "MIN");
                i += 3;
            },
            '.' => {},
            else => {
                out[i] = std.ascii.toUpper(c);
                i += 1;
            },
        }
    }
    return out;
}

fn absoluteDir(raw: ?[]const u8) ?[]const u8 {
    const t = std.mem.trim(u8, raw orelse return null, " \t\r\n");
    if (t.len == 0 or t[0] != '/') return null;
    const dir = if (t.len > 1) std.mem.trimEnd(u8, t, "/") else t;
    if (dir.len == 0 or hasDotDot(dir)) return null;
    return dir;
}

/// The directory a loaded module recorded, when that path is absolute and has no `..` component.
/// Otherwise `planned`.
pub fn livePrefix(planned: []const u8, ebroot: ?[]const u8) []const u8 {
    return absoluteDir(ebroot) orelse planned;
}

const install_token = "<EASYBUILD_INSTALLPATH>";

/// Replace a leading `<EASYBUILD_INSTALLPATH>` with the directory the loaded modules set.
/// `EASYBUILD_INSTALLPATH_SOFTWARE` is used when the remainder is `/software` or a path below it.
/// Returns `planned` unchanged when the token is absent or neither variable is an absolute directory.
pub fn expandInstallPrefix(a: Allocator, planned: []const u8, software: ?[]const u8, install: ?[]const u8) Allocator.Error![]const u8 {
    if (!std.mem.startsWith(u8, planned, install_token)) return planned;
    const rest = planned[install_token.len..];
    if ((rest.len != 0 and rest[0] != '/') or hasDotDot(rest)) return planned;
    const software_tail = "/software";
    if (absoluteDir(software)) |sw| {
        if (std.mem.eql(u8, rest, software_tail) or std.mem.startsWith(u8, rest, software_tail ++ "/")) {
            return try std.fmt.allocPrint(a, "{s}{s}", .{ sw, rest[software_tail.len..] });
        }
    }
    if (absoluteDir(install)) |base| {
        return try std.fmt.allocPrint(a, "{s}{s}", .{ base, rest });
    }
    return planned;
}

/// Read the interpreter and the RPATH and RUNPATH entries of an ELF image.
/// A second PT_INTERP or PT_DYNAMIC, an empty PT_INTERP, and a dynamic section without DT_NULL are malformed.
pub fn parse(a: Allocator, b: []const u8) Allocator.Error!Parsed {
    if (b.len < 4 or !std.mem.eql(u8, b[0..4], "\x7fELF")) return .plain;
    const img = elfinfo.Image.parse(b) catch return .malformed;
    var interps: usize = 0;
    var dynamics: usize = 0;
    var headers = img.programHeaders();
    while (headers.next() catch return .malformed) |ph| {
        switch (ph.kind) {
            elfinfo.pt.interp => {
                interps += 1;
                if (interps > 1 or ph.filesz == 0) return .malformed;
            },
            elfinfo.pt.dynamic => {
                dynamics += 1;
                if (dynamics > 1) return .malformed;
            },
            else => {},
        }
    }
    const interp = img.interpreter() catch return .malformed;
    const dyn = (img.dynamic() catch return .malformed) orelse return .{ .elf = .{ .interp = interp } };
    // `zc.elfinfo` sets `Dynamic.count` to the entries before `DT_NULL`.
    // A table with no spare slot has no terminator.
    const width = img.wordSize() * 2;
    if (dyn.count >= dyn.table.len / width) return .malformed;
    var libs: std.ArrayList([]const u8) = .empty;
    var entries = dyn.entries();
    while (entries.next() catch return .malformed) |e| {
        if (e.tag != elfinfo.dt.rpath and e.tag != elfinfo.dt.runpath) continue;
        const text = dyn.string(e.val) catch return .malformed;
        var it = elfinfo.runPathEntries(text);
        while (it.next()) |entry| try libs.append(a, entry.text);
    }
    return .{ .elf = .{ .interp = interp, .libs = try libs.toOwnedSlice(a) } };
}

/// Append one finding for each interpreter or library path of `path` outside `roots`.
pub fn inspect(a: Allocator, path: []const u8, bytes: []const u8, roots: []const []const u8, out: *std.ArrayList(Finding)) Allocator.Error!bool {
    switch (try parse(a, bytes)) {
        .plain => return false,
        .malformed => {
            try out.append(a, .{ .path = path, .kind = .malformed });
            return true;
        },
        .elf => |img| {
            if (img.interp) |interp| {
                if (!interpreterAllowed(interp, roots)) {
                    try out.append(a, .{ .path = path, .kind = .interpreter, .value = interp });
                }
            }
            for (img.libs) |lib| {
                if (!libraryAllowed(lib, roots) and !originResolvesUnder(lib, path, roots)) {
                    try out.append(a, .{ .path = path, .kind = .library, .value = lib });
                }
            }
            return true;
        },
    }
}

/// `EESSI_CVMFS_REPO` when that value is an absolute path, otherwise `default_root`.
pub fn eessiRoot(from_env: ?[]const u8) []const u8 {
    if (from_env) |raw| {
        const t = std.mem.trim(u8, raw, " \t\r\n");
        if (t.len > 0 and t[0] == '/') return t;
    }
    return default_root;
}

const Walk = struct {
    a: Allocator,
    roots: []const []const u8,
    findings: std.ArrayList(Finding) = .empty,
    seen: usize = 0,
};

fn walk(w: *Walk, dir: []const u8) !?[]const u8 {
    const a = w.a;
    const dir_fd = zc.sys.openat(zc.fsx.cwd, dir, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0) catch |err| {
        return try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ dir, try eb.formatOsError(a, err) });
    };
    var names: std.ArrayList([]const u8) = .empty;
    {
        defer zc.sys.close(dir_fd);
        var dents: [16 * 1024]u8 align(8) = undefined;
        while (true) {
            const rc = linux.getdents64(dir_fd, &dents, dents.len);
            const e = linux.errno(rc);
            if (e == .INTR) continue;
            if (e != .SUCCESS) {
                return try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ dir, try eb.formatErrno(a, e) });
            }
            if (rc == 0) break;
            var pos: usize = 0;
            while (pos < rc) {
                const rec = zc.fsx.direntAt(&dents, pos, rc) catch break;
                pos = rec.next;
                if (std.mem.eql(u8, rec.name, ".") or std.mem.eql(u8, rec.name, "..")) continue;
                try names.append(a, try a.dupe(u8, rec.name));
            }
        }
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);

    for (names.items) |name| {
        const full = try std.fs.path.join(a, &.{ dir, name });
        const st = zc.fsx.statAt(zc.fsx.cwd, full, false) catch |err| {
            return try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ full, try eb.formatOsError(a, err) });
        };
        if (st.isLink()) continue;
        if (st.isDir()) {
            if (try walk(w, full)) |msg| return msg;
            continue;
        }
        if (!st.isReg()) continue;
        const opened = zc.fsx.openRegular(zc.fsx.cwd, full, false) catch |err| {
            return try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ full, try eb.formatOsError(a, err) });
        };
        defer zc.sys.close(opened.fd);
        const mapped = elfinfo.mapFile(std.heap.page_allocator, opened.fd, std.math.maxInt(usize)) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ full, try eb.formatOsError(a, err) });
        };
        defer mapped.deinit();
        const before = w.findings.items.len;
        if (try inspect(a, full, mapped.bytes, w.roots, &w.findings)) w.seen += 1;
        for (w.findings.items[before..]) |*f| f.value = try a.dupe(u8, f.value);
    }
    return null;
}

fn report(a: Allocator, f: Finding) !void {
    const line = switch (f.kind) {
        .malformed => try std.fmt.allocPrint(a, "{s}: malformed ELF\n", .{f.path}),
        .interpreter => try std.fmt.allocPrint(a, "{s}: interpreter {s} is outside the allowed prefixes\n", .{ f.path, f.value }),
        .library => try std.fmt.allocPrint(a, "{s}: library path {s} is outside the allowed prefixes\n", .{ f.path, f.value }),
    };
    zc.sys.writeAll(2, line) catch {};
}

/// `eb-pipeline __elf-check --prefix DIR [--allow DIR]...`
/// A prefix that starts with `<EASYBUILD_INSTALLPATH>` is expanded from the loaded modules.
/// When `EB_PIPELINE_MODULES` names a module whose `EBROOT` variable is an absolute directory with no `..` component, that directory is checked.
pub fn run(a: Allocator, args: []const []const u8, env: zc.env.Env) !u8 {
    var prefix: ?[]const u8 = null;
    var roots: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--prefix") or std.mem.eql(u8, arg, "--allow")) {
            if (i + 1 >= args.len) {
                zc.sys.writeAll(2, "__elf-check option requires a value\n") catch {};
                return eb.Exit.usage;
            }
            i += 1;
            if (std.mem.eql(u8, arg, "--prefix")) {
                prefix = args[i];
            } else {
                try roots.append(a, args[i]);
            }
        } else {
            zc.sys.writeAll(2, try std.fmt.allocPrint(a, "__elf-check: unexpected argument `{s}`\n", .{arg})) catch {};
            return eb.Exit.usage;
        }
    }
    const planned = prefix orelse {
        zc.sys.writeAll(2, "__elf-check requires --prefix DIR\n") catch {};
        return eb.Exit.usage;
    };
    const expanded = try expandInstallPrefix(a, planned, env.get("EASYBUILD_INSTALLPATH_SOFTWARE"), env.get("EASYBUILD_INSTALLPATH"));
    defer if (expanded.ptr != planned.ptr) a.free(expanded);
    var dir = expanded;
    if (env.get("EB_PIPELINE_MODULES")) |mods| {
        if (lastModule(mods)) |module| {
            const key = try ebRootName(a, module);
            defer a.free(key);
            dir = livePrefix(expanded, env.get(key));
        }
    }
    if (roots.items.len == 0) try roots.append(a, eessiRoot(env.get("EESSI_CVMFS_REPO")));
    try roots.append(a, dir);

    var w: Walk = .{ .a = a, .roots = roots.items };
    if (try walk(&w, dir)) |msg| {
        zc.sys.writeAll(2, try std.fmt.allocPrint(a, "{s}\n", .{msg})) catch {};
        return eb.Exit.failed;
    }
    for (w.findings.items) |f| try report(a, f);
    if (w.findings.items.len > 0) return eb.Exit.failed;
    _ = try eb.writeStdoutChecked(a, try std.fmt.allocPrint(a, "elf-check: {d} ELF files under {s}\n", .{ w.seen, dir }));
    return eb.Exit.ok;
}

const testing = std.testing;

/// A 64-bit little-endian ELF image with one PT_LOAD, an optional PT_INTERP and an optional RUNPATH.
pub fn fixture(a: Allocator, interp: ?[]const u8, runpath: ?[]const u8) ![]u8 {
    const ehsize = 64;
    const phnum: u16 = 3;
    const phsize = 56;
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendNTimes(a, 0, ehsize + phsize * phnum);

    const interp_off = buf.items.len;
    if (interp) |s| {
        try buf.appendSlice(a, s);
        try buf.append(a, 0);
    }
    const interp_len = buf.items.len - interp_off;

    const str_off = buf.items.len;
    try buf.append(a, 0);
    const run_rel = buf.items.len - str_off;
    if (runpath) |s| {
        try buf.appendSlice(a, s);
        try buf.append(a, 0);
    }
    const str_len = buf.items.len - str_off;

    while (buf.items.len % 8 != 0) try buf.append(a, 0);
    const dyn_off = buf.items.len;
    const base: u64 = 0x400000;
    try dynEntry(a, &buf, elfinfo.dt.strtab, base + str_off);
    try dynEntry(a, &buf, elfinfo.dt.strsz, str_len);
    if (runpath != null) try dynEntry(a, &buf, elfinfo.dt.runpath, run_rel);
    try dynEntry(a, &buf, elfinfo.dt.end, 0);
    const dyn_len = buf.items.len - dyn_off;
    const total = buf.items.len;

    const b = buf.items;
    @memcpy(b[0..4], "\x7fELF");
    b[4] = 2;
    b[5] = 1;
    b[6] = 1;
    std.mem.writeInt(u16, b[16..18], 3, .little);
    std.mem.writeInt(u16, b[18..20], 62, .little);
    std.mem.writeInt(u32, b[20..24], 1, .little);
    std.mem.writeInt(u64, b[32..40], ehsize, .little);
    std.mem.writeInt(u16, b[52..54], ehsize, .little);
    std.mem.writeInt(u16, b[54..56], phsize, .little);
    std.mem.writeInt(u16, b[56..58], phnum, .little);

    putPhdr(b, ehsize, elfinfo.pt.load, 0, base, total);
    if (interp != null) {
        putPhdr(b, ehsize + phsize, elfinfo.pt.interp, interp_off, base + interp_off, interp_len);
    } else {
        putPhdr(b, ehsize + phsize, 0, 0, 0, 0);
    }
    putPhdr(b, ehsize + 2 * phsize, elfinfo.pt.dynamic, dyn_off, base + dyn_off, dyn_len);
    return buf.toOwnedSlice(a);
}

fn dynEntry(a: Allocator, buf: *std.ArrayList(u8), tag: u64, val: u64) !void {
    var raw: [16]u8 = undefined;
    std.mem.writeInt(u64, raw[0..8], tag, .little);
    std.mem.writeInt(u64, raw[8..16], val, .little);
    try buf.appendSlice(a, &raw);
}

fn putPhdr(b: []u8, at: usize, kind: u32, offset: u64, vaddr: u64, filesz: u64) void {
    std.mem.writeInt(u32, b[at..][0..4], kind, .little);
    std.mem.writeInt(u64, b[at + 8 ..][0..8], offset, .little);
    std.mem.writeInt(u64, b[at + 16 ..][0..8], vaddr, .little);
    std.mem.writeInt(u64, b[at + 32 ..][0..8], filesz, .little);
    std.mem.writeInt(u64, b[at + 40 ..][0..8], filesz, .little);
}

const test_roots = [_][]const u8{default_root};

test "an EESSI interpreter and library path are accepted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const img = try fixture(a, "/cvmfs/software.eessi.io/versions/2023.06/compat/linux/x86_64/lib64/ld-linux-x86-64.so.2", "/cvmfs/software.eessi.io/versions/2023.06/software/linux/x86_64/lib:$ORIGIN/../lib");
    var out: std.ArrayList(Finding) = .empty;
    try testing.expect(try inspect(a, "bin/tool", img, &test_roots, &out));
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expectEqualStrings("$ORIGIN/../lib", out.items[0].value);

    const clean = try fixture(a, "/cvmfs/software.eessi.io/versions/2023.06/compat/linux/x86_64/lib64/ld-linux-x86-64.so.2", "/cvmfs/software.eessi.io/versions/2023.06/software/linux/x86_64/lib:$ORIGIN/lib");
    out.clearRetainingCapacity();
    try testing.expect(try inspect(a, "bin/tool", clean, &test_roots, &out));
    try testing.expectEqual(@as(usize, 0), out.items.len);
}

test "a foreign interpreter and library path are refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const img = try fixture(a, "/lib64/ld-linux-x86-64.so.2", "/usr/local/lib");
    var out: std.ArrayList(Finding) = .empty;
    try testing.expect(try inspect(a, "bin/tool", img, &test_roots, &out));
    try testing.expectEqual(@as(usize, 2), out.items.len);
    try testing.expect(out.items[0].kind == .interpreter);
    try testing.expect(out.items[1].kind == .library);
}

test "a sibling prefix is outside the allowed prefixes" {
    try testing.expect(!underRoot("/cvmfs/software.eessi.io-old/lib", default_root));
    try testing.expect(underRoot("/cvmfs/software.eessi.io/lib", default_root));
    try testing.expect(!underRoot("/cvmfs/software.eessi.io/../other/lib", default_root));
}

test "a plain file is ignored and a truncated ELF is malformed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(Finding) = .empty;
    try testing.expect(!try inspect(a, "share/readme", "hello", &test_roots, &out));
    try testing.expect(try inspect(a, "bin/cut", "\x7fELF\x02", &test_roots, &out));
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expect(out.items[0].kind == .malformed);
}

test "a second PT_INTERP or PT_DYNAMIC, an empty PT_INTERP and an unterminated dynamic section are malformed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ph = 64;
    const size = 56;

    const two_interp = try fixture(a, "/lib64/ld-linux-x86-64.so.2", null);
    std.mem.writeInt(u32, two_interp[ph..][0..4], elfinfo.pt.interp, .little);
    switch (try parse(a, two_interp)) {
        .malformed => {},
        else => return error.TestUnexpectedResult,
    }

    const two_dynamic = try fixture(a, "/lib64/ld-linux-x86-64.so.2", null);
    std.mem.writeInt(u32, two_dynamic[ph + size ..][0..4], elfinfo.pt.dynamic, .little);
    switch (try parse(a, two_dynamic)) {
        .malformed => {},
        else => return error.TestUnexpectedResult,
    }

    const empty_interp = try fixture(a, "/lib64/ld-linux-x86-64.so.2", null);
    std.mem.writeInt(u64, empty_interp[ph + size + 32 ..][0..8], 0, .little);
    switch (try parse(a, empty_interp)) {
        .malformed => {},
        else => return error.TestUnexpectedResult,
    }

    const open_dynamic = try fixture(a, null, "/opt/lib");
    const dyn_at = std.mem.readInt(u64, open_dynamic[ph + 2 * size + 8 ..][0..8], .little);
    const dyn_len = std.mem.readInt(u64, open_dynamic[ph + 2 * size + 32 ..][0..8], .little);
    const last: usize = @intCast(dyn_at + dyn_len - 16);
    std.mem.writeInt(u64, open_dynamic[last..][0..8], elfinfo.dt.needed, .little);
    switch (try parse(a, open_dynamic)) {
        .malformed => {},
        else => return error.TestUnexpectedResult,
    }

    const disagree = try fixture(a, "/lib64/ld-linux-x86-64.so.2", "/opt/lib");
    const dyn_hdr = ph + 2 * size;
    const listed = std.mem.readInt(u64, disagree[dyn_hdr + 8 ..][0..8], .little);
    std.mem.writeInt(u64, disagree[dyn_hdr + 8 ..][0..8], listed + 8, .little);
    switch (try parse(a, disagree)) {
        .malformed => {},
        else => return error.TestUnexpectedResult,
    }
}

const SearchPath = struct { tag: u64, text: []const u8 };

/// A 64-bit little-endian image whose dynamic section lists `paths` in order.
fn imageWithSearchPaths(a: Allocator, paths: []const SearchPath) ![]u8 {
    const ehsize = 64;
    const phnum: u16 = 3;
    const phsize = 56;
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendNTimes(a, 0, ehsize + phsize * phnum);
    const str_off = buf.items.len;
    try buf.append(a, 0);
    var rels: std.ArrayList(u64) = .empty;
    defer rels.deinit(a);
    for (paths) |p| {
        try rels.append(a, @intCast(buf.items.len - str_off));
        try buf.appendSlice(a, p.text);
        try buf.append(a, 0);
    }
    const str_len = buf.items.len - str_off;
    while (buf.items.len % 8 != 0) try buf.append(a, 0);
    const dyn_off = buf.items.len;
    const base: u64 = 0x400000;
    try dynEntry(a, &buf, elfinfo.dt.strtab, base + str_off);
    try dynEntry(a, &buf, elfinfo.dt.strsz, str_len);
    for (paths, rels.items) |p, rel| try dynEntry(a, &buf, p.tag, rel);
    try dynEntry(a, &buf, elfinfo.dt.end, 0);
    const dyn_len = buf.items.len - dyn_off;
    const total = buf.items.len;
    const b = buf.items;
    @memcpy(b[0..4], "\x7fELF");
    b[4] = 2;
    b[5] = 1;
    b[6] = 1;
    std.mem.writeInt(u16, b[16..18], 3, .little);
    std.mem.writeInt(u16, b[18..20], 62, .little);
    std.mem.writeInt(u32, b[20..24], 1, .little);
    std.mem.writeInt(u64, b[32..40], ehsize, .little);
    std.mem.writeInt(u16, b[52..54], ehsize, .little);
    std.mem.writeInt(u16, b[54..56], phsize, .little);
    std.mem.writeInt(u16, b[56..58], phnum, .little);
    putPhdr(b, ehsize, elfinfo.pt.load, 0, base, total);
    putPhdr(b, ehsize + phsize, 0, 0, 0, 0);
    putPhdr(b, ehsize + 2 * phsize, elfinfo.pt.dynamic, dyn_off, base + dyn_off, dyn_len);
    return buf.toOwnedSlice(a);
}

test "repeated DT_RPATH and DT_RUNPATH entries are read in file order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const paths = [_]SearchPath{
        .{ .tag = elfinfo.dt.rpath, .text = "/rpath/one::/rpath/two" },
        .{ .tag = elfinfo.dt.runpath, .text = "/run/mid" },
        .{ .tag = elfinfo.dt.rpath, .text = "/rpath/three" },
    };
    switch (try parse(a, try imageWithSearchPaths(a, &paths))) {
        .elf => |img| {
            try testing.expectEqual(@as(usize, 5), img.libs.len);
            try testing.expectEqualStrings("/rpath/one", img.libs[0]);
            try testing.expectEqualStrings("", img.libs[1]);
            try testing.expectEqualStrings("/rpath/two", img.libs[2]);
            try testing.expectEqualStrings("/run/mid", img.libs[3]);
            try testing.expectEqualStrings("/rpath/three", img.libs[4]);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "the walker checks regular files under the prefix" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &buf);
    const root = try a.dupe(u8, buf[0..n]);
    try tmp.dir.createDirPath(testing.io, "bin");
    const good = try fixture(a, "/cvmfs/software.eessi.io/compat/ld-linux.so", "$ORIGIN");
    const bad = try fixture(a, "/lib64/ld-linux-x86-64.so.2", null);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/good", .data = good });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/bad", .data = bad });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "README", .data = "text" });

    var w: Walk = .{ .a = a, .roots = &test_roots };
    try testing.expect((try walk(&w, root)) == null);
    try testing.expectEqual(@as(usize, 2), w.seen);
    try testing.expectEqual(@as(usize, 1), w.findings.items.len);
    try testing.expect(w.findings.items[0].kind == .interpreter);
}

test "the walker leaves a symbolic link unread" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var hidden = testing.tmpDir(.{});
    defer hidden.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &buf);
    const root = try a.dupe(u8, buf[0..n]);
    var hbuf: [std.fs.max_path_bytes]u8 = undefined;
    const hn = try hidden.dir.realPath(testing.io, &hbuf);
    try tmp.dir.createDirPath(testing.io, "bin");
    const good = try fixture(a, "/cvmfs/software.eessi.io/compat/ld-linux.so", "$ORIGIN");
    const bad = try fixture(a, "/lib64/ld-linux-x86-64.so.2", null);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/good", .data = good });
    try hidden.dir.writeFile(testing.io, .{ .sub_path = "bad", .data = bad });
    const target = try std.fs.path.join(a, &.{ hbuf[0..hn], "bad" });
    try tmp.dir.symLink(testing.io, target, "bin/linked", .{});

    var w: Walk = .{ .a = a, .roots = &test_roots };
    try testing.expect((try walk(&w, root)) == null);
    try testing.expectEqual(@as(usize, 1), w.seen);
    try testing.expectEqual(@as(usize, 0), w.findings.items.len);
}

test "the walker reads files larger than 512 MiB" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &buf);
    const root = try a.dupe(u8, buf[0..n]);
    try tmp.dir.createDirPath(testing.io, "lib");
    try tmp.dir.createDirPath(testing.io, "share");
    const big: u64 = 600 * 1024 * 1024;
    const bad = try fixture(a, "/lib64/ld-linux-x86-64.so.2", null);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/libbig.so", .data = bad });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "share/empty", .data = "" });
    for ([_][]const u8{ "lib/libbig.so", "share/data" }) |sub| {
        const f = try tmp.dir.createFile(testing.io, sub, .{ .truncate = false });
        defer f.close(testing.io);
        try f.setLength(testing.io, big);
    }

    var w: Walk = .{ .a = a, .roots = &test_roots };
    try testing.expect((try walk(&w, root)) == null);
    try testing.expectEqual(@as(usize, 1), w.seen);
    try testing.expectEqual(@as(usize, 1), w.findings.items.len);
    try testing.expect(w.findings.items[0].kind == .interpreter);
    try testing.expectEqualStrings("/lib64/ld-linux-x86-64.so.2", w.findings.items[0].value);
}

test "an origin path with .. is accepted when it stays under an allowed root" {
    const file = "/opt/site/software/Demo/1.0/bin/demo";
    const roots = [_][]const u8{ "/opt/site", default_root };
    try testing.expect(originResolvesUnder("$ORIGIN/../lib", file, &roots));
    try testing.expect(originResolvesUnder("${ORIGIN}/../lib64", file, &roots));
    try testing.expect(!originResolvesUnder("$ORIGIN/../../../../../../tmp/evil", file, &roots));
    try testing.expect(!originResolvesUnder("$ORIGIN/../lib", "bin/demo", &roots));
    try testing.expect(interpreterAllowed("/cvmfs/software.eessi.io/versions/2023.06/compat/linux/x86_64/lib/../lib64/ld-linux-x86-64.so.2", &test_roots));
    try testing.expect(!interpreterAllowed("/cvmfs/software.eessi.io/../other/ld-linux.so.2", &test_roots));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const img = try fixture(
        a,
        "/cvmfs/software.eessi.io/versions/2023.06/compat/linux/x86_64/lib/../lib64/ld-linux-x86-64.so.2",
        "$ORIGIN/../lib:/cvmfs/software.eessi.io/versions/2023.06/compat/linux/x86_64/lib/../lib64",
    );
    var out: std.ArrayList(Finding) = .empty;
    try testing.expect(try inspect(a, file, img, &roots, &out));
    try testing.expectEqual(@as(usize, 0), out.items.len);
}

test "the module EBROOT directory replaces the planned prefix" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const key = try ebRootName(a, "SciPy-bundle/2023.06");
    try testing.expectEqualStrings("EBROOTSCIPYMINBUNDLE", key);
    const fortran = try ebRootName(a, "netCDF-Fortran/4.9.2");
    try testing.expectEqualStrings("EBROOTNETCDFMINFORTRAN", fortran);
    const plus = try ebRootName(a, "C++/1.0");
    try testing.expectEqualStrings("EBROOTCPLUSPLUS", plus);
    const dotted = try ebRootName(a, "Boost.Python/1.82.0");
    try testing.expectEqualStrings("EBROOTBOOSTPYTHON", dotted);
    const plain = try ebRootName(a, "Python/3.11.5");
    try testing.expectEqualStrings("EBROOTPYTHON", plain);
    const planned = "/opt/site/software/SciPy-bundle/2023.06";
    try testing.expectEqualStrings("/cvmfs/site/versions/2023.06/software/linux/x86_64/software/SciPy-bundle/2023.06", livePrefix(planned, "/cvmfs/site/versions/2023.06/software/linux/x86_64/software/SciPy-bundle/2023.06/"));
    try testing.expectEqualStrings(planned, livePrefix(planned, null));
    try testing.expectEqualStrings(planned, livePrefix(planned, "relative/dir"));
    try testing.expectEqualStrings(planned, livePrefix(planned, "/cvmfs/site/../tmp"));

    const token = "<EASYBUILD_INSTALLPATH>/software/Demo/1.0";
    const from_software = try expandInstallPrefix(a, token, "/cvmfs/site/software/", "/cvmfs/site");
    defer a.free(from_software);
    try testing.expectEqualStrings("/cvmfs/site/software/Demo/1.0", from_software);
    const from_install = try expandInstallPrefix(a, token, "relative", "/cvmfs/site/");
    defer a.free(from_install);
    try testing.expectEqualStrings("/cvmfs/site/software/Demo/1.0", from_install);
    const kept = try expandInstallPrefix(a, planned, "/cvmfs/site/software", "/cvmfs/site");
    try testing.expectEqualStrings(planned, kept);
    const escaped = try expandInstallPrefix(a, token, "/cvmfs/site/../tmp", null);
    try testing.expectEqualStrings(token, escaped);
    try testing.expectEqualStrings("/cvmfs/site/software/linux/Demo/1.0", livePrefix(from_software, "/cvmfs/site/software/linux/Demo/1.0"));
}

fn writeInt(b: []u8, off: usize, comptime T: type, v: T, endian: std.builtin.Endian) void {
    std.mem.writeInt(T, b[off..][0..@sizeOf(T)], v, endian);
}

fn dynEntryEnd(a: Allocator, buf: *std.ArrayList(u8), is64: bool, endian: std.builtin.Endian, tag: u64, val: u64) !void {
    if (is64) {
        var raw: [16]u8 = undefined;
        std.mem.writeInt(u64, raw[0..8], tag, endian);
        std.mem.writeInt(u64, raw[8..16], val, endian);
        try buf.appendSlice(a, &raw);
    } else {
        var raw: [8]u8 = undefined;
        std.mem.writeInt(u32, raw[0..4], @intCast(tag), endian);
        std.mem.writeInt(u32, raw[4..8], @intCast(val), endian);
        try buf.appendSlice(a, &raw);
    }
}

/// A 32-bit or 64-bit ELF image in either byte order, with PT_INTERP and DT_RPATH.
fn imageOf(a: Allocator, is64: bool, endian: std.builtin.Endian, interp: []const u8, rpath: []const u8) ![]u8 {
    const ehsize: usize = if (is64) 64 else 52;
    const phsize: usize = if (is64) 56 else 32;
    const phnum: usize = 3;
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendNTimes(a, 0, ehsize + phsize * phnum);
    const interp_off: u64 = @intCast(buf.items.len);
    try buf.appendSlice(a, interp);
    try buf.append(a, 0);
    const interp_len: u64 = @intCast(buf.items.len - @as(usize, @intCast(interp_off)));
    const str_off: u64 = @intCast(buf.items.len);
    try buf.append(a, 0);
    const rpath_rel: u64 = @intCast(buf.items.len - @as(usize, @intCast(str_off)));
    try buf.appendSlice(a, rpath);
    try buf.append(a, 0);
    const str_len: u64 = @intCast(buf.items.len - @as(usize, @intCast(str_off)));
    const align_to: usize = if (is64) 8 else 4;
    while (buf.items.len % align_to != 0) try buf.append(a, 0);
    const dyn_off: u64 = @intCast(buf.items.len);
    const base: u64 = 0x400000;
    try dynEntryEnd(a, &buf, is64, endian, elfinfo.dt.strtab, base + str_off);
    try dynEntryEnd(a, &buf, is64, endian, elfinfo.dt.strsz, str_len);
    try dynEntryEnd(a, &buf, is64, endian, elfinfo.dt.rpath, rpath_rel);
    try dynEntryEnd(a, &buf, is64, endian, elfinfo.dt.end, 0);
    const dyn_len: u64 = @intCast(buf.items.len - @as(usize, @intCast(dyn_off)));
    const total: u64 = @intCast(buf.items.len);
    const b = buf.items;
    @memcpy(b[0..4], "\x7fELF");
    b[4] = if (is64) 2 else 1;
    b[5] = if (endian == .little) 1 else 2;
    b[6] = 1;
    writeInt(b, 16, u16, 3, endian);
    writeInt(b, 18, u16, if (is64) 62 else 3, endian);
    writeInt(b, 20, u32, 1, endian);
    if (is64) {
        writeInt(b, 32, u64, ehsize, endian);
        writeInt(b, 52, u16, @intCast(ehsize), endian);
        writeInt(b, 54, u16, @intCast(phsize), endian);
        writeInt(b, 56, u16, @intCast(phnum), endian);
    } else {
        writeInt(b, 28, u32, @intCast(ehsize), endian);
        writeInt(b, 40, u16, @intCast(ehsize), endian);
        writeInt(b, 42, u16, @intCast(phsize), endian);
        writeInt(b, 44, u16, @intCast(phnum), endian);
    }
    const load_at = ehsize;
    const interp_at = ehsize + phsize;
    const dyn_at = ehsize + 2 * phsize;
    if (is64) {
        writeInt(b, load_at, u32, elfinfo.pt.load, endian);
        writeInt(b, load_at + 8, u64, 0, endian);
        writeInt(b, load_at + 16, u64, base, endian);
        writeInt(b, load_at + 32, u64, total, endian);
        writeInt(b, interp_at, u32, elfinfo.pt.interp, endian);
        writeInt(b, interp_at + 8, u64, interp_off, endian);
        writeInt(b, interp_at + 16, u64, base + interp_off, endian);
        writeInt(b, interp_at + 32, u64, interp_len, endian);
        writeInt(b, dyn_at, u32, elfinfo.pt.dynamic, endian);
        writeInt(b, dyn_at + 8, u64, dyn_off, endian);
        writeInt(b, dyn_at + 16, u64, base + dyn_off, endian);
        writeInt(b, dyn_at + 32, u64, dyn_len, endian);
    } else {
        writeInt(b, load_at, u32, elfinfo.pt.load, endian);
        writeInt(b, load_at + 4, u32, 0, endian);
        writeInt(b, load_at + 8, u32, @intCast(base), endian);
        writeInt(b, load_at + 16, u32, @intCast(total), endian);
        writeInt(b, interp_at, u32, elfinfo.pt.interp, endian);
        writeInt(b, interp_at + 4, u32, @intCast(interp_off), endian);
        writeInt(b, interp_at + 8, u32, @intCast(base + interp_off), endian);
        writeInt(b, interp_at + 16, u32, @intCast(interp_len), endian);
        writeInt(b, dyn_at, u32, elfinfo.pt.dynamic, endian);
        writeInt(b, dyn_at + 4, u32, @intCast(dyn_off), endian);
        writeInt(b, dyn_at + 8, u32, @intCast(base + dyn_off), endian);
        writeInt(b, dyn_at + 16, u32, @intCast(dyn_len), endian);
    }
    return buf.toOwnedSlice(a);
}

test "32-bit and big-endian images expose the interpreter and DT_RPATH" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const interp = "/cvmfs/software.eessi.io/compat/ld-linux.so";
    const rpath = "$ORIGIN/../lib:/cvmfs/software.eessi.io/lib";
    const cases = [_]struct { is64: bool, endian: std.builtin.Endian }{
        .{ .is64 = true, .endian = .big },
        .{ .is64 = false, .endian = .little },
        .{ .is64 = false, .endian = .big },
    };
    for (cases) |c| {
        const img = try imageOf(a, c.is64, c.endian, interp, rpath);
        const parsed = try parse(a, img);
        try testing.expect(parsed == .elf);
        try testing.expectEqualStrings(interp, parsed.elf.interp.?);
        try testing.expectEqual(@as(usize, 2), parsed.elf.libs.len);
        try testing.expectEqualStrings("$ORIGIN/../lib", parsed.elf.libs[0]);
        try testing.expectEqualStrings("/cvmfs/software.eessi.io/lib", parsed.elf.libs[1]);
    }
}
