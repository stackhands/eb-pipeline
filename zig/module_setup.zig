//! Module setup applied in process.
//! Lmod's init, EESSI's Lmod init and Environment Modules' init are read as data.
//! Assignments that name the module command are applied, and that command is run directly.
//! Command substitution and other shell syntax are refused.

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");

const Allocator = std.mem.Allocator;
const Builder = zc.env.Builder;

/// The module system `locate` found.
pub const Kind = enum { lmod, modules };

/// The module command `locate` returns.
/// The caller owns `cmd`.
pub const Setup = struct {
    kind: Kind,
    cmd: []u8,
};

fn nonempty(v: ?[]const u8) ?[]const u8 {
    const x = v orelse return null;
    return if (x.len == 0) null else x;
}

fn fileAccess(path: []const u8, mode: u32) bool {
    const st = zc.fsx.statAt(zc.fsx.cwd, path, true) catch return false;
    if (!st.isReg()) return false;
    var zb: [zc.sys.path_max:0]u8 = undefined;
    const zp = zc.sys.z(&zb, path) catch return false;
    return linux.errno(linux.faccessat(zc.fsx.cwd, zp.ptr, mode, 0)) == .SUCCESS;
}

fn executable(path: []const u8) bool {
    return fileAccess(path, linux.X_OK);
}

fn readable(path: []const u8) bool {
    return fileAccess(path, linux.R_OK);
}

fn readSetup(a: Allocator, path: []const u8) ?[]u8 {
    if (!readable(path)) return null;
    const fd = zc.sys.openat(zc.fsx.cwd, path, .{ .ACCMODE = .RDONLY }, 0) catch return null;
    defer zc.sys.close(fd);
    return zc.fsx.readAll(a, fd, 1 << 20) catch null;
}

fn nameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn oneSegment(v: []const u8) bool {
    if (v.len == 0 or v[0] == '.' or std.mem.indexOf(u8, v, "..") != null) return false;
    for (v) |ch| switch (ch) {
        'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-' => {},
        else => return false,
    };
    return true;
}

fn machine(buf: *[64]u8) []const u8 {
    var u: linux.utsname = undefined;
    _ = linux.uname(&u);
    const name = std.mem.sliceTo(&u.machine, 0);
    const n = @min(name.len, buf.len);
    @memcpy(buf[0..n], name[0..n]);
    return buf[0..n];
}

/// Expand `$NAME`, `${NAME}` and `${NAME:-default}` in one assignment value.
/// Null when the value holds a command substitution or another expansion this reader does not apply.
pub fn expandValue(a: Allocator, b: *const Builder, value: []const u8) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < value.len) {
        const c = value[i];
        if (c == '`' or c == '(' or c == ')' or c == ';' or c == '&' or c == '|') {
            out.deinit(a);
            return null;
        }
        if (c != '$') {
            try out.append(a, c);
            i += 1;
            continue;
        }
        i += 1;
        if (i >= value.len) {
            out.deinit(a);
            return null;
        }
        var braced = false;
        if (value[i] == '{') {
            braced = true;
            i += 1;
        } else if (value[i] == '(') {
            out.deinit(a);
            return null;
        }
        const start = i;
        while (i < value.len and nameChar(value[i])) i += 1;
        const name = value[start..i];
        if (name.len == 0 or std.ascii.isDigit(name[0])) {
            out.deinit(a);
            return null;
        }
        var default: ?[]const u8 = null;
        var colon_default = false;
        if (braced) {
            if (i < value.len and (value[i] == ':' or value[i] == '-')) {
                if (value[i] == ':') {
                    if (i + 1 >= value.len or value[i + 1] != '-') {
                        out.deinit(a);
                        return null;
                    }
                    colon_default = true;
                    i += 2;
                } else {
                    i += 1;
                }
                const dstart = i;
                while (i < value.len and value[i] != '}') i += 1;
                default = value[dstart..i];
            }
            if (i >= value.len or value[i] != '}') {
                out.deinit(a);
                return null;
            }
            i += 1;
        }
        const current = b.get(name);
        if (current != null and !(colon_default and current.?.len == 0)) {
            try out.appendSlice(a, current.?);
        } else if (default) |d| {
            const inner = (try expandValue(a, b, d)) orelse {
                out.deinit(a);
                return null;
            };
            defer a.free(inner);
            try out.appendSlice(a, inner);
        }
    }
    return try out.toOwnedSlice(a);
}

const setup_names = [_][]const u8{
    "LMOD_CMD", "LMOD_DIR", "LMOD_PKG", "LMOD_ROOT", "MODULESHOME", "MODULEPATH", "MODULES_CMD", "LMOD_VERSION", "LMOD_SETTARG_FULL_SUPPORT",
};

fn knownName(name: []const u8) bool {
    for (setup_names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// One `NAME=VALUE` from a module setup line, with an optional leading `export`.
pub const Assignment = struct {
    name: []const u8,
    value: []const u8,
};

/// A known setup assignment, or null when the line is not one this reader applies.
pub fn assignmentOf(line_in: []const u8) ?Assignment {
    var line = std.mem.trim(u8, line_in, " \t\r");
    if (line.len == 0 or line[0] == '#') return null;
    if (std.mem.startsWith(u8, line, "export ")) line = std.mem.trimStart(u8, line["export ".len..], " \t");
    const eq = std.mem.indexOfScalar(u8, line, '=') orelse return null;
    const name = line[0..eq];
    if (!knownName(name)) return null;
    var value = line[eq + 1 ..];
    if (value.len > 0 and value[value.len - 1] == ';') value = value[0 .. value.len - 1];
    if (value.len >= 2 and (value[0] == '\'' or value[0] == '"') and value[value.len - 1] == value[0]) {
        value = value[1 .. value.len - 1];
    } else if (std.mem.indexOfAny(u8, value, " \t'\"") != null) return null;
    if (std.mem.indexOfScalar(u8, value, '@') != null) return null;
    return .{ .name = name, .value = value };
}

/// The file one setup line sources, as written.
pub fn sourcedOf(line_in: []const u8) ?[]const u8 {
    const line = std.mem.trim(u8, line_in, " \t\r");
    var rest: []const u8 = undefined;
    if (std.mem.startsWith(u8, line, ". ")) {
        rest = line[2..];
    } else if (std.mem.startsWith(u8, line, "source ")) {
        rest = line["source ".len..];
    } else return null;
    rest = std.mem.trim(u8, rest, " \t");
    if (std.mem.indexOfScalar(u8, rest, ' ')) |sp| rest = rest[0..sp];
    if (rest.len >= 2 and (rest[0] == '\'' or rest[0] == '"') and rest[rest.len - 1] == rest[0]) rest = rest[1 .. rest.len - 1];
    if (rest.len == 0) return null;
    return rest;
}

/// The Environment Modules command named by an init line such as `_mlcode=$(tclsh '/usr/share/Modules/libexec/modulecmd.tcl' sh autoinit)`.
/// A `#` comment does not name that command.
pub fn modulesCmdIn(text: []const u8) ?[]const u8 {
    const hit = modulesCmdAfter(text, 0) orelse return null;
    return hit.path;
}

const ModulesCmdHit = struct {
    path: []const u8,
    end: usize,
};

fn tokenStop(c: u8) bool {
    return c == '\'' or c == '"' or c == ' ' or c == '=' or c == '\n' or c == '\t' or c == '\r' or c == ';';
}

fn lineStartAt(text: []const u8, index: usize) usize {
    var i = index;
    while (i > 0) {
        i -= 1;
        if (text[i] == '\n') return i + 1;
    }
    return 0;
}

fn inComment(text: []const u8, index: usize) bool {
    const line_start = lineStartAt(text, index);
    var quote: u8 = 0;
    var i = line_start;
    while (i < index) : (i += 1) {
        const c = text[i];
        if (quote == 0 and (c == '\'' or c == '"')) {
            quote = c;
        } else if (quote != 0 and c == quote) {
            quote = 0;
        } else if (quote == 0 and c == '#' and (i == line_start or text[i - 1] == ' ' or text[i - 1] == '\t' or text[i - 1] == '\r')) {
            return true;
        }
    }
    return false;
}

fn modulesCmdAfter(text: []const u8, pos: usize) ?ModulesCmdHit {
    var cursor = pos;
    while (std.mem.indexOfPos(u8, text, cursor, "modulecmd")) |at| {
        var start = at;
        while (start > 0 and !tokenStop(text[start - 1])) start -= 1;
        var end = at;
        while (end < text.len and !tokenStop(text[end])) end += 1;
        const word = text[start..end];
        cursor = end;
        if (word.len == 0 or word[0] != '/') continue;
        if (inComment(text, start)) continue;
        const base = std.fs.path.basename(word);
        if (std.mem.eql(u8, base, "modulecmd") or std.mem.eql(u8, base, "modulecmd.tcl")) {
            return .{ .path = word, .end = end };
        }
    }
    return null;
}

const Assigned = struct {
    lmod_cmd: ?[]u8 = null,
    modules_cmd: ?[]u8 = null,

    fn deinit(self: *Assigned, a: Allocator) void {
        if (self.lmod_cmd) |cmd| a.free(cmd);
        if (self.modules_cmd) |cmd| a.free(cmd);
        self.* = .{};
    }
};

fn applyAssignments(a: Allocator, b: *Builder, text: []const u8) !Assigned {
    var assigned: Assigned = .{};
    errdefer assigned.deinit(a);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const asg = assignmentOf(line) orelse continue;
        const value = (try expandValue(a, b, asg.value)) orelse continue;
        defer a.free(value);
        try b.set(asg.name, value);
        if (std.mem.eql(u8, asg.name, "LMOD_CMD")) {
            if (assigned.lmod_cmd) |old| a.free(old);
            assigned.lmod_cmd = try a.dupe(u8, value);
        } else if (std.mem.eql(u8, asg.name, "MODULES_CMD")) {
            if (assigned.modules_cmd) |old| a.free(old);
            assigned.modules_cmd = try a.dupe(u8, value);
        }
    }
    return assigned;
}

fn isEessiInit(path: []const u8) bool {
    return std.mem.endsWith(u8, path, "/init/lmod/bash") or std.mem.endsWith(u8, path, "/init/lmod/sh");
}

/// Lmod beside an Lmod init file PKG/init/bash.
fn lmodBeside(a: Allocator, init_file: []const u8) !?[]u8 {
    const init_dir = std.fs.path.dirname(init_file) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(init_dir), "init")) return null;
    const pkg = std.fs.path.dirname(init_dir) orelse return null;
    const candidate = try std.fs.path.join(a, &.{ pkg, "libexec", "lmod" });
    if (executable(candidate)) return candidate;
    a.free(candidate);
    return null;
}

fn bindLmod(b: *Builder, lmod_cmd: []const u8) !void {
    try b.set("LMOD_CMD", lmod_cmd);
    if (b.get("LMOD_ROOT") == null) try b.set("LMOD_ROOT", "");
    const lmod_dir = std.fs.path.dirname(lmod_cmd) orelse return;
    try b.set("LMOD_DIR", lmod_dir);
    if (std.fs.path.dirname(lmod_dir)) |pkg| {
        try b.set("LMOD_PKG", pkg);
        try b.set("MODULESHOME", pkg);
    }
}

fn lmodOp(a: Allocator, b: *Builder, lmod_cmd: []const u8, op: []const u8, args: []const []const u8) !bool {
    const res = zc.lmod.applyOp(a, lmod_cmd, b, op, args, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer res.deinit(a);
    if (res.stderr.len > 0) zc.cli.put(2, res.stderr);
    return !res.failed;
}

/// EESSI's init takes Lmod and `MODULEPATH` from this repository.
/// `EESSI_CVMFS_REPO` names it when set, and otherwise it is `/cvmfs/software.eessi.io`, wherever the init file lives.
fn eessiRoot(b: *const Builder) []const u8 {
    return nonempty(b.get("EESSI_CVMFS_REPO")) orelse "/cvmfs/software.eessi.io";
}

/// EESSI's Lmod executable for an init file at REPO/versions/VER/init/lmod/bash.
fn eessiLmod(a: Allocator, b: *Builder, init_file: []const u8) !?[]u8 {
    const lmod_dir = std.fs.path.dirname(init_file) orelse return null;
    const init_parent = std.fs.path.dirname(lmod_dir) orelse return null;
    const version_dir = std.fs.path.dirname(init_parent) orelse return null;
    const versions = std.fs.path.dirname(version_dir) orelse return null;
    if (std.fs.path.dirname(versions) == null) return null;
    const version = std.fs.path.basename(version_dir);
    if (!std.mem.eql(u8, std.fs.path.basename(versions), "versions")) return null;
    const already = std.mem.eql(u8, b.get("__Init_EESSI_Default_Modules") orelse "", "1");
    const default_version = nonempty(b.get("__EESSI_VERSION_USED_FOR_INIT")) orelse version;
    const eessi_version = if (already) version else (nonempty(b.get("EESSI_VERSION")) orelse default_version);
    if (!oneSegment(eessi_version)) return null;
    var mbuf: [64]u8 = undefined;
    const arch = machine(&mbuf);
    const lmod_version = if (std.mem.eql(u8, eessi_version, "2023.06")) "2025.06" else eessi_version;
    const candidate = try std.fmt.allocPrint(a, "{s}/versions/{s}/compat/linux/{s}/usr/share/Lmod/libexec/lmod", .{ eessiRoot(b), lmod_version, arch });
    if (executable(candidate)) return candidate;
    a.free(candidate);
    return null;
}

fn applyEessi(a: Allocator, b: *Builder, init_file: []const u8) !?[]u8 {
    const lmod_cmd = (try eessiLmod(a, b, init_file)) orelse return null;
    errdefer a.free(lmod_cmd);
    const lmod_dir = std.fs.path.dirname(init_file).?;
    const version_dir = std.fs.path.dirname(std.fs.path.dirname(lmod_dir).?).?;
    const version = std.fs.path.basename(version_dir);
    const already = std.mem.eql(u8, b.get("__Init_EESSI_Default_Modules") orelse "", "1");
    const default_version = nonempty(b.get("__EESSI_VERSION_USED_FOR_INIT")) orelse version;
    const eessi_version = try a.dupe(u8, if (already) version else (nonempty(b.get("EESSI_VERSION")) orelse default_version));
    defer a.free(eessi_version);
    const internal = try a.dupe(u8, eessiRoot(b));
    defer a.free(internal);
    if (b.get("EESSI_VERSION") != null) try b.set("EESSI_VERSION", eessi_version);
    if (nonempty(b.get("__EESSI_VERSION_USED_FOR_INIT")) == null) try b.set("__EESSI_VERSION_USED_FOR_INIT", eessi_version);

    var defaults: std.ArrayList(u8) = .empty;
    defer defaults.deinit(a);
    const prepend = b.get("EESSI_DEFAULT_MODULES_PREPEND") orelse "";
    const append = b.get("EESSI_DEFAULT_MODULES_APPEND") orelse "";
    if (prepend.len > 0) {
        try defaults.appendSlice(a, prepend);
        try defaults.append(a, ':');
    }
    try defaults.print(a, "EESSI/{s}", .{eessi_version});
    if (append.len > 0) {
        try defaults.append(a, ':');
        try defaults.appendSlice(a, append);
    }
    try b.set("LMOD_SYSTEM_DEFAULT_MODULES", defaults.items);
    if (!already) {
        if (nonempty(b.get("EESSI_NO_MODULE_PURGE_ON_INIT")) == null) {
            if (nonempty(b.get("LMOD_CMD"))) |prior| {
                if (try zc.proc.resolveExecutable(a, prior, b.get("PATH"))) |resolved| {
                    defer a.free(resolved);
                    _ = try lmodOp(a, b, resolved, "purge", &.{});
                }
            }
        }
        b.unset("__LMOD_REF_COUNT_MODULEPATH");
        b.unset("_ModuleTable001_");
        const extra = b.get("EESSI_EXTRA_MODULEPATH") orelse "";
        const modulepath = if (extra.len > 0)
            try std.fmt.allocPrint(a, "{s}/init/modules:{s}", .{ internal, extra })
        else
            try std.fmt.allocPrint(a, "{s}/init/modules", .{internal});
        defer a.free(modulepath);
        try b.set("MODULEPATH", modulepath);
        try bindLmod(b, lmod_cmd);
        _ = try lmodOp(a, b, lmod_cmd, "--initial_load", &.{ "--no_redirect", "restore" });
    } else {
        try bindLmod(b, lmod_cmd);
        _ = try lmodOp(a, b, lmod_cmd, "reset", &.{});
    }
    return lmod_cmd;
}

fn applySetupFile(a: Allocator, b: *Builder, path: []const u8, depth: u8) !?Setup {
    if (depth > 2) return null;
    const text = readSetup(a, path) orelse return null;
    defer a.free(text);
    if (isEessiInit(path)) {
        if (try applyEessi(a, b, path)) |cmd| return .{ .kind = .lmod, .cmd = cmd };
        return null;
    }
    var assigned = try applyAssignments(a, b, text);
    defer assigned.deinit(a);
    if (try lmodBeside(a, path)) |cmd| {
        try bindLmod(b, cmd);
        return .{ .kind = .lmod, .cmd = cmd };
    }
    var scan: usize = 0;
    while (modulesCmdAfter(text, scan)) |hit| {
        scan = hit.end;
        if (try zc.proc.resolveExecutable(a, hit.path, b.get("PATH"))) |resolved| {
            errdefer a.free(resolved);
            try b.set("MODULES_CMD", resolved);
            _ = try applyModules(a, b, resolved, "autoinit", &.{});
            return .{ .kind = .modules, .cmd = resolved };
        }
    }
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const named = sourcedOf(line) orelse continue;
        const expanded = (try expandValue(a, b, named)) orelse continue;
        defer a.free(expanded);
        if (expanded.len == 0 or expanded[0] != '/' or std.mem.indexOf(u8, expanded, "..") != null) continue;
        if (try applySetupFile(a, b, expanded, depth + 1)) |found| return found;
    }
    if (assigned.lmod_cmd) |cmd| {
        if (nonempty(cmd)) |named| {
            if (try zc.proc.resolveExecutable(a, named, b.get("PATH"))) |resolved| {
                errdefer a.free(resolved);
                try bindLmod(b, resolved);
                return .{ .kind = .lmod, .cmd = resolved };
            }
        }
    }
    if (assigned.modules_cmd) |cmd| {
        if (nonempty(cmd)) |named| {
            if (try zc.proc.resolveExecutable(a, named, b.get("PATH"))) |resolved| {
                errdefer a.free(resolved);
                try b.set("MODULES_CMD", resolved);
                _ = try applyModules(a, b, resolved, "autoinit", &.{});
                return .{ .kind = .modules, .cmd = resolved };
            }
        }
    }
    return null;
}

/// Apply the setup file at `path`.
/// A relative path is taken from the working directory, and an empty path names no setup.
pub fn applySetup(a: Allocator, b: *Builder, path: []const u8) !?Setup {
    if (path.len == 0) return null;
    const abs = if (path[0] == '/') try a.dupe(u8, path) else zc.fsx.absPath(a, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer a.free(abs);
    return applySetupFile(a, b, abs, 0);
}

fn knownSetups(a: Allocator, b: *Builder) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| a.free(p);
        out.deinit(a);
    }
    const repo = nonempty(b.get("EESSI_CVMFS_REPO")) orelse "/cvmfs/software.eessi.io";
    const ver = nonempty(b.get("EESSI_VERSION")) orelse "2026.06";
    if (oneSegment(ver) and repo[0] == '/') {
        try out.append(a, try std.fmt.allocPrint(a, "{s}/versions/{s}/init/lmod/bash", .{ repo, ver }));
    }
    const pkg = nonempty(b.get("LMOD_PKG")) orelse "/usr/share/lmod/lmod";
    if (pkg[0] == '/') try out.append(a, try std.fmt.allocPrint(a, "{s}/init/bash", .{pkg}));
    try out.append(a, try a.dupe(u8, "/usr/share/lmod/lmod/init/bash"));
    try out.append(a, try a.dupe(u8, "/etc/profile.d/lmod.sh"));
    const home = nonempty(b.get("MODULESHOME")) orelse "/usr/share/Modules";
    if (home[0] == '/') try out.append(a, try std.fmt.allocPrint(a, "{s}/init/sh", .{home}));
    try out.append(a, try a.dupe(u8, "/etc/profile.d/modules.sh"));
    return out.toOwnedSlice(a);
}

/// Find the module command without starting a shell.
/// `EB_PIPELINE_SHELL_INIT` names the setup file when it is set.
/// Otherwise the command comes from `EB_PIPELINE_LMOD_CMD`, then `zig_common.lmod.findCmd`, then `MODULES_CMD`, then the known setup files.
pub fn locate(a: Allocator, b: *Builder) !?Setup {
    if (nonempty(b.get("EB_PIPELINE_SHELL_INIT"))) |setup| {
        const path = try a.dupe(u8, setup);
        defer a.free(path);
        return applySetup(a, b, path);
    }
    if (nonempty(b.get("EB_PIPELINE_LMOD_CMD"))) |cmd| {
        if (try zc.proc.resolveExecutable(a, cmd, b.get("PATH"))) |resolved| return .{ .kind = .lmod, .cmd = resolved };
    }
    if (try zc.lmod.findCmd(a, zc.env.Env.fromEnvp(try b.envp()))) |cmd| return .{ .kind = .lmod, .cmd = cmd };
    if (nonempty(b.get("MODULES_CMD"))) |cmd| {
        if (try zc.proc.resolveExecutable(a, cmd, b.get("PATH"))) |resolved| {
            errdefer a.free(resolved);
            try b.set("MODULES_CMD", resolved);
            _ = try applyModules(a, b, resolved, "autoinit", &.{});
            return .{ .kind = .modules, .cmd = resolved };
        }
    }
    const setups = try knownSetups(a, b);
    defer {
        for (setups) |p| a.free(p);
        a.free(setups);
    }
    for (setups) |setup| {
        if (!readable(setup)) continue;
        if (try applySetup(a, b, setup)) |found| return found;
    }
    return null;
}

/// Run one Environment Modules operation through `MODULES_CMD`.
/// `modulecmd python` prints the assignments, and those assignments are applied here.
pub fn applyModules(a: Allocator, b: *Builder, cmd: []const u8, op: []const u8, args: []const []const u8) !?u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.append(a, cmd);
    try argv.append(a, "python");
    try argv.append(a, op);
    try argv.appendSlice(a, args);
    const envp = try b.envp();
    const ran = zc.proc.run(a, cmd, argv.items, envp, .{ .stdout_limit = 16 << 20, .stderr_fd = 2, .timeout_ms = 300_000, .exec_error = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return 1,
    };
    defer ran.deinit(a);
    const changes = try zc.lmod.parsePython(a, ran.stdout);
    defer {
        for (changes) |c| {
            a.free(c.name);
            if (c.value) |v| a.free(v);
        }
        a.free(changes);
    }
    _ = try zc.lmod.applyChanges(b, changes);
    const code = ran.term.code();
    if (code != 0) return @intCast(@min(code, 255));
    return null;
}

test "assignmentOf reads a module setup assignment" {
    const got = assignmentOf("export LMOD_CMD=$LMOD_PKG/libexec/lmod").?;
    try std.testing.expectEqualStrings("LMOD_CMD", got.name);
    try std.testing.expectEqualStrings("$LMOD_PKG/libexec/lmod", got.value);
    const quoted = assignmentOf("  MODULEPATH='/mods'").?;
    try std.testing.expectEqualStrings("/mods", quoted.value);
    try std.testing.expect(assignmentOf("# LMOD_CMD=/x") == null);
    try std.testing.expect(assignmentOf("PATH=/bin") == null);
    try std.testing.expect(assignmentOf("export LMOD_CMD=@PKGV@/libexec/lmod") == null);
}

test "expandValue expands module setup variables" {
    const a = std.testing.allocator;
    var b = Builder.init(a);
    defer b.deinit();
    try b.set("LMOD_PKG", "/opt/lmod");
    const v = (try expandValue(a, &b, "$LMOD_PKG/libexec/lmod")).?;
    defer a.free(v);
    try std.testing.expectEqualStrings("/opt/lmod/libexec/lmod", v);
    const d = (try expandValue(a, &b, "${MODULES_CMD:-/usr/bin/modulecmd}")).?;
    defer a.free(d);
    try std.testing.expectEqualStrings("/usr/bin/modulecmd", d);
    try std.testing.expect((try expandValue(a, &b, "$(dirname x)")) == null);
}

test "modulesCmdIn finds the Environment Modules command" {
    try std.testing.expectEqualStrings("/usr/share/Modules/libexec/modulecmd.tcl", modulesCmdIn("_mlcode=$(tclsh '/usr/share/Modules/libexec/modulecmd.tcl' sh autoinit)").?);
    try std.testing.expect(modulesCmdIn("module() { :; }") == null);
    try std.testing.expectEqualStrings("/opt/lmod/init/bash", sourcedOf("source /opt/lmod/init/bash").?);
    try std.testing.expectEqualStrings("/opt/lmod/init/sh", sourcedOf(". \"/opt/lmod/init/sh\"").?);
    const commented =
        \\# /usr/bin/modulecmd
        \\echo kept # /opt/old/libexec/modulecmd.tcl
        \\_mlcode=$(tclsh '/usr/share/Modules/libexec/modulecmd.tcl' sh autoinit)
    ;
    try std.testing.expectEqualStrings("/usr/share/Modules/libexec/modulecmd.tcl", modulesCmdIn(commented).?);
    const crlf = "_mlcode=$(tclsh '/usr/share/Modules/libexec/modulecmd.tcl' sh autoinit)\r\n";
    try std.testing.expectEqualStrings("/usr/share/Modules/libexec/modulecmd.tcl", modulesCmdIn(crlf).?);
}
