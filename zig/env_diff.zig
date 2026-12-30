//! The environment changes that run --env-diff records in the result file.
//! The same rules decide which dropped values run prints in its warnings.
//! Secret values are withheld before a change is stored.

const std = @import("std");
const zc = @import("zig_common");
const eb = @import("eb_common");
const resolve = @import("resolve.zig");
const plan_mod = @import("plan.zig");

const Allocator = std.mem.Allocator;
const EnvMap = resolve.EnvMap;

/// Parts of a variable name, in any case, that mark its value as secret.
/// `pass`, `key` and `auth` match only as a whole segment, in `secret_segments`.
pub const secret_names = [_][]const u8{
    "secret",
    "token",
    "password",
    "passwd",
    "passphrase",
    "passcode",
    "passkey",
    "passfile",
    "dbpass",
    "sshpass",
    "pgpass",
    "mysqlpass",
    "mysql_pwd",
    "rootpass",
    "adminpass",
    "smtppass",
    "credential",
    "authoriz",
    "authentic",
    "oauth",
    "basicauth",
    "httpauth",
    "proxyauth",
    "private",
    "cookie",
    "session",
    "webhook",
    "bearer",
    "signature",
    "cert",
    "jwt",
    "dsn",
    "salt",
    "license",
    "licence",
    "keylog",
    "keytab",
    "keystore",
    "keyfile",
    "keypair",
    "keyring",
    "apikey",
    "accesskey",
    "sshkey",
    "gpgkey",
    "pgpkey",
    "rsakey",
    "signkey",
    "signingkey",
    "deploykey",
    "masterkey",
    "authkey",
    "appkey",
};

/// Words that mark a secret only when a whole segment of the name equals one.
pub const secret_segments = [_][]const u8{ "pass", "key", "auth" };

/// Parts of a value, in any case, that mark that value as secret.
pub const secret_values = [_][]const u8{
    "secret",
    "token",
    "passw",
    "passphrase",
    "credential",
    "authorization",
    "bearer",
    "apikey",
    "api_key",
    "api-key",
    "access_key",
    "private_key",
    "private key",
    "-----begin",
    "ghp_",
    "gho_",
    "ghs_",
    "ghu_",
    "ghr_",
    "github_pat_",
    "glpat-",
    "xoxb-",
    "xoxp-",
};

/// Shortest secret value that is also looked for inside other values.
pub const echo_min = 8;

/// One variable whose value changed. A null side is an unset variable.
/// A withheld change keeps neither value.
pub const Change = struct {
    name: []const u8,
    before: ?[]const u8,
    after: ?[]const u8,
    withheld: bool = false,
};

/// The changes one command of a phase makes over its phase environment.
pub const CommandDiff = struct {
    name: []const u8,
    changes: []const Change,
};

/// The changes one phase makes over the environment of the run.
pub const PhaseDiff = struct {
    name: []const u8,
    changes: []const Change,
    commands: []const CommandDiff = &.{},
};

/// The environment changes of one run.
pub const EnvDiff = struct {
    site: []const Change = &.{},
    phases: []const PhaseDiff = &.{},
};

/// The environment of the process before and after the site environment policy.
pub const SiteEnv = struct {
    before: EnvMap,
    after: EnvMap,
};

/// Secret values seen in the environments of one run.
pub const Secrets = struct {
    values: std.ArrayList([]const u8) = .empty,

    /// Remember the value of each secret variable in env.
    pub fn collect(self: *Secrets, a: Allocator, env: *const EnvMap) Allocator.Error!void {
        var it = env.map.iterator();
        while (it.next()) |e| {
            const v = e.value_ptr.*;
            if (v.len < echo_min) continue;
            if (!secretName(e.key_ptr.*) and !secretValue(v)) continue;
            var seen = false;
            for (self.values.items) |s| {
                if (std.mem.eql(u8, s, v)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) try self.values.append(a, v);
        }
    }

    /// True when value is secret itself or holds a remembered secret value.
    pub fn holds(self: *const Secrets, value: []const u8) bool {
        if (secretValue(value)) return true;
        for (self.values.items) |s| {
            if (std.mem.indexOf(u8, value, s) != null) return true;
        }
        return false;
    }
};

fn containsAny(text: []const u8, parts: []const []const u8) bool {
    for (parts) |p| {
        if (std.ascii.findIgnoreCase(text, p) != null) return true;
    }
    return false;
}

fn hasSecretSegment(name: []const u8) bool {
    var i: usize = 0;
    while (i < name.len) {
        while (i < name.len and !std.ascii.isAlphanumeric(name[i])) i += 1;
        const start = i;
        while (i < name.len and std.ascii.isAlphanumeric(name[i])) i += 1;
        if (start == i) break;
        for (secret_segments) |word| {
            if (std.ascii.eqlIgnoreCase(name[start..i], word)) return true;
        }
    }
    return false;
}

/// `SSH_AUTH_SOCK` names a socket path, and `GIT_CONFIG_KEY_` plus digits names a git setting.
fn ordinaryBuildName(name: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(name, "SSH_AUTH_SOCK")) return true;
    const prefix = "GIT_CONFIG_KEY_";
    if (name.len <= prefix.len or !std.ascii.startsWithIgnoreCase(name, prefix)) return false;
    for (name[prefix.len..]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// True when name marks its variable as secret.
/// A part in `secret_names` matches anywhere in the name.
/// A word in `secret_segments` matches only a whole run of letters and digits.
/// `SSH_AUTH_SOCK` and `GIT_CONFIG_KEY_` followed only by digits stay plain.
pub fn secretName(name: []const u8) bool {
    if (containsAny(name, &secret_names)) return true;
    if (ordinaryBuildName(name)) return false;
    return hasSecretSegment(name);
}

/// True when an `@` follows the first `://` in value.
/// No byte ends the user part: libpq keeps `?` and `#` in a password, and SQLAlchemy also keeps `/`.
fn hasUserinfo(value: []const u8) bool {
    const i = std.mem.indexOf(u8, value, "://") orelse return false;
    return std.mem.findScalar(u8, value[i + 3 ..], '@') != null;
}

/// True when value looks secret or is not valid UTF-8.
pub fn secretValue(value: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(value)) return true;
    return containsAny(value, &secret_values) or hasUserinfo(value);
}

/// Copy env into a map. The first entry of a repeated name wins.
pub fn snapshot(a: Allocator, env: zc.env.Env) Allocator.Error!EnvMap {
    var out: EnvMap = .{};
    for (env.entries) |entry_z| {
        const entry = std.mem.span(entry_z);
        const eq = std.mem.findScalar(u8, entry, '=') orelse continue;
        const name = entry[0..eq];
        if (out.get(name) != null) continue;
        try out.put(a, name, entry[eq + 1 ..]);
    }
    return out;
}

/// base without the names in unset, then with every variable of over set.
pub fn overlay(a: Allocator, base: *const EnvMap, unset: []const []const u8, over: *const EnvMap) Allocator.Error!EnvMap {
    var out: EnvMap = .{};
    var it = base.map.iterator();
    outer: while (it.next()) |e| {
        for (unset) |u| {
            if (std.mem.eql(u8, u, e.key_ptr.*)) continue :outer;
        }
        try out.put(a, e.key_ptr.*, e.value_ptr.*);
    }
    try out.extend(a, over);
    return out;
}

fn textName(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(name)) return name;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < name.len) {
        const n = std.unicode.utf8ByteSequenceLength(name[i]) catch 0;
        if (n > 0 and i + n <= name.len and std.unicode.utf8ValidateSlice(name[i .. i + n])) {
            try out.appendSlice(a, name[i .. i + n]);
            i += n;
        } else {
            try out.appendSlice(a, "\xef\xbf\xbd");
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}

fn same(x: ?[]const u8, y: ?[]const u8) bool {
    if (x) |xv| {
        if (y) |yv| return std.mem.eql(u8, xv, yv);
        return false;
    }
    return y == null;
}

fn sortNames(names: [][]const u8) void {
    std.mem.sort([]const u8, names, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
}

/// What run prints in place of a withheld value of a dropped variable.
pub const withheld_text = "withheld";

/// The secret values of inherited and of set, the two environments known
/// before run drops any variable. The returned values are copies.
pub fn dropSecrets(a: Allocator, inherited: *const EnvMap, set: *const EnvMap) Allocator.Error!Secrets {
    var secrets: Secrets = .{};
    try secrets.collect(a, inherited);
    try secrets.collect(a, set);
    for (secrets.values.items) |*v| v.* = try a.dupe(u8, v.*);
    return secrets;
}

/// The text run prints for value when [environment] drops the variable name.
/// It is withheld_text whenever a change that removes that variable is withheld.
pub fn droppedValue(secrets: *const Secrets, name: []const u8, value: []const u8) []const u8 {
    if (secretName(name) or secrets.holds(value)) return withheld_text;
    return value;
}

fn addChange(a: Allocator, out: *std.ArrayList(Change), name: []const u8, b: ?[]const u8, c: ?[]const u8, secrets: *const Secrets) Allocator.Error!void {
    if (same(b, c)) return;
    const shown = try textName(a, name);
    const hide = secretName(name) or
        (if (b) |v| secrets.holds(v) else false) or
        (if (c) |v| secrets.holds(v) else false);
    if (hide) {
        try out.append(a, .{ .name = shown, .before = null, .after = null, .withheld = true });
    } else {
        try out.append(a, .{ .name = shown, .before = b, .after = c });
    }
}

/// Every variable whose value differs between before and after, sorted by name.
pub fn diff(a: Allocator, before: *const EnvMap, after: *const EnvMap, secrets: *const Secrets) Allocator.Error![]const Change {
    var names: std.ArrayList([]const u8) = .empty;
    var bi = before.map.iterator();
    while (bi.next()) |e| try names.append(a, e.key_ptr.*);
    var ai = after.map.iterator();
    while (ai.next()) |e| {
        if (before.get(e.key_ptr.*) == null) try names.append(a, e.key_ptr.*);
    }
    sortNames(names.items);

    var out: std.ArrayList(Change) = .empty;
    for (names.items) |name| try addChange(a, &out, name, before.get(name), after.get(name), secrets);
    return out.toOwnedSlice(a);
}

/// The changes that setting every variable of over on base makes, sorted by name.
pub fn setDiff(a: Allocator, base: *const EnvMap, over: *const EnvMap, secrets: *const Secrets) Allocator.Error![]const Change {
    var out: std.ArrayList(Change) = .empty;
    for (try over.sortedKeys(a)) |name| try addChange(a, &out, name, base.get(name), over.get(name), secrets);
    return out.toOwnedSlice(a);
}

/// The changes of the site environment policy and of each phase of phases.
/// base is the environment the run starts its commands from.
/// unset names the variables removed before a phase environment is set.
pub fn record(a: Allocator, site: *const SiteEnv, base: *const EnvMap, unset: []const []const u8, phases: []const plan_mod.PlanPhase) Allocator.Error!EnvDiff {
    var secrets: Secrets = .{};
    try secrets.collect(a, &site.before);
    try secrets.collect(a, &site.after);
    try secrets.collect(a, base);
    for (phases) |*ph| {
        try secrets.collect(a, &ph.env);
        for (ph.commands) |*cmd| try secrets.collect(a, &cmd.env);
    }

    var out: std.ArrayList(PhaseDiff) = .empty;
    for (phases) |*ph| {
        if (ph.env.count() == 0) continue;
        const phase_env = try overlay(a, base, unset, &ph.env);
        var commands: std.ArrayList(CommandDiff) = .empty;
        for (ph.commands) |*cmd| {
            if (cmd.env.count() == 0) continue;
            const changes = try setDiff(a, &phase_env, &cmd.env, &secrets);
            if (changes.len == 0) continue;
            try commands.append(a, .{ .name = try textName(a, cmd.name), .changes = changes });
        }
        try out.append(a, .{
            .name = try textName(a, ph.name),
            .changes = try diff(a, base, &phase_env, &secrets),
            .commands = try commands.toOwnedSlice(a),
        });
    }
    return .{
        .site = try diff(a, &site.before, &site.after, &secrets),
        .phases = try out.toOwnedSlice(a),
    };
}

fn indent(out: *std.ArrayList(u8), a: Allocator, level: usize) Allocator.Error!void {
    for (0..level * 2) |_| try out.append(a, ' ');
}

fn writeValue(out: *std.ArrayList(u8), a: Allocator, v: ?[]const u8) Allocator.Error!void {
    if (v) |s| try eb.writeJsonString(out, a, s) else try out.appendSlice(a, "null");
}

fn writeChanges(out: *std.ArrayList(u8), a: Allocator, changes: []const Change, level: usize) Allocator.Error!void {
    if (changes.len == 0) return out.appendSlice(a, "[]");
    try out.appendSlice(a, "[\n");
    for (changes, 0..) |c, i| {
        if (i > 0) try out.appendSlice(a, ",\n");
        try indent(out, a, level + 1);
        try out.appendSlice(a, "{\n");
        try indent(out, a, level + 2);
        try out.appendSlice(a, "\"name\": ");
        try eb.writeJsonString(out, a, c.name);
        try out.appendSlice(a, ",\n");
        try indent(out, a, level + 2);
        try out.appendSlice(a, "\"before\": ");
        try writeValue(out, a, if (c.withheld) null else c.before);
        try out.appendSlice(a, ",\n");
        try indent(out, a, level + 2);
        try out.appendSlice(a, "\"after\": ");
        try writeValue(out, a, if (c.withheld) null else c.after);
        if (c.withheld) {
            try out.appendSlice(a, ",\n");
            try indent(out, a, level + 2);
            try out.appendSlice(a, "\"withheld\": true");
        }
        try out.append(a, '\n');
        try indent(out, a, level + 1);
        try out.append(a, '}');
    }
    try out.append(a, '\n');
    try indent(out, a, level);
    try out.append(a, ']');
}

/// Write d as the JSON object of env_diff, indented under level.
pub fn writeJson(out: *std.ArrayList(u8), a: Allocator, d: *const EnvDiff, level: usize) Allocator.Error!void {
    try out.appendSlice(a, "{\n");
    try indent(out, a, level + 1);
    try out.appendSlice(a, "\"site\": ");
    try writeChanges(out, a, d.site, level + 1);
    try out.appendSlice(a, ",\n");
    try indent(out, a, level + 1);
    try out.appendSlice(a, "\"phases\": ");
    if (d.phases.len == 0) {
        try out.appendSlice(a, "[]");
    } else {
        try out.appendSlice(a, "[\n");
        for (d.phases, 0..) |ph, i| {
            if (i > 0) try out.appendSlice(a, ",\n");
            try indent(out, a, level + 2);
            try out.appendSlice(a, "{\n");
            try indent(out, a, level + 3);
            try out.appendSlice(a, "\"name\": ");
            try eb.writeJsonString(out, a, ph.name);
            try out.appendSlice(a, ",\n");
            try indent(out, a, level + 3);
            try out.appendSlice(a, "\"changes\": ");
            try writeChanges(out, a, ph.changes, level + 3);
            if (ph.commands.len > 0) {
                try out.appendSlice(a, ",\n");
                try indent(out, a, level + 3);
                try out.appendSlice(a, "\"commands\": [\n");
                for (ph.commands, 0..) |cmd, j| {
                    if (j > 0) try out.appendSlice(a, ",\n");
                    try indent(out, a, level + 4);
                    try out.appendSlice(a, "{\n");
                    try indent(out, a, level + 5);
                    try out.appendSlice(a, "\"name\": ");
                    try eb.writeJsonString(out, a, cmd.name);
                    try out.appendSlice(a, ",\n");
                    try indent(out, a, level + 5);
                    try out.appendSlice(a, "\"changes\": ");
                    try writeChanges(out, a, cmd.changes, level + 5);
                    try out.append(a, '\n');
                    try indent(out, a, level + 4);
                    try out.append(a, '}');
                }
                try out.append(a, '\n');
                try indent(out, a, level + 3);
                try out.append(a, ']');
            }
            try out.append(a, '\n');
            try indent(out, a, level + 2);
            try out.append(a, '}');
        }
        try out.append(a, '\n');
        try indent(out, a, level + 1);
        try out.append(a, ']');
    }
    try out.append(a, '\n');
    try indent(out, a, level);
    try out.append(a, '}');
}

const testing = std.testing;

fn mapOf(a: Allocator, pairs: []const [2][]const u8) !EnvMap {
    var m: EnvMap = .{};
    for (pairs) |p| try m.put(a, p[0], p[1]);
    return m;
}

fn expectChange(c: Change, name: []const u8, before: ?[]const u8, after: ?[]const u8) !void {
    try testing.expectEqualStrings(name, c.name);
    try testing.expect(!c.withheld);
    try testing.expect(same(before, c.before));
    try testing.expect(same(after, c.after));
}

fn expectWithheld(c: Change, name: []const u8) !void {
    try testing.expectEqualStrings(name, c.name);
    try testing.expect(c.withheld);
    try testing.expect(c.before == null and c.after == null);
}

test "the diff holds exactly the changed names in name order" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const before = try mapOf(a, &.{ .{ "HOME", "/home/u" }, .{ "MODULEPATH", "/old" }, .{ "GONE", "1" } });
    const after = try mapOf(a, &.{ .{ "HOME", "/home/u" }, .{ "MODULEPATH", "/new" }, .{ "ADDED", "" } });
    const secrets: Secrets = .{};
    const got = try diff(a, &before, &after, &secrets);
    try testing.expectEqual(@as(usize, 3), got.len);
    try expectChange(got[0], "ADDED", null, "");
    try expectChange(got[1], "GONE", "1", null);
    try expectChange(got[2], "MODULEPATH", "/old", "/new");
    try testing.expectEqual(@as(usize, 0), (try diff(a, &before, &before, &secrets)).len);
}

test "secret names and secret values are withheld" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const before = try mapOf(a, &.{
        .{ "GITHUB_TOKEN", "tok-value-1" },
        .{ "db_password", "hunter2-long" },
        .{ "MIRROR", "https://user:pw@example.org/x" },
        .{ "COPY", "prefix-hunter2-long" },
        .{ "RAW", "\xff" },
        .{ "PLAIN", "ada@example.org via https://example.org/a" },
    });
    const after = try mapOf(a, &.{.{ "GITHUB_TOKEN", "tok-value-2" }});
    var secrets: Secrets = .{};
    try secrets.collect(a, &before);
    try secrets.collect(a, &after);
    const got = try diff(a, &before, &after, &secrets);
    try testing.expectEqual(@as(usize, 6), got.len);
    try expectWithheld(got[0], "COPY");
    try expectWithheld(got[1], "GITHUB_TOKEN");
    try expectWithheld(got[2], "MIRROR");
    try expectChange(got[3], "PLAIN", "ada@example.org via https://example.org/a", null);
    try expectWithheld(got[4], "RAW");
    try expectWithheld(got[5], "db_password");

    var out: std.ArrayList(u8) = .empty;
    try writeJson(&out, a, &.{ .site = got }, 0);
    for ([_][]const u8{ "tok-value", "hunter2", "user:pw" }) |s| {
        try testing.expect(std.mem.indexOf(u8, out.items, s) == null);
    }
    const doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, out.items, .{})).object;
    const first = doc.get("site").?.array.items[0].object;
    try testing.expect(first.get("withheld").?.bool);
    try testing.expect(first.get("before").? == .null);
}

test "embedded JSON and copied secrets stay out of the result" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const secret = "hunter2-long";
    const before = try mapOf(a, &.{
        .{ "GIT_AUTHOR_NAME", "Ada Lovelace" },
        .{ "EBROOTKEYUTILS", "/cvmfs/keyutils" },
        .{ "COMPILER_PASSES", "OFF" },
        .{ "NOTE", "author keyboard compass" },
        .{ "HINT", "not-a-password-here" },
        .{ "DB_PASS", secret },
        .{ "COPY", "prefix-hunter2-long-suffix" },
        .{ "EMBED", "{\"user\":\"x\",\"note\":\"prefix-hunter2-long-suffix\"}" },
        .{ "URLJSON", "{\"mirror\":\"https://user:pw@example.org/x\"}" },
        .{ "WORDY", "{\"note\":\"token inside json\"}" },
    });
    const after = try mapOf(a, &.{
        .{ "GIT_AUTHOR_NAME", "Grace Hopper" },
        .{ "EBROOTKEYUTILS", "/cvmfs/keyutils" },
        .{ "COMPILER_PASSES", "OFF" },
        .{ "NOTE", "still a compass" },
        .{ "DB_PASS", "other-secret-val" },
    });
    var secrets: Secrets = .{};
    try secrets.collect(a, &before);
    try secrets.collect(a, &after);
    const got = try diff(a, &before, &after, &secrets);
    try testing.expectEqual(@as(usize, 8), got.len);
    try expectWithheld(got[0], "COPY");
    try expectWithheld(got[1], "DB_PASS");
    try expectWithheld(got[2], "EMBED");
    try expectChange(got[3], "GIT_AUTHOR_NAME", "Ada Lovelace", "Grace Hopper");
    try expectWithheld(got[4], "HINT");
    try expectChange(got[5], "NOTE", "author keyboard compass", "still a compass");
    try expectWithheld(got[6], "URLJSON");
    try expectWithheld(got[7], "WORDY");

    var out: std.ArrayList(u8) = .empty;
    try writeJson(&out, a, &.{ .site = got }, 0);
    for ([_][]const u8{ secret, "other-secret-val", "user:pw", "token inside", "not-a-password-here" }) |s| {
        try testing.expect(std.mem.indexOf(u8, out.items, s) == null);
    }
    try testing.expect(std.mem.indexOf(u8, out.items, "Ada Lovelace") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "Grace Hopper") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "author keyboard compass") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "/cvmfs/keyutils") == null);
    const doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, out.items, .{})).object;
    try testing.expectEqual(got.len, doc.get("site").?.array.items.len);
    try testing.expectEqual(@as(usize, 0), doc.get("phases").?.array.items.len);
}

test "a snapshot keeps the first entry of a repeated name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const entries = [_][*:0]const u8{ "A=1", "NOEQUALS", "A=2", "B=x=y" };
    const got = try snapshot(a, .{ .entries = &entries });
    try testing.expectEqual(@as(usize, 2), got.count());
    try testing.expectEqualStrings("1", got.get("A").?);
    try testing.expectEqualStrings("x=y", got.get("B").?);
}

test "each phase and command records its own changes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const site: SiteEnv = .{
        .before = try mapOf(a, &.{ .{ "HOME", "/h" }, .{ "LEAK", "1" } }),
        .after = try mapOf(a, &.{ .{ "HOME", "/h" }, .{ "EESSI_USER_INSTALL", "1" } }),
    };
    const phase_env = try mapOf(a, &.{ .{ "HOME", "/h" }, .{ "EASYBUILD_TMPDIR", "/t" } });
    const cmds = [_]plan_mod.Cmd{
        .{ .name = "build:One", .argv = &.{"eb"}, .env = try mapOf(a, &.{ .{ "EASYBUILD_TMPDIR", "/u" }, .{ "API_KEY", "k-123456" } }) },
        .{ .name = "build:Two", .argv = &.{"eb"}, .env = try mapOf(a, &.{.{ "HOME", "/h" }}) },
        .{ .name = "build:Three", .argv = &.{"eb"} },
    };
    const phases = [_]plan_mod.PlanPhase{
        .{ .name = "preflight", .status = "planned" },
        .{ .name = "build", .status = "planned", .env = phase_env, .commands = &cmds },
    };
    const d = try record(a, &site, &site.after, &.{"EESSI_USER_INSTALL"}, &phases);
    try testing.expectEqual(@as(usize, 2), d.site.len);
    try expectChange(d.site[0], "EESSI_USER_INSTALL", null, "1");
    try expectChange(d.site[1], "LEAK", "1", null);
    try testing.expectEqual(@as(usize, 1), d.phases.len);
    const ph = d.phases[0];
    try testing.expectEqualStrings("build", ph.name);
    try testing.expectEqual(@as(usize, 2), ph.changes.len);
    try expectChange(ph.changes[0], "EASYBUILD_TMPDIR", null, "/t");
    try expectChange(ph.changes[1], "EESSI_USER_INSTALL", "1", null);
    try testing.expectEqual(@as(usize, 1), ph.commands.len);
    try testing.expectEqualStrings("build:One", ph.commands[0].name);
    try testing.expectEqual(@as(usize, 2), ph.commands[0].changes.len);
    try expectWithheld(ph.commands[0].changes[0], "API_KEY");
    try expectChange(ph.commands[0].changes[1], "EASYBUILD_TMPDIR", "/t", "/u");

    var out: std.ArrayList(u8) = .empty;
    try writeJson(&out, a, &d, 1);
    try testing.expect(std.mem.indexOf(u8, out.items, "k-123456") == null);
    const doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, out.items, .{})).object;
    const p0 = doc.get("phases").?.array.items[0].object;
    try testing.expectEqual(@as(usize, 1), p0.get("commands").?.array.items.len);
}

test "a name that is not UTF-8 is written as valid JSON" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const before = try mapOf(a, &.{.{ "N\xfe", "1" }});
    const after: EnvMap = .{};
    const secrets: Secrets = .{};
    const got = try diff(a, &before, &after, &secrets);
    try testing.expectEqualStrings("N\xef\xbf\xbd", got[0].name);
}

test "pass, key and auth match whole segments, and ordinary build names stay plain" {
    try testing.expect(!secretName("GIT_AUTHOR_NAME"));
    try testing.expect(!secretName("GIT_AUTHOR_EMAIL"));
    try testing.expect(!secretName("GIT_AUTHOR_DATE"));
    try testing.expect(!secretName("SSH_AUTH_SOCK"));
    try testing.expect(!secretName("ssh_auth_sock"));
    try testing.expect(!secretName("SSH_ASKPASS"));
    try testing.expect(!secretName("GIT_ASKPASS"));
    try testing.expect(!secretName("SUDO_ASKPASS"));
    try testing.expect(secretName("GIT_CONFIG_KEY"));
    try testing.expect(secretName("GIT_CONFIG_KEY_"));
    try testing.expect(!secretName("GIT_CONFIG_KEY_0"));
    try testing.expect(!secretName("git_config_key_12"));
    try testing.expect(!secretName("KEYBOARD"));
    try testing.expect(secretName("GIT_CONFIG_KEY_A"));
    try testing.expect(secretName("API_KEY"));
    try testing.expect(secretName("AWS_ACCESS_KEY_ID"));
    try testing.expect(secretName("AWS_SECRET_ACCESS_KEY"));
    try testing.expect(secretName("PRIVATE_KEY"));
    try testing.expect(secretName("DB_PASS"));
    try testing.expect(secretName("db_password"));
    try testing.expect(secretName("PASSPHRASE"));
    try testing.expect(secretName("AUTH_TOKEN"));
    try testing.expect(secretName("HTTP_AUTHORIZATION"));
    try testing.expect(secretName("DOCKER_AUTH"));
    try testing.expect(secretName("SSLKEYLOGFILE"));
    try testing.expect(secretName("GITHUB_TOKEN"));
    try testing.expect(!secretValue("keyboard"));
    try testing.expect(!secretValue("the author"));
    try testing.expect(!secretValue("/usr/bin/ssh-askpass"));
    try testing.expect(!secretValue("protocol.file.allow"));
    try testing.expect(secretValue("hunter2-password"));
    try testing.expect(secretValue("https://user:pw@example.org/x"));

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rows = [_]struct { []const u8, []const u8, bool }{
        .{ "API_KEY", "k-12345678", true },
        .{ "AUTH_TOKEN", "auth-hidden-1", true },
        .{ "AWS_ACCESS_KEY_ID", "AKIA12345678", true },
        .{ "AWS_SECRET_ACCESS_KEY", "aws-secret-1", true },
        .{ "DB_PASS", "db-secret-1", true },
        .{ "GIT_ASKPASS", "/usr/bin/git-askpass", false },
        .{ "GIT_AUTHOR_EMAIL", "ada@example.org", false },
        .{ "GIT_AUTHOR_NAME", "Ada Lovelace", false },
        .{ "GIT_CONFIG_KEY_0", "protocol.file.allow", false },
        .{ "GIT_CONFIG_VALUE_0", "user", false },
        .{ "HTTP_AUTHORIZATION", "Bearer secret-token", true },
        .{ "KEYBOARD", "us", false },
        .{ "PASSPHRASE", "phrase-secret", true },
        .{ "SSH_ASKPASS", "/usr/bin/ssh-askpass", false },
        .{ "SSH_AUTH_SOCK", "/tmp/agent.sock", false },
        .{ "SSLKEYLOGFILE", "/tmp/keys.log", true },
        .{ "SUDO_ASKPASS", "/usr/bin/sudo-askpass", false },
        .{ "db_password", "hunter2-long", true },
    };
    var pairs: [rows.len][2][]const u8 = undefined;
    for (rows, 0..) |r, i| pairs[i] = .{ r[0], r[1] };
    const before = try mapOf(a, &pairs);
    const after: EnvMap = .{};
    var secrets: Secrets = .{};
    try secrets.collect(a, &before);
    const got = try diff(a, &before, &after, &secrets);
    try testing.expectEqual(rows.len, got.len);
    for (rows, got) |r, c| {
        try testing.expectEqualStrings(r[0], c.name);
        if (r[2]) {
            try expectWithheld(c, r[0]);
        } else {
            try expectChange(c, r[0], r[1], null);
        }
    }
    var out: std.ArrayList(u8) = .empty;
    try writeJson(&out, a, &.{ .site = got }, 0);
    for ([_][]const u8{ "k-12345678", "auth-hidden-1", "AKIA12345678", "aws-secret-1", "db-secret-1", "hunter2-long", "phrase-secret", "Bearer secret-token", "/tmp/keys.log" }) |s| {
        try testing.expect(std.mem.indexOf(u8, out.items, s) == null);
    }
    for ([_][]const u8{ "Ada Lovelace", "protocol.file.allow", "/usr/bin/ssh-askpass", "/tmp/agent.sock" }) |s| {
        try testing.expect(std.mem.indexOf(u8, out.items, s) != null);
    }
}

test "a phase lists the EESSI variables a command drops" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const unset = [_][]const u8{
        "EESSI_CVMFS_INSTALL",
        "EESSI_SITE_INSTALL",
        "EESSI_PROJECT_INSTALL",
        "EESSI_USER_INSTALL",
        "EESSI_ACCELERATOR_INSTALL",
        "EESSI_SOFTWARE_SUBDIR_OVERRIDE",
        "EESSI_ACCELERATOR_TARGET_OVERRIDE",
    };
    var base = try mapOf(a, &.{.{ "HOME", "/h" }});
    for (unset) |n| try base.put(a, n, "inherited");
    const phase_env = try mapOf(a, &.{ .{ "EASYBUILD_TMPDIR", "/t" }, .{ "EESSI_SITE_INSTALL", "1" } });
    const phases = [_]plan_mod.PlanPhase{
        .{ .name = "build", .status = "planned", .env = phase_env },
    };
    const site: SiteEnv = .{ .before = base, .after = base };
    const d = try record(a, &site, &base, &unset, &phases);
    try testing.expectEqual(@as(usize, 0), d.site.len);
    try testing.expectEqual(@as(usize, 1), d.phases.len);
    const changes = d.phases[0].changes;
    try testing.expectEqual(@as(usize, unset.len + 1), changes.len);
    try expectChange(changes[0], "EASYBUILD_TMPDIR", null, "/t");
    try expectChange(changes[1], "EESSI_ACCELERATOR_INSTALL", "inherited", null);
    try expectChange(changes[2], "EESSI_ACCELERATOR_TARGET_OVERRIDE", "inherited", null);
    try expectChange(changes[3], "EESSI_CVMFS_INSTALL", "inherited", null);
    try expectChange(changes[4], "EESSI_PROJECT_INSTALL", "inherited", null);
    try expectChange(changes[5], "EESSI_SITE_INSTALL", "inherited", "1");
    try expectChange(changes[6], "EESSI_SOFTWARE_SUBDIR_OVERRIDE", "inherited", null);
    try expectChange(changes[7], "EESSI_USER_INSTALL", "inherited", null);
    try testing.expect(findName(changes, "HOME") == null);
}

fn findName(changes: []const Change, name: []const u8) ?Change {
    for (changes) |c| if (std.mem.eql(u8, c.name, name)) return c;
    return null;
}

test "compound secret names are withheld and longer ordinary words are not" {
    const plain = [_][]const u8{
        "XAUTHORITY",
        "AUTHOR",
        "GIT_COMMITTER_NAME",
        "SSH_ASKPASS_REQUIRE",
        "EBROOTKEYUTILS",
        "EBVERSIONKEYUTILS",
        "KEYUTILS_CFLAGS",
        "KEYWORD",
        "LESSKEY",
        "MONKEY",
        "COMPILER_PASSES",
        "PASSTHROUGH",
        "BYPASS_PROXY",
        "COMPASS_ROOT",
        "MODULEPATH",
        "CMAKE_PREFIX_PATH",
        "PKG_CONFIG_PATH",
        "",
        "__",
    };
    for (plain) |n| try testing.expect(!secretName(n));

    const hidden = [_][]const u8{
        "KEY",
        "PASS",
        "AUTH",
        "API-KEY",
        "api.key",
        "APIKEY",
        "apiKey",
        "AWSAccessKeyId",
        "DEPLOY_KEY",
        "SIGNING_KEY",
        "EB_PIPELINE__ATTEST__KEY",
        "EB_PIPELINE__CLOSURE__SIGN_KEY",
        "EB_PIPELINE__CLOSURE__LEDGER_KEY",
        "GPGKEY",
        "SSHKEY",
        "KEYTAB",
        "KEYSTORE",
        "DBPASS",
        "SSHPASS",
        "PGPASSFILE",
        "PGPASSWORD",
        "htpasswd",
        "BASIC_AUTH",
        "BasicAuth",
        "DOCKER_AUTH_CONFIG",
        "NPM_CONFIG__AUTH",
        "OAUTH",
        "OAUTH2",
        "AUTHENTICATION",
        "SSH_AUTH_SOCK_KEY",
        "GIT_CONFIG_KEY_0_TOKEN",
    };
    for (hidden) |n| try testing.expect(secretName(n));
}

test "a quote, a space, a slash, a question mark or a hash inside a URL user part still withholds the value" {
    const hidden = [_][]const u8{
        "https://user:ab'cd@host.example/db",
        "https://user:ab\"cd@host.example/db",
        "http://user:p'w@proxy.example:8080",
        "https://user:ab cd@host.example/db",
        "https://user:ab\tcd@host.example/db",
        "https://user:ab\ncd@host.example/db",
        "https://user:ab\rcd@host.example/db",
        "https://user:!$&'()*+,;=%41@host.example/db",
        "https://user:<a>|b^c`d{e}[f]\\g@host.example/db",
        "https://user:ab\xc3\xa9cd@host.example/db",
        "postgresql://user:pa?ss@db.example/app",
        "postgresql://user:pa#ss@db.example/app",
        "postgresql+psycopg2://user:pa/ss@db.example/app",
        "postgresql://user:p@ss@db.example/app",
        "https://example.org/x postgresql://user:pa?ss@later.example/app",
        "https://example.org/a ada@example.org",
        "https://example.org/x https://user:p'w@host.example",
        "{\"mirror\":\"https://user:p'w@host.example/x\"}",
        "https://example.org ada@example.org",
        "https://example.org\tada@example.org",
        "https://example.org\nada@example.org",
        "https://example.org/a'b@c",
        "https://example.org?to=ada@example.org",
        "https://example.org#ada@example.org",
        "https://example.org/ada@example.org",
        "see \"https://github.com/org/repo\" from ada@example.org",
    };
    for (hidden) |v| try testing.expect(secretValue(v));
    const plain = [_][]const u8{
        "ada@example.org",
        "ada@example.org via https://example.org/a",
        "ada@example.org https://example.org/a https://example.org/b",
        "https://example.org/a'b?c#d",
        "https:/user:pw@host.example",
    };
    for (plain) |v| try testing.expect(!secretValue(v));

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const before = try mapOf(a, &.{
        .{ "DATABASE_URL", "https://user:ab'cd@host.example/db" },
        .{ "HTTP_PROXY", "http://user:p\"w@proxy.example:8080" },
        .{ "GAP_URL", "https://example.org ada@example.org" },
        .{ "MULTI", "https://kept.example/x https://user:p'w@second.example/y" },
        .{ "LATER_URL", "https://example.org/x postgresql://user:pa?ss@later.example/app" },
        .{ "PG_QUERY", "postgresql://user:pa?ss@query.example/app" },
        .{ "PG_HASH", "postgresql://user:pa#ss@hash.example/app" },
        .{ "SA_SLASH", "postgresql+psycopg2://user:pa/ss@slash.example/app" },
        .{ "PLAIN", "ada@example.org via https://example.org/a'b" },
    });
    const after = try mapOf(a, &.{.{ "REDIS_URL", "redis://user:r s@host.example:6379" }});
    var secrets: Secrets = .{};
    try secrets.collect(a, &before);
    try secrets.collect(a, &after);
    const got = try diff(a, &before, &after, &secrets);
    try testing.expectEqual(@as(usize, 10), got.len);
    try expectWithheld(got[0], "DATABASE_URL");
    try expectWithheld(got[1], "GAP_URL");
    try expectWithheld(got[2], "HTTP_PROXY");
    try expectWithheld(got[3], "LATER_URL");
    try expectWithheld(got[4], "MULTI");
    try expectWithheld(got[5], "PG_HASH");
    try expectWithheld(got[6], "PG_QUERY");
    try expectChange(got[7], "PLAIN", "ada@example.org via https://example.org/a'b", null);
    try expectWithheld(got[8], "REDIS_URL");
    try expectWithheld(got[9], "SA_SLASH");
    var out: std.ArrayList(u8) = .empty;
    try writeJson(&out, a, &.{ .site = got }, 0);
    for ([_][]const u8{
        "ab'cd",
        "r s",
        "p'w",
        "pa?ss",
        "pa#ss",
        "pa/ss",
        "user:",
        "host.example",
        "proxy.example",
        "query.example",
        "hash.example",
        "slash.example",
        "later.example",
        "example.org ada",
        "kept.example",
        "second.example",
    }) |s| {
        try testing.expect(std.mem.indexOf(u8, out.items, s) == null);
    }
    try testing.expect(std.mem.indexOf(u8, out.items, "ada@example.org via https://example.org/a'b") != null);
}

test "no byte ends a URL user part" {
    const head = "https://user:ab";
    const tail = "cd@host.example/db";
    var buf: [head.len + 1 + tail.len]u8 = undefined;
    @memcpy(buf[0..head.len], head);
    @memcpy(buf[head.len + 1 ..], tail);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for (0..256) |i| {
        const c: u8 = @intCast(i);
        buf[head.len] = c;
        const value = buf[0..];
        try testing.expect(hasUserinfo(value));
        try testing.expect(secretValue(value));
        const before = try mapOf(a, &.{.{ "U", value }});
        const after: EnvMap = .{};
        var secrets: Secrets = .{};
        try secrets.collect(a, &before);
        const got = try diff(a, &before, &after, &secrets);
        try testing.expectEqual(@as(usize, 1), got.len);
        try expectWithheld(got[0], "U");
        var out: std.ArrayList(u8) = .empty;
        try writeJson(&out, a, &.{ .site = got }, 0);
        try testing.expect(std.mem.indexOf(u8, out.items, "host.example") == null);
        try testing.expect(std.mem.indexOf(u8, out.items, "user:ab") == null);
    }
}

test "ghs_, ghu_ and ghr_ mark a value as secret" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][]const u8{ "ghs_example1", "ghu_example2", "ghr_example3", "GHS_EXAMPLE4", "x=ghu_example5" }) |v| {
        try testing.expect(secretValue(v));
        const before = try mapOf(a, &.{.{ "CI_HANDLE", v }});
        const after: EnvMap = .{};
        const secrets: Secrets = .{};
        const got = try diff(a, &before, &after, &secrets);
        try testing.expectEqual(@as(usize, 1), got.len);
        try expectWithheld(got[0], "CI_HANDLE");
    }
    for ([_][]const u8{ "ghs", "ghost_mode", "ghx_example", "/usr/share/gh" }) |v| try testing.expect(!secretValue(v));
}

test "MYSQL_PWD is a secret name and PWD stays plain" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][]const u8{ "MYSQL_PWD", "mysql_pwd", "TEST_MYSQL_PWD" }) |n| try testing.expect(secretName(n));
    for ([_][]const u8{ "PWD", "OLDPWD", "MYSQL_HOME", "EBROOTMYSQL" }) |n| try testing.expect(!secretName(n));
    const before = try mapOf(a, &.{ .{ "MYSQL_PWD", "hunter2-long" }, .{ "COPY", "x-hunter2-long" }, .{ "PWD", "/home/u/work" } });
    const after: EnvMap = .{};
    var secrets: Secrets = .{};
    try secrets.collect(a, &before);
    const got = try diff(a, &before, &after, &secrets);
    try testing.expectEqual(@as(usize, 3), got.len);
    try expectWithheld(got[0], "COPY");
    try expectWithheld(got[1], "MYSQL_PWD");
    try expectChange(got[2], "PWD", "/home/u/work", null);
}

test "a dropped value is withheld exactly when the diff withholds it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var inherited = try mapOf(a, &.{
        .{ "GITHUB_TOKEN", "inherited-hidden-1" },
        .{ "MYSQL_PWD", "pw" },
        .{ "EMPTY_SECRET", "" },
        .{ "HANDLE", "ghs_example1" },
        .{ "MIRROR", "https://user:pw@example.org/x" },
        .{ "RAW", "\xff" },
        .{ "COPY", "x-inherited-hidden-1" },
        .{ "LATER", "x-site-hidden-22" },
        .{ "SHORT", "pw" },
        .{ "PYTHONPATH", "/opt/py" },
        .{ "EMPTY", "" },
    });
    const set = try mapOf(a, &.{.{ "SITE_SECRET", "site-hidden-22" }});
    const secrets = try dropSecrets(a, &inherited, &set);
    const none: EnvMap = .{};
    const got = try diff(a, &inherited, &none, &secrets);
    try testing.expectEqual(inherited.count(), got.len);
    var hidden: usize = 0;
    for (got) |c| {
        const v = inherited.get(c.name).?;
        try testing.expectEqualStrings(if (c.withheld) withheld_text else v, droppedValue(&secrets, c.name, v));
        if (c.withheld) hidden += 1;
    }
    try testing.expectEqual(@as(usize, 8), hidden);
    try testing.expectEqualStrings("/opt/py", droppedValue(&secrets, "PYTHONPATH", "/opt/py"));
    try testing.expectEqualStrings("", droppedValue(&secrets, "EMPTY", ""));
    inherited.deinit(a);
    try testing.expectEqualStrings(withheld_text, droppedValue(&secrets, "COPY", "x-inherited-hidden-1"));
}
