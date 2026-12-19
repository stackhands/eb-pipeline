//! `exec force-flags`: the lines of a build list that force a reinstall, the
//! commit that put each flag there, and a reminder to its author.
//!
//! A forced line rebuilds its module on every run, so a flag left behind
//! after the install it was meant for replaces a working module each time.
//! Port of `src/force_flags.rs`. git and sendmail are exec'd directly.

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");
const list_mod = @import("list");

const Allocator = std.mem.Allocator;
const fsx = zc.fsx;
const sys = zc.sys;

/// The words that make EasyBuild reinstall a module it already has.
const force_words = [_][]const u8{ "-f", "--force", "-force" };

/// A list line that forces a reinstall.
pub const Forced = struct {
    /// The line's number in the list, counted from 1.
    line: usize,
    /// The line, trimmed.
    text: []u8,
};

pub const Blame = struct {
    commit: []u8,
    email: []u8,

    pub fn deinit(self: *Blame, gpa: Allocator) void {
        gpa.free(self.commit);
        gpa.free(self.email);
        self.commit = &.{};
        self.email = &.{};
    }
};

fn freeForced(gpa: Allocator, rows: []Forced) void {
    for (rows) |*r| gpa.free(r.text);
    gpa.free(rows);
}

fn isForce(word: []const u8) bool {
    for (force_words) |w| if (std.mem.eql(u8, word, w)) return true;
    return false;
}

fn splitWhitespace(gpa: Allocator, s: []const u8) Allocator.Error![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |w| gpa.free(w);
        out.deinit(gpa);
    }
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + len, s.len);
        const cp: u21 = if (len == end - i) (std.unicode.utf8Decode(s[i..end]) catch s[i]) else s[i];
        if (list_mod.isUnicodeWhitespace(cp)) {
            i = end;
            continue;
        }
        const start = i;
        i = end;
        while (i < s.len) {
            const nlen = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            const nend = @min(i + nlen, s.len);
            const ncp: u21 = if (nlen == nend - i) (std.unicode.utf8Decode(s[i..nend]) catch s[i]) else s[i];
            if (list_mod.isUnicodeWhitespace(ncp)) break;
            i = nend;
        }
        try out.append(gpa, try gpa.dupe(u8, s[start..i]));
    }
    return try out.toOwnedSlice(gpa);
}

/// Every line of `text` that holds a force flag among its words. Blank lines
/// and comments are skipped as the list parser skips them. A line the parser
/// cannot split is split at blanks, so a quoting mistake cannot hide a flag.
pub fn forced(gpa: Allocator, text_in: []const u8) Allocator.Error![]Forced {
    const text = if (std.mem.startsWith(u8, text_in, "\xef\xbb\xbf")) text_in[3..] else text_in;
    var out: std.ArrayList(Forced) = .empty;
    errdefer {
        for (out.items) |*r| gpa.free(r.text);
        out.deinit(gpa);
    }
    var i: usize = 0;
    var line_no: usize = 0;
    while (i < text.len or (line_no == 0 and text.len == 0)) {
        if (text.len == 0) break;
        const nl = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
        var line = text[i..nl];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        line_no += 1;
        i = if (nl < text.len) nl + 1 else text.len;
        const t = list_mod.trimUnicode(line);
        if (t.len == 0 or t[0] == '#') {
            if (i >= text.len) break;
            continue;
        }
        const words = switch (try list_mod.splitArgs(gpa, t)) {
            .ok => |w| w,
            .err => |e| blk: {
                gpa.free(e);
                break :blk try splitWhitespace(gpa, t);
            },
        };
        defer {
            for (words) |w| gpa.free(w);
            gpa.free(words);
        }
        var hit = false;
        if (words.len > 1) {
            for (words[1..]) |w| if (isForce(w)) {
                hit = true;
                break;
            };
        }
        if (hit) try out.append(gpa, .{ .line = line_no, .text = try gpa.dupe(u8, t) });
        if (i >= text.len) break;
    }
    return try out.toOwnedSlice(gpa);
}

fn nextRustLine(text: []const u8, i: *usize) ?[]const u8 {
    if (i.* > text.len or (i.* == text.len)) return null;
    const start = i.*;
    if (start == text.len) return null;
    const nl = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
    var end = nl;
    if (end > start and text[end - 1] == '\r') end -= 1;
    i.* = if (nl < text.len) nl + 1 else text.len;
    return text[start..end];
}

/// The first record of porcelain blame output.
pub fn parseBlame(gpa: Allocator, out: []const u8) Allocator.Error!?Blame {
    var i: usize = 0;
    const first = nextRustLine(out, &i) orelse return null;
    const commit = blk: {
        var end: usize = 0;
        while (end < first.len) {
            const len = std.unicode.utf8ByteSequenceLength(first[end]) catch break;
            const nend = @min(end + len, first.len);
            const cp: u21 = if (len == nend - end) (std.unicode.utf8Decode(first[end..nend]) catch break) else break;
            if (list_mod.isUnicodeWhitespace(cp)) break;
            end = nend;
        }
        break :blk first[0..end];
    };
    if (commit.len < 40) return null;
    for (commit) |b| if (!std.ascii.isHex(b)) return null;
    var email: ?[]const u8 = null;
    while (nextRustLine(out, &i)) |l| {
        if (l.len > 0 and l[0] == '\t') break;
        if (std.mem.startsWith(u8, l, "author-mail ")) email = l["author-mail ".len..];
    }
    const raw = email orelse return null;
    var trimmed = list_mod.trimUnicode(raw);
    while (trimmed.len > 0 and trimmed[0] == '<') trimmed = trimmed[1..];
    while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '>') trimmed = trimmed[0 .. trimmed.len - 1];
    return .{
        .commit = try gpa.dupe(u8, commit),
        .email = try gpa.dupe(u8, trimmed),
    };
}

/// Whether `email` is a plain mailbox: no blank, no leading dash, nothing a
/// mail program could read as an option, a header or a second recipient.
pub fn plainMailbox(email: []const u8) bool {
    const at = std.mem.indexOfScalar(u8, email, '@') orelse return false;
    const local = email[0..at];
    const domain = email[at + 1 ..];
    if (local.len == 0 or email[0] == '-') return false;
    for (local) |b| {
        if (!(std.ascii.isAlphanumeric(b) or b == '.' or b == '_' or b == '%' or b == '+' or b == '-')) return false;
    }
    var labels: usize = 0;
    var start: usize = 0;
    while (start <= domain.len) {
        const dot = std.mem.indexOfScalarPos(u8, domain, start, '.') orelse domain.len;
        const label = domain[start..dot];
        if (label.len == 0) return false;
        for (label) |b| if (!(std.ascii.isAlphanumeric(b) or b == '-')) return false;
        labels += 1;
        if (dot == domain.len) break;
        start = dot + 1;
    }
    return labels >= 2;
}

/// The reminder sent to the author of a forced line.
pub fn message(gpa: Allocator, to: []const u8, blame: *const Blame, f: *const Forced) Allocator.Error![]u8 {
    return std.fmt.allocPrint(gpa,
        \\To: {s}
        \\Subject: Jenkins, warning
        \\
        \\Hi there!
        \\
        \\I see that you have added a "force" flag to the build list. Please, do not forget to remove it after the installation is finished. Otherwise I may accidentally break the software stack.
        \\
        \\Here is some info I extracted from git:
        \\Commit: {s}
        \\Email:  {s}
        \\Line:   {s}
        \\
        \\Yours sincerely,
        \\Jenkins
        \\
    , .{ to, blame.commit, to, f.text });
}

fn signalName(sig: u32) []const u8 {
    return switch (sig) {
        1 => "SIGHUP",
        2 => "SIGINT",
        3 => "SIGQUIT",
        4 => "SIGILL",
        5 => "SIGTRAP",
        6 => "SIGABRT",
        7 => "SIGBUS",
        8 => "SIGFPE",
        9 => "SIGKILL",
        10 => "SIGUSR1",
        11 => "SIGSEGV",
        12 => "SIGUSR2",
        13 => "SIGPIPE",
        14 => "SIGALRM",
        15 => "SIGTERM",
        16 => "SIGSTKFLT",
        17 => "SIGCHLD",
        18 => "SIGCONT",
        19 => "SIGSTOP",
        20 => "SIGTSTP",
        21 => "SIGTTIN",
        22 => "SIGTTOU",
        23 => "SIGURG",
        24 => "SIGXCPU",
        25 => "SIGXFSZ",
        26 => "SIGVTALRM",
        27 => "SIGPROF",
        28 => "SIGWINCH",
        29 => "SIGIO",
        30 => "SIGPWR",
        31 => "SIGSYS",
        else => "",
    };
}

fn statusText(gpa: Allocator, term: zc.proc.Term) Allocator.Error![]u8 {
    return switch (term) {
        .exited => |c| std.fmt.allocPrint(gpa, "exit status: {d}", .{c}),
        .signaled => |s| blk: {
            const name = signalName(s);
            if (name.len == 0) break :blk std.fmt.allocPrint(gpa, "signal: {d}", .{s});
            break :blk std.fmt.allocPrint(gpa, "signal: {d} ({s})", .{ s, name });
        },
    };
}

fn lossyTrim(gpa: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return gpa.dupe(u8, list_mod.trimUnicode(bytes));
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (bytes) |b| {
        if (b < 0x80) try out.append(gpa, b) else try out.appendSlice(gpa, "\xef\xbf\xbd");
    }
    const owned = try out.toOwnedSlice(gpa);
    const trimmed = list_mod.trimUnicode(owned);
    if (trimmed.len == owned.len and trimmed.ptr == owned.ptr) return owned;
    const copy = try gpa.dupe(u8, trimmed);
    gpa.free(owned);
    return copy;
}

const Resolved = struct { path: []const u8, owned: ?[]u8 };

fn resolveExe(gpa: Allocator, exe: []const u8, envp: zc.proc.Envp) Allocator.Error!?Resolved {
    if (exe.len > 0 and exe[0] == '/') return .{ .path = exe, .owned = null };
    const env = zc.env.Env.fromEnvp(envp);
    const found = try zc.proc.resolveExecutable(gpa, exe, env.get("PATH"));
    return if (found) |p| .{ .path = p, .owned = p } else null;
}

fn runAbs(
    gpa: Allocator,
    exe: []const u8,
    argv: []const []const u8,
    envp: zc.proc.Envp,
    opts: zc.proc.Options,
) (Allocator.Error)!union(enum) { ok: zc.proc.Result, err: []u8 } {
    const resolved = (try resolveExe(gpa, exe, envp)) orelse {
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot run {s}: No such file or directory (os error 2)", .{exe}) };
    };
    defer if (resolved.owned) |p| gpa.free(p);
    const ran = zc.proc.run(gpa, resolved.path, argv, envp, opts) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        const detail = if (sys.asError(e)) |se| try eb.formatOsError(gpa, se) else try gpa.dupe(u8, @errorName(e));
        defer gpa.free(detail);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot run {s}: {s}", .{ exe, detail }) };
    };
    return .{ .ok = ran };
}

fn gitBlameEnv(gpa: Allocator, base: zc.proc.Envp) (Allocator.Error || error{InvalidArgument})!zc.env.Builder {
    var b = try zc.env.Builder.fromEnv(gpa, zc.env.Env.fromEnvp(base));
    errdefer b.deinit();
    try b.set("GIT_CONFIG_NOSYSTEM", "1");
    try b.set("GIT_CONFIG_GLOBAL", "/dev/null");
    try b.set("GIT_TERMINAL_PROMPT", "0");
    try b.set("LC_ALL", "C");
    try b.set("GIT_NO_REPLACE_OBJECTS", "1");
    const drop = [_][]const u8{
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_INDEX_FILE",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_CONFIG_COUNT",
        "GIT_CONFIG_PARAMETERS",
        "GIT_CONFIG_SYSTEM",
        "GIT_NAMESPACE",
        "GIT_REPLACE_REF_BASE",
    };
    for (drop) |n| b.unset(n);
    return b;
}

fn blameOne(gpa: Allocator, git: []const u8, repo: []const u8, list_path: []const u8, line: usize, envp: zc.proc.Envp) (Allocator.Error)!union(enum) { ok: Blame, err: []u8 } {
    const range = try std.fmt.allocPrint(gpa, "{d},{d}", .{ line, line });
    defer gpa.free(range);
    // `--no-replace-objects` is a git global option and must precede `blame`.
    // This git's blame has no `--no-mailmap`; an empty mailmap file plus the
    // cleared git config is what stops a mailmap from rewriting the author.
    const argv = [_][]const u8{ git, "--no-replace-objects", "-C", repo, "-c", "mailmap.file=/dev/null", "blame", "--porcelain", "-L", range, "--", list_path };
    var env_b = gitBlameEnv(gpa, envp) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .err = try gpa.dupe(u8, "cannot build a git environment") },
    };
    defer env_b.deinit();
    const child_env = env_b.envp() catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .err = try gpa.dupe(u8, "cannot build a git environment") },
    };
    const ran = switch (try runAbs(gpa, git, &argv, child_env, .{
        .stdin = null,
        .stdout_limit = 1 << 20,
        .stderr_limit = 1 << 20,
        .timeout_ms = null,
        .new_session = true,
        .exec_error = true,
    })) {
        .err => |e| return .{ .err = e },
        .ok => |r| r,
    };
    defer ran.deinit(gpa);
    switch (ran.term) {
        .exited => |c| if (c != 0) {
            const st = try statusText(gpa, ran.term);
            defer gpa.free(st);
            const err_txt = try lossyTrim(gpa, ran.stderr);
            defer gpa.free(err_txt);
            return .{ .err = try std.fmt.allocPrint(gpa, "git blame: {s}: {s}", .{ st, err_txt }) };
        },
        .signaled => {
            const st = try statusText(gpa, ran.term);
            defer gpa.free(st);
            const err_txt = try lossyTrim(gpa, ran.stderr);
            defer gpa.free(err_txt);
            return .{ .err = try std.fmt.allocPrint(gpa, "git blame: {s}: {s}", .{ st, err_txt }) };
        },
    }
    if (!std.unicode.utf8ValidateSlice(ran.stdout)) {
        return .{ .err = try gpa.dupe(u8, "git blame: no commit and author in its output") };
    }
    return if (try parseBlame(gpa, ran.stdout)) |b|
        .{ .ok = b }
    else
        .{ .err = try gpa.dupe(u8, "git blame: no commit and author in its output") };
}

fn sendMail(gpa: Allocator, sendmail: []const u8, to: []const u8, text: []const u8, envp: zc.proc.Envp) (Allocator.Error)!?[]u8 {
    const argv = [_][]const u8{ sendmail, "-oi", "--", to };
    const devnull = sys.openat(fsx.cwd, "/dev/null", .{ .ACCMODE = .WRONLY }, 0) catch |e| {
        const detail = try eb.formatOsError(gpa, e);
        defer gpa.free(detail);
        return try std.fmt.allocPrint(gpa, "cannot run {s}: {s}", .{ sendmail, detail });
    };
    defer sys.close(devnull);
    const ran = switch (try runAbs(gpa, sendmail, &argv, envp, .{
        .stdin = text,
        .stdout_fd = devnull,
        .stderr_fd = 2,
        .timeout_ms = null,
        .new_session = true,
        .exec_error = true,
    })) {
        .err => |e| return e,
        .ok => |r| r,
    };
    defer ran.deinit(gpa);
    switch (ran.term) {
        .exited => |c| if (c != 0) {
            const st = try statusText(gpa, ran.term);
            defer gpa.free(st);
            return try std.fmt.allocPrint(gpa, "{s}: {s}", .{ sendmail, st });
        },
        .signaled => {
            const st = try statusText(gpa, ran.term);
            defer gpa.free(st);
            return try std.fmt.allocPrint(gpa, "{s}: {s}", .{ sendmail, st });
        },
    }
    return null;
}

fn readList(gpa: Allocator, path: []const u8) (Allocator.Error)!union(enum) { ok: []u8, err: []u8 } {
    const body = eb.readTextFile(gpa, path, 1 << 32) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidUtf8 => return .{ .err = try gpa.dupe(u8, "stream did not contain valid UTF-8") },
        error.StreamTooLong => return .{ .err = try gpa.dupe(u8, "stream too long") },
        else => return .{ .err = try eb.formatOsError(gpa, e) },
    };
    return .{ .ok = body };
}

fn stdoutLine(gpa: Allocator, comptime fmt: []const u8, args: anytype) void {
    const s = std.fmt.allocPrint(gpa, fmt ++ "\n", args) catch return;
    defer gpa.free(s);
    const err = eb.writeStdoutRaw(gpa, s) catch null;
    if (err) |m| gpa.free(m);
}

fn allZero(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (c != '0') return false;
    return true;
}

/// `exec force-flags`. Status 0 when no line is forced or every forced line's
/// author was reminded (or no reminder was asked for), 1 when a reminder could
/// not be sent or the list cannot be read, 2 when a program is not named by
/// its absolute path.
pub fn main(
    gpa: Allocator,
    git: []const u8,
    sendmail: ?[]const u8,
    repo: []const u8,
    list_path: []const u8,
    envp: zc.proc.Envp,
) i32 {
    return run(gpa, git, sendmail, repo, list_path, envp) catch eb.Exit.failed;
}

fn run(
    gpa: Allocator,
    git: []const u8,
    sendmail: ?[]const u8,
    repo: []const u8,
    list_path: []const u8,
    envp: zc.proc.Envp,
) !i32 {
    const bins = [_]?[]const u8{ git, sendmail };
    for (bins) |maybe| if (maybe) |p| if (!std.fs.path.isAbsolute(p)) {
        eb.logPrint("force-flags: {s}: not an absolute path; no program is looked up on PATH", .{p});
        return 2;
    };
    const text = switch (try readList(gpa, list_path)) {
        .ok => |t| t,
        .err => |e| {
            defer gpa.free(e);
            eb.logPrint("force-flags: cannot read {s}: {s}", .{ list_path, e });
            return 1;
        },
    };
    defer gpa.free(text);
    const found = try forced(gpa, text);
    defer freeForced(gpa, found);
    if (found.len == 0) {
        stdoutLine(gpa, "force-flags: {s}: no line forces a reinstall", .{list_path});
        return 0;
    }
    var rc: i32 = 0;
    for (found) |*f| {
        stdoutLine(gpa, "force-flags: {s}:{d}: {s}", .{ list_path, f.line, f.text });
        const blamed = try blameOne(gpa, git, repo, list_path, f.line, envp);
        var b = switch (blamed) {
            .err => |e| {
                defer gpa.free(e);
                stdoutLine(gpa, "  {s}", .{e});
                if (sendmail != null) rc = @max(rc, 1);
                continue;
            },
            .ok => |got| got,
        };
        defer b.deinit(gpa);
        stdoutLine(gpa, "  commit {s} by {s}", .{ b.commit, b.email });
        const mailer = sendmail orelse continue;
        if (allZero(b.commit)) {
            stdoutLine(gpa, "  not committed yet: no reminder", .{});
        } else if (!plainMailbox(b.email)) {
            stdoutLine(gpa, "  not a plain mailbox: no reminder", .{});
            rc = 1;
        } else {
            const body = try message(gpa, b.email, &b, f);
            defer gpa.free(body);
            if (try sendMail(gpa, mailer, b.email, body, envp)) |e| {
                defer gpa.free(e);
                stdoutLine(gpa, "  reminder not sent: {s}", .{e});
                rc = 1;
            } else {
                stdoutLine(gpa, "  reminder sent", .{});
            }
        }
    }
    return rc;
}

test "every spelling of force is found and comments are not" {
    const gpa = std.testing.allocator;
    const text = "# a -f comment\n\nA-1.eb\nB-1.eb -f\nC-1.eb --force --hooks=x\n  D-1.eb -force\nE-1.eb --rebuild\nF-1.eb 'unclosed -f\n";
    const rows = try forced(gpa, text);
    defer freeForced(gpa, rows);
    try std.testing.expectEqual(@as(usize, 4), rows.len);
    try std.testing.expectEqual(@as(usize, 4), rows[0].line);
    try std.testing.expectEqual(@as(usize, 5), rows[1].line);
    try std.testing.expectEqual(@as(usize, 6), rows[2].line);
    try std.testing.expectEqual(@as(usize, 8), rows[3].line);
    try std.testing.expectEqualStrings("C-1.eb --force --hooks=x", rows[1].text);
}

test "a force named easyconfig or a flag value is not a flag" {
    const gpa = std.testing.allocator;
    const rows = try forced(gpa, "-f\nX-1.eb --amend=-f\nY-1.eb --from-pr=1\n");
    defer freeForced(gpa, rows);
    try std.testing.expectEqual(@as(usize, 0), rows.len);
}

test "porcelain blame gives the commit and the author address" {
    const gpa = std.testing.allocator;
    const out = "0123456789abcdef0123456789abcdef01234567 4 4 1\nauthor A\nauthor-mail <a.b@example.org>\nauthor-time 1\nfilename x\n\tB-1.eb -f\n";
    var b = (try parseBlame(gpa, out)).?;
    defer b.deinit(gpa);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef01234567", b.commit);
    try std.testing.expectEqualStrings("a.b@example.org", b.email);
    try std.testing.expect((try parseBlame(gpa, "not a record\n")) == null);
}

test "only a plain mailbox is written to" {
    try std.testing.expect(plainMailbox("a.b+c@mail.example.org"));
    for ([_][]const u8{
        "-oQ@example.org",
        "a b@example.org",
        "a@localhost",
        "a@example..org",
        "a,b@example.org",
        "a@example.org\nBcc: c@example.org",
        "not.committed.yet",
        "",
    }) |bad| {
        try std.testing.expect(!plainMailbox(bad));
    }
}
