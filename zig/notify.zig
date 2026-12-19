//! `[notify]` webhook: POST `summary.json` after a run, passing the URL via
//! `curl --config -` on stdin and scrubbing secrets from all stderr logs
//! (parity port of `src/notify.rs`).

const std = @import("std");
const zc = @import("zig_common");
const eb = @import("eb_common");
const schema = @import("schema.zig");
const native_exec = @import("native_exec.zig");

const Allocator = std.mem.Allocator;

pub fn checkUrl(url: []const u8) ?[]const u8 {
    const rest = if (std.mem.startsWith(u8, url, "https://"))
        url[8..]
    else if (std.mem.startsWith(u8, url, "http://"))
        url[7..]
    else
        return "must start with http:// or https://";

    for (url) |c| {
        if (std.ascii.isWhitespace(c) or c < 0x20 or c == 0x7f or c == '"' or c == '\\' or c == '{' or c == '}') {
            return "must not hold a space, a quote, a backslash, a brace or a control character";
        }
    }

    const auth = authorityOf(rest);
    if (!std.mem.startsWith(u8, auth, "[")) {
        var colons: usize = 0;
        for (auth) |c| if (c == ':') {
            colons += 1;
        };
        if (colons > 1) return "an IPv6 address must be enclosed in brackets";
    }
    if (hostNameOf(auth).len == 0) {
        return "names no host";
    }
    return null;
}

fn authorityOf(rest: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const auth = rest[0..end];
    if (std.mem.lastIndexOfScalar(u8, auth, '@')) |at| {
        return auth[at + 1 ..];
    }
    return auth;
}

fn hostNameOf(auth: []const u8) []const u8 {
    if (std.mem.startsWith(u8, auth, "[")) {
        const close = std.mem.indexOfScalar(u8, auth[1..], ']') orelse return "";
        return auth[1 .. 1 + close];
    }
    if (std.mem.indexOfScalar(u8, auth, ':')) |colon| {
        return auth[0..colon];
    }
    return auth;
}

pub fn redacted(a: Allocator, url: []const u8) Allocator.Error![]u8 {
    if (std.mem.indexOf(u8, url, "://")) |idx| {
        const scheme = url[0..idx];
        const rest = url[idx + 3 ..];
        return std.fmt.allocPrint(a, "{s}://{s}/...", .{ scheme, authorityOf(rest) });
    }
    return a.dupe(u8, "(webhook)");
}

pub fn scrub(a: Allocator, text: []const u8, url: []const u8) Allocator.Error![]u8 {
    const red = try redacted(a, url);
    var out = try native_exec.replaceAll(a, text, url, red);
    if (std.mem.indexOf(u8, url, "://")) |idx| {
        const rest = url[idx + 3 ..];
        const tail_start = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
        const tail = rest[tail_start..];
        if (tail.len > 1) {
            out = try native_exec.replaceAll(a, out, tail, "/...");
        }
        const before_tail = rest[0..tail_start];
        if (std.mem.lastIndexOfScalar(u8, before_tail, '@')) |at| {
            const user = before_tail[0..at];
            if (user.len > 0) {
                out = try native_exec.replaceAll(a, out, user, "...");
            }
        }
    }
    return out;
}

pub fn send(
    a: Allocator,
    site: *const schema.Site,
    target: []const u8,
    exit_code: i32,
    summary_path: []const u8,
    wrapper: []const []const u8,
    env_map: zc.env.Env,
    envp: zc.proc.Envp,
) void {
    const n = site.notifyOn() orelse return;
    if (std.mem.eql(u8, n.when, "problems") and exit_code == 0) {
        eb.logPrint("INFO [notify] {s}: the run exited 0 and notify.when is problems; nothing sent", .{target});
        return;
    }

    const url: []const u8 = blk: {
        if (n.webhook) |u| break :blk u;
        if (n.webhook_env) |var_name| {
            if (env_map.get(var_name)) |v| {
                if (v.len > 0) break :blk v;
            }
            eb.logPrint("WARN [notify] {s}: {s} is unset or empty; nothing sent", .{ target, var_name });
            return;
        }
        return;
    };

    if (checkUrl(url)) |why| {
        const from = n.webhook_env orelse "notify.webhook";
        eb.logPrint("WARN [notify] {s}: the URL in {s} {s}; nothing sent", .{ target, from, why });
        return;
    }

    const shown = redacted(a, url) catch "(webhook)";
    const name = std.fs.path.basename(summary_path);
    if (post(a, n, url, summary_path, wrapper, env_map, envp) catch "internal error") |err_msg| {
        const scrubbed = scrub(a, err_msg, url) catch err_msg;
        eb.logPrint("WARN [notify] {s}: POST of {s} to {s} failed: {s}", .{ target, name, shown, scrubbed });
    } else {
        eb.logPrint("INFO [notify] {s}: {s} posted to {s}", .{ target, name, shown });
    }
}

fn post(
    a: Allocator,
    n: *const schema.Notify,
    url: []const u8,
    body_path: []const u8,
    wrapper: []const []const u8,
    env_map: zc.env.Env,
    envp: zc.proc.Envp,
) Allocator.Error!?[]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    for (wrapper) |w| try argv.append(a, w);
    try argv.append(a, n.curl);
    try argv.appendSlice(a, &.{
        "-q",
        "--globoff",
        "--proto",
        "=http,https",
        "--proto-redir",
        "=http,https",
        "--silent",
        "--show-error",
        "--fail",
        "--max-time",
        try std.fmt.allocPrint(a, "{d}", .{n.timeout_seconds}),
        "--request",
        "POST",
        "--header",
        "Content-Type: application/json",
        "--header",
        "Expect:",
        "--data-binary",
        try std.fmt.allocPrint(a, "@{s}", .{body_path}),
        "--config",
        "-",
    });

    const program = argv.items[0];
    const resolved = (zc.proc.resolveExecutable(a, program, env_map.get("PATH")) catch |e| {
        return try std.fmt.allocPrint(a, "cannot start {s}: {s}", .{ program, @errorName(e) });
    }) orelse {
        return try std.fmt.allocPrint(a, "cannot start {s}: No such file or directory (os error 2)", .{program});
    };

    var env_b = try zc.env.Builder.fromEnv(a, zc.env.Env.fromEnvp(envp));
    defer env_b.deinit();
    const drop = [_][]const u8{
        "CURL_HOME", "http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY",
        "all_proxy", "ALL_PROXY",  "no_proxy",    "NO_PROXY",
    };
    for (drop) |name| env_b.unset(name);
    const child_env = env_b.envp() catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try std.fmt.allocPrint(a, "cannot start {s}: {s}", .{ program, @errorName(e) }),
    };

    const stdin_cfg = try std.fmt.allocPrint(a, "url = \"{s}\"\n", .{url});
    const out = zc.proc.run(a, resolved, argv.items, child_env, .{
        .stdin = stdin_cfg,
        .stdout_limit = 64 * 1024,
        .stderr_limit = 256 * 1024,
        .timeout_ms = null,
        .exec_error = true,
    }) catch |e| {
        const detail = if (zc.sys.asError(e)) |se| try eb.formatOsError(a, se) else @errorName(e);
        return try std.fmt.allocPrint(a, "cannot start {s}: {s}", .{ program, detail });
    };

    if (out.term == .exited and out.term.exited == 0) return null;

    const err_trimmed = std.mem.trim(u8, out.stderr, " \t\r\n");
    const code_str = switch (out.term) {
        .exited => |c| try std.fmt.allocPrint(a, "{d}", .{c}),
        .signaled => try a.dupe(u8, "on a signal"),
    };
    if (err_trimmed.len == 0) {
        return try std.fmt.allocPrint(a, "curl exited {s}", .{code_str});
    }
    return try std.fmt.allocPrint(a, "curl exited {s}: {s}", .{ code_str, err_trimmed });
}

test "redacted and scrub hide credentials and path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const u = "https://bot:pw@hooks.example.org:8443/p/s3cr3t?t=1";
    try std.testing.expectEqualStrings("https://hooks.example.org:8443/...", try redacted(a, u));
    const s = try scrub(a, "error at https://bot:pw@hooks.example.org:8443/p/s3cr3t?t=1 or /p/s3cr3t?t=1 by bot:pw", u);
    try std.testing.expect(std.mem.indexOf(u8, s, "s3cr3t") == null);
    try std.testing.expect(std.mem.indexOf(u8, s, "pw") == null);
    try std.testing.expect(checkUrl("https://hooks.example.org/x?y=1") == null);
    try std.testing.expect(checkUrl("ftp://hooks.example.org/x") != null);
}
