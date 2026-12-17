//! Read-only consumption of bundles written by `eb-stack package plan`.

const std = @import("std");
const zc = @import("zig_common");
const eb = @import("eb_common");
const list_mod = @import("list");

const Allocator = std.mem.Allocator;

pub const R_DESCRIPTION_CHECK =
    "p <- commandArgs(TRUE)[1]; i <- installed.packages(); if (!(p %in% rownames(i))) stop(sprintf(\"package %s is not installed\", p)); d <- tools::package_dependencies(p, db=i, which=c(\"Depends\",\"Imports\",\"LinkingTo\"), recursive=FALSE)[[p]]; m <- setdiff(d, rownames(i)); if (length(m)) stop(sprintf(\"%s has missing DESCRIPTION dependencies: %s\", p, paste(m, collapse=\", \")))";

pub const Verification = union(enum) {
    pip: struct { recipe: []const u8 },
    r: struct { recipe: []const u8, package: []const u8 },

    pub fn module(self: Verification, a: Allocator) !?[]u8 {
        const recipe = switch (self) {
            .pip => |p| p.recipe,
            .r => |r| r.recipe,
        };
        return eb.moduleRel(a, recipe);
    }

    pub fn eql(x: Verification, y: Verification) bool {
        return switch (x) {
            .pip => |px| switch (y) {
                .pip => |py| std.mem.eql(u8, px.recipe, py.recipe),
                .r => false,
            },
            .r => |rx| switch (y) {
                .r => |ry| std.mem.eql(u8, rx.recipe, ry.recipe) and std.mem.eql(u8, rx.package, ry.package),
                .pip => false,
            },
        };
    }
};

pub const Input = struct {
    bundle: []const u8,
    digest: []const u8,
    lines: []const list_mod.ListLine,
    verification: []const Verification,
};

pub const LoadResult = union(enum) {
    ok: Input,
    err: []u8,
};

fn readRegularJson(a: Allocator, path: []const u8, what: []const u8) !struct {
    bytes: []const u8,
    val: ?std.json.Value,
    err: ?[]u8,
} {
    switch (try eb.readJsonOutput(a, path, what)) {
        .ok => |loaded| return .{ .bytes = loaded.bytes, .val = loaded.parsed.value, .err = null },
        .err => |msg| return .{ .bytes = "", .val = null, .err = msg },
    }
}

fn checkSchemaOne(a: Allocator, path: []const u8, val: std.json.Value) !?[]u8 {
    if (val != .object) return try std.fmt.allocPrint(a, "{s} has no integer schema_version", .{path});
    const sv = val.object.get("schema_version") orelse
        return try std.fmt.allocPrint(a, "{s} has no integer schema_version", .{path});
    const num = eb.jsonAsU64(sv) orelse return try std.fmt.allocPrint(a, "{s} has no integer schema_version", .{path});
    if (num == 1) return null;
    return try std.fmt.allocPrint(a, "{s} has unsupported schema_version {d}", .{ path, num });
}

fn ensureContained(a: Allocator, bundle: []const u8, path: []const u8, what: []const u8) !struct {
    canonical: ?[]u8,
    err: ?[]u8,
} {
    var bbuf: [zc.sys.path_max]u8 = undefined;
    const cb = zc.fsx.realpath(zc.fsx.cwd, bundle, &bbuf) catch |e| {
        return .{ .canonical = null, .err = try std.fmt.allocPrint(a, "cannot resolve {s}: {s}", .{ bundle, @errorName(e) }) };
    };
    var pbuf: [zc.sys.path_max]u8 = undefined;
    const cp = zc.fsx.realpath(zc.fsx.cwd, path, &pbuf) catch |e| {
        return .{ .canonical = null, .err = try std.fmt.allocPrint(a, "cannot resolve {s}: {s}", .{ path, @errorName(e) }) };
    };
    if (!pathStartsWith(cp, cb)) {
        return .{ .canonical = null, .err = try std.fmt.allocPrint(a, "{s} escapes the package-plan bundle: {s}", .{ what, path }) };
    }
    return .{ .canonical = try a.dupe(u8, cp), .err = null };
}

fn pathStartsWith(path: []const u8, prefix: []const u8) bool {
    const p = std.mem.trimEnd(u8, prefix, "/");
    if (p.len == 0) return path.len > 0 and path[0] == '/';
    if (!std.mem.startsWith(u8, path, p)) return false;
    return path.len == p.len or path[p.len] == '/';
}

fn safeRelative(a: Allocator, bundle: []const u8, raw: []const u8, what: []const u8) !struct {
    path: ?[]u8,
    err: ?[]u8,
} {
    if (raw.len == 0 or raw[0] == '/') {
        return .{ .path = null, .err = try std.fmt.allocPrint(a, "{s} must be a non-empty bundle-relative path: {s}", .{ what, raw }) };
    }
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, raw, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            return .{ .path = null, .err = try std.fmt.allocPrint(a, "{s} must be a non-empty bundle-relative path: {s}", .{ what, raw }) };
        }
        try parts.append(a, seg);
    }
    if (parts.items.len == 0) {
        return .{ .path = null, .err = try std.fmt.allocPrint(a, "{s} must be a non-empty bundle-relative path: {s}", .{ what, raw }) };
    }
    var joined: std.ArrayList(u8) = .empty;
    try joined.appendSlice(a, std.mem.trimEnd(u8, bundle, "/"));
    for (parts.items) |seg| {
        try joined.append(a, '/');
        try joined.appendSlice(a, seg);
    }
    const path = try joined.toOwnedSlice(a);
    if (zc.fsx.statAt(zc.fsx.cwd, path, true)) |_| {
        const c = try ensureContained(a, bundle, path, what);
        if (c.err) |e| return .{ .path = null, .err = e };
    } else |_| {}
    return .{ .path = path, .err = null };
}

fn discover(a: Allocator, bundle: []const u8, root: []const u8, ext_no_dot: []const u8) !struct {
    files: []const []const u8,
    err: ?[]u8,
} {
    const rst = zc.fsx.statAt(zc.fsx.cwd, root, true) catch return .{ .files = &.{}, .err = null };
    if (!rst.isDir()) return .{ .files = &.{}, .err = null };

    const croot = try ensureContained(a, bundle, root, "package-plan directory");
    if (croot.err) |e| return .{ .files = &.{}, .err = e };

    var dirs: std.ArrayList([]const u8) = .empty;
    try dirs.append(a, root);
    var seen_dirs: std.ArrayList([]const u8) = .empty;
    try seen_dirs.append(a, croot.canonical.?);
    var files: std.ArrayList([]const u8) = .empty;
    const dot_ext = try std.fmt.allocPrint(a, ".{s}", .{ext_no_dot});

    while (dirs.items.len > 0) {
        const dir = dirs.pop().?;
        const entries = eb.listDirNames(a, dir) catch |e| {
            return .{ .files = &.{}, .err = try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ dir, @errorName(e) }) };
        };
        for (entries) |name| {
            const child = try std.fs.path.join(a, &.{ dir, name });
            const cst = zc.fsx.statAt(zc.fsx.cwd, child, true) catch continue;
            if (cst.isDir()) {
                const cc = try ensureContained(a, bundle, child, "package-plan directory");
                if (cc.err) |e| return .{ .files = &.{}, .err = e };
                var already = false;
                for (seen_dirs.items) |sd| {
                    if (std.mem.eql(u8, sd, cc.canonical.?)) {
                        already = true;
                        break;
                    }
                }
                if (!already) {
                    try seen_dirs.append(a, cc.canonical.?);
                    try dirs.append(a, child);
                }
            } else if (std.mem.endsWith(u8, name, dot_ext) and name.len > dot_ext.len) {
                const cc = try ensureContained(a, bundle, child, "package-plan file");
                if (cc.err) |e| return .{ .files = &.{}, .err = e };
                try files.append(a, child);
            }
        }
    }

    std.mem.sort([]const u8, files.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return .{ .files = try files.toOwnedSlice(a), .err = null };
}

fn declaredRecipes(a: Allocator, bundle: []const u8) !struct {
    recipes: []const []const u8,
    err: ?[]u8,
} {
    const order = try std.fs.path.join(a, &.{ bundle, "build-order.json" });
    const has_order = blk: {
        const st = zc.fsx.statAt(zc.fsx.cwd, order, true) catch break :blk false;
        break :blk st.isReg();
    };
    if (!has_order) {
        const ec = try std.fs.path.join(a, &.{ bundle, "easyconfigs" });
        const d = try discover(a, bundle, ec, "eb");
        return .{ .recipes = d.files, .err = d.err };
    }
    const rj = try readRegularJson(a, order, "eb-stack package plan");
    if (rj.err) |e| return .{ .recipes = &.{}, .err = e };
    const val = rj.val.?;
    if (try checkSchemaOne(a, order, val)) |e| return .{ .recipes = &.{}, .err = e };

    const rec_val = val.object.get("recipes") orelse
        return .{ .recipes = &.{}, .err = try std.fmt.allocPrint(a, "{s} has no recipes array", .{order}) };
    if (rec_val != .array) return .{ .recipes = &.{}, .err = try std.fmt.allocPrint(a, "{s} has no recipes array", .{order}) };

    var declared: std.ArrayList([]const u8) = .empty;
    for (rec_val.array.items) |entry| {
        if (entry != .string) return .{ .recipes = &.{}, .err = try std.fmt.allocPrint(a, "{s} recipes must be strings", .{order}) };
        const raw = entry.string;
        const sr = try safeRelative(a, bundle, raw, "build-order recipe");
        if (sr.err) |e| return .{ .recipes = &.{}, .err = e };
        const path = sr.path.?;
        const pst = zc.fsx.statAt(zc.fsx.cwd, path, true) catch {
            return .{ .recipes = &.{}, .err = try std.fmt.allocPrint(a, "build-order recipe does not exist: {s}", .{path}) };
        };
        if (!pst.isReg()) {
            return .{ .recipes = &.{}, .err = try std.fmt.allocPrint(a, "build-order recipe does not exist: {s}", .{path}) };
        }
        for (declared.items) |prev| {
            if (std.mem.eql(u8, prev, path)) {
                return .{ .recipes = &.{}, .err = try std.fmt.allocPrint(a, "{s} lists recipe more than once: {s}", .{ order, raw }) };
            }
        }
        try declared.append(a, path);
    }
    return .{ .recipes = try declared.toOwnedSlice(a), .err = null };
}

fn planIdentity(a: Allocator, path: []const u8) !struct {
    origin: []const u8,
    package: []const u8,
    err: ?[]u8,
} {
    const rj = try readRegularJson(a, path, "eb-stack package plan");
    if (rj.err) |e| return .{ .origin = "", .package = "", .err = e };
    const val = rj.val.?;
    if (try checkSchemaOne(a, path, val)) |e| return .{ .origin = "", .package = "", .err = e };

    const origin_v = val.object.get("origin") orelse
        return .{ .origin = "", .package = "", .err = try std.fmt.allocPrint(a, "{s} has no origin", .{path}) };
    if (origin_v != .string) return .{ .origin = "", .package = "", .err = try std.fmt.allocPrint(a, "{s} has no origin", .{path}) };

    const pkg_obj = val.object.get("package") orelse
        return .{ .origin = "", .package = "", .err = try std.fmt.allocPrint(a, "{s} has no package.name", .{path}) };
    if (pkg_obj != .object) return .{ .origin = "", .package = "", .err = try std.fmt.allocPrint(a, "{s} has no package.name", .{path}) };
    const pkg_name = pkg_obj.object.get("name") orelse
        return .{ .origin = "", .package = "", .err = try std.fmt.allocPrint(a, "{s} has no package.name", .{path}) };
    if (pkg_name != .string) return .{ .origin = "", .package = "", .err = try std.fmt.allocPrint(a, "{s} has no package.name", .{path}) };

    return .{
        .origin = try a.dupe(u8, origin_v.string),
        .package = try a.dupe(u8, pkg_name.string),
        .err = null,
    };
}

fn forRecipes(a: Allocator, origin: []const u8, package: []const u8, recipes: []const []const u8) ![]const Verification {
    var out: std.ArrayList(Verification) = .empty;
    for (recipes) |r| {
        if (std.mem.eql(u8, origin, "pypi")) {
            try out.append(a, .{ .pip = .{ .recipe = r } });
        } else if (std.mem.eql(u8, origin, "cran")) {
            try out.append(a, .{ .r = .{ .recipe = r, .package = package } });
        }
    }
    return try out.toOwnedSlice(a);
}

fn loadVerification(a: Allocator, bundle: []const u8, recipes: []const []const u8) !struct {
    items: []const Verification,
    err: ?[]u8,
} {
    const closure = try std.fs.path.join(a, &.{ bundle, "closure.plan.json" });
    const has_closure = blk: {
        const st = zc.fsx.statAt(zc.fsx.cwd, closure, true) catch break :blk false;
        break :blk st.isReg();
    };
    if (!has_closure) {
        const manifest = try std.fs.path.join(a, &.{ bundle, "package.plan.json" });
        const id = try planIdentity(a, manifest);
        if (id.err) |e| return .{ .items = &.{}, .err = e };
        return .{ .items = try forRecipes(a, id.origin, id.package, recipes), .err = null };
    }

    const rj = try readRegularJson(a, closure, "eb-stack package plan");
    if (rj.err) |e| return .{ .items = &.{}, .err = e };
    const val = rj.val.?;
    if (try checkSchemaOne(a, closure, val)) |e| return .{ .items = &.{}, .err = e };

    const root = val.object.get("root") orelse
        return .{ .items = &.{}, .err = try std.fmt.allocPrint(a, "{s} has no root package reference", .{closure}) };

    var refs: std.ArrayList(std.json.Value) = .empty;
    try refs.append(a, root);
    if (val.object.get("companions")) |comp| {
        switch (comp) {
            .null => {},
            .array => |arr| try refs.appendSlice(a, arr.items),
            else => return .{ .items = &.{}, .err = try std.fmt.allocPrint(a, "{s} companions must be an array", .{closure}) },
        }
    }

    var out: std.ArrayList(Verification) = .empty;
    for (refs.items) |entry| {
        if (entry != .object) {
            return .{ .items = &.{}, .err = try std.fmt.allocPrint(a, "{s} package reference has no manifest", .{closure}) };
        }
        const man_v = entry.object.get("manifest") orelse
            return .{ .items = &.{}, .err = try std.fmt.allocPrint(a, "{s} package reference has no manifest", .{closure}) };
        if (man_v != .string) {
            return .{ .items = &.{}, .err = try std.fmt.allocPrint(a, "{s} package reference has no manifest", .{closure}) };
        }
        const sr_man = try safeRelative(a, bundle, man_v.string, "closure manifest");
        if (sr_man.err) |e| return .{ .items = &.{}, .err = e };
        const id = try planIdentity(a, sr_man.path.?);
        if (id.err) |e| return .{ .items = &.{}, .err = e };

        const rec_v = entry.object.get("recipes") orelse
            return .{ .items = &.{}, .err = try std.fmt.allocPrint(a, "{s} package reference has no recipes", .{closure}) };
        if (rec_v != .array) {
            return .{ .items = &.{}, .err = try std.fmt.allocPrint(a, "{s} package reference has no recipes", .{closure}) };
        }

        var entry_paths: std.ArrayList([]const u8) = .empty;
        for (rec_v.array.items) |rv| {
            if (rv != .string) {
                return .{ .items = &.{}, .err = try std.fmt.allocPrint(a, "{s} recipes must be strings", .{closure}) };
            }
            const sr = try safeRelative(a, bundle, rv.string, "closure recipe");
            if (sr.err) |e| return .{ .items = &.{}, .err = e };
            var found = false;
            for (recipes) |rp| {
                if (std.mem.eql(u8, rp, sr.path.?)) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                return .{ .items = &.{}, .err = try std.fmt.allocPrint(a, "{s} recipe is absent from build-order.json: {s}", .{ closure, rv.string }) };
            }
            try entry_paths.append(a, sr.path.?);
        }

        const checks = try forRecipes(a, id.origin, id.package, entry_paths.items);
        for (checks) |chk| {
            var dup = false;
            for (out.items) |prev| {
                if (prev.eql(chk)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) try out.append(a, chk);
        }
    }
    return .{ .items = try out.toOwnedSlice(a), .err = null };
}

fn makeAbsolute(a: Allocator, path: []const u8) ![]u8 {
    if (path.len > 0 and path[0] == '/') return try a.dupe(u8, path);
    var cbuf: [zc.sys.path_max]u8 = undefined;
    const cwd = zc.fsx.realpath(zc.fsx.cwd, ".", &cbuf) catch ".";
    return std.fs.path.join(a, &.{ cwd, path });
}

/// Read an eb-stack package-plan bundle without modifying it.
pub fn load(a: Allocator, path: []const u8) !LoadResult {
    const bundle = try makeAbsolute(a, path);
    const bst = zc.fsx.statAt(zc.fsx.cwd, bundle, true) catch {
        return .{ .err = try std.fmt.allocPrint(a, "package-plan bundle is not a directory: {s}", .{bundle}) };
    };
    if (!bst.isDir()) {
        return .{ .err = try std.fmt.allocPrint(a, "package-plan bundle is not a directory: {s}", .{bundle}) };
    }

    const manifest = try std.fs.path.join(a, &.{ bundle, "package.plan.json" });
    const rj = try readRegularJson(a, manifest, "eb-stack package plan");
    if (rj.err) |e| return .{ .err = e };
    if (try checkSchemaOne(a, manifest, rj.val.?)) |e| return .{ .err = e };

    var digest_bytes: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(rj.bytes, &digest_bytes, .{});
    const digest = try a.alloc(u8, 64);
    const hex = "0123456789abcdef";
    for (digest_bytes, 0..) |b, i| {
        digest[i * 2] = hex[b >> 4];
        digest[i * 2 + 1] = hex[b & 0x0f];
    }

    const dr = try declaredRecipes(a, bundle);
    if (dr.err) |e| return .{ .err = e };
    if (dr.recipes.len == 0) {
        const ec = try std.fs.path.join(a, &.{ bundle, "easyconfigs" });
        return .{ .err = try std.fmt.allocPrint(a, "package-plan bundle has no emitted recipes under {s}", .{ec}) };
    }

    const ec_dir = try std.fs.path.join(a, &.{ bundle, "easyconfigs" });
    const robot = try std.fmt.allocPrint(a, "--robot={s}", .{ec_dir});
    const eb_dir = try std.fs.path.join(a, &.{ bundle, "easyblocks" });
    const ebs = try discover(a, bundle, eb_dir, "py");
    if (ebs.err) |e| return .{ .err = e };

    const include: ?[]const u8 = if (ebs.files.len > 0) blk: {
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(a, "--include-easyblocks=");
        for (ebs.files, 0..) |f, i| {
            if (i > 0) try buf.append(a, ',');
            try buf.appendSlice(a, f);
        }
        break :blk try buf.toOwnedSlice(a);
    } else null;

    var lines: std.ArrayList(list_mod.ListLine) = .empty;
    for (dr.recipes) |recipe| {
        var args: std.ArrayList([]u8) = .empty;
        try args.append(a, try a.dupe(u8, robot));
        if (include) |inc| try args.append(a, try a.dupe(u8, inc));

        var raw: std.ArrayList(u8) = .empty;
        switch (try list_mod.listWord(a, recipe)) {
            .ok => |w0| try raw.appendSlice(a, w0),
            .err => |msg| return .{ .err = msg },
        }
        for (args.items) |arg| {
            try raw.append(a, ' ');
            switch (try list_mod.listWord(a, arg)) {
                .ok => |wa| try raw.appendSlice(a, wa),
                .err => |msg| return .{ .err = msg },
            }
        }
        try lines.append(a, .{
            .raw = try raw.toOwnedSlice(a),
            .easyconfig = try a.dupe(u8, recipe),
            .args = try args.toOwnedSlice(a),
        });
    }

    const ver = try loadVerification(a, bundle, dr.recipes);
    if (ver.err) |e| return .{ .err = e };

    return .{ .ok = .{
        .bundle = bundle,
        .digest = digest,
        .lines = try lines.toOwnedSlice(a),
        .verification = ver.items,
    } };
}
