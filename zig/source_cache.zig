//! A site approves individual inputs. Each run consumes a verified private copy.
const std = @import("std");
const schema = @import("schema.zig");
const Allocator = std.mem.Allocator;
const Config = schema.SourceCache;
const File = schema.CacheFile;

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn component(name: []const u8) bool {
    if (name.len == 0 or name.len > 255 or name[0] == '.') return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "_+@.,=~-", ch) == null) return false;
    }
    return true;
}

fn cleanPath(path: []const u8) bool {
    if (!std.fs.path.isAbsolute(path) or std.mem.indexOfAny(u8, path, ":\x00") != null) return false;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |p| if (p.len == 0 or eq(p, "..") or eq(p, ".")) return false;
    return true;
}

fn below(path: []const u8, base: []const u8) bool {
    return std.mem.startsWith(u8, path, base) and (path.len == base.len or path[base.len] == '/');
}

pub fn validate(a: Allocator, cache: Config, paths: []const []const u8) Allocator.Error!?[]const u8 {
    if (!eq(cache.mode, "read-write") and !eq(cache.mode, "read-only") and !eq(cache.mode, "off")) return "mode must be off, read-only or read-write";
    if (!cleanPath(cache.root)) return "root must be an absolute directory with no empty, dot or parent components";
    if (!component(cache.tree)) return "expected one release identifier";
    if (!eq(cache.mode, "off")) {
        if (paths.len == 0 or !cleanPath(paths[0]) or std.mem.indexOf(u8, paths[0], "{run_id}") == null or std.mem.indexOf(u8, paths[0], "{target}") == null)
            return "the first source path needs an absolute private directory containing both {run_id} and {target}";
        if (below(cache.root, paths[0])) return "the cache cannot be inside the private directory";
        for (paths) |path| {
            if (below(path, cache.root)) return "keep the cache and its views out of source_paths";
        }
        if (cache.files.len == 0) return "supply at least one reviewed input";
    }
    var names: std.StringHashMapUnmanaged(File) = .empty;
    defer names.deinit(a);
    var lengths: std.StringHashMapUnmanaged(u64) = .empty;
    defer lengths.deinit(a);
    for (cache.files) |file| {
        if (!component(file.recipe) or !std.mem.endsWith(u8, file.recipe, ".eb")) return "recipe must name one easyconfig ending in .eb";
        var parts = std.mem.splitScalar(u8, file.name, '/');
        var count: usize = 0;
        while (parts.next()) |part| {
            if (!component(part)) return "name must contain safe relative path components";
            count += 1;
        }
        if (count < 3 or count > 32) return "expected a relative EasyBuild path such as a/App/archive.tar.gz";
        if (file.sha256.len != 64) return "expected a 64 digit SHA-256";
        for (file.sha256) |ch| if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return "expected a lowercase SHA-256";
        const name = try names.getOrPut(a, file.name);
        if (name.found_existing and !eq(name.value_ptr.sha256, file.sha256)) return "one name cannot identify different objects within a tree";
        name.value_ptr.* = file;
        const size = try lengths.getOrPut(a, file.sha256);
        if (size.found_existing and size.value_ptr.* != file.bytes) return "one object cannot have multiple lengths";
        size.value_ptr.* = file.bytes;
    }
    return null;
}
