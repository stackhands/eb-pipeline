//! Content-addressed offline bundles made after source prefetch
//! (parity port of `src/offline.rs`).

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");
const schema = @import("schema.zig");
const resolve = @import("resolve.zig");
const staging = @import("staging.zig");

const Allocator = std.mem.Allocator;

pub const Entry = struct {
    url: []const u8,
    sha256: []const u8,
    local_name: []const u8,
    consumer: []const u8,
    object: []const u8,
};

pub const Manifest = struct {
    files: []const Entry,
};

pub const WriteResult = union(enum) {
    ok: Manifest,
    err: []u8,
};

fn openRegularNoFollow(a: Allocator, path: []const u8) !union(enum) { ok: zc.sys.fd_t, err: []u8 } {
    const fd = zc.sys.openat(zc.fsx.cwd, path, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    }, 0) catch |err| {
        return .{ .err = try std.fmt.allocPrint(a, "cannot read offline asset {s}: {s}", .{ path, try eb.formatOsError(a, err) }) };
    };
    const st = zc.fsx.fstat(fd) catch |err| {
        zc.sys.close(fd);
        return .{ .err = try std.fmt.allocPrint(a, "cannot stat offline asset {s}: {s}", .{ path, try eb.formatOsError(a, err) }) };
    };
    if (!st.isReg()) {
        zc.sys.close(fd);
        return .{ .err = try std.fmt.allocPrint(a, "offline asset {s} is not a regular file", .{path}) };
    }
    return .{ .ok = fd };
}

const HashResult = union(enum) { ok: []u8, err: []u8 };

fn sha256File(a: Allocator, path: []const u8) !HashResult {
    const fd = switch (try openRegularNoFollow(a, path)) {
        .ok => |fd| fd,
        .err => |e| return .{ .err = e },
    };
    defer zc.sys.close(fd);
    return sha256Fd(a, fd, path);
}

fn sha256Fd(a: Allocator, fd: zc.sys.fd_t, path: []const u8) !HashResult {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = zc.sys.read(fd, &buf) catch |err| {
            return .{ .err = try std.fmt.allocPrint(a, "cannot read offline asset {s}: {s}", .{ path, try eb.formatOsError(a, err) }) };
        };
        if (n == 0) break;
        h.update(buf[0..n]);
    }
    var dig: [32]u8 = undefined;
    h.final(&dig);
    const hex = "0123456789abcdef";
    const out = try a.alloc(u8, 64);
    for (dig, 0..) |b, idx| {
        out[idx * 2] = hex[b >> 4];
        out[idx * 2 + 1] = hex[b & 0x0f];
    }
    return .{ .ok = out };
}

fn filesUnder(a: Allocator, dir: []const u8, out: *std.ArrayList([]u8)) !?[]u8 {
    const names = eb.listDirNames(a, dir) catch |err| {
        const detail = if (zc.sys.asError(err)) |se| try eb.formatOsError(a, se) else @errorName(err);
        return try std.fmt.allocPrint(a, "cannot list source path {s}: {s}", .{ dir, detail });
    };
    for (names) |name| {
        const full = try std.fs.path.join(a, &.{ dir, name });
        const st = zc.fsx.statAt(zc.fsx.cwd, full, false) catch |err| {
            return try std.fmt.allocPrint(a, "cannot inspect source path {s}: {s}", .{ full, try eb.formatOsError(a, err) });
        };
        if (st.isDir()) {
            if (try filesUnder(a, full, out)) |e| return e;
        } else if (st.isReg()) {
            try out.append(a, full);
        } else if (st.isLink()) {
            return try std.fmt.allocPrint(a, "source path {s} is a symbolic link; an offline bundle only copies regular files", .{full});
        }
    }
    return null;
}

fn encodeLocator(a: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    const hex = "0123456789ABCDEF";
    var out: std.ArrayList(u8) = .empty;
    for (bytes) |b| {
        if (std.ascii.isAlphanumeric(b) or b == '/' or b == '.' or b == '_' or b == '-') {
            try out.append(a, b);
        } else {
            try out.appendSlice(a, &[_]u8{ '%', hex[b >> 4], hex[b & 0x0f] });
        }
    }
    return out.toOwnedSlice(a);
}

fn openDirAt(parent: zc.sys.fd_t, name: []const u8) ?zc.sys.fd_t {
    return zc.sys.openat(parent, name, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0) catch null;
}

fn ensureDirAt(a: Allocator, parent: zc.sys.fd_t, name: []const u8) !union(enum) { ok: zc.sys.fd_t, err: []u8 } {
    if (openDirAt(parent, name)) |fd| return .{ .ok = fd };
    var buf: [zc.sys.path_max:0]u8 = undefined;
    const nz = zc.sys.z(&buf, name) catch |err| {
        return .{ .err = try eb.formatOsError(a, err) };
    };
    _ = zc.sys.call(linux.mkdirat, .{ parent, nz.ptr, @as(linux.mode_t, 0o700) }) catch {};
    const fd = zc.sys.openat(parent, name, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0) catch |err| {
        return .{ .err = try std.fmt.allocPrint(a, "cannot create {s}: {s}", .{ name, try eb.formatOsError(a, err) }) };
    };
    return .{ .ok = fd };
}

const ObjectLook = union(enum) { missing, ok: []u8, err: []u8 };

fn acceptExistingObject(a: Allocator, root_fd: zc.sys.fd_t, digest: []const u8, rel: []u8) !ObjectLook {
    const objects = openDirAt(root_fd, "objects") orelse return .missing;
    defer zc.sys.close(objects);
    const sha = openDirAt(objects, "sha256") orelse return .missing;
    defer zc.sys.close(sha);
    const shard = openDirAt(sha, digest[0..2]) orelse return .missing;
    defer zc.sys.close(shard);

    const st = zc.fsx.statAt(shard, digest, false) catch return .missing;
    if (!st.isReg()) {
        return .{ .err = try std.fmt.allocPrint(a, "offline object {s} is not a regular file", .{rel}) };
    }
    const fd = zc.sys.openat(shard, digest, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    }, 0) catch |err| {
        return .{ .err = try std.fmt.allocPrint(a, "cannot read offline object {s}: {s}", .{ rel, try eb.formatOsError(a, err) }) };
    };
    defer zc.sys.close(fd);
    const fst = zc.fsx.fstat(fd) catch |err| {
        return .{ .err = try std.fmt.allocPrint(a, "cannot stat offline object {s}: {s}", .{ rel, try eb.formatOsError(a, err) }) };
    };
    if (!fst.isReg() or fst.ino != st.ino or fst.dev != st.dev) {
        return .{ .err = try std.fmt.allocPrint(a, "offline object {s} is not a regular file", .{rel}) };
    }
    const found = switch (try sha256Fd(a, fd, rel)) {
        .ok => |d| d,
        .err => |e| return .{ .err = e },
    };
    if (!std.mem.eql(u8, found, digest)) {
        return .{ .err = try std.fmt.allocPrint(a, "offline object {s} has SHA-256 {s}, expected {s}", .{ rel, found, digest }) };
    }
    return .{ .ok = rel };
}

fn readRegularNoFollow(a: Allocator, path: []const u8, max: u64) !union(enum) { ok: []u8, err: []u8 } {
    const fd = switch (try openRegularNoFollow(a, path)) {
        .ok => |fd| fd,
        .err => |e| return .{ .err = e },
    };
    defer zc.sys.close(fd);
    var out: std.ArrayList(u8) = .empty;
    var buf: [64 * 1024]u8 = undefined;
    var total: u64 = 0;
    while (true) {
        const n = zc.sys.read(fd, &buf) catch |err| {
            return .{ .err = try std.fmt.allocPrint(a, "cannot read offline asset {s}: {s}", .{ path, try eb.formatOsError(a, err) }) };
        };
        if (n == 0) break;
        total += n;
        if (total > max) {
            return .{ .err = try std.fmt.allocPrint(a, "offline asset {s} exceeds the read limit", .{path}) };
        }
        try out.appendSlice(a, buf[0..n]);
    }
    return .{ .ok = try out.toOwnedSlice(a) };
}

fn publishBytes(dirfd: zc.sys.fd_t, name: []const u8, data: []const u8) !void {
    var tmp_store: [96]u8 = undefined;
    const ts = eb.nowTimespec();
    const tmp = std.fmt.bufPrint(&tmp_store, ".{d}-{d}-{d}.tmp", .{ linux.getpid(), ts.sec, ts.nsec }) catch return error.NameTooLong;
    const fd = try zc.sys.openat(dirfd, tmp, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o600);
    var off: usize = 0;
    var failed = false;
    while (off < data.len) {
        const n = zc.sys.call(linux.write, .{ fd, data[off..].ptr, data.len - off }) catch {
            failed = true;
            break;
        };
        if (n == 0) {
            failed = true;
            break;
        }
        off += n;
    }
    zc.sys.close(fd);
    if (failed or off != data.len) {
        zc.sys.unlinkat(dirfd, tmp, 0) catch {};
        return error.ShortWrite;
    }
    var nb: [zc.sys.path_max:0]u8 = undefined;
    var tb: [zc.sys.path_max:0]u8 = undefined;
    const nz = zc.sys.z(&nb, name) catch {
        zc.sys.unlinkat(dirfd, tmp, 0) catch {};
        return error.NameTooLong;
    };
    const tz = zc.sys.z(&tb, tmp) catch {
        zc.sys.unlinkat(dirfd, tmp, 0) catch {};
        return error.NameTooLong;
    };
    const flags: linux.RENAME = .{ .NOREPLACE = true };
    if (zc.sys.call(linux.renameat2, .{ dirfd, tz.ptr, dirfd, nz.ptr, flags })) |_| {
        return;
    } else |err| {
        zc.sys.unlinkat(dirfd, tmp, 0) catch {};
        return err;
    }
}

fn storeObject(a: Allocator, root: []const u8, src_path: []const u8, digest: []const u8) !union(enum) { ok: []u8, err: []u8 } {
    if (digest.len != 64) {
        return .{ .err = try a.dupe(u8, "offline digest is not a SHA-256 hex string") };
    }
    const rel = try std.fmt.allocPrint(a, "objects/sha256/{s}/{s}", .{ digest[0..2], digest });
    const root_fd = zc.sys.openat(zc.fsx.cwd, root, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .CLOEXEC = true,
    }, 0) catch |err| {
        return .{ .err = try std.fmt.allocPrint(a, "cannot open offline bundle {s}: {s}", .{ root, try eb.formatOsError(a, err) }) };
    };
    defer zc.sys.close(root_fd);

    switch (try acceptExistingObject(a, root_fd, digest, rel)) {
        .missing => {},
        .ok => |found| return .{ .ok = found },
        .err => |e| return .{ .err = e },
    }

    const data = switch (try readRegularNoFollow(a, src_path, 2 * 1024 * 1024 * 1024)) {
        .ok => |d| d,
        .err => |e| return .{ .err = e },
    };
    const copied = eb.sha256Hex(data);
    if (!std.mem.eql(u8, &copied, digest)) {
        return .{ .err = try std.fmt.allocPrint(a, "offline asset {s} changed while it was copied: expected SHA-256 {s}, copied {s}", .{ src_path, digest, copied }) };
    }

    const objects = switch (try ensureDirAt(a, root_fd, "objects")) {
        .ok => |fd| fd,
        .err => |e| return .{ .err = e },
    };
    defer zc.sys.close(objects);
    const sha = switch (try ensureDirAt(a, objects, "sha256")) {
        .ok => |fd| fd,
        .err => |e| return .{ .err = e },
    };
    defer zc.sys.close(sha);
    const shard = switch (try ensureDirAt(a, sha, digest[0..2])) {
        .ok => |fd| fd,
        .err => |e| return .{ .err = e },
    };
    defer zc.sys.close(shard);

    publishBytes(shard, digest, data) catch |err| {
        switch (try acceptExistingObject(a, root_fd, digest, rel)) {
            .ok => |found| return .{ .ok = found },
            .err => |e| return .{ .err = e },
            .missing => return .{ .err = try std.fmt.allocPrint(a, "cannot publish offline object {s}: {s}", .{ rel, @errorName(err) }) },
        }
    };
    return .{ .ok = rel };
}

const LocalNameResult = union(enum) { ok: []const u8, err: []u8 };

fn localName(a: Allocator, path: []const u8) !LocalNameResult {
    const base = std.fs.path.basename(path);
    if (!safeLocalName(base)) {
        return .{ .err = try std.fmt.allocPrint(a, "offline asset {s} has an unsafe local name", .{path}) };
    }
    return .{ .ok = base };
}

fn safeLocalName(name: []const u8) bool {
    if (name.len == 0 or name.len > 255 or !std.unicode.utf8ValidateSlice(name)) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    if (std.mem.indexOfScalar(u8, name, '/') != null) return false;
    if (std.mem.indexOfScalar(u8, name, '\\') != null) return false;
    if (std.mem.indexOfScalar(u8, name, 0) != null) return false;
    return true;
}

fn resolveLocalName(a: Allocator, path: []const u8, supplied: ?[]const u8) !LocalNameResult {
    if (supplied) |n| {
        if (!safeLocalName(n)) {
            return .{ .err = try std.fmt.allocPrint(a, "offline asset {s} has an unsafe local name", .{path}) };
        }
        return .{ .ok = n };
    }
    return localName(a, path);
}

pub fn prepare(a: Allocator, root: []const u8) !?[]u8 {
    var zbuf: [zc.sys.path_max:0]u8 = undefined;
    const zp = zc.sys.z(&zbuf, root) catch |err| {
        return try std.fmt.allocPrint(a, "cannot create new offline bundle {s}: {s}; choose an absent directory", .{ root, try eb.formatOsError(a, err) });
    };
    _ = zc.sys.call(linux.mkdirat, .{ zc.fsx.cwd, zp.ptr, @as(linux.mode_t, 0o700) }) catch |err| {
        return try std.fmt.allocPrint(a, "cannot create new offline bundle {s}: {s}; choose an absent directory", .{ root, try eb.formatOsError(a, err) });
    };
    return null;
}

fn entryLessThan(_: void, x: Entry, y: Entry) bool {
    const c1 = std.mem.order(u8, x.url, y.url);
    if (c1 != .eq) return c1 == .lt;
    const c2 = std.mem.order(u8, x.sha256, y.sha256);
    if (c2 != .eq) return c2 == .lt;
    const c3 = std.mem.order(u8, x.local_name, y.local_name);
    if (c3 != .eq) return c3 == .lt;
    const c4 = std.mem.order(u8, x.consumer, y.consumer);
    if (c4 != .eq) return c4 == .lt;
    return std.mem.order(u8, x.object, y.object) == .lt;
}

fn entryEql(x: Entry, y: Entry) bool {
    return std.mem.eql(u8, x.url, y.url) and
        std.mem.eql(u8, x.sha256, y.sha256) and
        std.mem.eql(u8, x.local_name, y.local_name) and
        std.mem.eql(u8, x.consumer, y.consumer) and
        std.mem.eql(u8, x.object, y.object);
}

fn pathStartsWith(path: []const u8, prefix: []const u8) bool {
    const p = std.mem.trimEnd(u8, prefix, "/");
    if (p.len == 0) return path.len > 0 and path[0] == '/';
    if (!std.mem.startsWith(u8, path, p)) return false;
    return path.len == p.len or path[p.len] == '/';
}

fn stripPrefixPath(path: []const u8, prefix: []const u8) []const u8 {
    if (!pathStartsWith(path, prefix)) return path;
    const p = std.mem.trimEnd(u8, prefix, "/");
    return std.mem.trimStart(u8, path[p.len..], "/");
}

pub fn writeBundle(a: Allocator, root: []const u8, scope: *const resolve.Scope, assets: []const schema.OfflineAsset) !WriteResult {
    var rbuf: [zc.sys.path_max]u8 = undefined;
    const canonical_root = zc.fsx.realpath(zc.fsx.cwd, root, &rbuf) catch |err| {
        return .{ .err = try std.fmt.allocPrint(a, "cannot resolve offline bundle {s}: {s}", .{ root, try eb.formatOsError(a, err) }) };
    };
    const canonical_root_owned = try a.dupe(u8, canonical_root);

    var entries: std.ArrayList(Entry) = .empty;

    const planner_dir = try std.fs.path.join(a, &.{ root, "planner" });
    if (zc.fsx.statAt(zc.fsx.cwd, planner_dir, true)) |pst| {
        if (pst.isDir()) {
            var files: std.ArrayList([]u8) = .empty;
            if (try filesUnder(a, planner_dir, &files)) |e| return .{ .err = e };
            std.mem.sort([]u8, files.items, {}, struct {
                fn lt(_: void, x: []u8, y: []u8) bool {
                    return std.mem.order(u8, x, y) == .lt;
                }
            }.lt);
            for (files.items) |p| {
                const dig = switch (try sha256File(a, p)) {
                    .ok => |d| d,
                    .err => |e| return .{ .err = e },
                };
                const rel = stripPrefixPath(p, planner_dir);
                const loc = try std.fmt.allocPrint(a, "eb-stack-planner:{s}", .{try encodeLocator(a, rel)});
                const lname = switch (try localName(a, p)) {
                    .ok => |n| n,
                    .err => |e| return .{ .err = e },
                };
                const obj = switch (try storeObject(a, root, p, dig)) {
                    .ok => |o| o,
                    .err => |e| return .{ .err = e },
                };
                try entries.append(a, .{
                    .url = loc,
                    .sha256 = dig,
                    .local_name = lname,
                    .consumer = "eb-stack",
                    .object = obj,
                });
            }
        }
    } else |_| {}

    const source_paths = try scope.sourcePaths(a);
    for (source_paths) |source| {
        if (zc.fsx.statAt(zc.fsx.cwd, source, true)) |_| {} else |_| continue;
        var sbuf: [zc.sys.path_max]u8 = undefined;
        const canonical_source = zc.fsx.realpath(zc.fsx.cwd, source, &sbuf) catch |err| {
            return .{ .err = try std.fmt.allocPrint(a, "cannot resolve source path {s}: {s}", .{ source, try eb.formatOsError(a, err) }) };
        };
        const canonical_source_owned = try a.dupe(u8, canonical_source);

        var files: std.ArrayList([]u8) = .empty;
        if (try filesUnder(a, source, &files)) |e| return .{ .err = e };
        std.mem.sort([]u8, files.items, {}, struct {
            fn lt(_: void, x: []u8, y: []u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.lt);
        for (files.items) |p| {
            var pbuf: [zc.sys.path_max]u8 = undefined;
            const canonical_path = zc.fsx.realpath(zc.fsx.cwd, p, &pbuf) catch |err| {
                return .{ .err = try std.fmt.allocPrint(a, "cannot resolve offline input {s}: {s}", .{ p, try eb.formatOsError(a, err) }) };
            };
            if (pathStartsWith(canonical_path, canonical_root_owned)) continue;
            const rel = stripPrefixPath(canonical_path, canonical_source_owned);
            if (pathStartsWith(rel, staging.STAGING_DIR)) continue;

            const dig = switch (try sha256File(a, p)) {
                .ok => |d| d,
                .err => |e| return .{ .err = e },
            };
            const loc = try std.fmt.allocPrint(a, "easybuild-source:{s}", .{try encodeLocator(a, rel)});
            const lname = switch (try localName(a, p)) {
                .ok => |n| n,
                .err => |e| return .{ .err = e },
            };
            const obj = switch (try storeObject(a, root, p, dig)) {
                .ok => |o| o,
                .err => |e| return .{ .err = e },
            };
            try entries.append(a, .{
                .url = loc,
                .sha256 = dig,
                .local_name = lname,
                .consumer = "easybuild",
                .object = obj,
            });
        }
    }

    for (assets) |asset| {
        const st = zc.fsx.statAt(zc.fsx.cwd, asset.path, false) catch |err| {
            return .{ .err = try std.fmt.allocPrint(a, "cannot inspect offline asset {s}: {s}", .{ asset.path, try eb.formatOsError(a, err) }) };
        };
        if (!st.isReg()) {
            return .{ .err = try std.fmt.allocPrint(a, "offline asset {s} is not a regular file", .{asset.path}) };
        }
        const dig = switch (try sha256File(a, asset.path)) {
            .ok => |d| d,
            .err => |e| return .{ .err = e },
        };
        if (!std.mem.eql(u8, dig, asset.sha256)) {
            return .{ .err = try std.fmt.allocPrint(a, "offline asset {s} has SHA-256 {s}, expected {s}", .{ asset.path, dig, asset.sha256 }) };
        }
        const lname = switch (try resolveLocalName(a, asset.path, asset.local_name)) {
            .ok => |n| n,
            .err => |e| return .{ .err = e },
        };
        const obj = switch (try storeObject(a, root, asset.path, dig)) {
            .ok => |o| o,
            .err => |e| return .{ .err = e },
        };
        try entries.append(a, .{
            .url = asset.url,
            .sha256 = dig,
            .local_name = lname,
            .consumer = asset.consumer,
            .object = obj,
        });
    }

    // Sort and deduplicate like BTreeSet<Entry>
    std.mem.sort(Entry, entries.items, {}, entryLessThan);
    var dedup: std.ArrayList(Entry) = .empty;
    for (entries.items) |ent| {
        if (dedup.items.len > 0 and entryEql(dedup.items[dedup.items.len - 1], ent)) continue;
        try dedup.append(a, ent);
    }

    // Validate no conflicting (url, consumer, local_name) -> different sha256
    for (dedup.items, 0..) |ent, idx| {
        var j: usize = idx + 1;
        while (j < dedup.items.len) : (j += 1) {
            const other = dedup.items[j];
            if (std.mem.eql(u8, ent.url, other.url) and
                std.mem.eql(u8, ent.consumer, other.consumer) and
                std.mem.eql(u8, ent.local_name, other.local_name) and
                !std.mem.eql(u8, ent.sha256, other.sha256))
            {
                return .{ .err = try std.fmt.allocPrint(a, "conflicting offline locator {s} for consumer {s} and local name {s}", .{ ent.url, ent.consumer, ent.local_name }) };
            }
        }
    }

    var json: std.ArrayList(u8) = .empty;
    try json.appendSlice(a, "{\n  \"schema_version\": 1,\n  \"kind\": \"offline-bundle\",\n  \"files\": ");
    if (dedup.items.len == 0) {
        try json.appendSlice(a, "[]");
    } else {
        try json.appendSlice(a, "[\n");
        for (dedup.items, 0..) |f, idx| {
            if (idx > 0) try json.appendSlice(a, ",\n");
            try json.appendSlice(a, "    {\n      \"url\": ");
            try eb.writeJsonString(&json, a, f.url);
            try json.appendSlice(a, ",\n      \"sha256\": ");
            try eb.writeJsonString(&json, a, f.sha256);
            try json.appendSlice(a, ",\n      \"local_name\": ");
            try eb.writeJsonString(&json, a, f.local_name);
            try json.appendSlice(a, ",\n      \"consumer\": ");
            try eb.writeJsonString(&json, a, f.consumer);
            try json.appendSlice(a, ",\n      \"object\": ");
            try eb.writeJsonString(&json, a, f.object);
            try json.appendSlice(a, "\n    }");
        }
        try json.appendSlice(a, "\n  ]");
    }
    try json.appendSlice(a, "\n}\n");

    const manifest_path = try std.fs.path.join(a, &.{ root, "manifest.json" });
    if (try eb.writeAtomic(a, manifest_path, json.items)) |err_msg| {
        return .{ .err = try std.fmt.allocPrint(a, "cannot publish offline manifest: {s}", .{err_msg}) };
    }
    return .{ .ok = .{ .files = try dedup.toOwnedSlice(a) } };
}
