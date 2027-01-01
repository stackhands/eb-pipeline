//! Command-line behaviour of eb-pipeline run --env-diff.
//! The tests run the eb-pipeline binary that build.zig builds.

const std = @import("std");
const eb_pipeline = @import("env_diff_cli_options").eb_pipeline;

const testing = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const site_keep =
    \\schema_version = 1
    \\kind = "site"
    \\
    \\[site]
    \\name = "example"
    \\
    \\[scheduler]
    \\kind = "local"
    \\
    \\[scheduler.env]
    \\SITE_MODE = "batch"
    \\
    \\[[targets]]
    \\name = "cpu"
    \\
    \\[filesystems]
    \\scratch = "{s}/scratch"
    \\tmp = "{s}/scratch/tmp"
    \\build_path = "{s}/scratch/build"
    \\install_root = "{s}/software"
    \\log_root = "{s}/logs"
    \\
    \\[modules]
    \\init = []
    \\
    \\[modules.eessi]
    \\site_install = true
    \\
    \\[modules.package_env.Example]
    \\PACKAGE_FLAG = "on"
    \\PACKAGE_SECRET = "package-hidden-1"
    \\
    \\[environment]
    \\keep = ["PATH", "HOME", "EESSI_CVMFS_INSTALL"]
    \\
    \\[environment.set]
    \\MODULEPATH = "/site/modules"
    \\
;

const site_drop =
    \\schema_version = 1
    \\kind = "site"
    \\
    \\[site]
    \\name = "example"
    \\
    \\[scheduler]
    \\kind = "local"
    \\
    \\[scheduler.env]
    \\SITE_MODE = "batch"
    \\
    \\[[targets]]
    \\name = "cpu"
    \\
    \\[filesystems]
    \\scratch = "{s}/scratch"
    \\tmp = "{s}/scratch/tmp"
    \\build_path = "{s}/scratch/build"
    \\install_root = "{s}/software"
    \\log_root = "{s}/logs"
    \\
    \\[modules]
    \\init = []
    \\
    \\[modules.package_env.Example]
    \\PACKAGE_FLAG = "on"
    \\PACKAGE_SECRET = "package-hidden-1"
    \\
    \\[environment]
    \\drop = ["LEAKED", "GIT_AUTHOR_NAME", "GITHUB_TOKEN"]
    \\
;

const stub_eb =
    \\#!/bin/sh
    \\i=0
    \\if [ -f call.count ]; then
    \\  i=$(cat call.count)
    \\fi
    \\i=$((i + 1))
    \\printf '%s\n' "$i" > call.count
    \\{
    \\  printf '%s\n' "$*"
    \\  env
    \\} > "call-$i.env"
    \\exit 0
    \\
;

const Policy = enum { keep, drop };

const Outcome = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,
};

const Work = struct {
    tmp: testing.TmpDir,
    root: []const u8,
    bin: []const u8,
    env: std.process.Environ.Map,
};

fn openWork(a: Allocator) !Work {
    return openPolicy(a, .keep);
}

fn openPolicy(a: Allocator, policy: Policy) !Work {
    var tmp = testing.tmpDir(.{});
    errdefer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &buf);
    const root = try a.dupe(u8, buf[0..n]);
    const text = switch (policy) {
        .keep => try std.fmt.allocPrint(a, site_keep, .{ root, root, root, root, root }),
        .drop => try std.fmt.allocPrint(a, site_drop, .{ root, root, root, root, root }),
    };
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "site.toml", .data = text });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.list", .data = "Example-1.0.eb\n" });
    for ([_][]const u8{ "scratch/tmp", "scratch/build", "software", "logs", "stubs" }) |d| try tmp.dir.createDirPath(testing.io, d);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "stubs/eb", .data = stub_eb });
    const stub_path = try std.fmt.allocPrint(a, "{s}/stubs/eb", .{root});
    const stub_z = try a.dupeSentinel(u8, stub_path, 0);
    const rc = std.os.linux.chmod(stub_z.ptr, 0o755);
    if (std.os.linux.errno(rc) != .SUCCESS) return error.ChmodFailed;
    const bin = if (std.fs.path.isAbsolute(eb_pipeline)) eb_pipeline else blk: {
        const m = try Io.Dir.cwd().realPathFile(testing.io, eb_pipeline, &buf);
        break :blk try a.dupe(u8, buf[0..m]);
    };
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", try std.fmt.allocPrint(a, "{s}/stubs:/usr/bin:/bin", .{root}));
    try env.put("HOME", root);
    try env.put("MODULEPATH", "/inherited");
    try env.put("LEAKED", "yes");
    try env.put("GITHUB_TOKEN", "inherited-hidden-1");
    try env.put("EESSI_CVMFS_INSTALL", "1");
    try env.put("GIT_AUTHOR_NAME", "Ada Lovelace");
    try env.put("SSH_AUTH_SOCK", "/tmp/agent.sock");
    try env.put("SSH_ASKPASS", "/usr/bin/ssh-askpass");
    try env.put("GIT_CONFIG_KEY_0", "protocol.file.allow");
    try env.put("GIT_CONFIG_VALUE_0", "user");
    try env.put("API_KEY", "k-12345678");
    try env.put("DB_PASS", "db-secret-1");
    return .{ .tmp = tmp, .root = root, .bin = bin, .env = env };
}

fn invoke(a: Allocator, w: *const Work, extra: []const []const u8) !Outcome {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ w.bin, "run", "--site", "site.toml", "--list", "build.list", "--target", "cpu", "--build-type", "production", "--run-id", "nightly" });
    try argv.appendSlice(a, extra);
    const result = try std.process.run(a, testing.io, .{
        .argv = argv.items,
        .cwd = .{ .path = w.root },
        .environ_map = &w.env,
    });
    const code: u8 = switch (result.term) {
        .exited => |c| c,
        else => return error.TestUnexpectedResult,
    };
    return .{ .code = code, .stdout = result.stdout, .stderr = result.stderr };
}

fn readResult(a: Allocator, w: *const Work, name: []const u8, got: Outcome) ![]u8 {
    return w.tmp.dir.readFileAlloc(testing.io, name, a, .limited(4 << 20)) catch |err| {
        std.debug.print("no {s} after exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ name, got.code, got.stdout, got.stderr });
        return err;
    };
}

fn fileMissing(dir: Io.Dir, name: []const u8) !void {
    if (dir.statFile(testing.io, name, .{})) |_| {
        std.debug.print("wrote {s}\n", .{name});
        return error.TestUnexpectedResult;
    } else |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    }
}

fn named(list: std.json.Value, name: []const u8) ?std.json.ObjectMap {
    for (list.array.items) |item| {
        if (std.mem.eql(u8, item.object.get("name").?.string, name)) return item.object;
    }
    return null;
}

fn expectSide(c: std.json.ObjectMap, side: []const u8, want: ?[]const u8) !void {
    const v = c.get(side).?;
    if (want) |s| try testing.expectEqualStrings(s, v.string) else try testing.expect(v == .null);
}

fn expectWithheld(c: std.json.ObjectMap) !void {
    try testing.expect(c.get("withheld").?.bool);
    try expectSide(c, "before", null);
    try expectSide(c, "after", null);
}

fn shellAdded(name: []const u8) bool {
    return std.mem.eql(u8, name, "PWD") or
        std.mem.eql(u8, name, "OLDPWD") or
        std.mem.eql(u8, name, "SHLVL") or
        std.mem.eql(u8, name, "_");
}

fn parseEnv(a: Allocator, text: []const u8) !std.StringHashMap([]const u8) {
    var map = std.StringHashMap([]const u8).init(a);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const eq = std.mem.findScalar(u8, line, '=') orelse continue;
        try map.put(line[0..eq], line[eq + 1 ..]);
    }
    return map;
}

fn lastBuildEnv(a: Allocator, w: *const Work) ![]u8 {
    const count_text = try w.tmp.dir.readFileAlloc(testing.io, "call.count", a, .limited(64));
    const n = try std.fmt.parseInt(usize, std.mem.trim(u8, count_text, " \n"), 10);
    var i = n;
    while (i > 0) : (i -= 1) {
        const name = try std.fmt.allocPrint(a, "call-{d}.env", .{i});
        const body = try w.tmp.dir.readFileAlloc(testing.io, name, a, .limited(4 << 20));
        const nl = std.mem.indexOfScalar(u8, body, '\n') orelse continue;
        const argv = body[0..nl];
        const env = body[nl + 1 ..];
        if (std.mem.indexOf(u8, argv, "Example-1.0.eb") != null and std.mem.indexOf(u8, env, "PACKAGE_FLAG=on\n") != null) {
            return env;
        }
    }
    std.debug.print("no build command recorded {d} calls\n", .{n});
    return error.TestUnexpectedResult;
}

fn changeFor(phase: std.json.ObjectMap, cmd: std.json.ObjectMap, name: []const u8) ?std.json.ObjectMap {
    if (named(cmd.get("changes").?, name)) |c| return c;
    if (named(phase.get("changes").?, name)) |c| return c;
    return null;
}

fn jsonSide(c: std.json.ObjectMap, side: []const u8) ?[]const u8 {
    const v = c.get(side).?;
    return if (v == .null) null else v.string;
}

fn isWithheld(c: std.json.ObjectMap) bool {
    const v = c.get("withheld") orelse return false;
    return v.bool;
}

fn remember(a: Allocator, names: *std.ArrayList([]const u8), seen: *std.StringHashMap(void), name: []const u8) !void {
    if (seen.get(name) != null) return;
    try seen.put(name, {});
    try names.append(a, name);
}

fn expectDumpMatches(a: Allocator, post: *const std.StringHashMap([]const u8), dump: *const std.StringHashMap([]const u8), phase: std.json.ObjectMap, cmd: std.json.ObjectMap) !void {
    var seen = std.StringHashMap(void).init(a);
    var names: std.ArrayList([]const u8) = .empty;
    var it_post = post.iterator();
    while (it_post.next()) |e| try remember(a, &names, &seen, e.key_ptr.*);
    var it_dump = dump.iterator();
    while (it_dump.next()) |e| try remember(a, &names, &seen, e.key_ptr.*);
    for (phase.get("changes").?.array.items) |item| try remember(a, &names, &seen, item.object.get("name").?.string);
    for (cmd.get("changes").?.array.items) |item| try remember(a, &names, &seen, item.object.get("name").?.string);

    for (names.items) |name| {
        const post_v = post.get(name);
        const dump_v = dump.get(name);
        const same = if (post_v) |p| if (dump_v) |d| std.mem.eql(u8, p, d) else false else dump_v == null;
        const change = changeFor(phase, cmd, name);
        if (same) {
            if (change != null) {
                std.debug.print("unchanged {s} is listed\n", .{name});
                return error.TestUnexpectedResult;
            }
            continue;
        }
        if (change == null) {
            if (shellAdded(name) and post_v == null) continue;
            std.debug.print("command env differs for {s}\n", .{name});
            return error.TestUnexpectedResult;
        }
        const c = change.?;
        if (isWithheld(c)) {
            try expectWithheld(c);
            continue;
        }
        try testing.expect(c.get("withheld") == null);
        try testing.expectEqual(post_v == null, jsonSide(c, "before") == null);
        if (post_v) |p| try testing.expectEqualStrings(p, jsonSide(c, "before").?);
        try testing.expectEqual(dump_v == null, jsonSide(c, "after") == null);
        if (dump_v) |d| try testing.expectEqualStrings(d, jsonSide(c, "after").?);
    }
}

test "run --env-diff records site, phase and command changes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var w = try openWork(a);
    defer w.tmp.cleanup();

    const plain = try invoke(a, &w, &.{ "--log-stamp", "20261117_090000", "--result", "plain.json" });
    const plain_text = try readResult(a, &w, "plain.json", plain);
    const plain_doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, plain_text, .{})).object;
    try testing.expect(plain_doc.get("env_diff") == null);

    const got = try invoke(a, &w, &.{ "--log-stamp", "20261117_090100", "--result", "diff.json", "--env-diff" });
    const text = try readResult(a, &w, "diff.json", got);
    try testing.expectEqual(plain.code, got.code);
    for ([_][]const u8{ "inherited-hidden-1", "package-hidden-1", "k-12345678", "db-secret-1" }) |s| {
        try testing.expect(std.mem.indexOf(u8, text, s) == null);
    }
    for ([_][]const u8{ "Ada Lovelace", "protocol.file.allow", "/usr/bin/ssh-askpass", "/tmp/agent.sock" }) |s| {
        try testing.expect(std.mem.indexOf(u8, text, s) != null);
    }

    const doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{})).object;
    try testing.expectEqual(plain_doc.count() + 1, doc.count());
    const d = doc.get("env_diff").?.object;

    const site = d.get("site").?;
    try testing.expectEqual(@as(usize, 10), site.array.items.len);
    try testing.expect(named(site, "HOME") == null);
    try testing.expect(named(site, "PATH") == null);
    try testing.expect(named(site, "EESSI_CVMFS_INSTALL") == null);
    try expectWithheld(named(site, "GITHUB_TOKEN").?);
    try expectWithheld(named(site, "API_KEY").?);
    try expectWithheld(named(site, "DB_PASS").?);
    const author = named(site, "GIT_AUTHOR_NAME").?;
    try expectSide(author, "before", "Ada Lovelace");
    try expectSide(author, "after", null);
    try testing.expect(author.get("withheld") == null);
    const ask = named(site, "SSH_ASKPASS").?;
    try expectSide(ask, "before", "/usr/bin/ssh-askpass");
    try expectSide(ask, "after", null);
    const sock = named(site, "SSH_AUTH_SOCK").?;
    try expectSide(sock, "before", "/tmp/agent.sock");
    try expectSide(sock, "after", null);
    const key = named(site, "GIT_CONFIG_KEY_0").?;
    try expectSide(key, "before", "protocol.file.allow");
    try expectSide(key, "after", null);
    const leaked = named(site, "LEAKED").?;
    try expectSide(leaked, "before", "yes");
    try expectSide(leaked, "after", null);
    const mp = named(site, "MODULEPATH").?;
    try expectSide(mp, "before", "/inherited");
    try expectSide(mp, "after", "/site/modules");

    const build = named(d.get("phases").?, "build").?;
    const mode = named(build.get("changes").?, "SITE_MODE").?;
    try expectSide(mode, "before", null);
    try expectSide(mode, "after", "batch");
    try testing.expect(named(build.get("changes").?, "HOME") == null);
    const dropped = named(build.get("changes").?, "EESSI_CVMFS_INSTALL").?;
    try expectSide(dropped, "before", "1");
    try expectSide(dropped, "after", null);
    const installed = named(build.get("changes").?, "EESSI_SITE_INSTALL").?;
    try expectSide(installed, "before", null);
    try expectSide(installed, "after", "1");

    const cmd = named(build.get("commands").?, "build:Example-1.0").?;
    const flag = named(cmd.get("changes").?, "PACKAGE_FLAG").?;
    try expectSide(flag, "before", null);
    try expectSide(flag, "after", "on");
    try expectWithheld(named(cmd.get("changes").?, "PACKAGE_SECRET").?);

    const env_text = try lastBuildEnv(a, &w);
    try testing.expect(std.mem.indexOf(u8, env_text, "PACKAGE_SECRET=package-hidden-1\n") != null);
    try testing.expect(std.mem.indexOf(u8, env_text, "API_KEY=") == null);
    try testing.expect(std.mem.indexOf(u8, env_text, "GITHUB_TOKEN=") == null);
    try testing.expect(std.mem.indexOf(u8, env_text, "EESSI_CVMFS_INSTALL=") == null);
    var post = std.StringHashMap([]const u8).init(a);
    try post.put("PATH", w.env.get("PATH").?);
    try post.put("HOME", w.root);
    try post.put("EESSI_CVMFS_INSTALL", "1");
    try post.put("MODULEPATH", "/site/modules");
    var dump = try parseEnv(a, env_text);
    try expectDumpMatches(a, &post, &dump, build, cmd);
}

test "an environment drop records the removed names and leaves the rest" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var w = try openPolicy(a, .drop);
    defer w.tmp.cleanup();

    const got = try invoke(a, &w, &.{ "--log-stamp", "20261117_090200", "--result", "drop.json", "--env-diff" });
    const text = try readResult(a, &w, "drop.json", got);
    try testing.expectEqual(@as(u8, 0), got.code);
    try testing.expect(std.mem.indexOf(u8, text, "inherited-hidden-1") == null);
    try testing.expect(std.mem.indexOf(u8, text, "Ada Lovelace") != null);
    const doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{})).object;
    const site = doc.get("env_diff").?.object.get("site").?;
    try testing.expectEqual(@as(usize, 3), site.array.items.len);
    const author = named(site, "GIT_AUTHOR_NAME").?;
    try expectSide(author, "before", "Ada Lovelace");
    try expectSide(author, "after", null);
    try testing.expect(author.get("withheld") == null);
    try expectWithheld(named(site, "GITHUB_TOKEN").?);
    const leaked = named(site, "LEAKED").?;
    try expectSide(leaked, "before", "yes");
    try expectSide(leaked, "after", null);
    try testing.expect(named(site, "API_KEY") == null);
    try testing.expect(named(site, "SSH_AUTH_SOCK") == null);
    try testing.expect(named(site, "MODULEPATH") == null);
    try testing.expect(named(site, "HOME") == null);
}

test "run --locked writes env_diff only when the saved plan matches" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var w = try openWork(a);
    defer w.tmp.cleanup();

    const saved = try invoke(a, &w, &.{ "--log-stamp", "20261117_090300", "--dry-run", "--plan-out", "plan.json" });
    try testing.expectEqual(@as(u8, 0), saved.code);
    try testing.expect(std.mem.indexOf(u8, saved.stdout, "Example-1.0.eb") != null);

    const locked = try invoke(a, &w, &.{ "--log-stamp", "20261117_090300", "--locked", "plan.json", "--result", "locked.json", "--env-diff" });
    const text = try readResult(a, &w, "locked.json", locked);
    try testing.expectEqual(@as(u8, 0), locked.code);
    const doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{})).object;
    const site = doc.get("env_diff").?.object.get("site").?;
    const sock = named(site, "SSH_AUTH_SOCK").?;
    try expectSide(sock, "before", "/tmp/agent.sock");
    try expectSide(sock, "after", null);
    try testing.expect(sock.get("withheld") == null);
    try expectWithheld(named(site, "API_KEY").?);
    try testing.expect(std.mem.indexOf(u8, text, "k-12345678") == null);

    try w.tmp.dir.writeFile(testing.io, .{ .sub_path = "build.list", .data = "Example-9.9.eb\n" });
    const refused = try invoke(a, &w, &.{ "--log-stamp", "20261117_090300", "--locked", "plan.json", "--result", "refused.json", "--env-diff" });
    try testing.expectEqual(@as(u8, 78), refused.code);
    try testing.expect(std.mem.indexOf(u8, refused.stderr, "nothing was started") != null);
    try fileMissing(w.tmp.dir, "refused.json");
}

test "run --env-diff needs a result file and a live run" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var w = try openWork(a);
    defer w.tmp.cleanup();

    const bare = try invoke(a, &w, &.{"--env-diff"});
    try testing.expectEqual(@as(u8, 2), bare.code);
    try testing.expect(std.mem.indexOf(u8, bare.stderr, "--env-diff requires --result") != null);

    const dry = try invoke(a, &w, &.{ "--env-diff", "--result", "dry.json", "--dry-run" });
    try testing.expectEqual(@as(u8, 2), dry.code);
    try testing.expect(std.mem.indexOf(u8, dry.stderr, "--env-diff cannot be used with --dry-run") != null);
    try fileMissing(w.tmp.dir, "dry.json");

    const valued = try invoke(a, &w, &.{ "--env-diff=1", "--result", "valued.json" });
    try testing.expectEqual(@as(u8, 2), valued.code);
    try testing.expect(std.mem.indexOf(u8, valued.stderr, "unexpected argument `--env-diff=1`") != null);

    const help = try invoke(a, &w, &.{"--help"});
    try testing.expectEqual(@as(u8, 0), help.code);
    try testing.expect(std.mem.indexOf(u8, help.stdout, "--env-diff") != null);

    const again = try invoke(a, &w, &.{ "--env-diff", "--env-diff", "--result", "again.json", "--log-stamp", "20261117_090200" });
    try testing.expectEqual(@as(u8, 0), again.code);
    const again_text = try readResult(a, &w, "again.json", again);
    const again_doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, again_text, .{})).object;
    try testing.expectEqual(@as(usize, 10), again_doc.get("env_diff").?.object.get("site").?.array.items.len);

    const plain_dry = try invoke(a, &w, &.{ "--dry-run", "--log-stamp", "20261117_090300" });
    try testing.expectEqual(@as(u8, 0), plain_dry.code);
    try testing.expect(std.mem.indexOf(u8, plain_dry.stderr, "--env-diff") == null);
}

test "run --env-diff keeps quoted, spaced and delimited URL user parts out of the result" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var w = try openWork(a);
    defer w.tmp.cleanup();

    const quote_url = "https://user:ab'cd@quote.example/db";
    const dquote_url = "https://user:ab\"cd@dquote.example/db";
    const space_url = "https://user:ab cd@space.example/db";
    const tab_url = "https://user:ab\tcd@tab.example/db";
    const sub_url = "https://user:!$&'()*+,;=%41@sub.example/db";
    const gap_url = "https://gap.example ada@person.example";
    const second_url = "https://kept.example/x https://user:p'w@second.example/y";
    const query_url = "postgresql://user:pa?ss@query.example/app";
    const hash_url = "postgresql://user:pa#ss@hash.example/app";
    const slash_url = "postgresql+psycopg2://user:pa/ss@slash.example/app";
    const later_url = "https://example.org/x postgresql://user:pa?ss@later.example/app";
    const path_url = "https://path.example/a ada@person.example";
    const plain_url = "ada@person.example via https://plain.example/a'b";
    try w.env.put("DATABASE_URL", quote_url);
    try w.env.put("HTTP_PROXY", dquote_url);
    try w.env.put("ALL_PROXY", space_url);
    try w.env.put("TAB_URL", tab_url);
    try w.env.put("MIRROR_URL", sub_url);
    try w.env.put("GAP_URL", gap_url);
    try w.env.put("SECOND_URL", second_url);
    try w.env.put("PG_QUERY_URL", query_url);
    try w.env.put("PG_HASH_URL", hash_url);
    try w.env.put("SA_SLASH_URL", slash_url);
    try w.env.put("LATER_URL", later_url);
    try w.env.put("PATH_URL", path_url);
    try w.env.put("PLAIN_URL", plain_url);

    const got = try invoke(a, &w, &.{ "--log-stamp", "20261117_090400", "--result", "urls.json", "--env-diff" });
    try testing.expectEqual(@as(u8, 0), got.code);
    const text = try readResult(a, &w, "urls.json", got);
    const hidden = [_][]const u8{
        "ab'cd",
        "ab\"cd",
        "ab cd",
        "ab\tcd",
        "quote.example",
        "dquote.example",
        "space.example",
        "tab.example",
        "sub.example",
        "gap.example",
        "p'w",
        "pa?ss",
        "pa#ss",
        "pa/ss",
        "query.example",
        "hash.example",
        "slash.example",
        "later.example",
        "path.example",
        "second.example",
        "kept.example",
        "user:",
    };
    for (hidden) |s| {
        if (std.mem.indexOf(u8, text, s) != null) {
            std.debug.print("result holds {s}\n", .{s});
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(std.mem.indexOf(u8, text, plain_url) != null);

    const doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{})).object;
    const site = doc.get("env_diff").?.object.get("site").?;
    try expectWithheld(named(site, "DATABASE_URL").?);
    try expectWithheld(named(site, "HTTP_PROXY").?);
    try expectWithheld(named(site, "ALL_PROXY").?);
    try expectWithheld(named(site, "TAB_URL").?);
    try expectWithheld(named(site, "MIRROR_URL").?);
    try expectWithheld(named(site, "GAP_URL").?);
    try expectWithheld(named(site, "SECOND_URL").?);
    try expectWithheld(named(site, "PG_QUERY_URL").?);
    try expectWithheld(named(site, "PG_HASH_URL").?);
    try expectWithheld(named(site, "SA_SLASH_URL").?);
    try expectWithheld(named(site, "LATER_URL").?);
    try expectWithheld(named(site, "PATH_URL").?);
    const plain = named(site, "PLAIN_URL").?;
    try expectSide(plain, "before", plain_url);
    try expectSide(plain, "after", null);
    try testing.expect(plain.get("withheld") == null);
}

test "run --env-diff records the hook context and a per-run source path" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var w = try openWork(a);
    defer w.tmp.cleanup();

    const hidden = "postgresql://user:pa?ss@hook.example/app";
    var site_text: []const u8 = try w.tmp.dir.readFileAlloc(testing.io, "site.toml", a, .limited(1 << 20));
    const sources = try std.fmt.allocPrint(a, "[filesystems]\nsource_paths = [\"{s}/sources/{{target}}/{{run_id}}\"]\n", .{w.root});
    const chain = try std.fmt.allocPrint(a, "site_install = true\nhooks_chain = \"{s}/chain.py\"\n", .{w.root});
    site_text = try std.mem.replaceOwned(u8, a, site_text, "[filesystems]\n", sources);
    site_text = try std.mem.replaceOwned(u8, a, site_text, "site_install = true\n", chain);
    site_text = try std.fmt.allocPrint(a, "{s}EB_PIPELINE_STAGED_RUN_ID = \"{s}\"\n", .{ site_text, hidden });
    try w.tmp.dir.writeFile(testing.io, .{ .sub_path = "site.toml", .data = site_text });
    try w.tmp.dir.writeFile(testing.io, .{ .sub_path = "chain.py", .data = "" });
    try w.tmp.dir.createDirPath(testing.io, "sources/cpu/nightly");

    const got = try invoke(a, &w, &.{ "--log-stamp", "20261117_090500", "--result", "hooks.json", "--env-diff" });
    const text = try readResult(a, &w, "hooks.json", got);
    try testing.expectEqual(@as(u8, 0), got.code);
    try testing.expect(std.mem.indexOf(u8, text, "hook.example") == null);
    const doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{})).object;
    const d = doc.get("env_diff").?.object;
    try expectWithheld(named(d.get("site").?, "EB_PIPELINE_STAGED_RUN_ID").?);

    const build = named(d.get("phases").?, "build").?;
    const want = try std.fmt.allocPrint(a, "{s}/sources/cpu/nightly", .{w.root});
    for ([_][]const u8{ "EASYBUILD_SOURCEPATH", "EASYBUILD_SOURCEPATH_DATA" }) |name| {
        const c = named(build.get("changes").?, name).?;
        try expectSide(c, "before", null);
        try expectSide(c, "after", want);
    }

    const cmd = named(build.get("commands").?, "build:Example-1.0").?;
    const context = [_][2][]const u8{
        .{ "EB_PIPELINE_STEP", "build" },
        .{ "EB_PIPELINE_EASYCONFIG", "Example-1.0.eb" },
        .{ "EB_PIPELINE_REBUILD_MODE_FILE", "" },
    };
    for (context) |pair| {
        const c = named(cmd.get("changes").?, pair[0]).?;
        try expectSide(c, "before", null);
        try expectSide(c, "after", pair[1]);
    }
    try expectWithheld(named(cmd.get("changes").?, "EB_PIPELINE_STAGED_RUN_ID").?);

    var post = std.StringHashMap([]const u8).init(a);
    try post.put("PATH", w.env.get("PATH").?);
    try post.put("HOME", w.root);
    try post.put("EESSI_CVMFS_INSTALL", "1");
    try post.put("MODULEPATH", "/site/modules");
    try post.put("EB_PIPELINE_STAGED_RUN_ID", hidden);
    var dump = try parseEnv(a, try lastBuildEnv(a, &w));
    try testing.expectEqualStrings("build", dump.get("EB_PIPELINE_STEP").?);
    try expectDumpMatches(a, &post, &dump, build, cmd);
}

test "the warning for a dropped variable withholds a secret value" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var w = try openPolicy(a, .drop);
    defer w.tmp.cleanup();

    var site_text: []const u8 = try w.tmp.dir.readFileAlloc(testing.io, "site.toml", a, .limited(1 << 20));
    site_text = try std.mem.replaceOwned(u8, a, site_text, "\"GITHUB_TOKEN\"]", "\"COPY\", \"FROMSET\", \"GITHUB_TOKEN\", \"MYSQL_PWD\", \"HANDLE\", \"MIRROR\"]");
    site_text = try std.mem.replaceOwned(u8, a, site_text, "[environment]\n", "[environment]\nkeep = [\"PATH\", \"HOME\", \"EESSI_CVMFS_INSTALL\"]\n");
    site_text = try std.mem.concat(a, u8, &.{ site_text, "[environment.set]\nSITE_SECRET = \"site-only-hidden-9\"\n" });
    try w.tmp.dir.writeFile(testing.io, .{ .sub_path = "site.toml", .data = site_text });
    try w.env.put("COPY", "copy-of-inherited-hidden-1");
    try w.env.put("FROMSET", "pre-site-only-hidden-9");
    try w.env.put("MYSQL_PWD", "mysql-hidden-2");
    try w.env.put("HANDLE", "ghs_hidden3");
    try w.env.put("MIRROR", "https://user:mirror-hidden-4@example.org/x");

    const runs = [_][]const []const u8{
        &.{ "--log-stamp", "20261117_090600", "--dry-run" },
        &.{ "--log-stamp", "20261117_090700", "--result", "plain.json" },
        &.{ "--log-stamp", "20261117_090800", "--result", "drop.json", "--env-diff" },
    };
    for (runs) |extra| {
        const got = try invoke(a, &w, extra);
        try testing.expectEqual(@as(u8, 0), got.code);
        try expectDropWarnings(a, got);
    }

    const saved = try invoke(a, &w, &.{ "--log-stamp", "20261117_090900", "--dry-run", "--plan-out", "plan.json" });
    try testing.expectEqual(@as(u8, 0), saved.code);
    try expectDropWarnings(a, saved);
    const locked = try invoke(a, &w, &.{ "--log-stamp", "20261117_090900", "--dry-run", "--locked", "plan.json" });
    try testing.expectEqual(@as(u8, 0), locked.code);
    try expectDropWarnings(a, locked);
}

fn expectDropWarnings(a: Allocator, got: Outcome) !void {
    try testing.expect(std.mem.indexOf(u8, got.stderr, "WARN [run] example: dropping the inherited LEAKED (yes)\n") != null);
    try testing.expect(std.mem.indexOf(u8, got.stderr, "WARN [run] example: dropping the inherited GIT_AUTHOR_NAME (Ada Lovelace)\n") != null);
    for ([_][]const u8{ "COPY", "FROMSET", "GITHUB_TOKEN", "MYSQL_PWD", "HANDLE", "MIRROR" }) |name| {
        const line = try std.fmt.allocPrint(a, "WARN [run] example: dropping the inherited {s} (withheld)\n", .{name});
        try testing.expect(std.mem.indexOf(u8, got.stderr, line) != null);
    }
    const copy_at = std.mem.indexOf(u8, got.stderr, "dropping the inherited COPY (withheld)").?;
    const token_at = std.mem.indexOf(u8, got.stderr, "dropping the inherited GITHUB_TOKEN (withheld)").?;
    try testing.expect(copy_at < token_at);
    for ([_][]const u8{ "inherited-hidden-1", "mysql-hidden-2", "ghs_hidden3", "mirror-hidden-4", "site-only-hidden-9" }) |s| {
        try testing.expect(std.mem.indexOf(u8, got.stderr, s) == null);
        try testing.expect(std.mem.indexOf(u8, got.stdout, s) == null);
    }
}
