//! Watch EESSI for changes under the local installs a target recorded, and
//! rebuild what those changes reach in dependency order (100% parity port
//! of `src/watch.rs`).

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");
const schema = @import("schema.zig");
const resolve = @import("resolve.zig");
const plan_mod = @import("plan.zig");
const list_mod = @import("list");
const tools = @import("tools.zig");
const eessi = @import("eessi.zig");
const run_mod = @import("run.zig");
const native_exec = @import("native_exec.zig");

const Allocator = std.mem.Allocator;
const Fail = plan_mod.Fail;
const Planner = plan_mod.Planner;

pub const SCHEMA_VERSION: u32 = 1;
const REBUILD_SET_SCHEMA: u64 = 5;

// ---------------------------------------------------------------------------
// State file data types
// ---------------------------------------------------------------------------

pub const Dep = struct {
    easyconfig: []const u8,
    identity: []const u8,
    class: []const u8,
    edge_kind: []const u8,
};

pub const Change = struct {
    module: []const u8,
    change: []const u8,
    class: []const u8,
    edge_kind: []const u8,
};

pub const Install = struct {
    easyconfig: []const u8,
    args: []const []const u8,
    how: []const u8,
    run: []const u8,
    recorded_at: []const u8,
    eessi_version: []const u8,
    software_subdir: []const u8,
    modules_dirs: []const []const u8,
    revision: ?u64,
    deps: std.StringArrayHashMapUnmanaged(Dep),
    pending: []const Change,
};

pub const AbiBaseline = struct {
    fields: std.StringArrayHashMapUnmanaged([]const u8),

    pub fn eql(self: *const AbiBaseline, other: *const AbiBaseline) bool {
        if (self.fields.count() != other.fields.count()) return false;
        var it = self.fields.iterator();
        while (it.next()) |ent| {
            const ov = other.fields.get(ent.key_ptr.*) orelse return false;
            if (!std.mem.eql(u8, ent.value_ptr.*, ov)) return false;
        }
        return true;
    }
};

pub const Input = struct {
    path: []const u8,
    size: u64,
    sha256: []const u8,
};

pub const Inputs = struct {
    site_file: Input,
    easyconfig_trees: []const Input = &.{},
};

const Stamp = struct {
    path: []const u8,
    dev: u64,
    ino: u64,
    mode: u32,
    size: u64,
    mtime_sec: i64,
    mtime_nsec: i64,
    ctime_sec: i64,
    ctime_nsec: i64,

    fn of(path: []const u8, st: zc.fsx.Stat) Stamp {
        return .{
            .path = path,
            .dev = st.dev,
            .ino = st.ino,
            .mode = st.mode,
            .size = st.size,
            .mtime_sec = st.mtime.sec,
            .mtime_nsec = st.mtime.nsec,
            .ctime_sec = st.ctime.sec,
            .ctime_nsec = st.ctime.nsec,
        };
    }

    fn eql(a_s: Stamp, b_s: Stamp) bool {
        return std.mem.eql(u8, a_s.path, b_s.path) and
            a_s.dev == b_s.dev and
            a_s.ino == b_s.ino and
            a_s.mode == b_s.mode and
            a_s.size == b_s.size and
            a_s.mtime_sec == b_s.mtime_sec and
            a_s.mtime_nsec == b_s.mtime_nsec and
            a_s.ctime_sec == b_s.ctime_sec and
            a_s.ctime_nsec == b_s.ctime_nsec;
    }
};

fn collectStamps(a: Allocator, path: []const u8, out: *std.ArrayList(Stamp)) !?Fail {
    const link = zc.fsx.statAt(zc.fsx.cwd, path, false) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return Fail.failed(try std.fmt.allocPrint(a, "cannot stat {s}: {s}", .{ path, detail }));
    };
    const meta = zc.fsx.statAt(zc.fsx.cwd, path, true) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return Fail.failed(try std.fmt.allocPrint(a, "cannot stat {s}: {s}", .{ path, detail }));
    };
    if (link.isLink()) {
        try out.append(a, Stamp.of(path, link));
        if (meta.isDir()) return null;
    }
    try out.append(a, Stamp.of(path, meta));
    if (!meta.isDir()) return null;
    const names = eb.listDirNames(a, path) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return Fail.failed(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ path, detail }));
    };
    sortMutStrings(names);
    for (names) |name| {
        const child = try std.fs.path.join(a, &.{ path, name });
        if (try collectStamps(a, child, out)) |f| return f;
    }
    return null;
}

fn stampsEql(lhs: []const Stamp, rhs: []const Stamp) bool {
    if (lhs.len != rhs.len) return false;
    for (lhs, rhs) |x, y| {
        if (!x.eql(y)) return false;
    }
    return true;
}

fn hashFileContent(a: Allocator, path: []const u8, name: []const u8, hash: *std.crypto.hash.sha2.Sha256, total_size: *u64) !?Fail {
    const fd = eb.openRegularFile(path) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return Fail.failed(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ path, detail }));
    };
    defer zc.sys.close(fd);
    const st = zc.fsx.fstat(fd) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return Fail.failed(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ path, detail }));
    };
    const length = st.size;
    hash.update("file\x00");
    hash.update(name);
    hash.update("\x00");
    var len_le: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_le, length, .little);
    hash.update(&len_le);
    var block: [65536]u8 = undefined;
    var seen: u64 = 0;
    while (true) {
        const n = zc.sys.read(fd, &block) catch |err| {
            const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
            return Fail.failed(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ path, detail }));
        };
        if (n == 0) break;
        hash.update(block[0..n]);
        seen += n;
    }
    if (seen != length) {
        return Fail.failed(try std.fmt.allocPrint(a, "{s} changed while it was read", .{path}));
    }
    total_size.* += length;
    return null;
}

fn hashTreeContent(a: Allocator, path: []const u8, hash: *std.crypto.hash.sha2.Sha256, total_size: *u64) !?Fail {
    const names = eb.listDirNames(a, path) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return Fail.failed(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ path, detail }));
    };
    sortMutStrings(names);
    for (names) |name| {
        const child = try std.fs.path.join(a, &.{ path, name });
        const link = zc.fsx.statAt(zc.fsx.cwd, child, false) catch |err| {
            const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
            return Fail.failed(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ child, detail }));
        };
        if (link.isDir()) {
            hash.update("directory\x00");
            hash.update(name);
            hash.update("\x00");
            if (try hashTreeContent(a, child, hash, total_size)) |f| return f;
        } else if (link.isLink()) {
            const target = zc.fsx.statAt(zc.fsx.cwd, child, true) catch |err| {
                const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
                return Fail.failed(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ child, detail }));
            };
            if (target.isDir()) {
                var zbuf: [zc.sys.path_max:0]u8 = undefined;
                var lbuf: [zc.sys.path_max]u8 = undefined;
                const zchild = zc.sys.z(&zbuf, child) catch |err| {
                    return Fail.failed(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ child, try eb.formatOsError(a, err) }));
                };
                const n = zc.sys.call(linux.readlinkat, .{ zc.fsx.cwd, zchild.ptr, &lbuf, lbuf.len }) catch |err| {
                    const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
                    return Fail.failed(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ child, detail }));
                };
                const ltarget = lbuf[0..n];
                hash.update("link\x00");
                hash.update(name);
                hash.update("\x00");
                hash.update(ltarget);
                hash.update("\x00");
            } else {
                if (try hashFileContent(a, child, name, hash, total_size)) |f| return f;
            }
        } else if (link.isReg()) {
            if (try hashFileContent(a, child, name, hash, total_size)) |f| return f;
        } else {
            return Fail.failed(try std.fmt.allocPrint(a, "{s} is neither a file, a directory nor a link", .{child}));
        }
    }
    return null;
}

const InputResult = union(enum) { ok: Input, err: Fail };
const InputsResult = union(enum) { ok: Inputs, err: Fail };

pub fn computeInput(a: Allocator, raw_path: []const u8) !InputResult {
    const canon = eb.realpathAlloc(a, raw_path) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot resolve {s}: {s}", .{ raw_path, detail })) };
    };
    const root_meta = zc.fsx.statAt(zc.fsx.cwd, canon, true) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot stat {s}: {s}", .{ canon, detail })) };
    };
    var attempt: usize = 0;
    while (attempt < 3) : (attempt += 1) {
        var before: std.ArrayList(Stamp) = .empty;
        if (try collectStamps(a, canon, &before)) |f| return .{ .err = f };
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        var total_size: u64 = 0;
        if (root_meta.isDir()) {
            hash.update("tree\x00");
            if (try hashTreeContent(a, canon, &hash, &total_size)) |f| return .{ .err = f };
        } else {
            if (try hashFileContent(a, canon, "", &hash, &total_size)) |f| return .{ .err = f };
        }
        var after: std.ArrayList(Stamp) = .empty;
        if (try collectStamps(a, canon, &after)) |f| return .{ .err = f };
        if (stampsEql(before.items, after.items)) {
            var digest: [32]u8 = undefined;
            hash.final(&digest);
            const hex = "0123456789abcdef";
            var hex_buf: [64]u8 = undefined;
            for (digest, 0..) |b, i| {
                hex_buf[i * 2] = hex[b >> 4];
                hex_buf[i * 2 + 1] = hex[b & 0x0f];
            }
            return .{ .ok = .{
                .path = canon,
                .size = total_size,
                .sha256 = try a.dupe(u8, &hex_buf),
            } };
        }
    }
    return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s} kept changing while it was read", .{canon})) };
}

/// The input that `computeInput` gives for a file at `path` whose content is `bytes`.
fn inputOfBytes(a: Allocator, path: []const u8, bytes: []const u8) Allocator.Error!Input {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("file\x00");
    hash.update("\x00");
    var len_le: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_le, bytes.len, .little);
    hash.update(&len_le);
    hash.update(bytes);
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return .{ .path = path, .size = bytes.len, .sha256 = try a.dupe(u8, &hex) };
}

pub fn computeInputs(a: Allocator, p: *const Planner) !InputsResult {
    const sf = p.scope.site_file orelse return .{ .err = Fail.failed("cannot identify the site file of the watch record") };
    const site_inp = if (p.scope.site_bytes) |bytes| try inputOfBytes(a, sf, bytes) else switch (try computeInput(a, sf)) {
        .ok => |v| v,
        .err => |f| return .{ .err = f },
    };
    var trees: std.ArrayList(Input) = .empty;
    if (p.site().watchOn()) |w| {
        for (w.easyconfigs) |tree| {
            const ti = switch (try computeInput(a, tree)) {
                .ok => |v| v,
                .err => |f| return .{ .err = f },
            };
            try trees.append(a, ti);
        }
    }
    return .{ .ok = .{
        .site_file = site_inp,
        .easyconfig_trees = try trees.toOwnedSlice(a),
    } };
}

pub const State = struct {
    schema_version: u32 = SCHEMA_VERSION,
    target: []const u8,
    inputs: ?Inputs = null,
    abi_baseline: ?AbiBaseline = null,
    installs: std.StringArrayHashMapUnmanaged(Install) = .{},

    pub fn empty(target: []const u8) State {
        return .{ .schema_version = SCHEMA_VERSION, .target = target };
    }
};

pub const Row = struct {
    changed: []const u8,
    dependent: []const u8,
    class: []const u8,
    edge_kind: []const u8,
};

pub const ToRecord = struct {
    module: []const u8,
    easyconfig: []const u8,
    args: []const []const u8,
    how: []const u8,
};

pub const Verdict = struct {
    module: []const u8,
    easyconfig: []const u8,
    args: []const []const u8,
    action: []const u8,
    changes: std.ArrayList(Change) = .empty,
};

pub const AbiFieldChange = struct {
    field: []const u8,
    providers: []const []const u8,
};

pub const Universe = struct {
    eessi_dir: []u8,
    local_dir: []u8,
    installed: []u8,
    eessi_files: std.StringArrayHashMapUnmanaged([]const u8),
    local_files: std.StringArrayHashMapUnmanaged([]const u8),
};

pub const PlanDoc = struct {
    schema_version: u32 = SCHEMA_VERSION,
    kind: []const u8 = "watch-plan",
    target: []const u8,
    eessi: eessi.Probe,
    revision: ?u64,
    outcome: []const u8,
    installs: []const Verdict,
    rebuild: []const []const u8 = &.{},

    pub fn new(target: []const u8, pr: *const eessi.Probe, rev: ?u64, verdicts: []const Verdict) PlanDoc {
        var has_rebuild = false;
        var has_keep = false;
        for (verdicts) |v| {
            if (std.mem.eql(u8, v.action, "rebuild")) has_rebuild = true;
            if (std.mem.eql(u8, v.action, "keep")) has_keep = true;
        }
        const outcome: []const u8 = if (has_rebuild) "rebuild" else if (has_keep) "kept" else "unaffected";
        return .{
            .schema_version = SCHEMA_VERSION,
            .kind = "watch-plan",
            .target = target,
            .eessi = pr.*,
            .revision = rev,
            .outcome = outcome,
            .installs = verdicts,
            .rebuild = &.{},
        };
    }

    pub fn unchanged(a: Allocator, target: []const u8, pr: *const eessi.Probe, rev: ?u64, state: *const State) Allocator.Error!PlanDoc {
        var keys: std.ArrayList([]const u8) = .empty;
        var it = state.installs.iterator();
        while (it.next()) |ent| try keys.append(a, ent.key_ptr.*);
        sortStrings(keys.items);

        var verdicts: std.ArrayList(Verdict) = .empty;
        for (keys.items) |k| {
            const inst = state.installs.get(k).?;
            try verdicts.append(a, .{
                .module = k,
                .easyconfig = inst.easyconfig,
                .args = inst.args,
                .action = "unaffected",
                .changes = .empty,
            });
        }
        var doc = PlanDoc.new(target, pr, rev, try verdicts.toOwnedSlice(a));
        doc.outcome = "unchanged";
        return doc;
    }

    pub fn text(self: *const PlanDoc, a: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        const rev_str = if (self.revision) |r| try std.fmt.allocPrint(a, " at revision {d}", .{r}) else "";
        const rec_str = if (std.mem.eql(u8, self.outcome, "unchanged")) ", as recorded" else "";

        var c_rebuild: usize = 0;
        var c_keep: usize = 0;
        var c_unaff: usize = 0;
        var c_gone: usize = 0;
        for (self.installs) |v| {
            if (std.mem.eql(u8, v.action, "rebuild")) c_rebuild += 1 else if (std.mem.eql(u8, v.action, "keep")) c_keep += 1 else if (std.mem.eql(u8, v.action, "unaffected")) c_unaff += 1 else if (std.mem.eql(u8, v.action, "gone")) c_gone += 1;
        }
        const n = self.installs.len;
        try out.print(a, "EESSI {s} {s}{s}{s}: {d} recorded install{s}, {d} to rebuild, {d} kept, {d} unaffected, {d} gone\n", .{
            self.eessi.version,
            self.eessi.software_subdir,
            rev_str,
            rec_str,
            n,
            if (n == 1) "" else "s",
            c_rebuild,
            c_keep,
            c_unaff,
            c_gone,
        });

        var width: usize = 0;
        for (self.installs) |v| width = @max(width, v.module.len);
        for (self.rebuild) |line| {
            var tok = std.mem.tokenizeAny(u8, line, " \t");
            if (tok.next()) |first| {
                if (eb.moduleRel(a, first) catch null) |m| width = @max(width, m.len);
            }
        }

        var by_file: std.StringHashMapUnmanaged(*const Verdict) = .{};
        for (self.installs) |*v| try by_file.put(a, fileName(v.easyconfig), v);

        if (self.rebuild.len > 0) {
            try out.appendSlice(a, "rebuild, in this order:\n");
            for (self.rebuild, 0..) |line, i| {
                var tok = std.mem.tokenizeAny(u8, line, " \t");
                const first = tok.next() orelse line;
                if (by_file.get(fileName(first))) |v| {
                    try out.print(a, "  {d:>2}. {s}", .{ i + 1, v.module });
                    try appendSpaces(&out, a, width -| v.module.len);
                    try out.print(a, "  {s}\n", .{try formatWhy(a, v.changes.items)});
                } else if (eb.moduleRel(a, first) catch null) |m| {
                    try out.print(a, "  {d:>2}. {s}", .{ i + 1, m });
                    try appendSpaces(&out, a, width -| m.len);
                    try out.appendSlice(a, "  not installed: a dependency eb-stack plans for the rebuild\n");
                } else {
                    try out.print(a, "  {d:>2}. {s}\n", .{ i + 1, line });
                }
            }
        }

        const Section = struct { action: []const u8, title: []const u8 };
        const sections = [_]Section{
            if (self.rebuild.len == 0)
                .{ .action = "rebuild", .title = "rebuild, in an order not known without eb-stack" }
            else
                .{ .action = "", .title = "" },
            .{ .action = "keep", .title = "kept" },
            .{ .action = "unaffected", .title = "unaffected" },
            .{ .action = "gone", .title = "gone, dropped from the record" },
        };
        for (sections) |sec| {
            if (sec.action.len == 0) continue;
            var any = false;
            for (self.installs) |v| {
                if (std.mem.eql(u8, v.action, sec.action)) {
                    any = true;
                    break;
                }
            }
            if (!any) continue;
            try out.print(a, "{s}:\n", .{sec.title});
            for (self.installs) |v| {
                if (!std.mem.eql(u8, v.action, sec.action)) continue;
                const w_str = try formatWhy(a, v.changes.items);
                if (w_str.len == 0) {
                    try out.print(a, "      {s}\n", .{v.module});
                } else {
                    try out.print(a, "      {s}", .{v.module});
                    try appendSpaces(&out, a, width -| v.module.len);
                    try out.print(a, "  {s}\n", .{w_str});
                }
            }
        }
        return out.toOwnedSlice(a);
    }
};

fn appendSpaces(out: *std.ArrayList(u8), a: Allocator, n: usize) Allocator.Error!void {
    var i: usize = 0;
    while (i < n) : (i += 1) try out.append(a, ' ');
}

fn formatWhy(a: Allocator, changes: []const Change) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (changes, 0..) |c, i| {
        if (i > 0) try out.appendSlice(a, "; ");
        try out.print(a, "{s} {s} ({s}, {s})", .{ c.module, c.change, c.class, c.edge_kind });
    }
    return out.toOwnedSlice(a);
}

fn sortStrings(slice: [][]const u8) void {
    std.mem.sort([]const u8, slice, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
}

fn sortMutStrings(slice: [][]u8) void {
    std.mem.sort([]u8, slice, {}, struct {
        fn lt(_: void, x: []u8, y: []u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
}

fn fileName(easyconfig: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, easyconfig, '/')) |idx| return easyconfig[idx + 1 ..];
    return easyconfig;
}

// ---------------------------------------------------------------------------
// State paths, locks, load/save, and JSON serialization
// ---------------------------------------------------------------------------

pub fn statePath(a: Allocator, dir: []const u8, target: []const u8) Allocator.Error![]u8 {
    return std.fs.path.join(a, &.{ dir, try std.fmt.allocPrint(a, "{s}.json", .{target}) });
}

fn stateLockPath(a: Allocator, dir: []const u8, target: []const u8) Allocator.Error![]u8 {
    return std.fs.path.join(a, &.{ dir, try std.fmt.allocPrint(a, "{s}.lock", .{target}) });
}

pub fn localModulesDir(a: Allocator, p: *const Planner) Allocator.Error![]u8 {
    return std.fs.path.join(a, &.{ try p.scope.modulesRoot(a), "all" });
}

pub fn workDir(a: Allocator, p: *const Planner, purpose: []const u8) !union(enum) { ok: []u8, err: Fail } {
    const base = try std.fs.path.join(a, &.{
        p.site().filesystems.scratch,
        "eb-pipeline-watch",
        p.scope.target.name,
        p.scope.log_stamp,
        purpose,
    });
    eb.removeTree(a, base);
    native_exec.mkdirAllNative(a, base) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ base, detail })) };
    };
    return .{ .ok = base };
}

pub fn needEbStack(a: Allocator, site: *const schema.Site, env_map: zc.env.Env, envp: zc.proc.Envp) !?Fail {
    const bin = tools.Tool.eb_stack.bin(site);
    const found = switch (try tools.probe(a, bin, env_map, envp)) {
        .ok => |v| v,
        .err => |msg| {
            return .{
                .code = eb.Exit.refused,
                .msg = try std.fmt.allocPrint(a, "eb-stack tells what an install depends on, and {s}", .{msg}),
            };
        },
    };
    if (tools.Tool.eb_stack.minVersion(site)) |ms| {
        if (try tools.parseVersion(a, ms)) |mv| {
            if (tools.cmpVersion(found, mv) == .lt) {
                var f_buf: std.ArrayList(u8) = .empty;
                for (found, 0..) |part, i| {
                    if (i > 0) try f_buf.append(a, '.');
                    try f_buf.print(a, "{d}", .{part});
                }
                var m_buf: std.ArrayList(u8) = .empty;
                for (mv, 0..) |part, i| {
                    if (i > 0) try m_buf.append(a, '.');
                    try m_buf.print(a, "{d}", .{part});
                }
                return Fail.usage(try std.fmt.allocPrint(a, "eb_stack: version {s} is below min_version {s}", .{ f_buf.items, m_buf.items }));
            }
        }
    }
    return null;
}

fn refusalQuote(a: Allocator, log_path: []const u8) Allocator.Error![]u8 {
    const text = eb.readTextFile(a, log_path, 64 * 1024 * 1024) catch return a.dupe(u8, "");
    if (native_exec.jobDirRefusal(text)) |r| {
        return std.fmt.allocPrint(a, ": \"{s}\"", .{r});
    }
    return a.dupe(u8, "");
}

const LOCK_EX: i32 = 2;
const LOCK_NB: i32 = 4;

fn flockCall(fd: zc.sys.fd_t, op: i32) linux.E {
    return linux.errno(linux.syscall2(.flock, @as(usize, @bitCast(@as(isize, fd))), @as(usize, @bitCast(@as(isize, op)))));
}

/// Hold `<target>.watch.lock` for the whole of a watch; contention is TEMPFAIL (75).
pub fn hold(a: Allocator, dir: []const u8, target: []const u8) !union(enum) { ok: zc.sys.fd_t, err: Fail } {
    native_exec.mkdirAllNative(a, dir) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ dir, detail })) };
    };
    const p = try std.fs.path.join(a, &.{ dir, try std.fmt.allocPrint(a, "{s}.watch.lock", .{target}) });
    const fd = eb.openLock(p, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o666) catch |err| {
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot open {s}: {s}", .{ p, try eb.formatOsError(a, err) })) };
    };
    while (true) {
        switch (flockCall(fd, LOCK_EX | LOCK_NB)) {
            .SUCCESS => return .{ .ok = fd },
            .INTR => continue,
            .AGAIN => {
                zc.sys.close(fd);
                return .{ .err = .{ .code = eb.Exit.tempfail, .msg = try std.fmt.allocPrint(a, "another watch of target {s} holds {s}", .{ target, p }) } };
            },
            else => |e| {
                zc.sys.close(fd);
                return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot lock {s}: {s}", .{ p, @tagName(e) })) };
            },
        }
    }
}

pub fn checkDirs(a: Allocator, pr: *const eessi.Probe) !?Fail {
    for (pr.modules_dirs) |d| {
        const names = eb.listDirNames(a, d) catch |err| {
            const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
            return .{ .code = eb.Exit.tempfail, .msg = try std.fmt.allocPrint(a, "cannot read the EESSI module tree {s}: {s}", .{ d, detail }) };
        };
        _ = names;
    }
    return null;
}

pub fn revisionOf(a: Allocator, pr: *const eessi.Probe) !union(enum) { ok: ?u64, err: Fail } {
    const repo = pr.repository orelse return .{ .ok = null };
    const rev = eessi.revision(a, repo) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return .{ .err = .{
            .code = eb.Exit.tempfail,
            .msg = try std.fmt.allocPrint(a, "cannot read CVMFS revision of {s}: {s}", .{ repo, detail }),
        } };
    };
    return .{ .ok = rev };
}

/// Probe the EESSI module environment of `p.scope.target` by running `env -0`
/// (or native `__env0`) inside the target's module wrap on the plan role.
pub fn probe(
    a: Allocator,
    p: *const Planner,
    work: []const u8,
    env_map: zc.env.Env,
) !union(enum) { ok: struct { probe: eessi.Probe, env: resolve.EnvMap }, err: Fail } {
    const self_bin = try eb.selfExeOrDefault(a);
    const inner = [_][]const u8{ self_bin, "exec", "env-dump", "-" };
    const cmd = switch (try p.planRoleCmd(a, "watch", &inner)) {
        .ok => |c| c,
        .err => |f| return .{ .err = f },
    };
    const log_path = try std.fs.path.join(a, &.{ work, "eessi-probe.log" });
    const env = try p.scope.env(a);
    const unset = try p.scope.eessiUnsetEnv(a);
    const cap = switch (try run_mod.execCaptureStdout(a, &cmd, &env, unset, log_path, env_map)) {
        .ok => |v| v,
        .err => |f| return .{ .err = f },
    };
    if (cap.code != 0 or cap.stdout.len == 0) {
        const quote = try refusalQuote(a, log_path);
        const code: u8 = if (cap.code == 130 or cap.code == 143) @intCast(cap.code) else eb.Exit.tempfail;
        return .{ .err = .{
            .code = code,
            .msg = try std.fmt.allocPrint(a, "the module environment of target {s} did not load (exit {d}); its output is in {s}{s}", .{ p.scope.target.name, cap.code, log_path, quote }),
        } };
    }
    const env_kv = try eessi.parseEnv0(a, cap.stdout);
    const w = p.site().watch;
    const repo_override: ?[]const u8 = if (w) |wc| wc.repository else null;
    const dirs_override: []const []const u8 = if (w) |wc| wc.modules_dirs else &.{};
    const pr = eessi.Probe.fromEnv(a, &env_kv, repo_override, dirs_override) catch |err| {
        return .{ .err = .{
            .code = eb.Exit.refused,
            .msg = try std.fmt.allocPrint(a, "no EESSI in the module environment of target {s}: {s}", .{ p.scope.target.name, eessi.Probe.fromEnvErrorMessage(err) }),
        } };
    };
    return .{ .ok = .{ .probe = pr, .env = env_kv } };
}

const StateResult = union(enum) { ok: State, err: []u8 };

pub fn load(a: Allocator, dir: []const u8, target: []const u8) !StateResult {
    const p = try statePath(a, dir, target);
    const text = eb.readTextFile(a, p, 64 * 1024 * 1024) catch |err| switch (err) {
        error.NotFound => return .{ .ok = State.empty(target) },
        else => {
            const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
            return .{ .err = try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ p, detail }) };
        },
    };
    const parsed = std.json.parseFromSlice(std.json.Value, a, text, .{}) catch |err| {
        return .{ .err = try std.fmt.allocPrint(a, "cannot parse {s}: {s}", .{ p, @errorName(err) }) };
    };
    return parseState(a, p, target, parsed.value);
}

fn parseState(a: Allocator, path: []const u8, target: []const u8, v: std.json.Value) !StateResult {
    if (v != .object) return .{ .err = try std.fmt.allocPrint(a, "{s}: expected JSON object", .{path}) };
    const obj = v.object;
    const sv = obj.get("schema_version") orelse return .{ .err = try std.fmt.allocPrint(a, "{s}: missing schema_version", .{path}) };
    if (eb.jsonAsU64(sv) != SCHEMA_VERSION) {
        return .{ .err = try std.fmt.allocPrint(a, "{s}: unsupported schema_version; this eb-pipeline reads {d}", .{ path, SCHEMA_VERSION }) };
    }
    var st = State.empty(if (obj.get("target")) |tv| if (tv == .string) tv.string else target else target);

    if (obj.get("inputs")) |inpv| {
        if (inpv == .object) {
            if (inpv.object.get("site_file")) |sfv| {
                if (sfv == .object) {
                    const sf_path = if (sfv.object.get("path")) |x| if (x == .string) x.string else "" else "";
                    const sf_size = if (sfv.object.get("size")) |x| eb.jsonAsU64(x) orelse 0 else 0;
                    const sf_sha = if (sfv.object.get("sha256")) |x| if (x == .string) x.string else "" else "";
                    var trees: std.ArrayList(Input) = .empty;
                    if (inpv.object.get("easyconfig_trees")) |tv| if (tv == .array) {
                        for (tv.array.items) |item| {
                            if (item != .object) continue;
                            try trees.append(a, .{
                                .path = if (item.object.get("path")) |x| if (x == .string) x.string else "" else "",
                                .size = if (item.object.get("size")) |x| eb.jsonAsU64(x) orelse 0 else 0,
                                .sha256 = if (item.object.get("sha256")) |x| if (x == .string) x.string else "" else "",
                            });
                        }
                    };
                    st.inputs = .{
                        .site_file = .{ .path = sf_path, .size = sf_size, .sha256 = sf_sha },
                        .easyconfig_trees = try trees.toOwnedSlice(a),
                    };
                }
            }
        }
    }

    if (obj.get("abi_baseline")) |abv| {
        if (abv == .object) {
            if (abv.object.get("fields")) |fv| {
                if (fv == .object) {
                    var fields: std.StringArrayHashMapUnmanaged([]const u8) = .{};
                    var it = fv.object.iterator();
                    while (it.next()) |ent| {
                        if (ent.value_ptr.* == .string) {
                            try fields.put(a, ent.key_ptr.*, ent.value_ptr.string);
                        }
                    }
                    st.abi_baseline = .{ .fields = fields };
                }
            }
        }
    }

    if (obj.get("installs")) |iv| {
        if (iv == .object) {
            var it = iv.object.iterator();
            while (it.next()) |ent| {
                if (ent.value_ptr.* != .object) continue;
                const io = ent.value_ptr.object;
                const ec = if (io.get("easyconfig")) |x| if (x == .string) x.string else "" else "";
                var args: std.ArrayList([]const u8) = .empty;
                if (io.get("args")) |av| if (av == .array) {
                    for (av.array.items) |item| if (item == .string) try args.append(a, item.string);
                };
                const how = if (io.get("how")) |x| if (x == .string) x.string else "" else "";
                const run_s = if (io.get("run")) |x| if (x == .string) x.string else "" else "";
                const rec = if (io.get("recorded_at")) |x| if (x == .string) x.string else "" else "";
                const ev = if (io.get("eessi_version")) |x| if (x == .string) x.string else "" else "";
                const ss = if (io.get("software_subdir")) |x| if (x == .string) x.string else "" else "";
                var mdirs: std.ArrayList([]const u8) = .empty;
                if (io.get("modules_dirs")) |mv| if (mv == .array) {
                    for (mv.array.items) |item| if (item == .string) try mdirs.append(a, item.string);
                };
                const rev: ?u64 = if (io.get("revision")) |rv|
                    eb.jsonAsU64(rv)
                else
                    null;

                var deps: std.StringArrayHashMapUnmanaged(Dep) = .{};
                if (io.get("deps")) |dv| if (dv == .object) {
                    var dit = dv.object.iterator();
                    while (dit.next()) |dent| {
                        if (dent.value_ptr.* != .object) continue;
                        const d = dent.value_ptr.object;
                        try deps.put(a, dent.key_ptr.*, .{
                            .easyconfig = if (d.get("easyconfig")) |x| if (x == .string) x.string else "" else "",
                            .identity = if (d.get("identity")) |x| if (x == .string) x.string else "" else "",
                            .class = if (d.get("class")) |x| if (x == .string) x.string else "" else "",
                            .edge_kind = if (d.get("edge_kind")) |x| if (x == .string) x.string else "" else "",
                        });
                    }
                };

                var pending: std.ArrayList(Change) = .empty;
                if (io.get("pending")) |pv| if (pv == .array) {
                    for (pv.array.items) |item| {
                        if (item != .object) continue;
                        const co = item.object;
                        try pending.append(a, .{
                            .module = if (co.get("module")) |x| if (x == .string) x.string else "" else "",
                            .change = if (co.get("change")) |x| if (x == .string) x.string else "" else "",
                            .class = if (co.get("class")) |x| if (x == .string) x.string else "" else "",
                            .edge_kind = if (co.get("edge_kind")) |x| if (x == .string) x.string else "" else "",
                        });
                    }
                };

                try st.installs.put(a, ent.key_ptr.*, .{
                    .easyconfig = ec,
                    .args = try args.toOwnedSlice(a),
                    .how = how,
                    .run = run_s,
                    .recorded_at = rec,
                    .eessi_version = ev,
                    .software_subdir = ss,
                    .modules_dirs = try mdirs.toOwnedSlice(a),
                    .revision = rev,
                    .deps = deps,
                    .pending = try pending.toOwnedSlice(a),
                });
            }
        }
    }
    return .{ .ok = st };
}

fn writeInputJson(out: *std.ArrayList(u8), a: Allocator, inp: Input, indent: []const u8) Allocator.Error!void {
    try out.appendSlice(a, "{\n");
    try out.appendSlice(a, indent);
    try out.appendSlice(a, "  \"path\": ");
    try eb.writeJsonString(out, a, inp.path);
    try out.appendSlice(a, ",\n");
    try out.appendSlice(a, indent);
    try out.print(a, "  \"size\": {d},\n", .{inp.size});
    try out.appendSlice(a, indent);
    try out.appendSlice(a, "  \"sha256\": ");
    try eb.writeJsonString(out, a, inp.sha256);
    try out.appendSlice(a, "\n");
    try out.appendSlice(a, indent);
    try out.append(a, '}');
}

fn serializeState(a: Allocator, st: *const State) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\n");
    try out.print(a, "  \"schema_version\": {d},\n", .{st.schema_version});
    try out.appendSlice(a, "  \"kind\": \"watch-state\",\n");
    try out.appendSlice(a, "  \"target\": ");
    try eb.writeJsonString(&out, a, st.target);

    if (st.inputs) |inp| {
        try out.appendSlice(a, ",\n  \"inputs\": {\n    \"site_file\": ");
        try writeInputJson(&out, a, inp.site_file, "    ");
        if (inp.easyconfig_trees.len > 0) {
            try out.appendSlice(a, ",\n    \"easyconfig_trees\": [");
            for (inp.easyconfig_trees, 0..) |t, i| {
                if (i > 0) try out.append(a, ',');
                try out.appendSlice(a, "\n      ");
                try writeInputJson(&out, a, t, "      ");
            }
            try out.appendSlice(a, "\n    ]");
        }
        try out.appendSlice(a, "\n  }");
    }

    if (st.abi_baseline) |ab| {
        try out.appendSlice(a, ",\n  \"abi_baseline\": {\n    \"fields\": {");
        var keys: std.ArrayList([]const u8) = .empty;
        var it = ab.fields.iterator();
        while (it.next()) |ent| try keys.append(a, ent.key_ptr.*);
        sortStrings(keys.items);
        for (keys.items, 0..) |k, i| {
            if (i > 0) try out.append(a, ',');
            try out.appendSlice(a, "\n      ");
            try eb.writeJsonString(&out, a, k);
            try out.appendSlice(a, ": ");
            try eb.writeJsonString(&out, a, ab.fields.get(k).?);
        }
        if (keys.items.len > 0) try out.appendSlice(a, "\n    ");
        try out.appendSlice(a, "}\n  }");
    }

    try out.appendSlice(a, ",\n  \"installs\": {");
    var ikeys: std.ArrayList([]const u8) = .empty;
    var iit = st.installs.iterator();
    while (iit.next()) |ent| try ikeys.append(a, ent.key_ptr.*);
    sortStrings(ikeys.items);

    for (ikeys.items, 0..) |k, idx| {
        if (idx > 0) try out.append(a, ',');
        const inst = st.installs.get(k).?;
        try out.appendSlice(a, "\n    ");
        try eb.writeJsonString(&out, a, k);
        try out.appendSlice(a, ": {\n      \"easyconfig\": ");
        try eb.writeJsonString(&out, a, inst.easyconfig);
        if (inst.args.len > 0) {
            try out.appendSlice(a, ",\n      \"args\": [");
            for (inst.args, 0..) |arg, ai| {
                if (ai > 0) try out.appendSlice(a, ", ");
                try eb.writeJsonString(&out, a, arg);
            }
            try out.append(a, ']');
        }
        try out.appendSlice(a, ",\n      \"how\": ");
        try eb.writeJsonString(&out, a, inst.how);
        try out.appendSlice(a, ",\n      \"run\": ");
        try eb.writeJsonString(&out, a, inst.run);
        try out.appendSlice(a, ",\n      \"recorded_at\": ");
        try eb.writeJsonString(&out, a, inst.recorded_at);
        try out.appendSlice(a, ",\n      \"eessi_version\": ");
        try eb.writeJsonString(&out, a, inst.eessi_version);
        try out.appendSlice(a, ",\n      \"software_subdir\": ");
        try eb.writeJsonString(&out, a, inst.software_subdir);
        try out.appendSlice(a, ",\n      \"modules_dirs\": [");
        for (inst.modules_dirs, 0..) |md, mi| {
            if (mi > 0) try out.appendSlice(a, ", ");
            try eb.writeJsonString(&out, a, md);
        }
        try out.append(a, ']');
        if (inst.revision) |r| try out.print(a, ",\n      \"revision\": {d}", .{r});

        try out.appendSlice(a, ",\n      \"deps\": {");
        var dkeys: std.ArrayList([]const u8) = .empty;
        var dit = inst.deps.iterator();
        while (dit.next()) |dent| try dkeys.append(a, dent.key_ptr.*);
        sortStrings(dkeys.items);
        for (dkeys.items, 0..) |dk, di| {
            if (di > 0) try out.append(a, ',');
            const d = inst.deps.get(dk).?;
            try out.appendSlice(a, "\n        ");
            try eb.writeJsonString(&out, a, dk);
            try out.appendSlice(a, ": {\n          \"class\": ");
            try eb.writeJsonString(&out, a, d.class);
            try out.appendSlice(a, ",\n          \"easyconfig\": ");
            try eb.writeJsonString(&out, a, d.easyconfig);
            try out.appendSlice(a, ",\n          \"edge_kind\": ");
            try eb.writeJsonString(&out, a, d.edge_kind);
            try out.appendSlice(a, ",\n          \"identity\": ");
            try eb.writeJsonString(&out, a, d.identity);
            try out.appendSlice(a, "\n        }");
        }
        if (dkeys.items.len > 0) try out.appendSlice(a, "\n      ");
        try out.append(a, '}');

        if (inst.pending.len > 0) {
            try out.appendSlice(a, ",\n      \"pending\": [");
            for (inst.pending, 0..) |c, ci| {
                if (ci > 0) try out.append(a, ',');
                try out.appendSlice(a, "\n        {\n          \"change\": ");
                try eb.writeJsonString(&out, a, c.change);
                try out.appendSlice(a, ",\n          \"class\": ");
                try eb.writeJsonString(&out, a, c.class);
                try out.appendSlice(a, ",\n          \"edge_kind\": ");
                try eb.writeJsonString(&out, a, c.edge_kind);
                try out.appendSlice(a, ",\n          \"module\": ");
                try eb.writeJsonString(&out, a, c.module);
                try out.appendSlice(a, "\n        }");
            }
            try out.appendSlice(a, "\n      ]");
        }
        try out.appendSlice(a, "\n    }");
    }
    if (ikeys.items.len > 0) try out.appendSlice(a, "\n  ");
    try out.appendSlice(a, "}\n}\n");
    return out.toOwnedSlice(a);
}

fn saveLocked(a: Allocator, dir: []const u8, target: []const u8, st: *const State) !?[]u8 {
    native_exec.mkdirAllNative(a, dir) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ dir, detail });
    };
    const lpath = try stateLockPath(a, dir, target);
    const fd = eb.openLock(lpath, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o666) catch |err| {
        return try std.fmt.allocPrint(a, "cannot open {s}: {s}", .{ lpath, try eb.formatOsError(a, err) });
    };
    defer zc.sys.close(fd);
    var flock_rc: linux.E = .SUCCESS;
    while (true) {
        flock_rc = flockCall(fd, LOCK_EX);
        if (flock_rc != .INTR) break;
    }
    if (flock_rc != .SUCCESS) {
        return try std.fmt.allocPrint(a, "cannot lock {s}: {s}", .{ lpath, @tagName(flock_rc) });
    }

    const json = try serializeState(a, st);
    const spath = try statePath(a, dir, target);
    if (try eb.writeAtomic(a, spath, json)) |err_msg| {
        return try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ spath, err_msg });
    }
    return null;
}

/// Serialize `PlanDoc` as sorted-key JSON for `--plan-out` / `watch-plan.json` / `summary.json`.
pub fn planDocToJson(a: Allocator, doc: *const PlanDoc) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\n  \"eessi\": {\n    \"modules_dirs\": [");
    for (doc.eessi.modules_dirs, 0..) |d, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try eb.writeJsonString(&out, a, d);
    }
    try out.appendSlice(a, "],\n");
    if (doc.eessi.repository) |r| {
        try out.appendSlice(a, "    \"repository\": ");
        try eb.writeJsonString(&out, a, r);
        try out.appendSlice(a, ",\n");
    }
    try out.appendSlice(a, "    \"software_subdir\": ");
    try eb.writeJsonString(&out, a, doc.eessi.software_subdir);
    try out.appendSlice(a, ",\n    \"version\": ");
    try eb.writeJsonString(&out, a, doc.eessi.version);
    try out.appendSlice(a, "\n  },\n  \"installs\": [");
    for (doc.installs, 0..) |v, i| {
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, "\n    {\n      \"action\": ");
        try eb.writeJsonString(&out, a, v.action);
        if (v.args.len > 0) {
            try out.appendSlice(a, ",\n      \"args\": [");
            for (v.args, 0..) |arg, ai| {
                if (ai > 0) try out.appendSlice(a, ", ");
                try eb.writeJsonString(&out, a, arg);
            }
            try out.append(a, ']');
        }
        if (v.changes.items.len > 0) {
            try out.appendSlice(a, ",\n      \"changes\": [");
            for (v.changes.items, 0..) |c, ci| {
                if (ci > 0) try out.appendSlice(a, ", ");
                try out.appendSlice(a, "{\"change\": ");
                try eb.writeJsonString(&out, a, c.change);
                try out.appendSlice(a, ", \"class\": ");
                try eb.writeJsonString(&out, a, c.class);
                try out.appendSlice(a, ", \"edge_kind\": ");
                try eb.writeJsonString(&out, a, c.edge_kind);
                try out.appendSlice(a, ", \"module\": ");
                try eb.writeJsonString(&out, a, c.module);
                try out.append(a, '}');
            }
            try out.append(a, ']');
        }
        try out.appendSlice(a, ",\n      \"easyconfig\": ");
        try eb.writeJsonString(&out, a, v.easyconfig);
        try out.appendSlice(a, ",\n      \"module\": ");
        try eb.writeJsonString(&out, a, v.module);
        try out.appendSlice(a, "\n    }");
    }
    if (doc.installs.len > 0) try out.appendSlice(a, "\n  ");
    try out.appendSlice(a, "],\n  \"kind\": ");
    try eb.writeJsonString(&out, a, doc.kind);
    try out.appendSlice(a, ",\n  \"outcome\": ");
    try eb.writeJsonString(&out, a, doc.outcome);
    try out.appendSlice(a, ",\n  \"rebuild\": [");
    for (doc.rebuild, 0..) |r, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try eb.writeJsonString(&out, a, r);
    }
    try out.appendSlice(a, "],\n");
    if (doc.revision) |rev| {
        try out.print(a, "  \"revision\": {d},\n", .{rev});
    }
    try out.print(a, "  \"schema_version\": {d},\n", .{doc.schema_version});
    try out.appendSlice(a, "  \"target\": ");
    try eb.writeJsonString(&out, a, doc.target);
    try out.appendSlice(a, "\n}\n");
    return out.toOwnedSlice(a);
}

// ---------------------------------------------------------------------------
// Staging universe & `eb-stack rebuild-set`
// ---------------------------------------------------------------------------

fn linkEasyconfigs(
    a: Allocator,
    dir: []const u8,
    mods: *const eessi.ModuleMap,
) !union(enum) { ok: std.StringArrayHashMapUnmanaged([]const u8), err: Fail } {
    native_exec.mkdirAllNative(a, dir) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ dir, detail })) };
    };
    var map: std.StringArrayHashMapUnmanaged([]const u8) = .{};
    for (mods.entries.items) |ent| {
        const m = ent.value;
        const src = m.easyconfig orelse continue;
        const fname = fileName(src);
        const dest = try std.fs.path.join(a, &.{ dir, fname });
        zc.sys.unlinkat(zc.fsx.cwd, dest, 0) catch {};
        var zsrc: [zc.sys.path_max:0]u8 = undefined;
        var zdest: [zc.sys.path_max:0]u8 = undefined;
        const zs = zc.sys.z(&zsrc, src) catch continue;
        const zd = zc.sys.z(&zdest, dest) catch continue;
        _ = zc.sys.call(linux.symlinkat, .{ zs.ptr, zc.fsx.cwd, zd.ptr }) catch |err| {
            return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot symlink {s}: {s}", .{ dest, try eb.formatOsError(a, err) })) };
        };
        try map.put(a, fname, m.name);
    }
    return .{ .ok = map };
}

pub fn stage(
    a: Allocator,
    work: []const u8,
    eessi_mods: *const eessi.ModuleMap,
    local_mods: *const eessi.ModuleMap,
) !union(enum) { ok: Universe, err: Fail } {
    const eessi_dir = try std.fs.path.join(a, &.{ work, "eessi-easyconfigs" });
    const local_dir = try std.fs.path.join(a, &.{ work, "local-easyconfigs" });
    const installed = try std.fs.path.join(a, &.{ work, "installed.txt" });

    const eessi_files = switch (try linkEasyconfigs(a, eessi_dir, eessi_mods)) {
        .ok => |m| m,
        .err => |f| return .{ .err = f },
    };
    const local_files = switch (try linkEasyconfigs(a, local_dir, local_mods)) {
        .ok => |m| m,
        .err => |f| return .{ .err = f },
    };

    var names: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .{};
    for (eessi_mods.entries.items) |ent| {
        const m = ent.value;
        if (!seen.contains(m.name)) {
            try seen.put(a, m.name, {});
            try names.append(a, m.name);
        }
    }
    for (local_mods.entries.items) |ent| {
        const m = ent.value;
        if (!seen.contains(m.name)) {
            try seen.put(a, m.name, {});
            try names.append(a, m.name);
        }
    }
    sortStrings(names.items);
    var inst_buf: std.ArrayList(u8) = .empty;
    for (names.items) |n| {
        try inst_buf.appendSlice(a, n);
        try inst_buf.append(a, '\n');
    }
    if (try eb.writeAtomic(a, installed, inst_buf.items)) |err_msg| {
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ installed, err_msg })) };
    }

    return .{ .ok = .{
        .eessi_dir = eessi_dir,
        .local_dir = local_dir,
        .installed = installed,
        .eessi_files = eessi_files,
        .local_files = local_files,
    } };
}

pub const RowsResult = union(enum) { ok: []const Row, err: Fail };

fn rebuildSet(
    a: Allocator,
    p: *const Planner,
    work: []const u8,
    u: *const Universe,
    changed: []const []const u8,
    name: []const u8,
    label: []const u8,
    env_map: zc.env.Env,
) !RowsResult {
    if (changed.len == 0) return .{ .ok = &.{} };
    const list_path = try std.fs.path.join(a, &.{ work, try std.fmt.allocPrint(a, "{s}.changed", .{name}) });
    const out_dir = try std.fs.path.join(a, &.{ work, name });
    var buf: std.ArrayList(u8) = .empty;
    for (changed) |c| {
        try buf.appendSlice(a, c);
        try buf.append(a, '\n');
    }
    if (try eb.writeAtomic(a, list_path, buf.items)) |err_msg| {
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ list_path, err_msg })) };
    }
    const inner = [_][]const u8{
        tools.Tool.eb_stack.bin(p.site()),
        "rebuild-set",
        "--changed",
        list_path,
        "--easyconfigs",
        u.eessi_dir,
        "--easyconfigs",
        u.local_dir,
        "--installed",
        u.installed,
        "--installed-label",
        label,
        "--out-dir",
        out_dir,
    };
    const cmd = switch (try p.planRoleCmd(a, "watch", &inner)) {
        .ok => |c| c,
        .err => |f| return .{ .err = f },
    };
    const log_path = try std.fs.path.join(a, &.{ work, try std.fmt.allocPrint(a, "{s}.log", .{name}) });
    const env = try p.scope.env(a);
    const unset = try p.scope.eessiUnsetEnv(a);
    const code = switch (try run_mod.execLogged(a, &cmd, &env, unset, log_path, env_map)) {
        .ok => |c| c,
        .err => |f| return .{ .err = f },
    };
    if (code != 0) {
        const quote = try refusalQuote(a, log_path);
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "eb-stack rebuild-set exited {d}; its output is in {s}{s}", .{ code, log_path, quote })) };
    }
    const json_path = try std.fs.path.join(a, &.{ out_dir, "rebuild-set.json" });
    return readRows(a, json_path);
}

fn readRows(a: Allocator, path: []const u8) !RowsResult {
    const loaded = switch (try eb.readJsonOutput(a, path, "eb-stack rebuild-set")) {
        .ok => |v| v,
        .err => |msg| return .{ .err = Fail.failed(msg) },
    };
    const val = loaded.parsed.value;
    if (val != .object) return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s}: expected object", .{path})) };
    const sv = val.object.get("schema_version");
    if (sv == null or eb.jsonAsU64(sv.?) != REBUILD_SET_SCHEMA) {
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s}: schema_version mismatch; this eb-pipeline reads {d}", .{ path, REBUILD_SET_SCHEMA })) };
    }
    const rows_val = val.object.get("rows") orelse return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s}: missing rows", .{path})) };
    if (rows_val != .array) return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "{s}: rows must be array", .{path})) };

    var out: std.ArrayList(Row) = .empty;
    for (rows_val.array.items) |item| {
        if (item != .object) continue;
        const o = item.object;
        try out.append(a, .{
            .changed = if (o.get("changed")) |x| if (x == .string) x.string else "" else "",
            .dependent = if (o.get("dependent")) |x| if (x == .string) x.string else "" else "",
            .class = if (o.get("class")) |x| if (x == .string) x.string else "" else "",
            .edge_kind = if (o.get("edge_kind")) |x| if (x == .string) x.string else "" else "",
        });
    }
    return .{ .ok = try out.toOwnedSlice(a) };
}

fn rank(class: []const u8) u8 {
    if (std.mem.eql(u8, class, "must-rebuild")) return 2;
    if (std.mem.eql(u8, class, "review")) return 1;
    return 0;
}

pub fn depsOf(
    a: Allocator,
    rows: []const Row,
    install: []const u8,
    files: *const std.StringArrayHashMapUnmanaged([]const u8),
    modules: *const eessi.ModuleMap,
) Allocator.Error!std.StringArrayHashMapUnmanaged(Dep) {
    var out: std.StringArrayHashMapUnmanaged(Dep) = .{};
    for (rows) |r| {
        if (!std.mem.eql(u8, r.dependent, install)) continue;
        var it = std.mem.splitSequence(u8, r.changed, ", ");
        while (it.next()) |file| {
            const mod_name = files.get(file) orelse continue;
            const m = modules.get(mod_name) orelse continue;
            if (out.get(m.name)) |existing| {
                if (rank(existing.class) >= rank(r.class)) continue;
            }
            try out.put(a, m.name, .{
                .easyconfig = file,
                .identity = m.identity,
                .class = r.class,
                .edge_kind = r.edge_kind,
            });
        }
    }
    return out;
}

// ---------------------------------------------------------------------------
// Recording installs & run listings
// ---------------------------------------------------------------------------

pub const Listings = std.StringArrayHashMapUnmanaged([][]u8);

fn listingFor(a: Allocator, p: *const Planner, rel: []const u8) ![][]u8 {
    const dir = try std.fs.path.join(a, &.{ try p.scope.softwareRoot(a), rel, "easybuild" });
    const names = eb.listDirNames(a, dir) catch |err| {
        const name = @errorName(err);
        if (std.mem.eql(u8, name, "FileNotFound") or std.mem.eql(u8, name, "NotDir") or std.mem.eql(u8, name, "NOENT") or std.mem.eql(u8, name, "NOTDIR")) {
            return &.{};
        }
        if (zc.sys.asError(err)) |se| {
            const detail = try eb.formatOsError(a, se);
            if (std.mem.indexOf(u8, detail, "No such file") != null or std.mem.indexOf(u8, detail, "Not a directory") != null or std.mem.indexOf(u8, detail, "ENOENT") != null or std.mem.indexOf(u8, detail, "ENOTDIR") != null) {
                return &.{};
            }
        }
        return err;
    };
    std.mem.sort([]u8, names, {}, struct {
        fn lt(_: void, x: []u8, y: []u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return names;
}

fn listingEql(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |a_s, b_s| {
        if (!std.mem.eql(u8, a_s, b_s)) return false;
    }
    return true;
}

pub fn listings(a: Allocator, p: *const Planner, lines: []const list_mod.ListLine) !Listings {
    var out: Listings = .{};
    for (lines) |l| {
        const rel = (eb.moduleRel(a, l.easyconfig) catch null) orelse continue;
        try out.put(a, rel, try listingFor(a, p, rel));
    }
    return out;
}

const PreparedInstall = struct {
    eessi_mods: eessi.ModuleMap,
    local_mods: eessi.ModuleMap,
    rows: []const Row,
    u: Universe,
    now: []const u8,
};

fn prepareInstallContext(
    a: Allocator,
    p: *const Planner,
    work: []const u8,
    pr: *const eessi.Probe,
    env_map: zc.env.Env,
) !union(enum) { ok: PreparedInstall, err: Fail } {
    const eessi_mods = try eessi.scan(a, pr.modules_dirs);
    const ldir = try localModulesDir(a, p);
    const local_mods = try eessi.scan(a, &.{ldir});
    const u = switch (try stage(a, work, &eessi_mods, &local_mods)) {
        .ok => |v| v,
        .err => |f| return .{ .err = f },
    };
    var changed: std.ArrayList([]const u8) = .empty;
    var it = u.eessi_files.iterator();
    while (it.next()) |ent| {
        if (!u.local_files.contains(ent.key_ptr.*)) try changed.append(a, ent.key_ptr.*);
    }
    const rows = switch (try rebuildSet(a, p, work, &u, changed.items, "rebuild-set", pr.software_subdir, env_map)) {
        .ok => |v| v,
        .err => |f| return .{ .err = f },
    };
    const now = try eb.nowUtcRfc3339(a);
    return .{ .ok = .{
        .eessi_mods = eessi_mods,
        .local_mods = local_mods,
        .rows = rows,
        .u = u,
        .now = now,
    } };
}

fn lockWatchState(a: Allocator, dir: []const u8, target: []const u8) !union(enum) { ok: i32, err: Fail } {
    native_exec.mkdirAllNative(a, dir) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ dir, detail })) };
    };
    const lock_path = try std.fs.path.join(a, &.{ dir, try std.fmt.allocPrint(a, "{s}.lock", .{target}) });
    // CLOEXEC keeps the fd off eb-stack children.
    const fd = eb.openLock(
        lock_path,
        .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true, .NOFOLLOW = true },
        0o644,
    ) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot lock {s}: {s}", .{ lock_path, detail })) };
    };
    var spins: u32 = 0;
    while (true) {
        switch (flockCall(fd, LOCK_EX)) {
            .SUCCESS => return .{ .ok = fd },
            .INTR => {
                spins += 1;
                if (spins > 1000) {
                    zc.sys.close(fd);
                    return .{ .err = .{
                        .code = eb.Exit.tempfail,
                        .msg = try std.fmt.allocPrint(a, "interrupted while locking {s}", .{lock_path}),
                    } };
                }
            },
            else => |e| {
                zc.sys.close(fd);
                return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot lock {s}: {s}", .{ lock_path, @tagName(e) })) };
            },
        }
    }
}

fn unlockWatchState(fd: i32) void {
    zc.sys.close(fd);
}

fn writeStateUnlocked(a: Allocator, dir: []const u8, target: []const u8, st: *State) !?[]const u8 {
    const json = try serializeState(a, st);
    const spath = try statePath(a, dir, target);
    return eb.writeAtomic(a, spath, json);
}

fn applyInstalls(
    a: Allocator,
    p: *const Planner,
    st: *State,
    ctx: *const PreparedInstall,
    pr: *const eessi.Probe,
    revision: ?u64,
    installs: []const ToRecord,
    replace: bool,
) !union(enum) { ok: [][]const u8, err: Fail } {
    var names: std.ArrayList([]const u8) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;
    var fresh: @TypeOf(st.installs) = .{};
    const dest = if (replace) &fresh else &st.installs;
    for (installs) |inst| {
        if (ctx.local_mods.get(inst.module) == null) {
            try missing.append(a, inst.module);
            continue;
        }
        try dest.put(a, inst.module, .{
            .easyconfig = inst.easyconfig,
            .args = inst.args,
            .how = inst.how,
            .run = p.scope.log_stamp,
            .recorded_at = ctx.now,
            .eessi_version = pr.version,
            .software_subdir = pr.software_subdir,
            .modules_dirs = pr.modules_dirs,
            .revision = revision,
            .deps = try depsOf(a, ctx.rows, inst.module, &ctx.u.eessi_files, &ctx.eessi_mods),
            .pending = &.{},
        });
        try names.append(a, inst.module);
    }
    if (replace and missing.items.len > 0) {
        return .{ .err = .{
            .code = eb.Exit.tempfail,
            .msg = try std.fmt.allocPrint(a, "not adopting {s}: it is not in the local module scan, so recorded installs were left unchanged", .{missing.items[0]}),
        } };
    }
    if (replace) st.installs = fresh;
    return .{ .ok = try names.toOwnedSlice(a) };
}

fn refreshObservedDeps(a: Allocator, st: *State, dirs: []const []const u8, modules: []const []const u8) !void {
    for (modules) |mod| {
        const inst = st.installs.getPtr(mod) orelse continue;
        var keys: std.ArrayList([]const u8) = .empty;
        var dit = inst.deps.iterator();
        while (dit.next()) |dent| try keys.append(a, dent.key_ptr.*);
        var missing: std.ArrayList(Change) = .empty;
        for (keys.items) |dname| {
            if (try eessi.find(a, dirs, dname)) |m| {
                if (inst.deps.getPtr(dname)) |d| d.identity = m.identity;
            } else if (inst.deps.get(dname)) |dep| {
                try missing.append(a, .{
                    .module = dname,
                    .change = "vanished",
                    .class = dep.class,
                    .edge_kind = dep.edge_kind,
                });
            }
        }
        inst.pending = if (missing.items.len == 0) &.{} else try missing.toOwnedSlice(a);
    }
}

const RecordResult = union(enum) { ok: [][]const u8, err: Fail };

fn commitRecorded(
    a: Allocator,
    p: *const Planner,
    work: []const u8,
    pr: *const eessi.Probe,
    revision: ?u64,
    installs: []const ToRecord,
    replace: bool,
    refresh: []const []const u8,
    env_map: zc.env.Env,
) !RecordResult {
    const ctx = switch (try prepareInstallContext(a, p, work, pr, env_map)) {
        .ok => |v| v,
        .err => |f| return .{ .err = f },
    };
    const cur_inputs = switch (try computeInputs(a, p)) {
        .ok => |v| v,
        .err => |f| return .{ .err = f },
    };
    const state_dir = (try p.scope.watchStateDir(a)).?;
    const target = p.scope.target.name;
    const fd = switch (try lockWatchState(a, state_dir, target)) {
        .ok => |fd| fd,
        .err => |f| return .{ .err = f },
    };
    defer unlockWatchState(fd);
    var st = switch (try load(a, state_dir, target)) {
        .ok => |v| v,
        .err => |msg| return .{ .err = Fail.failed(msg) },
    };
    st.inputs = cur_inputs;
    const names = switch (try applyInstalls(a, p, &st, &ctx, pr, revision, installs, replace)) {
        .ok => |n| n,
        .err => |f| return .{ .err = f },
    };
    if (refresh.len > 0) try refreshObservedDeps(a, &st, pr.modules_dirs, refresh);
    if (try writeStateUnlocked(a, state_dir, target, &st)) |err_msg| {
        return .{ .err = Fail.failed(err_msg) };
    }
    return .{ .ok = names };
}

fn commitRefresh(
    a: Allocator,
    p: *const Planner,
    pr: *const eessi.Probe,
    modules: []const []const u8,
) !union(enum) { ok: void, err: Fail } {
    const state_dir = (try p.scope.watchStateDir(a)).?;
    const target = p.scope.target.name;
    const fd = switch (try lockWatchState(a, state_dir, target)) {
        .ok => |fd| fd,
        .err => |f| return .{ .err = f },
    };
    defer unlockWatchState(fd);
    var st = switch (try load(a, state_dir, target)) {
        .ok => |v| v,
        .err => |msg| return .{ .err = Fail.failed(msg) },
    };
    try refreshObservedDeps(a, &st, pr.modules_dirs, modules);
    if (try writeStateUnlocked(a, state_dir, target, &st)) |err_msg| {
        return .{ .err = Fail.failed(err_msg) };
    }
    return .{ .ok = {} };
}

pub fn record(
    a: Allocator,
    p: *const Planner,
    work: []const u8,
    pr: *const eessi.Probe,
    revision: ?u64,
    installs: []const ToRecord,
    replace: bool,
    env_map: zc.env.Env,
) !RecordResult {
    return commitRecorded(a, p, work, pr, revision, installs, replace, &.{}, env_map);
}

fn builtBy(
    a: Allocator,
    p: *const Planner,
    lines: []const list_mod.ListLine,
    res: *const run_mod.RunResult,
    before: *const Listings,
) !union(enum) { ok: struct { built: []const ToRecord, refreshed: []const []const u8, unchanged: usize }, err: Fail } {
    const sel = switch (try p.selectLines(a, lines)) {
        .ok => |v| v,
        .err => |f| return .{ .err = f },
    };
    var built: std.ArrayList(ToRecord) = .empty;
    var refreshed: std.ArrayList([]const u8) = .empty;
    var unchanged: usize = 0;
    for (res.lines) |lr| {
        if (!std.mem.eql(u8, lr.status, "success")) continue;
        const rel = (eb.moduleRel(a, lr.easyconfig) catch null) orelse continue;
        const after = listingFor(a, p, rel) catch |err| {
            const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
            return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot list {s}/easybuild: {s}", .{ rel, detail })) };
        };
        if (before.get(rel)) |bef| {
            const bef_const: []const []const u8 = bef;
            const aft_const: []const []const u8 = after;
            if (listingEql(bef_const, aft_const)) {
                unchanged += 1;
                continue;
            }
        }
        var kept_args: std.ArrayList([]const u8) = .empty;
        for (sel.kept) |k| {
            if (std.mem.eql(u8, k.easyconfig, lr.easyconfig)) {
                for (k.args) |arg| {
                    if (!std.mem.eql(u8, arg, "--rebuild") and !std.mem.eql(u8, arg, "-f") and !std.mem.eql(u8, arg, "--force")) {
                        try kept_args.append(a, arg);
                    }
                }
                break;
            }
        }
        try built.append(a, .{
            .module = rel,
            .easyconfig = lr.easyconfig,
            .args = try kept_args.toOwnedSlice(a),
            .how = "built",
        });
    }
    return .{ .ok = .{ .built = try built.toOwnedSlice(a), .refreshed = try refreshed.toOwnedSlice(a), .unchanged = unchanged } };
}

pub fn recordRun(
    a: Allocator,
    p: *const Planner,
    lines: []const list_mod.ListLine,
    res: *const run_mod.RunResult,
    before: *const Listings,
    env_map: zc.env.Env,
    envp: zc.proc.Envp,
) void {
    const target = p.scope.target.name;
    const bb = switch (builtBy(a, p, lines, res, before) catch return) {
        .ok => |v| v,
        .err => |f| {
            run_mod.logPhase("WARN", "watch", target, std.fmt.allocPrint(a, "not recorded: {s}; no EESSI change under them is seen until watch --adopt records them", .{f.msg}) catch f.msg);
            return;
        },
    };
    if (bb.unchanged > 0) {
        run_mod.logPhase("INFO", "watch", target, std.fmt.allocPrint(a, "{d} line(s) left their install as it was and are not recorded again", .{bb.unchanged}) catch "unchanged");
    }
    if (bb.built.len == 0 and bb.refreshed.len == 0) return;

    var what_buf: std.ArrayList(u8) = .empty;
    for (bb.built, 0..) |b, i| {
        if (i > 0) what_buf.appendSlice(a, ", ") catch {};
        what_buf.appendSlice(a, b.module) catch {};
    }
    for (bb.refreshed, 0..) |m, i| {
        if (bb.built.len > 0 or i > 0) what_buf.appendSlice(a, ", ") catch {};
        what_buf.appendSlice(a, m) catch {};
    }
    const what = what_buf.items;

    if (res.interrupted_by) |sig| {
        run_mod.logPhase("WARN", "watch", target, std.fmt.allocPrint(a, "{s} not recorded: the run was stopped by {s}; no EESSI change under them is seen until watch --adopt records them", .{ what, sig }) catch "not recorded");
        return;
    }

    if (needEbStack(a, p.site(), env_map, envp) catch null) |f| {
        run_mod.logPhase("WARN", "watch", target, std.fmt.allocPrint(a, "{s} not recorded: {s}; no EESSI change under them is seen until watch --adopt records them", .{ what, f.msg }) catch f.msg);
        return;
    }
    const work = switch (workDir(a, p, "record") catch return) {
        .ok => |w| w,
        .err => |f| {
            run_mod.logPhase("WARN", "watch", target, f.msg);
            return;
        },
    };
    const pr = switch (probe(a, p, work, env_map) catch return) {
        .ok => |v| v.probe,
        .err => |f| {
            run_mod.logPhase("WARN", "watch", target, std.fmt.allocPrint(a, "{s} not recorded: {s}; no EESSI change under them is seen until watch --adopt records them", .{ what, f.msg }) catch f.msg);
            return;
        },
    };
    const rev = switch (revisionOf(a, &pr) catch return) {
        .ok => |r| r,
        .err => |f| {
            run_mod.logPhase("WARN", "watch", target, std.fmt.allocPrint(a, "{s} not recorded: {s}; no EESSI change under them is seen until watch --adopt records them", .{ what, f.msg }) catch f.msg);
            return;
        },
    };
    var names: []const []const u8 = &.{};
    if (bb.built.len > 0) {
        names = switch (commitRecorded(a, p, work, &pr, rev, bb.built, false, bb.refreshed, env_map) catch return) {
            .ok => |n| n,
            .err => |f| {
                run_mod.logPhase("WARN", "watch", target, std.fmt.allocPrint(a, "{s} not recorded: {s}; no EESSI change under them is seen until watch --adopt records them", .{ what, f.msg }) catch f.msg);
                return;
            },
        };
    } else {
        switch (commitRefresh(a, p, &pr, bb.refreshed) catch return) {
            .ok => {},
            .err => |f| {
                run_mod.logPhase("WARN", "watch", target, std.fmt.allocPrint(a, "{s} not recorded: {s}; no EESSI change under them is seen until watch --adopt records them", .{ what, f.msg }) catch f.msg);
                return;
            },
        }
        names = bb.refreshed;
    }
    eb.removeTree(a, work);

    var joined: std.ArrayList(u8) = .empty;
    for (names, 0..) |n, i| {
        if (i > 0) joined.appendSlice(a, ", ") catch {};
        joined.appendSlice(a, n) catch {};
    }
    const rev_s = if (rev) |r| std.fmt.allocPrint(a, " at revision {d}", .{r}) catch "" else "";
    const ref_note = if (bb.refreshed.len > 0) std.fmt.allocPrint(a, "; refreshed {d} unchanged install(s)", .{bb.refreshed.len}) catch "" else "";
    run_mod.logPhase("INFO", "watch", target, std.fmt.allocPrint(a, "recorded {d} against EESSI {s} {s}{s}: {s}{s}", .{ names.len, pr.version, pr.software_subdir, rev_s, joined.items, ref_note }) catch "recorded");
}

// ---------------------------------------------------------------------------
// Drift assessment, cascade, ABI drift, ordering, and settle
// ---------------------------------------------------------------------------

pub const OtherInstall = struct {
    module: []const u8,
    install: *const Install,
};

pub fn builtAgainstOther(
    a: Allocator,
    state: *const State,
    version: []const u8,
    subdir: ?[]const u8,
) Allocator.Error![]OtherInstall {
    var keys: std.ArrayList([]const u8) = .empty;
    var it = state.installs.iterator();
    while (it.next()) |ent| try keys.append(a, ent.key_ptr.*);
    sortStrings(keys.items);

    var out: std.ArrayList(OtherInstall) = .empty;
    for (keys.items) |k| {
        const inst = state.installs.getPtr(k).?;
        const diff_ver = !std.mem.eql(u8, inst.eessi_version, version);
        const diff_sub = if (subdir) |s| !std.mem.eql(u8, inst.software_subdir, s) else false;
        if (diff_ver or diff_sub) {
            try out.append(a, .{ .module = k, .install = inst });
        }
    }
    return out.toOwnedSlice(a);
}

pub fn otherEessi(a: Allocator, state: *const State, pr: *const eessi.Probe) Allocator.Error![]OtherInstall {
    return builtAgainstOther(a, state, pr.version, pr.software_subdir);
}

fn realpathInside(parent_in: []const u8, child_in: []const u8) bool {
    const parent = if (parent_in.len > 1 and parent_in[parent_in.len - 1] == '/') parent_in[0 .. parent_in.len - 1] else parent_in;
    const child = if (child_in.len > 1 and child_in[child_in.len - 1] == '/') child_in[0 .. child_in.len - 1] else child_in;
    if (parent.len == 1 and parent[0] == '/') return child.len > 0 and child[0] == '/';
    if (child.len < parent.len or !std.mem.startsWith(u8, child, parent)) return false;
    return child.len == parent.len or child[parent.len] == '/';
}

pub fn unchangedAt(a: Allocator, state: *const State, pr: *const eessi.Probe, rev: ?u64) bool {
    const r = rev orelse return false;
    const repo = pr.repository orelse return false;
    const crepo = eb.realpathAlloc(a, repo) catch return false;
    for (pr.modules_dirs) |d| {
        const cd = eb.realpathAlloc(a, d) catch return false;
        if (!realpathInside(crepo, cd)) return false;
    }
    var it = state.installs.iterator();
    while (it.next()) |ent| {
        const i = ent.value_ptr.*;
        if (i.revision != r or i.pending.len > 0) return false;
        if (i.modules_dirs.len != pr.modules_dirs.len) return false;
        for (i.modules_dirs, pr.modules_dirs) |x, y| {
            if (!std.mem.eql(u8, x, y)) return false;
        }
    }
    return true;
}

fn rebuilds(c: Change, review: bool) bool {
    if (std.mem.eql(u8, c.class, "must-rebuild")) return true;
    if (std.mem.eql(u8, c.class, "review")) return review;
    return std.mem.eql(u8, c.change, "vanished");
}

pub fn assess(
    a: Allocator,
    state: *const State,
    dirs: []const []const u8,
    local_dir: []const u8,
    review: bool,
) ![]Verdict {
    var keys: std.ArrayList([]const u8) = .empty;
    var it = state.installs.iterator();
    while (it.next()) |ent| try keys.append(a, ent.key_ptr.*);
    sortStrings(keys.items);

    var cache: std.StringHashMapUnmanaged(?eessi.Module) = .{};
    const local = [_][]const u8{local_dir};
    var out: std.ArrayList(Verdict) = .empty;

    for (keys.items) |m| {
        const inst = state.installs.get(m).?;
        var v: Verdict = .{
            .module = m,
            .easyconfig = inst.easyconfig,
            .args = inst.args,
            .action = "gone",
            .changes = .empty,
        };
        if ((try eessi.find(a, &local, m)) == null) {
            try out.append(a, v);
            continue;
        }

        var dkeys: std.ArrayList([]const u8) = .empty;
        var dit = inst.deps.iterator();
        while (dit.next()) |dent| try dkeys.append(a, dent.key_ptr.*);
        sortStrings(dkeys.items);

        for (dkeys.items) |dname| {
            const dep = inst.deps.get(dname).?;
            const found: ?eessi.Module = blk: {
                if (cache.get(dname)) |cached| break :blk cached;
                const f = try eessi.find(a, dirs, dname);
                try cache.put(a, dname, f);
                break :blk f;
            };
            const change_kind: []const u8 = if (found) |f|
                if (!std.mem.eql(u8, f.identity, dep.identity)) "changed" else continue
            else
                "vanished";
            var class = dep.class;
            var edge_kind = dep.edge_kind;
            for (inst.pending) |p| {
                if (std.mem.eql(u8, p.module, dname) and std.mem.eql(u8, p.change, change_kind) and rank(p.class) > rank(class)) {
                    class = p.class;
                    edge_kind = p.edge_kind;
                }
            }
            try v.changes.append(a, .{
                .module = dname,
                .change = change_kind,
                .class = class,
                .edge_kind = edge_kind,
            });
        }

        for (inst.pending) |p| {
            if (inst.deps.contains(p.module) and !std.mem.eql(u8, p.change, "rebuilt")) continue;
            var seen = false;
            for (v.changes.items) |c| {
                if (std.mem.eql(u8, c.module, p.module) and std.mem.eql(u8, c.change, p.change)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) try v.changes.append(a, p);
        }

        var do_rebuild = false;
        for (v.changes.items) |c| {
            if (rebuilds(c, review)) {
                do_rebuild = true;
                break;
            }
        }
        v.action = if (do_rebuild) "rebuild" else if (v.changes.items.len == 0) "unaffected" else "keep";
        try out.append(a, v);
    }
    return out.toOwnedSlice(a);
}

pub fn cascade(
    a: Allocator,
    p: *const Planner,
    work: []const u8,
    u: *const Universe,
    verdicts: []Verdict,
    review: bool,
    label: []const u8,
    env_map: zc.env.Env,
) !?Fail {
    var changed: std.ArrayList([]const u8) = .empty;
    for (verdicts) |v| {
        if (!std.mem.eql(u8, v.action, "rebuild")) continue;
        const fname = fileName(v.easyconfig);
        if (u.local_files.contains(fname)) try changed.append(a, fname);
    }
    const rows = switch (try rebuildSet(a, p, work, u, changed.items, "cascade", label, env_map)) {
        .ok => |r| r,
        .err => |f| return f,
    };
    for (verdicts) |*v| {
        if (!std.mem.eql(u8, v.action, "keep") and !std.mem.eql(u8, v.action, "unaffected")) continue;
        for (rows) |r| {
            if (!std.mem.eql(u8, r.dependent, v.module)) continue;
            var it = std.mem.splitSequence(u8, r.changed, ", ");
            while (it.next()) |file| {
                const m = u.local_files.get(file) orelse continue;
                if (std.mem.eql(u8, m, v.module)) continue;
                try v.changes.append(a, .{
                    .module = m,
                    .change = "rebuilt",
                    .class = r.class,
                    .edge_kind = r.edge_kind,
                });
            }
        }
        var do_rebuild = false;
        for (v.changes.items) |c| {
            if (rebuilds(c, review)) {
                do_rebuild = true;
                break;
            }
        }
        if (do_rebuild) {
            v.action = "rebuild";
        } else if (v.changes.items.len > 0) {
            v.action = "keep";
        }
    }
    return null;
}

pub fn robotTrees(a: Allocator, w: *const schema.Watch, env: *const resolve.EnvMap) Allocator.Error![]const []const u8 {
    if (w.easyconfigs.len > 0) return w.easyconfigs;
    if (env.get("EBROOTEASYBUILD")) |root| {
        const trimmed = std.mem.trimEnd(u8, root, "/");
        const dir = try std.fmt.allocPrint(a, "{s}/easybuild/easyconfigs", .{trimmed});
        if (zc.fsx.statAt(zc.fsx.cwd, dir, true) catch null) |st| {
            if (st.isDir()) {
                const out = try a.alloc([]const u8, 1);
                out[0] = dir;
                return out;
            }
        }
    }
    return &.{};
}

pub fn abiBaseline(
    a: Allocator,
    p: *const Planner,
    work: []const u8,
    conf: *const schema.AbiDrift,
    env_map: zc.env.Env,
) !union(enum) { ok: AbiBaseline, err: Fail } {
    var fields: std.StringArrayHashMapUnmanaged([]const u8) = .{};
    const env = try p.scope.env(a);
    const unset = try p.scope.eessiUnsetEnv(a);
    const self_bin = try eb.selfExeOrDefault(a);
    for (conf.probe.entries) |ent| {
        const out_path = try std.fs.path.join(a, &.{ work, try std.fmt.allocPrint(a, "abi-{s}.txt", .{ent.key}) });
        const log_path = try std.fs.path.join(a, &.{ work, try std.fmt.allocPrint(a, "abi-{s}.log", .{ent.key}) });
        var inner_list: std.ArrayList([]const u8) = .empty;
        try inner_list.appendSlice(a, &.{ self_bin, "exec", "capture", out_path, "--" });
        try inner_list.appendSlice(a, ent.value.argvOf());
        const cmd = switch (try p.planRoleCmd(a, "watch", inner_list.items)) {
            .ok => |c| c,
            .err => |f| return .{ .err = f },
        };
        const code = switch (try run_mod.execLogged(a, &cmd, &env, unset, log_path, env_map)) {
            .ok => |c| c,
            .err => |f| return .{ .err = f },
        };
        if (code != 0) {
            const quote = try refusalQuote(a, log_path);
            return .{ .err = .{
                .code = eb.Exit.tempfail,
                .msg = try std.fmt.allocPrint(a, "watch.abi_drift.probe.{s} exited {d}; its output is in {s}{s}", .{ ent.key, code, log_path, quote }),
            } };
        }
        const raw = eb.readTextFile(a, out_path, 64 * 1024 * 1024) catch |err| {
            const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
            return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ out_path, detail })) };
        };
        try fields.put(a, ent.key, std.mem.trim(u8, raw, " \t\r\n"));
    }
    return .{ .ok = .{ .fields = fields } };
}

pub fn abiChanges(
    a: Allocator,
    conf: *const schema.AbiDrift,
    state: *const State,
    now: *const AbiBaseline,
) Allocator.Error![]AbiFieldChange {
    const was = state.abi_baseline orelse return &.{};
    var out: std.ArrayList(AbiFieldChange) = .empty;
    for (conf.probe.entries) |ent| {
        const old = was.fields.get(ent.key) orelse continue;
        const cur = now.fields.get(ent.key) orelse continue;
        if (std.mem.eql(u8, old, cur)) continue;
        const provs = conf.providers.get(ent.key) orelse &.{};
        try out.append(a, .{ .field = ent.key, .providers = provs });
    }
    return out.toOwnedSlice(a);
}

fn mergeChange(a: Allocator, changes: *std.ArrayList(Change), c: Change) Allocator.Error!void {
    for (changes.items) |*ex| {
        if (std.mem.eql(u8, ex.module, c.module) and std.mem.eql(u8, ex.change, c.change)) {
            if (rank(c.class) > rank(ex.class)) {
                ex.class = c.class;
                ex.edge_kind = c.edge_kind;
            }
            return;
        }
    }
    try changes.append(a, c);
}

pub fn applyAbiChanges(
    a: Allocator,
    p: *const Planner,
    work: []const u8,
    u: *const Universe,
    verdicts: []Verdict,
    fields: []const AbiFieldChange,
    review: bool,
    label: []const u8,
    env_map: zc.env.Env,
) !?Fail {
    if (fields.len == 0) return null;
    var changed_set: std.StringArrayHashMapUnmanaged(void) = .{};
    var source: std.StringHashMapUnmanaged([]const u8) = .{};
    for (fields) |f| {
        if (f.providers.len == 0) {
            return Fail.refused(try std.fmt.allocPrint(a, "watch.abi_drift.probe.{s} changed, and watch.abi_drift.providers.{s} has no easyconfig file names", .{ f.field, f.field }));
        }
        for (f.providers) |prov| {
            try changed_set.put(a, prov, {});
            if (!source.contains(prov)) try source.put(a, prov, f.field);
        }
    }
    var changed: std.ArrayList([]const u8) = .empty;
    var cit = changed_set.iterator();
    while (cit.next()) |ent| try changed.append(a, ent.key_ptr.*);
    sortStrings(changed.items);

    const rows = switch (try rebuildSet(a, p, work, u, changed.items, "abi-drift", label, env_map)) {
        .ok => |r| r,
        .err => |f| return f,
    };
    var by_file: std.StringHashMapUnmanaged([]const u8) = .{};
    {
        var it = u.eessi_files.iterator();
        while (it.next()) |ent| try by_file.put(a, ent.key_ptr.*, ent.value_ptr.*);
    }
    {
        var it = u.local_files.iterator();
        while (it.next()) |ent| try by_file.put(a, ent.key_ptr.*, ent.value_ptr.*);
    }

    for (verdicts) |*v| {
        if (std.mem.eql(u8, v.action, "gone")) continue;
        for (rows) |r| {
            if (!std.mem.eql(u8, r.dependent, v.module)) continue;
            var it = std.mem.splitSequence(u8, r.changed, ", ");
            while (it.next()) |f| {
                const mapped = by_file.get(f) orelse f;
                const field = source.get(f) orelse "abi";
                try mergeChange(a, &v.changes, .{
                    .module = mapped,
                    .change = "changed",
                    .class = r.class,
                    .edge_kind = try std.fmt.allocPrint(a, "{s}:{s}", .{ field, r.edge_kind }),
                });
            }
        }
        var do_rebuild = false;
        for (v.changes.items) |c| {
            if (rebuilds(c, review)) {
                do_rebuild = true;
                break;
            }
        }
        v.action = if (do_rebuild) "rebuild" else if (v.changes.items.len == 0) "unaffected" else "keep";
    }
    return null;
}

fn moduleFileIn(map: *const std.StringArrayHashMapUnmanaged([]const u8), module: []const u8) ?[]const u8 {
    var it = map.iterator();
    while (it.next()) |ent| {
        if (std.mem.eql(u8, ent.value_ptr.*, module)) return ent.key_ptr.*;
    }
    return null;
}

fn easyconfigInTree(a: Allocator, dir: []const u8, base: []const u8, depth: u8) !bool {
    if (depth > 32) return false;
    const names = try eb.listDirNames(a, dir);
    for (names) |name| {
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const child = try std.fs.path.join(a, &.{ dir, name });
        const st = zc.fsx.statAt(zc.fsx.cwd, child, true) catch continue;
        if (st.isDir()) {
            if (try easyconfigInTree(a, child, base, depth + 1)) return true;
            continue;
        }
        if (std.mem.eql(u8, name, base)) return true;
    }
    return false;
}

fn closureNamePart(part: []const u8) bool {
    if (part.len == 0 or part.len > 200) return false;
    if (part[0] == '.' or part[part.len - 1] == '.') return false;
    if (std.mem.indexOf(u8, part, "..") != null) return false;
    for (part) |b| {
        if (!(std.ascii.isAlphanumeric(b) or b == '_' or b == '.' or b == '+' or b == '-')) return false;
    }
    return true;
}

/// `Name/version` from an eb-stack closure, with no extra slash and no path
/// characters, becomes `Name-version.eb`. Anything else is not a module id.
fn moduleClosureEasyconfig(a: Allocator, id: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.indexOfScalar(u8, id, 0) != null) return null;
    const slash = std.mem.indexOfScalar(u8, id, '/') orelse return null;
    if (std.mem.indexOfScalarPos(u8, id, slash + 1, '/') != null) return null;
    const name = id[0..slash];
    const ver = id[slash + 1 ..];
    if (!closureNamePart(name) or !closureNamePart(ver)) return null;
    if (std.mem.endsWith(u8, ver, ".eb")) return null;
    return try std.fmt.allocPrint(a, "{s}-{s}.eb", .{ name, ver });
}

fn closureEasyconfig(
    a: Allocator,
    id: []const u8,
    u: *const Universe,
    robot: []const []const u8,
) !union(enum) { ok: []const u8, err: Fail } {
    if (moduleFileIn(&u.local_files, id)) |f| return .{ .ok = f };
    if (moduleFileIn(&u.eessi_files, id)) |f| return .{ .ok = f };
    if (u.local_files.contains(id)) return .{ .ok = id };
    if (u.eessi_files.contains(id)) return .{ .ok = id };
    const base = fileName(id);
    if (std.mem.endsWith(u8, base, ".eb")) {
        if (u.local_files.contains(base) or u.eessi_files.contains(base)) return .{ .ok = base };
        for (robot) |dir| {
            if (std.mem.indexOf(u8, id, "..") == null and !std.fs.path.isAbsolute(id)) {
                const joined = try std.fs.path.join(a, &.{ dir, id });
                if (zc.fsx.statAt(zc.fsx.cwd, joined, true) catch null) |st| {
                    if (!st.isDir() and std.mem.endsWith(u8, fileName(joined), ".eb")) return .{ .ok = fileName(joined) };
                }
            }
            const found = easyconfigInTree(a, dir, base, 0) catch |err| {
                const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
                return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot resolve closure entry {s} under {s}: {s}", .{ id, dir, detail })) };
            };
            if (found) return .{ .ok = base };
        }
    }
    if (try moduleClosureEasyconfig(a, id)) |name| return .{ .ok = name };
    return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "closure entry {s} does not name a known easyconfig", .{id})) };
}

pub fn order(
    a: Allocator,
    p: *const Planner,
    work: []const u8,
    u: *const Universe,
    verdicts: []const Verdict,
    robot: []const []const u8,
    env_map: zc.env.Env,
) !union(enum) { ok: []const []const u8, err: Fail } {
    var rebuild: std.StringHashMapUnmanaged([]const u8) = .{};
    var list_buf: std.ArrayList(u8) = .empty;
    for (verdicts) |v| {
        if (!std.mem.eql(u8, v.action, "rebuild")) continue;
        var words: std.ArrayList(u8) = .empty;
        const w0 = switch (try list_mod.listWord(a, v.easyconfig)) {
            .ok => |w| w,
            .err => |msg| return .{ .err = Fail.usage(msg) },
        };
        try words.appendSlice(a, w0);
        for (v.args) |arg| {
            try words.append(a, ' ');
            const wa = switch (try list_mod.listWord(a, arg)) {
                .ok => |w| w,
                .err => |msg| return .{ .err = Fail.usage(msg) },
            };
            try words.appendSlice(a, wa);
        }
        try words.appendSlice(a, " --rebuild");
        try rebuild.put(a, fileName(v.easyconfig), try words.toOwnedSlice(a));
        try list_buf.print(a, "{s} --rebuild\n", .{fileName(v.easyconfig)});
    }
    const list_path = try std.fs.path.join(a, &.{ work, "rebuild.list" });
    if (try eb.writeAtomic(a, list_path, list_buf.items)) |err_msg| {
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "cannot write {s}: {s}", .{ list_path, err_msg })) };
    }
    const out_dir = try std.fs.path.join(a, &.{ work, "order" });
    var inner: std.ArrayList([]const u8) = .empty;
    try inner.appendSlice(a, &.{
        tools.Tool.eb_stack.bin(p.site()),
        "stack",
        "shard",
        "--build-list",
        list_path,
        "--shards",
        "1",
    });
    for (robot) |d| try inner.appendSlice(a, &.{ "--easyconfigs", d });
    try inner.appendSlice(a, &.{ "--easyconfigs", u.eessi_dir, "--easyconfigs", u.local_dir });
    try inner.appendSlice(a, &.{ "--installed", u.installed, "--out-dir", out_dir });

    const cmd = switch (try p.planRoleCmd(a, "watch", inner.items)) {
        .ok => |c| c,
        .err => |f| return .{ .err = f },
    };
    const log_path = try std.fs.path.join(a, &.{ work, "order.log" });
    const env = try p.scope.env(a);
    const unset = try p.scope.eessiUnsetEnv(a);
    const code = switch (try run_mod.execLogged(a, &cmd, &env, unset, log_path, env_map)) {
        .ok => |c| c,
        .err => |f| return .{ .err = f },
    };
    if (code != 0) {
        const quote = try refusalQuote(a, log_path);
        return .{ .err = Fail.failed(try std.fmt.allocPrint(a, "eb-stack stack shard exited {d}; its output is in {s}{s}", .{ code, log_path, quote })) };
    }

    const plan_path = try std.fs.path.join(a, &.{ out_dir, "plan.json" });
    const loaded_plan = switch (try eb.readJsonOutput(a, plan_path, "eb-stack stack shard")) {
        .ok => |v| v,
        .err => |msg| return .{ .err = Fail.failed(msg) },
    };
    const pval = loaded_plan.parsed.value;

    var listed: std.StringHashMapUnmanaged(void) = .{};
    var closure_of: std.StringHashMapUnmanaged([]const []const u8) = .{};
    if (pval == .object) {
        if (pval.object.get("lines")) |lv| if (lv == .array) {
            for (lv.array.items) |item| {
                if (item != .object) continue;
                const ec = if (item.object.get("easyconfig")) |x| if (x == .string) x.string else "" else "";
                const mod = if (item.object.get("module")) |x| if (x == .string) x.string else "" else "";
                if (mod.len > 0) try listed.put(a, mod, {});
                if (item.object.get("closure")) |cv| if (cv == .array) {
                    var cl: std.ArrayList([]const u8) = .empty;
                    for (cv.array.items) |ci| if (ci == .string) try cl.append(a, ci.string);
                    try closure_of.put(a, fileName(ec), try cl.toOwnedSlice(a));
                };
            }
        };
    }

    const units = switch (try plan_mod.readUnits(a, out_dir)) {
        .ok => |us| us,
        .err => |f| return .{ .err = f },
    };
    var ordered: std.ArrayList([]const u8) = .empty;
    var added: std.StringHashMapUnmanaged(void) = .{};
    for (units) |unit| {
        for (unit.lines) |l| {
            const file = fileName(l.easyconfig);
            if (closure_of.get(file)) |cl| {
                for (cl) |m| {
                    if (!listed.contains(m) and !added.contains(m)) {
                        const resolved = switch (try closureEasyconfig(a, m, u, robot)) {
                            .ok => |name| name,
                            .err => |f| return .{ .err = f },
                        };
                        if (!added.contains(resolved)) try ordered.append(a, resolved);
                        try added.put(a, m, {});
                        try added.put(a, resolved, {});
                    }
                }
            }
            try ordered.append(a, rebuild.get(file) orelse l.raw);
        }
    }
    return .{ .ok = try ordered.toOwnedSlice(a) };
}

pub const RebuildRef = struct {
    lines: []const list_mod.ListLine,
    res: *const run_mod.RunResult,
    before: *const Listings,
};

pub fn settle(
    a: Allocator,
    p: *const Planner,
    pr: *const eessi.Probe,
    revision: ?u64,
    verdicts: []const Verdict,
    rebuild_ref: ?RebuildRef,
    abi: ?*const AbiBaseline,
    env_map: zc.env.Env,
) !union(enum) { ok: [][]const u8, err: Fail } {
    var rebuilt: []const ToRecord = &.{};
    var refreshed: []const []const u8 = &.{};
    if (rebuild_ref) |rb| {
        const bb = switch (try builtBy(a, p, rb.lines, rb.res, rb.before)) {
            .ok => |v| v,
            .err => |f| return .{ .err = f },
        };
        rebuilt = bb.built;
        refreshed = bb.refreshed;
    }

    const state_dir = (try p.scope.watchStateDir(a)).?;
    const target = p.scope.target.name;
    var work_rm: ?[]const u8 = null;
    defer if (work_rm) |w| eb.removeTree(a, w);
    var prepared: ?PreparedInstall = null;
    if (rebuilt.len > 0) {
        const work = switch (try workDir(a, p, "record")) {
            .ok => |w| w,
            .err => |f| return .{ .err = f },
        };
        work_rm = work;
        prepared = switch (try prepareInstallContext(a, p, work, pr, env_map)) {
            .ok => |v| v,
            .err => |f| return .{ .err = f },
        };
    }
    const cur_inputs = switch (try computeInputs(a, p)) {
        .ok => |v| v,
        .err => |f| return .{ .err = f },
    };

    const fd = switch (try lockWatchState(a, state_dir, target)) {
        .ok => |fd| fd,
        .err => |f| return .{ .err = f },
    };
    defer unlockWatchState(fd);

    var st = switch (try load(a, state_dir, target)) {
        .ok => |v| v,
        .err => |msg| return .{ .err = Fail.failed(msg) },
    };
    st.inputs = cur_inputs;
    var recorded: [][]const u8 = &.{};
    if (prepared) |*ctx| {
        recorded = switch (try applyInstalls(a, p, &st, ctx, pr, revision, rebuilt, false)) {
            .ok => |n| n,
            .err => |f| return .{ .err = f },
        };
    }
    if (abi) |ab| st.abi_baseline = ab.*;

    const local = [_][]const u8{try localModulesDir(a, p)};
    for (verdicts) |v| {
        if (std.mem.eql(u8, v.action, "gone")) {
            if ((try eessi.find(a, &local, v.module)) == null) {
                _ = st.installs.swapRemove(v.module);
            }
        } else if (std.mem.eql(u8, v.action, "keep") or std.mem.eql(u8, v.action, "unaffected")) {
            if (st.installs.getPtr(v.module)) |inst| {
                for (v.changes.items) |c| {
                    if (try eessi.find(a, pr.modules_dirs, c.module)) |m| {
                        if (inst.deps.getPtr(c.module)) |d| d.identity = m.identity;
                    } else if (std.mem.eql(u8, c.change, "vanished")) {
                        _ = inst.deps.swapRemove(c.module);
                    }
                }
                inst.revision = revision;
                inst.modules_dirs = pr.modules_dirs;
                inst.pending = &.{};
            }
        } else if (std.mem.eql(u8, v.action, "rebuild")) {
            var was_recorded = false;
            for (recorded) |r| {
                if (std.mem.eql(u8, r, v.module)) {
                    was_recorded = true;
                    break;
                }
            }
            var was_refreshed = false;
            for (refreshed) |r| {
                if (std.mem.eql(u8, r, v.module)) {
                    was_refreshed = true;
                    break;
                }
            }
            if (!was_recorded and !was_refreshed) {
                if (st.installs.getPtr(v.module)) |inst| {
                    inst.pending = try a.dupe(Change, v.changes.items);
                }
            }
        }
    }
    if (refreshed.len > 0) try refreshObservedDeps(a, &st, pr.modules_dirs, refreshed);

    if (try writeStateUnlocked(a, state_dir, target, &st)) |err_msg| {
        return .{ .err = Fail.failed(err_msg) };
    }
    return .{ .ok = recorded };
}

test "rebuilds rule matches must-rebuild, review, and vanished" {
    try std.testing.expect(rebuilds(.{ .module = "A/1", .change = "changed", .class = "must-rebuild", .edge_kind = "dep" }, false));
    try std.testing.expect(!rebuilds(.{ .module = "A/1", .change = "changed", .class = "review", .edge_kind = "dep" }, false));
    try std.testing.expect(rebuilds(.{ .module = "A/1", .change = "changed", .class = "review", .edge_kind = "dep" }, true));
    try std.testing.expect(rebuilds(.{ .module = "A/1", .change = "vanished", .class = "no-rebuild", .edge_kind = "dep" }, false));
    try std.testing.expect(!rebuilds(.{ .module = "A/1", .change = "changed", .class = "no-rebuild", .edge_kind = "dep" }, true));
}
