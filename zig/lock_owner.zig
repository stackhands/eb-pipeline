//! Who holds an EasyBuild installation lock.
//!
//! EasyBuild's lock is an empty directory, and a build killed with SIGKILL
//! leaves it behind. The hook `share/hooks/eb_lock_owner.py` keeps a file
//! `.eb-HOST-PID-RANDOM` beside the locks, under a record lock for the life of
//! the eb process, and puts a link `owner` to it into each lock the process
//! makes. The kernel drops the record lock when the process ends, however it
//! ends. On GPFS every node sees a record lock (fcntl), and a flock(2) can stay
//! on its own node.

const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");

const Allocator = std.mem.Allocator;
const sys = eb.sys;
const fsx = eb.fsx;

const link_name = "owner";
const file_prefix = ".eb-";
const record_limit: usize = 4096;
const mountinfo_limit: usize = 16 << 20;

/// What the file of an eb process says about it. A missing field is empty.
pub const Record = struct {
    host: []const u8 = "",
    boot: []const u8 = "",
    /// The Slurm job as squeue prints it with `%i`.
    job: []const u8 = "",
    pid: u64 = 0,
};

pub const Holder = union(enum) {
    /// The lock has no link of the hook, so it says nothing about its maker.
    unknown,
    held: Held,
    free: Free,
};

/// The file of a process that has it locked.
pub const Held = struct {
    file: []const u8,
    record: Record,
    /// Why the file could not be locked, when another process holding it was
    /// not the reason.
    trouble: ?[]const u8,
};

/// The file of a process that has ended. This cleanup has it locked until `fd`
/// is closed, so a second cleanup leaves the same lock alone.
pub const Free = struct {
    fd: sys.fd_t,
    file: []const u8,
    record: Record,
    /// The file is free on every node. Otherwise only this node is known.
    everywhere: bool,
};

/// Follow the link in the lock `name` of the open directory `parent`.
/// The caller closes the descriptor of a `free` answer.
pub fn judge(a: Allocator, parent: sys.fd_t, name: []const u8) Allocator.Error!Holder {
    const lock_fd = openDir(parent, name) catch return .unknown;
    defer sys.close(lock_fd);
    const file = (try linkedFile(a, lock_fd)) orelse return .unknown;
    const fd = openFile(parent, file) catch |err| switch (err) {
        error.NotFound => return .unknown,
        else => return .{ .held = .{
            .file = file,
            .record = .{},
            .trouble = sys.errnoText(sys.last_errno) orelse @errorName(err),
        } },
    };
    var keep = false;
    defer if (!keep) sys.close(fd);
    const st = fsx.fstat(fd) catch return .unknown;
    if (!st.isReg()) return .unknown;
    const record = try readRecord(a, fd);
    const answer = tryLock(fd);
    if (answer != .SUCCESS) return .{ .held = .{
        .file = file,
        .record = record,
        .trouble = if (answer == .AGAIN) null else sys.errnoText(answer) orelse @tagName(answer),
    } };
    // Another cleanup removes the link before it lets go of the file.
    if ((try linkedFile(a, lock_fd)) == null) return .unknown;
    keep = true;
    return .{ .free = .{
        .fd = fd,
        .file = file,
        .record = record,
        .everywhere = freeEverywhere(a, fd, record),
    } };
}

/// Remove the lock `name` with the link of the hook, and then `file`. A lock
/// with other content stays whole, because that content is not ours.
pub fn unlink(a: Allocator, parent: sys.fd_t, name: []const u8, file: ?[]const u8) (sys.Error || Allocator.Error)!void {
    const lock_fd = try openDir(parent, name);
    defer sys.close(lock_fd);
    const has_link = (try linkedFile(a, lock_fd)) != null;
    var it = try fsx.DirIter.init(a, lock_fd);
    defer it.deinit(a);
    while (try it.next()) |ent| {
        if (!has_link or !std.mem.eql(u8, ent.name, link_name)) return error.NotEmpty;
    }
    if (has_link) try sys.unlinkat(lock_fd, link_name, 0);
    try sys.unlinkat(parent, name, sys.AT.REMOVEDIR);
    if (file) |f| sys.unlinkat(parent, f, 0) catch {};
}

/// Remove the files of ended processes from the directory of locks `dir`,
/// except the `linked` ones, which a remaining lock names.
pub fn sweep(a: Allocator, dir: []const u8, linked: []const []const u8) (sys.Error || Allocator.Error)!void {
    const fd = openDir(fsx.cwd, dir) catch |err| switch (err) {
        error.NotFound => return,
        else => |e| return e,
    };
    defer sys.close(fd);
    var it = try fsx.DirIter.init(a, fd);
    defer it.deinit(a);
    files: while (try it.next()) |ent| {
        if (!std.mem.startsWith(u8, ent.name, file_prefix)) continue;
        for (linked) |l| if (std.mem.eql(u8, l, ent.name)) continue :files;
        const file = openFile(fd, ent.name) catch continue;
        defer sys.close(file);
        const st = fsx.fstat(file) catch continue;
        // The hook locks its file before it writes the record. An empty file
        // can belong to a process that is about to lock it.
        if (!st.isReg() or st.size == 0) continue;
        if (tryLock(file) != .SUCCESS) continue;
        if (!freeEverywhere(a, file, try readRecord(a, file))) continue;
        sys.unlinkat(fd, ent.name, 0) catch {};
    }
}

/// The process in words, such as `eb process 4242 on node7 (job 1234)`.
pub fn describe(a: Allocator, r: Record) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (r.pid > 0) try out.print(a, "eb process {d}", .{r.pid}) else try out.appendSlice(a, "an eb process");
    if (r.host.len > 0) try out.print(a, " on {s}", .{r.host});
    if (r.job.len > 0) try out.print(a, " (job {s})", .{r.job});
    return out.toOwnedSlice(a);
}

fn openDir(parent: sys.fd_t, name: []const u8) sys.Error!sys.fd_t {
    return sys.openat(parent, name, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0);
}

/// Open for writing where that is allowed: only such a descriptor takes an
/// exclusive record lock.
fn openFile(parent: sys.fd_t, file: []const u8) sys.Error!sys.fd_t {
    return sys.openat(parent, file, .{ .ACCMODE = .RDWR, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0) catch
        sys.openat(parent, file, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0);
}

/// Lock the whole file. AGAIN when another process has it locked.
fn tryLock(fd: sys.fd_t) linux.E {
    var whole: linux.Flock = std.mem.zeroes(linux.Flock);
    whole.type = linux.F.WRLCK;
    while (true) {
        const answer = linux.errno(linux.fcntl(fd, linux.F.SETLK, @intFromPtr(&whole)));
        switch (answer) {
            .INTR => {},
            .ACCES => return .AGAIN,
            else => return answer,
        }
    }
}

fn linkedFile(a: Allocator, lock_fd: sys.fd_t) Allocator.Error!?[]const u8 {
    var buf: [512]u8 = undefined;
    const n = sys.call(linux.readlinkat, .{ lock_fd, link_name, &buf, buf.len }) catch return null;
    const file = fileOfLink(buf[0..n]) orelse return null;
    return try a.dupe(u8, file);
}

/// The file name in a link `../.eb-HOST-PID-RANDOM`, null for any other link.
fn fileOfLink(target: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, target, "../" ++ file_prefix)) return null;
    const file = target["../".len..];
    return if (plain(file)) file else null;
}

/// Letters, digits, `.`, `_`, `-` and `+` only, so that no path separator and
/// no control byte gets through.
fn plain(text: []const u8) bool {
    for (text) |b| {
        if (!std.ascii.isAlphanumeric(b) and std.mem.indexOfScalar(u8, "._-+", b) == null) return false;
    }
    return true;
}

fn readRecord(a: Allocator, fd: sys.fd_t) Allocator.Error!Record {
    const text = fsx.readAll(a, fd, record_limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    return parseRecord(a, text);
}

fn parseRecord(a: Allocator, text: []const u8) Record {
    const val = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return .{};
    if (val != .object) return .{};
    return .{
        .host = field(val, "host"),
        .boot = field(val, "boot"),
        .job = field(val, "job"),
        .pid = if (val.object.get("pid")) |v| (eb.jsonAsU64(v) orelse 0) else 0,
    };
}

fn field(val: std.json.Value, name: []const u8) []const u8 {
    const v = val.object.get(name) orelse return "";
    return if (v == .string and v.string.len <= 255 and plain(v.string)) v.string else "";
}

/// Whether a file that is unlocked here is unlocked on every node. That holds
/// for a process of this boot of this machine, for a file system that shows
/// record locks on every node, and for a local disk after this machine
/// restarted.
fn freeEverywhere(a: Allocator, fd: sys.fd_t, record: Record) bool {
    const boot: []const u8 = eb.readTextFile(a, "/proc/sys/kernel/random/boot_id", 128) catch "";
    if (record.boot.len > 0 and std.mem.eql(u8, record.boot, std.mem.trim(u8, boot, "\n"))) return true;
    const profile = zc.fsprofile.probeFd(a, fd) catch return false;
    return switch (profile.kind) {
        .gpfs, .ceph => true,
        .nfs => mountedWith(a, fd, "local_lock=none") or mountedWith(a, fd, "local_lock=flock"),
        .lustre => mountedWith(a, fd, "flock"),
        else => profile.isNodeLocalDisk() and ownHost(record.host),
    };
}

fn ownHost(host: []const u8) bool {
    var uts: linux.utsname = std.mem.zeroes(linux.utsname);
    if (linux.errno(linux.uname(&uts)) != .SUCCESS) return false;
    return host.len > 0 and std.mem.eql(u8, host, std.mem.sliceTo(&uts.nodename, 0));
}

fn mountedWith(a: Allocator, fd: sys.fd_t, option: []const u8) bool {
    const st = fsx.fstat(fd) catch return false;
    const text = eb.readTextFile(a, "/proc/self/mountinfo", mountinfo_limit) catch return false;
    return mountHas(text, st.mnt_id, option);
}

/// Whether the file system of mount `mnt_id` has `option` among its own
/// options, the last field of its line in mountinfo.
fn mountHas(text: []const u8, mnt_id: u64, option: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const first = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const id = std.fmt.parseInt(u64, line[0..first], 10) catch continue;
        if (id != mnt_id) continue;
        const last = std.mem.lastIndexOfScalar(u8, line, ' ') orelse return false;
        var options = std.mem.splitScalar(u8, line[last + 1 ..], ',');
        while (options.next()) |o| if (std.mem.eql(u8, o, option)) return true;
        return false;
    }
    return false;
}

test "only a link of the hook names a file" {
    try std.testing.expectEqualStrings(".eb-node7-42-0a1b2c3d", fileOfLink("../.eb-node7-42-0a1b2c3d").?);
    for ([_][]const u8{
        "",
        ".eb-node7-42-0a1b2c3d",
        "../node7.lock",
        "/etc/passwd",
        "../.eb-/../../etc/passwd",
        "../.eb-a\nb",
    }) |target| try std.testing.expect(fileOfLink(target) == null);
}

test "a record keeps only plain text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = parseRecord(a, "{\"host\":\"node7\",\"boot\":\"b-1\",\"pid\":42,\"job\":\"12_3\",\"new\":1}\n");
    try std.testing.expectEqualStrings("eb process 42 on node7 (job 12_3)", try describe(a, r));
    try std.testing.expectEqualStrings("b-1", r.boot);
    const odd = parseRecord(a, "{\"host\":\"a\\nb\",\"boot\":null,\"pid\":-1,\"job\":null}");
    try std.testing.expectEqualStrings("an eb process", try describe(a, odd));
    try std.testing.expectEqualStrings("an eb process", try describe(a, parseRecord(a, "[]")));
    try std.testing.expectEqualStrings("an eb process", try describe(a, parseRecord(a, "")));
}

test "an option counts for its own mount only" {
    const text =
        \\36 35 0:50 / /home rw,noatime shared:1 - nfs4 fs:/home rw,vers=4.2,local_lock=none,addr=10.0.0.2
        \\37 35 0:51 / /old rw,flock shared:2 - nfs fs:/old rw,vers=3,local_lock=flock
        \\38 35 0:52 / /work rw - lustre mds@o2ib:/work rw,localflock
        \\
    ;
    try std.testing.expect(mountHas(text, 36, "local_lock=none"));
    try std.testing.expect(!mountHas(text, 37, "local_lock=none"));
    try std.testing.expect(!mountHas(text, 37, "flock"));
    try std.testing.expect(!mountHas(text, 38, "flock"));
    try std.testing.expect(!mountHas(text, 39, "local_lock=none"));
    try std.testing.expect(!mountHas("", 0, ""));
}
