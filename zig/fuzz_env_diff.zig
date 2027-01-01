//! Fuzz tests for the environment changes of run --env-diff and for the
//! values run prints when [environment] drops a variable.
const std = @import("std");
const testing = std.testing;
const Smith = testing.Smith;
const corpus = @import("fuzz_corpus.zig");
const resolve = @import("resolve.zig");
const plan_mod = @import("plan.zig");
const env_diff = @import("env_diff.zig");

const max_input = 4096;
const marker = "zq9-withheld-value-zq9";
const payloads = [_][]const u8{
    "https://user:ab'cd@host.example/db",
    "http://user:p\"w@proxy.example:8080",
    "https://user:ab cd@host.example/db",
    "https://example.org ada@example.org",
    "https://user:!$&'()*+,;=%41@sub.example/db",
    "postgresql://user:pa?ss@query.example/app",
    "postgresql://user:pa#ss@hash.example/app",
    "postgresql+psycopg2://user:pa/ss@slash.example/app",
};

const seeds = [_][]const u8{
    corpus.entry(&.{"HOME=/home/u\nMODULEPATH=/old\nGITHUB_TOKEN=abc\n\nHOME=/home/u\nMODULEPATH=/new\nTZ=UTC"}),
    corpus.entry(&.{"A=1\nB=https://user:pw@example.org/x\nC=\xff\n\nA=2\nD=plain"}),
    corpus.entry(&.{"\xfe=1\nEMPTY=\n\n\xfe=2\nEMPTY="}),
    corpus.entry(&.{"PATH=/bin\n\nPATH=/bin"}),
    corpus.entry(&.{"DATABASE_URL=https://user:ab'cd@host.example/db\nHTTP_PROXY=http://user:p\"w@proxy.example:8080\n\nDATABASE_URL=https://user:ab cd@host.example/db\nPLAIN=https://example.org/a'b@c"}),
    corpus.entry(&.{"GAP_URL=https://example.org ada@example.org\nTAB_URL=https://user:ab\tcd@host.example/db\nSUB_URL=https://user:!$&'()*+,;=%41@sub.example/db\n\nGAP_URL=https://example.org/a ada@example.org\nPLAIN=https://example.org/a'b@c"}),
    corpus.entry(&.{"GIT_AUTHOR_NAME=Ada\nSSH_AUTH_SOCK=/tmp/a.sock\nSSH_ASKPASS=/usr/bin/ssh-askpass\nGIT_CONFIG_KEY_0=protocol.file.allow\nAPI_KEY=k-12345678\n\nGIT_AUTHOR_NAME=Grace\nSSH_AUTH_SOCK=/tmp/b.sock\nKEYBOARD=us"}),
    corpus.entry(&.{"GIT_AUTHOR_NAME=Ada\nEBROOTKEYUTILS=/cvmfs/keyutils\nLLVM_ENABLE_NEW_PASS_MANAGER=OFF\nAPI_KEY=sk-live-abcdefgh\n\nGIT_AUTHOR_NAME=Grace\nEBROOTKEYUTILS=/opt/keyutils\nLLVM_ENABLE_NEW_PASS_MANAGER=ON"}),
    corpus.entry(&.{"GIT_AUTHOR_NAME=Ada\nGIT_ASKPASS=/usr/bin/ssh-askpass\nGIT_CONFIG_KEY_0=user.name\nSSH_AUTH_SOCK=/tmp/ssh.sock\nSSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt\nAPI_KEY=k-12345678\nDB_PASS=hunter2-long\n\nGIT_AUTHOR_NAME=Nadya\nGIT_CONFIG_KEY_0=user.email\nAPI_KEY=k-87654321\nDB_PASS=hunter2-next"}),
    corpus.entry(&.{"GIT_AUTHOR_NAME=Ada\nSSH_AUTH_SOCK=/tmp/a.sock\nEBROOTKEYUTILS=/opt/keyutils\nAPI_KEY=k-12345678\n\nGIT_AUTHOR_NAME=Ada Lovelace\nGIT_ASKPASS=/usr/bin/askpass\nGIT_CONFIG_KEY_0=safe.directory"}),
    corpus.entry(&.{"PG_QUERY=postgresql://user:pa?ss@query.example/app\nPG_HASH=postgresql://user:pa#ss@hash.example/app\n\nSA_SLASH=postgresql+psycopg2://user:pa/ss@slash.example/app\nPLAIN=ada@example.org via https://example.org/a"}),
};

fn parse(a: std.mem.Allocator, text: []const u8) !resolve.EnvMap {
    var m: resolve.EnvMap = .{};
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const eq = std.mem.findScalar(u8, line, '=') orelse continue;
        try m.put(a, line[0..eq], line[eq + 1 ..]);
    }
    return m;
}

fn changed(before: *const resolve.EnvMap, after: *const resolve.EnvMap) usize {
    var n: usize = 0;
    var bi = before.map.iterator();
    while (bi.next()) |e| {
        const v = after.get(e.key_ptr.*) orelse {
            n += 1;
            continue;
        };
        if (!std.mem.eql(u8, v, e.value_ptr.*)) n += 1;
    }
    var ai = after.map.iterator();
    while (ai.next()) |e| {
        if (before.get(e.key_ptr.*) == null) n += 1;
    }
    return n;
}

fn schemeChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '+';
}

/// True when `prefix` ends with the SQLAlchemy scheme class `[\w+]`.
fn schemeBefore(prefix: []const u8) bool {
    if (prefix.len == 0) return false;
    var i: usize = prefix.len;
    while (i > 0) {
        if (!schemeChar(prefix[i - 1])) break;
        i -= 1;
    }
    return i < prefix.len;
}

/// True when libpq's scan after `://` reads a non-empty password.
/// The scan stops at `@` or `/`, so `?` and `#` stay inside the password.
fn libpqFindsPassword(value: []const u8) bool {
    var rest = value;
    while (std.mem.indexOf(u8, rest, "://")) |at| {
        const auth = rest[at + 3 ..];
        var i: usize = 0;
        var found_at = false;
        while (i < auth.len) : (i += 1) {
            if (auth[i] == '@') {
                found_at = true;
                break;
            }
            if (auth[i] == '/') break;
        }
        if (found_at) {
            const creds = auth[0..i];
            if (std.mem.findScalar(u8, creds, ':')) |colon| {
                if (colon + 1 < creds.len) return true;
            }
        }
        if (auth.len == 0) break;
        rest = auth;
    }
    return false;
}

/// True when the SQLAlchemy URL pattern reads a non-empty password.
/// The password runs from the colon after the user name to `@`, and `/`, `?` and `#` stay inside it.
fn sqlalchemyFindsPassword(value: []const u8) bool {
    var rest = value;
    while (std.mem.indexOf(u8, rest, "://")) |at| {
        const auth = rest[at + 3 ..];
        if (schemeBefore(rest[0..at])) {
            var i: usize = 0;
            while (i < auth.len and auth[i] != ':' and auth[i] != '/') : (i += 1) {}
            if (i < auth.len and auth[i] == ':') {
                const end = std.mem.findScalar(u8, auth[i + 1 ..], '@') orelse 0;
                if (end > 0) return true;
            }
        }
        if (auth.len == 0) break;
        rest = auth;
    }
    return false;
}

/// A kept value holds no libpq password, no SQLAlchemy password, and none of the fixed payloads.
fn keptValueOk(value: []const u8) !void {
    try testing.expect(!libpqFindsPassword(value));
    try testing.expect(!sqlalchemyFindsPassword(value));
    try testing.expect(std.mem.indexOf(u8, value, marker) == null);
    for (payloads) |p| try testing.expect(std.mem.indexOf(u8, value, p) == null);
}

fn checkChanges(changes: []const env_diff.Change, before: *const resolve.EnvMap, after: *const resolve.EnvMap) !void {
    try testing.expectEqual(changed(before, after), changes.len);
    for (changes) |c| {
        try testing.expect(std.unicode.utf8ValidateSlice(c.name));
        if (env_diff.secretName(c.name)) try testing.expect(c.withheld);
        if (c.withheld) {
            try testing.expect(c.before == null and c.after == null);
            continue;
        }
        try testing.expect(c.before != null or c.after != null);
        if (c.before) |b| {
            try keptValueOk(b);
            if (c.after) |v| try testing.expect(!std.mem.eql(u8, b, v));
        }
        if (c.after) |v| try keptValueOk(v);
    }
}

fn fuzzEnvDiff(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const n = smith.slice(&buf);
    const raw = buf[0..n];
    const cut = std.mem.indexOf(u8, raw, "\n\n") orelse n / 2;
    const left = raw[0..cut];
    const right = raw[@min(n, cut + 2)..];

    var site: env_diff.SiteEnv = .{ .before = try parse(a, left), .after = try parse(a, right) };
    try site.before.put(a, "FUZZ_API_TOKEN", marker);
    const phase_env = try parse(a, left);
    var cmd_env = try parse(a, right);
    try cmd_env.put(a, "FUZZ_PASSWORD", marker);
    const cmds = [_]plan_mod.Cmd{.{ .name = "build:Fuzz", .argv = &.{"eb"}, .env = cmd_env }};
    const phases = [_]plan_mod.PlanPhase{.{ .name = "build", .status = "planned", .env = phase_env, .commands = &cmds }};
    const unset = [_][]const u8{ "HOME", "PATH" };

    const d = try env_diff.record(a, &site, &site.after, &unset, &phases);
    try checkChanges(d.site, &site.before, &site.after);
    try testing.expectEqual(@as(usize, if (phase_env.count() == 0) 0 else 1), d.phases.len);
    for (d.phases) |ph| {
        const applied = try env_diff.overlay(a, &site.after, &unset, &phase_env);
        try checkChanges(ph.changes, &site.after, &applied);
        const cmd_applied = try env_diff.overlay(a, &applied, &.{}, &cmd_env);
        const want = changed(&applied, &cmd_applied);
        try testing.expectEqual(@as(usize, if (want == 0) 0 else 1), ph.commands.len);
        for (ph.commands) |c| try checkChanges(c.changes, &applied, &cmd_applied);
    }

    var out: std.ArrayList(u8) = .empty;
    try env_diff.writeJson(&out, a, &d, 1);
    if (std.mem.indexOf(u8, raw, marker) == null) try testing.expect(std.mem.indexOf(u8, out.items, marker) == null);
    const doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, out.items, .{})).object;
    try testing.expectEqual(d.site.len, doc.get("site").?.array.items.len);
    try testing.expectEqual(d.phases.len, doc.get("phases").?.array.items.len);
}

test "fuzz the environment changes of run --env-diff" {
    try testing.fuzz({}, fuzzEnvDiff, .{ .corpus = &seeds });
}

test "libpq and SQLAlchemy password readings stay outside the value under test" {
    const slash = "postgresql+psycopg2://user:pa/ss@slash.example/app";
    try testing.expect(!libpqFindsPassword(slash));
    try testing.expect(sqlalchemyFindsPassword(slash));
    try testing.expect(libpqFindsPassword("postgresql://user:pa?ss@query.example/app"));
    try testing.expect(libpqFindsPassword("postgresql://user:pa#ss@hash.example/app"));
    try testing.expect(sqlalchemyFindsPassword("postgresql://user:pa?ss@query.example/app"));
    try testing.expect(sqlalchemyFindsPassword("postgresql://user:pa#ss@hash.example/app"));
    const leaks = [_][]const u8{
        "postgresql://user:pa?ss@query.example/app",
        "postgresql://user:pa#ss@hash.example/app",
        slash,
        "https://example.org/x postgresql://user:pa?ss@db.example/app",
        "prefix postgresql://user:pa?ss@host/db",
        "postgresql://user:p@ss@db.example/app",
        "postgresql://app:s3cr?tpw@db.example/app",
        "postgresql://app:s3cr#tpw@db.example/app",
        "postgresql+psycopg2://app:s3cr/tpw@db.example/app",
        "https://user:ab cd@host.example/db",
        "http://user:p\"w@proxy.example:8080",
        "https://user:!$&'()*+,;=%41@sub.example/db",
    };
    for (leaks) |v| try testing.expect(libpqFindsPassword(v) or sqlalchemyFindsPassword(v));
    const plain = [_][]const u8{
        "ada@example.org",
        "ada@example.org via https://example.org/a",
        "ada@example.org https://example.org/a https://example.org/b",
        "https://example.org/a'b?c#d",
        "https:/user:pw@host.example",
        "https://example.org/ada@example.org",
        "https://example.org?to=ada@example.org",
        "https://example.org#ada@example.org",
        "https://example.org/a ada@example.org",
        "https://example.org/a https://example.org/b",
        "user:s3cret@tcp(host)",
        "postgresql://app:@db.example/app",
        "postgresql://app@db.example/app",
        "https://user@host.example/db",
        "",
    };
    for (plain) |v| {
        try testing.expect(!libpqFindsPassword(v));
        try testing.expect(!sqlalchemyFindsPassword(v));
    }
}

const drop_seeds = [_][]const u8{
    corpus.entry(&.{"PYTHONPATH=/opt/py\nGITHUB_TOKEN=abc\nEMPTY=\n"}),
    corpus.entry(&.{"MYSQL_PWD=hunter2-long\nCOPY=x-hunter2-long\nPWD=/home/u/work\nOLDPWD=/tmp"}),
    corpus.entry(&.{"A=ghs_example1\nB=ghu_example2\nC=ghr_example3\nD=GHS_EXAMPLE4\nE=ghost_mode"}),
    corpus.entry(&.{"DB=postgresql://user:pa?ss@query.example/app\nRAW=\xff\n\xfe=1"}),
    corpus.entry(&.{"GIT_AUTHOR_NAME=Ada\nSSH_AUTH_SOCK=/tmp/a.sock\nAPI_KEY=k-12345678\nNOTE=k-12345678"}),
};

const github_prefixes = [_][]const u8{ "ghs_", "ghu_", "ghr_" };

/// True when a name or a value is one that the drop warning must withhold.
fn mustWithhold(name: []const u8, value: []const u8) bool {
    if (std.ascii.findIgnoreCase(name, "mysql_pwd") != null) return true;
    if (std.ascii.findIgnoreCase(name, "token") != null) return true;
    for (github_prefixes) |p| {
        if (std.ascii.findIgnoreCase(value, p) != null) return true;
    }
    return false;
}

fn fuzzDropped(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const n = smith.slice(&buf);
    const raw = buf[0..n];

    var env = try parse(a, raw);
    try env.put(a, "FUZZ_API_TOKEN", marker);
    try env.put(a, "FUZZ_COPY", "copy-" ++ marker);
    const none: resolve.EnvMap = .{};
    const secrets = try env_diff.dropSecrets(a, &env, &none);
    const changes = try env_diff.diff(a, &env, &none, &secrets);
    const names = try env.sortedKeys(a);
    try testing.expectEqual(names.len, changes.len);
    for (names, changes) |name, c| {
        const value = env.get(name).?;
        const shown = env_diff.droppedValue(&secrets, name, value);
        if (mustWithhold(name, value)) try testing.expect(c.withheld);
        if (c.withheld) {
            try testing.expectEqualStrings(env_diff.withheld_text, shown);
            continue;
        }
        try testing.expectEqualStrings(value, shown);
        try keptValueOk(shown);
    }
}

test "fuzz the values printed for dropped variables" {
    try testing.fuzz({}, fuzzDropped, .{ .corpus = &drop_seeds });
}
