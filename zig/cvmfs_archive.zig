//! Optional pre-transaction ingest archive verification for `eb-cvmfs`
//! (parity port of `src/cvmfs_archive.rs`).
const std = @import("std");
const linux = std.os.linux;
const zc = @import("zig_common");
const eb = @import("eb_common");
const sys = zc.sys;
const fsx = zc.fsx;
const flate = std.compress.flate;
const Sha256 = std.crypto.hash.sha2.Sha256;

const Allocator = std.mem.Allocator;

const max_member_path: usize = 4096;
const max_symlink_hops: usize = 40;
const max_meta_bytes: u64 = 1024 * 1024;
const max_manifest_bytes: usize = 1024 * 1024;

pub const IdType = enum {
    u16,
    i32,
    u32,

    pub fn asStr(self: IdType) []const u8 {
        return switch (self) {
            .u16 => "u16",
            .i32 => "i32",
            .u32 => "u32",
        };
    }

    pub fn maxVal(self: IdType) u128 {
        return switch (self) {
            .u16 => std.math.maxInt(u16),
            .i32 => @as(u128, @intCast(std.math.maxInt(i32))),
            .u32 => std.math.maxInt(u32),
        };
    }
};

const Compression = enum {
    plain,
    gzip,
};

const Kind = enum {
    file,
    directory,
    hardlink,
    symlink,
};

const Manifest = struct {
    directory: []u8,
    name: []u8,
    sha256: []u8,
    uid_type: IdType,
    gid_type: IdType,
    compression: Compression,

    fn deinit(self: *Manifest, gpa: Allocator) void {
        gpa.free(self.directory);
        gpa.free(self.name);
        gpa.free(self.sha256);
    }
};

const Overrides = struct {
    path: ?[]u8 = null,
    link: ?[]u8 = null,
    size: ?u128 = null,
    uid: ?u128 = null,
    gid: ?u128 = null,

    fn reset(self: *Overrides, gpa: Allocator) void {
        if (self.path) |p| gpa.free(p);
        if (self.link) |l| gpa.free(l);
        self.* = .{};
    }
};

const Member = struct {
    kind: Kind,
    /// Owned symlink target text. Hardlinks are stored as the ultimate kind.
    link: ?[]u8 = null,
};

const Tree = struct {
    dirs: std.StringHashMapUnmanaged(void) = .empty,
    seen: std.StringHashMapUnmanaged(Member) = .empty,
    members: u64 = 0,

    fn deinit(self: *Tree, gpa: Allocator) void {
        var it_d = self.dirs.keyIterator();
        while (it_d.next()) |k| gpa.free(k.*);
        self.dirs.deinit(gpa);
        var it_s = self.seen.keyIterator();
        while (it_s.next()) |k| {
            if (self.seen.get(k.*)) |member| if (member.link) |l| gpa.free(l);
            gpa.free(k.*);
        }
        self.seen.deinit(gpa);
    }
};

pub const CheckResult = union(enum) {
    ok,
    err: []u8,
};

fn failMsg(gpa: Allocator, detail: []const u8) !CheckResult {
    return .{ .err = try std.fmt.allocPrint(gpa, "archive manifest: {s}", .{detail}) };
}

fn failFmt(gpa: Allocator, comptime fmt: []const u8, args: anytype) !CheckResult {
    const detail = try std.fmt.allocPrint(gpa, fmt, args);
    defer gpa.free(detail);
    return .{ .err = try std.fmt.allocPrint(gpa, "archive manifest: {s}", .{detail}) };
}

/// Validate `manifest_path` and its single ingest archive before any
/// `cvmfs_server` command runs. Returns `.ok` or `.err` with an owned message.
pub fn check(gpa: Allocator, manifest_path: []const u8) !CheckResult {
    var manifest = switch (try loadManifest(gpa, manifest_path)) {
        .ok => |m| m,
        .err => |msg| return .{ .err = msg },
    };
    defer manifest.deinit(gpa);

    const directory = try resolveDirectory(gpa, manifest_path, manifest.directory);
    defer gpa.free(directory);

    const fd = switch (try oneArchive(gpa, directory, manifest.name)) {
        .ok => |opened_fd| opened_fd,
        .err => |msg| return .{ .err = msg },
    };
    defer sys.close(fd);

    const actual = switch (try sha256Fd(gpa, fd)) {
        .ok => |digest| digest,
        .err => |msg| return .{ .err = msg },
    };
    if (!std.mem.eql(u8, &actual, manifest.sha256)) {
        return failMsg(gpa, "archive sha256 does not match the manifest");
    }

    if (try seekStart(gpa, fd)) |os_err| {
        defer gpa.free(os_err);
        return failFmt(gpa, "cannot read archive: {s}", .{os_err});
    }

    return parseArchive(gpa, fd, manifest.compression, manifest.uid_type, manifest.gid_type);
}

fn seekStart(gpa: Allocator, fd: sys.fd_t) !?[]u8 {
    _ = sys.call(linux.lseek, .{ fd, 0, linux.SEEK.SET }) catch |err| {
        return try eb.formatOsError(gpa, err);
    };
    return null;
}

const ManifestLoad = union(enum) {
    ok: Manifest,
    err: []u8,
};

fn loadManifest(gpa: Allocator, path: []const u8) !ManifestLoad {
    const fd = eb.openRegularFile(path) catch |err| {
        const os_err = try eb.formatOsError(gpa, err);
        defer gpa.free(os_err);
        return .{ .err = (try failFmt(gpa, "cannot read manifest {s}: {s}", .{ path, os_err })).err };
    };
    defer sys.close(fd);

    const raw = fsx.readAll(gpa, fd, max_manifest_bytes) catch |err| {
        const detail = switch (err) {
            error.StreamTooLong => try gpa.dupe(u8, "manifest exceeds size limit"),
            error.OutOfMemory => return error.OutOfMemory,
            else => |e| try eb.formatOsError(gpa, e),
        };
        defer gpa.free(detail);
        return .{ .err = (try failFmt(gpa, "cannot read manifest {s}: {s}", .{ path, detail })).err };
    };
    defer gpa.free(raw);

    if (!std.unicode.utf8ValidateSlice(raw)) {
        return .{ .err = (try failMsg(gpa, "manifest is invalid: invalid UTF-8")).err };
    }

    var parsed = std.json.parseFromSlice(std.json.Value, gpa, raw, .{
        .duplicate_field_behavior = .@"error",
    }) catch {
        return .{ .err = (try failMsg(gpa, "manifest is invalid: malformed JSON")).err };
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return .{ .err = (try failMsg(gpa, "manifest is invalid: expected JSON object")).err };
    }
    const obj = parsed.value.object;

    var directory: ?[]const u8 = null;
    var name: ?[]const u8 = null;
    var sha256: ?[]const u8 = null;
    var uid_type: ?IdType = null;
    var gid_type: ?IdType = null;

    var it = obj.iterator();
    while (it.next()) |entry| {
        const k = entry.key_ptr.*;
        const v = entry.value_ptr.*;
        if (std.mem.eql(u8, k, "directory")) {
            if (v != .string) return .{ .err = (try failMsg(gpa, "manifest is invalid: directory must be a string")).err };
            directory = v.string;
        } else if (std.mem.eql(u8, k, "name")) {
            if (v != .string) return .{ .err = (try failMsg(gpa, "manifest is invalid: name must be a string")).err };
            name = v.string;
        } else if (std.mem.eql(u8, k, "sha256")) {
            if (v != .string) return .{ .err = (try failMsg(gpa, "manifest is invalid: sha256 must be a string")).err };
            sha256 = v.string;
        } else if (std.mem.eql(u8, k, "uid_type")) {
            if (v != .string) return .{ .err = (try failMsg(gpa, "manifest is invalid: uid_type must be a string")).err };
            uid_type = parseIdType(v.string) orelse
                return .{ .err = (try failMsg(gpa, "manifest is invalid: unknown uid_type")).err };
        } else if (std.mem.eql(u8, k, "gid_type")) {
            if (v != .string) return .{ .err = (try failMsg(gpa, "manifest is invalid: gid_type must be a string")).err };
            gid_type = parseIdType(v.string) orelse
                return .{ .err = (try failMsg(gpa, "manifest is invalid: unknown gid_type")).err };
        } else {
            return .{ .err = (try failFmt(gpa, "manifest is invalid: unknown field `{s}`", .{k})).err };
        }
    }

    const dir_s = directory orelse return .{ .err = (try failMsg(gpa, "manifest is invalid: missing field `directory`")).err };
    const name_s = name orelse return .{ .err = (try failMsg(gpa, "manifest is invalid: missing field `name`")).err };
    const sha_s = sha256 orelse return .{ .err = (try failMsg(gpa, "manifest is invalid: missing field `sha256`")).err };
    const uid_t = uid_type orelse return .{ .err = (try failMsg(gpa, "manifest is invalid: missing field `uid_type`")).err };
    const gid_t = gid_type orelse return .{ .err = (try failMsg(gpa, "manifest is invalid: missing field `gid_type`")).err };

    if (dir_s.len == 0) {
        return .{ .err = (try failMsg(gpa, "manifest directory is empty")).err };
    }
    const compression = compressionOf(name_s) orelse {
        return .{ .err = (try failMsg(gpa, "manifest name must be one archive ending in .tar, .tar.gz, or .tgz")).err };
    };
    if (!validSha256(sha_s)) {
        return .{ .err = (try failMsg(gpa, "manifest sha256 must be 64 lowercase hexadecimal digits")).err };
    }

    const dir_copy = try gpa.dupe(u8, dir_s);
    errdefer gpa.free(dir_copy);
    const name_copy = try gpa.dupe(u8, name_s);
    errdefer gpa.free(name_copy);
    const sha_copy = try gpa.dupe(u8, sha_s);
    errdefer gpa.free(sha_copy);

    return .{ .ok = .{
        .directory = dir_copy,
        .name = name_copy,
        .sha256 = sha_copy,
        .uid_type = uid_t,
        .gid_type = gid_t,
        .compression = compression,
    } };
}

fn parseIdType(s: []const u8) ?IdType {
    if (std.mem.eql(u8, s, "u16")) return .u16;
    if (std.mem.eql(u8, s, "i32")) return .i32;
    if (std.mem.eql(u8, s, "u32")) return .u32;
    return null;
}

fn compressionOf(name: []const u8) ?Compression {
    if (name.len == 0 or
        std.mem.eql(u8, name, ".") or
        std.mem.eql(u8, name, "..") or
        std.mem.indexOfAny(u8, name, "/\\\x00") != null)
    {
        return null;
    }
    if (std.mem.endsWith(u8, name, ".tar.gz") or std.mem.endsWith(u8, name, ".tgz")) {
        return .gzip;
    }
    if (std.mem.endsWith(u8, name, ".tar")) {
        return .plain;
    }
    return null;
}

fn validSha256(text: []const u8) bool {
    if (text.len != 64) return false;
    for (text) |b| {
        const is_digit = b >= '0' and b <= '9';
        const is_lower_hex = b >= 'a' and b <= 'f';
        if (!is_digit and !is_lower_hex) return false;
    }
    return true;
}

fn resolveDirectory(gpa: Allocator, manifest_path: []const u8, directory: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(directory)) {
        return gpa.dupe(u8, directory);
    }
    if (std.fs.path.dirname(manifest_path)) |parent| {
        if (parent.len > 0) {
            return std.fs.path.join(gpa, &.{ parent, directory });
        }
    }
    return gpa.dupe(u8, directory);
}

const OneArchiveResult = union(enum) {
    ok: sys.fd_t,
    err: []u8,
};

fn oneArchive(gpa: Allocator, directory: []const u8, name: []const u8) !OneArchiveResult {
    const dir_st = fsx.statAt(fsx.cwd, directory, true) catch |err| switch (err) {
        error.NotFound => return .{ .err = (try failMsg(gpa, "directory does not exist")).err },
        else => {
            const os_err = try eb.formatOsError(gpa, err);
            defer gpa.free(os_err);
            return .{ .err = (try failFmt(gpa, "cannot read directory {s}: {s}", .{ directory, os_err })).err };
        },
    };
    if (!dir_st.isDir()) {
        return .{ .err = (try failMsg(gpa, "directory is not a directory")).err };
    }

    const dir_fd = sys.openat(fsx.cwd, directory, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
    }, 0) catch |err| {
        const os_err = try eb.formatOsError(gpa, err);
        defer gpa.free(os_err);
        return .{ .err = (try failFmt(gpa, "cannot read directory {s}: {s}", .{ directory, os_err })).err };
    };
    defer sys.close(dir_fd);

    var count: usize = 0;
    var single_name: ?[]u8 = null;
    defer if (single_name) |s| gpa.free(s);

    var buf: [32 * 1024]u8 align(@alignOf(linux.dirent64)) = undefined;
    while (true) {
        const n = sys.call(linux.getdents64, .{ dir_fd, &buf, buf.len }) catch |err| {
            const os_err = try eb.formatOsError(gpa, err);
            defer gpa.free(os_err);
            return .{ .err = (try failFmt(gpa, "cannot read directory {s}: {s}", .{ directory, os_err })).err };
        };
        if (n == 0) break;
        var pos: usize = 0;
        while (pos < n) {
            const ent: *align(1) const linux.dirent64 = @ptrCast(buf[pos..].ptr);
            const name_ptr: [*:0]const u8 = @ptrCast(&ent.name);
            const ent_name = std.mem.sliceTo(name_ptr, 0);
            pos += ent.reclen;
            if (std.mem.eql(u8, ent_name, ".") or std.mem.eql(u8, ent_name, "..")) continue;
            count += 1;
            if (count == 1) {
                single_name = try gpa.dupe(u8, ent_name);
            }
        }
    }

    if (count == 0) {
        return .{ .err = (try failMsg(gpa, "directory contains no archive")).err };
    }
    if (count > 1) {
        return .{ .err = (try failFmt(gpa, "directory contains {d} entries, expected exactly one archive", .{count})).err };
    }

    const found = single_name.?;
    if (!std.mem.eql(u8, found, name)) {
        return .{ .err = (try failMsg(gpa, "unrecognized archive entry")).err };
    }

    // Do NOT follow symlinks for the archive entry itself (matches Rust
    // `DirEntry::file_type().is_file()`).
    const ent_st = fsx.statAt(dir_fd, found, false) catch |err| {
        const os_err = try eb.formatOsError(gpa, err);
        defer gpa.free(os_err);
        return .{ .err = (try failFmt(gpa, "cannot read directory {s}: {s}", .{ directory, os_err })).err };
    };
    if (!ent_st.isReg()) {
        return .{ .err = (try failMsg(gpa, "unrecognized archive entry")).err };
    }
    if (ent_st.size == 0) {
        return .{ .err = (try failMsg(gpa, "archive is empty")).err };
    }

    // Pin the inode that was just statted. Re-opening `directory/found`
    // follows a swapped symlink and blocks on a swapped FIFO.
    const archive_path = try std.fs.path.join(gpa, &.{ directory, found });
    defer gpa.free(archive_path);

    const fd = sys.openat(dir_fd, found, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    }, 0) catch |err| {
        const os_err = try eb.formatOsError(gpa, err);
        defer gpa.free(os_err);
        return .{ .err = (try failFmt(gpa, "cannot read archive {s}: {s}", .{ archive_path, os_err })).err };
    };
    var release_fd = false;
    defer if (!release_fd) sys.close(fd);

    const st = fsx.fstat(fd) catch |err| {
        const os_err = try eb.formatOsError(gpa, err);
        defer gpa.free(os_err);
        return .{ .err = (try failFmt(gpa, "cannot read archive {s}: {s}", .{ archive_path, os_err })).err };
    };
    if (!st.isReg() or st.ino != ent_st.ino or st.dev != ent_st.dev) {
        return .{ .err = (try failMsg(gpa, "unrecognized archive entry")).err };
    }
    if (st.size == 0) {
        return .{ .err = (try failMsg(gpa, "archive is empty")).err };
    }

    release_fd = true;
    return .{ .ok = fd };
}

const ShaResult = union(enum) {
    ok: [64]u8,
    err: []u8,
};

fn sha256Fd(gpa: Allocator, fd: sys.fd_t) !ShaResult {
    if (try seekStart(gpa, fd)) |os_err| {
        defer gpa.free(os_err);
        return .{ .err = (try failFmt(gpa, "cannot read archive: {s}", .{os_err})).err };
    }
    var hasher = Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = readOnce(fd, &buf) catch |err| {
            const os_err = try eb.formatOsError(gpa, err);
            defer gpa.free(os_err);
            return .{ .err = (try failFmt(gpa, "cannot read archive: {s}", .{os_err})).err };
        };
        if (n == 0) break;
        hasher.update(buf[0..n]);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const digits = "0123456789abcdef";
    var hex_out: [64]u8 = undefined;
    for (digest, 0..) |b, i| {
        hex_out[i * 2] = digits[b >> 4];
        hex_out[i * 2 + 1] = digits[b & 0x0f];
    }
    return .{ .ok = hex_out };
}

fn readOnce(fd: sys.fd_t, buf: []u8) sys.Error!usize {
    return sys.call(linux.read, .{ fd, buf.ptr, buf.len });
}

/// Buffered reader over an open file descriptor that exposes a `std.Io.Reader`
/// interface for `std.compress.flate.Decompress` as well as plain tar streaming.
const FdReader = struct {
    fd: sys.fd_t,
    interface: std.Io.Reader,
    failed: bool = false,

    fn init(fd: sys.fd_t, buf: []u8) FdReader {
        return .{
            .fd = fd,
            .interface = .{
                .vtable = &.{
                    .stream = streamFn,
                },
                .buffer = buf,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn streamFn(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *FdReader = @fieldParentPtr("interface", r);
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const n = readOnce(self.fd, dest) catch {
            self.failed = true;
            return error.ReadFailed;
        };
        if (n == 0) return error.EndOfStream;
        w.advance(n);
        return n;
    }

    fn readBytes(self: *FdReader, out: []u8) error{ReadFailed}!usize {
        if (out.len == 0) return 0;
        const avail = self.interface.buffered();
        if (avail.len > 0) {
            const take = @min(avail.len, out.len);
            @memcpy(out[0..take], avail[0..take]);
            self.interface.toss(take);
            return take;
        }
        const n = readOnce(self.fd, out) catch {
            self.failed = true;
            return error.ReadFailed;
        };
        return n;
    }
};

/// Multi-member gzip reader verifying each member's CRC-32 and ISIZE and
/// rejecting any trailing non-gzip bytes after the final member (parity with
/// `flate2::bufread::MultiGzDecoder` + `leftover.is_empty()`).
const MultiGzReader = struct {
    src: *FdReader,
    window: []u8,
    decomp: flate.Decompress,
    crc: std.hash.Crc32,
    member_len: u32,
    active: bool,
    eof: bool,

    fn init(src: *FdReader, window: []u8) MultiGzReader {
        var r: MultiGzReader = .{
            .src = src,
            .window = window,
            .decomp = undefined,
            .crc = std.hash.Crc32.init(),
            .member_len = 0,
            .active = false,
            .eof = false,
        };
        r.startMember();
        return r;
    }

    fn startMember(self: *MultiGzReader) void {
        self.decomp = flate.Decompress.init(&self.src.interface, .gzip, self.window);
        self.crc = std.hash.Crc32.init();
        self.member_len = 0;
        self.active = true;
    }

    fn readBytes(self: *MultiGzReader, out: []u8) error{BadArchive}!usize {
        if (out.len == 0) return 0;
        while (true) {
            if (self.eof) return 0;
            if (!self.active) {
                self.startMember();
            }
            const n = self.decomp.reader.readSliceShort(out) catch return error.BadArchive;
            if (n > 0) {
                self.crc.update(out[0..n]);
                self.member_len +%= @as(u32, @truncate(n));
                return n;
            }
            // `readSliceShort` returned 0 => member reached EndOfStream.
            // Verify CRC-32 and ISIZE from the member trailer.
            const meta = self.decomp.container_metadata.gzip;
            if (meta.crc != self.crc.final() or meta.count != self.member_len) {
                return error.BadArchive;
            }
            self.active = false;
            // Check whether another gzip member starts or we are cleanly at EOF.
            const peek = self.src.interface.peek(1) catch |err| switch (err) {
                error.EndOfStream => {
                    self.eof = true;
                    return 0;
                },
                error.ReadFailed => return error.BadArchive,
            };
            if (peek.len == 0) {
                self.eof = true;
                return 0;
            }
            // Must be a valid gzip header magic for a subsequent member;
            // otherwise MultiGzDecoder / leftover check rejects trailing garbage.
            const peek2 = self.src.interface.peek(2) catch return error.BadArchive;
            if (peek2.len < 2 or peek2[0] != 0x1f or peek2[1] != 0x8b) {
                return error.BadArchive;
            }
        }
    }
};

const ArchiveStream = union(enum) {
    plain: *FdReader,
    gzip: *MultiGzReader,

    fn read(self: ArchiveStream, out: []u8) error{BadArchive}!usize {
        return switch (self) {
            .plain => |p| p.readBytes(out) catch return error.BadArchive,
            .gzip => |g| g.readBytes(out),
        };
    }

    fn readExact(self: ArchiveStream, out: []u8) error{BadArchive}!void {
        var filled: usize = 0;
        while (filled < out.len) {
            const n = try self.read(out[filled..]);
            if (n == 0) return error.BadArchive;
            filled += n;
        }
    }
};

fn parseArchive(
    gpa: Allocator,
    fd: sys.fd_t,
    compression: Compression,
    uid_type: IdType,
    gid_type: IdType,
) !CheckResult {
    var magic: [2]u8 = undefined;
    var magic_n: usize = 0;
    while (magic_n < 2) {
        const n = readOnce(fd, magic[magic_n..]) catch |err| {
            const os_err = try eb.formatOsError(gpa, err);
            defer gpa.free(os_err);
            return failFmt(gpa, "cannot read archive: {s}", .{os_err});
        };
        if (n == 0) break;
        magic_n += n;
    }
    if (try seekStart(gpa, fd)) |os_err| {
        defer gpa.free(os_err);
        return failFmt(gpa, "cannot read archive: {s}", .{os_err});
    }

    const gzip_magic = magic_n >= 2 and magic[0] == 0x1f and magic[1] == 0x8b;
    switch (compression) {
        .gzip => if (!gzip_magic) return failMsg(gpa, "unrecognized archive"),
        .plain => if (gzip_magic) return failMsg(gpa, "unrecognized archive"),
    }

    var io_buf: [64 * 1024]u8 = undefined;
    var fd_reader = FdReader.init(fd, &io_buf);

    switch (compression) {
        .plain => {
            const stream: ArchiveStream = .{ .plain = &fd_reader };
            return parseTar(gpa, stream, uid_type, gid_type);
        },
        .gzip => {
            const window = try gpa.alloc(u8, flate.max_window_len);
            defer gpa.free(window);
            var gz = MultiGzReader.init(&fd_reader, window);
            const stream: ArchiveStream = .{ .gzip = &gz };
            const res = try parseTar(gpa, stream, uid_type, gid_type);
            if (res == .err) return res;
            // Verify no unconsumed trailing bytes exist in the underlying file.
            if (fd_reader.interface.peek(1)) |_| {
                return failMsg(gpa, "unrecognized archive");
            } else |err| switch (err) {
                error.EndOfStream => return .ok,
                error.ReadFailed => return failMsg(gpa, "unrecognized archive"),
            }
        },
    }
}

fn parseTar(
    gpa: Allocator,
    stream: ArchiveStream,
    uid_type: IdType,
    gid_type: IdType,
) !CheckResult {
    var pending: Overrides = .{};
    defer pending.reset(gpa);
    var global: Overrides = .{};
    defer global.reset(gpa);
    var tree: Tree = .{};
    defer tree.deinit(gpa);

    while (true) {
        const block_opt = readBlock(stream) catch return failMsg(gpa, "unrecognized archive");
        const block = block_opt orelse return failMsg(gpa, "unrecognized archive");
        if (allZero(&block)) {
            const second_opt = readBlock(stream) catch return failMsg(gpa, "unrecognized archive");
            const second = second_opt orelse return failMsg(gpa, "unrecognized archive");
            if (!allZero(&second) or !consumeTrailer(stream)) {
                return failMsg(gpa, "unrecognized archive");
            }
            break;
        }
        if (!headerChecksum(&block) or !std.mem.eql(u8, block[257..262], "ustar")) {
            return failMsg(gpa, "unrecognized archive");
        }
        switch (block[156]) {
            'L', 'K', 'x', 'g' => {
                const res = try applyMeta(gpa, &block, stream, &pending, &global);
                if (res == .err) return res;
            },
            '0', 0, '5', '1', '2' => {
                const res = try acceptMember(gpa, &block, stream, &pending, &global, &tree, uid_type, gid_type);
                if (res == .err) return res;
            },
            else => return failMsg(gpa, "unrecognized archive"),
        }
    }
    if (tree.members == 0) {
        return failMsg(gpa, "archive has no members");
    }
    if (try findSymlinkEscape(gpa, &tree)) |msg| return .{ .err = msg };
    return .ok;
}

fn allZero(slice: []const u8) bool {
    for (slice) |b| if (b != 0) return false;
    return true;
}

fn applyMeta(
    gpa: Allocator,
    block: *const [512]u8,
    stream: ArchiveStream,
    pending: *Overrides,
    global: *Overrides,
) !CheckResult {
    const size = headerNumber(block[124..136]) orelse return failMsg(gpa, "unrecognized archive");
    const payload = readMeta(gpa, stream, size) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadArchive => return failMsg(gpa, "unrecognized archive"),
    };
    defer gpa.free(payload);

    switch (block[156]) {
        'L' => {
            const text = metaText(gpa, payload) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadArchive => return failMsg(gpa, "unrecognized archive"),
            };
            if (pending.path) |old| gpa.free(old);
            pending.path = text;
        },
        'K' => {
            const text = metaText(gpa, payload) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadArchive => return failMsg(gpa, "unrecognized archive"),
            };
            if (pending.link) |old| gpa.free(old);
            pending.link = text;
        },
        'x' => {
            if (!(try applyPax(gpa, payload, pending, false))) return failMsg(gpa, "unrecognized archive");
        },
        'g' => {
            if (!(try applyPax(gpa, payload, global, true))) return failMsg(gpa, "unrecognized archive");
        },
        else => return failMsg(gpa, "unrecognized archive"),
    }
    return .ok;
}

fn acceptMember(
    gpa: Allocator,
    block: *const [512]u8,
    stream: ArchiveStream,
    pending: *Overrides,
    global: *const Overrides,
    tree: *Tree,
    uid_type: IdType,
    gid_type: IdType,
) !CheckResult {
    const header_size = headerNumber(block[124..136]) orelse return failMsg(gpa, "unrecognized archive");
    const size_128 = pending.size orelse header_size;
    if (size_128 > std.math.maxInt(u64)) return failMsg(gpa, "unrecognized archive");
    const size: u64 = @intCast(size_128);

    const kind: Kind = switch (block[156]) {
        '5' => .directory,
        '1' => .hardlink,
        '2' => .symlink,
        else => .file,
    };

    const raw_path = memberPath(gpa, block, pending.path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotNormalized => return failMsg(gpa, "a member path is not normalized"),
    };
    defer gpa.free(raw_path);

    const path = normalize(gpa, raw_path, kind == .directory) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotNormalized => {
            const disp = displayPath(raw_path);
            return failFmt(gpa, "path `{s}` is not normalized", .{disp});
        },
    };
    defer gpa.free(path);

    var stored_kind: Kind = kind;
    var stored_link: ?[]u8 = null;
    var link_owned = true;
    defer if (link_owned) {
        if (stored_link) |l| gpa.free(l);
    };

    if (kind == .hardlink or kind == .symlink) {
        const raw_link = if (pending.link) |l|
            try gpa.dupe(u8, l)
        else
            fieldText(gpa, block[157..257]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotNormalized => return failMsg(gpa, "a member path is not normalized"),
            };
        defer gpa.free(raw_link);

        if (kind == .symlink) {
            if (!symlinkTargetStaysWithin(path, raw_link)) {
                return failFmt(gpa, "path `{s}` target is not normalized", .{path});
            }
            stored_link = try gpa.dupe(u8, raw_link);
        } else {
            const norm = normalize(gpa, raw_link, false) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotNormalized => return failFmt(gpa, "path `{s}` target is not normalized", .{path}),
            };
            defer gpa.free(norm);
            const prior = tree.seen.get(norm) orelse {
                return failFmt(gpa, "path `{s}` hardlink target is not an earlier member", .{path});
            };
            switch (prior.kind) {
                .symlink => {
                    const prior_link = prior.link orelse return failMsg(gpa, "unrecognized archive");
                    stored_kind = .symlink;
                    stored_link = try gpa.dupe(u8, prior_link);
                },
                .file, .directory => stored_kind = prior.kind,
                .hardlink => return failFmt(gpa, "path `{s}` hardlink target is not an earlier member", .{path}),
            }
        }
    }

    if (try requireAncestors(gpa, path, tree)) |err_msg| {
        return .{ .err = err_msg };
    }

    if (tree.seen.contains(path)) {
        return failFmt(gpa, "duplicate path `{s}`", .{path});
    }
    const seen_key = try gpa.dupe(u8, path);
    tree.seen.put(gpa, seen_key, .{ .kind = stored_kind, .link = stored_link }) catch |e| {
        gpa.free(seen_key);
        return e;
    };
    link_owned = false;

    const uid = pending.uid orelse global.uid orelse
        (headerNumber(block[108..116]) orelse return failMsg(gpa, "unrecognized archive"));
    const gid = pending.gid orelse global.gid orelse
        (headerNumber(block[116..124]) orelse return failMsg(gpa, "unrecognized archive"));

    if (uid > uid_type.maxVal()) {
        return failFmt(gpa, "path `{s}` uid {d} does not fit {s}", .{ path, uid, uid_type.asStr() });
    }
    if (gid > gid_type.maxVal()) {
        return failFmt(gpa, "path `{s}` gid {d} does not fit {s}", .{ path, gid, gid_type.asStr() });
    }

    if (kind == .directory) {
        if (!tree.dirs.contains(path)) {
            const dir_key = try gpa.dupe(u8, path);
            tree.dirs.put(gpa, dir_key, {}) catch |e| {
                gpa.free(dir_key);
                return e;
            };
        }
    }
    tree.members += 1;
    pending.reset(gpa);

    discard(stream, size) catch return failMsg(gpa, "unrecognized archive");
    return .ok;
}

fn memberPath(gpa: Allocator, block: *const [512]u8, pending_path: ?[]const u8) (Allocator.Error || error{NotNormalized})![]u8 {
    if (pending_path) |p| return gpa.dupe(u8, p);
    const name = try fieldText(gpa, block[0..100]);
    defer gpa.free(name);
    const prefix = try fieldText(gpa, block[345..500]);
    defer gpa.free(prefix);
    if (prefix.len == 0) return gpa.dupe(u8, name);
    if (name.len == 0) return gpa.dupe(u8, prefix);
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ prefix, name });
}

fn requireAncestors(gpa: Allocator, path: []const u8, tree: *const Tree) !?[]u8 {
    var idx: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, idx, '/')) |slash| {
        const prefix = path[0..slash];
        if (!tree.dirs.contains(prefix)) {
            return (try failFmt(gpa, "path `{s}` is missing explicit directory `{s}`", .{ path, prefix })).err;
        }
        idx = slash + 1;
    }
    return null;
}

fn normalize(gpa: Allocator, raw: []const u8, directory: bool) (Allocator.Error || error{NotNormalized})![]u8 {
    if (std.mem.indexOfAny(u8, raw, "\x00\\") != null) return error.NotNormalized;
    const path = if (directory) blk: {
        if (std.mem.endsWith(u8, raw, "/")) {
            const stripped = raw[0 .. raw.len - 1];
            if (stripped.len == 0 or std.mem.endsWith(u8, stripped, "/")) return error.NotNormalized;
            break :blk stripped;
        }
        break :blk raw;
    } else blk: {
        if (std.mem.endsWith(u8, raw, "/")) return error.NotNormalized;
        break :blk raw;
    };
    if (path.len == 0 or path.len > max_member_path or path[0] == '/') return error.NotNormalized;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) {
            return error.NotNormalized;
        }
    }
    return gpa.dupe(u8, path);
}

fn symlinkTargetStaysWithin(member_path: []const u8, target: []const u8) bool {
    if (target.len == 0 or
        target.len > max_member_path or
        target[0] == '/' or
        std.mem.indexOfAny(u8, target, "\x00\\") != null)
    {
        return false;
    }
    var depth: usize = 0;
    if (std.mem.lastIndexOfScalar(u8, member_path, '/')) |slash| {
        var pit = std.mem.splitScalar(u8, member_path[0..slash], '/');
        while (pit.next()) |p| {
            if (p.len > 0) depth += 1;
        }
    }
    var it = std.mem.splitScalar(u8, target, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (depth == 0) return false;
            depth -= 1;
        } else {
            depth += 1;
        }
    }
    return true;
}

fn shiftRest(gpa: Allocator, rest: *[]u8, after_off: usize) !void {
    const next = try gpa.dupe(u8, rest.*[after_off..]);
    gpa.free(rest.*);
    rest.* = next;
}

/// Follow `target` from the directory containing `member_path`. Intermediate
/// symlinks, including hardlinks that inherited a symlink inode, are expanded.
/// `../sibling` that never enters a symlink stays within the root.
fn symlinkResolvesWithin(gpa: Allocator, tree: *const Tree, member_path: []const u8, target: []const u8) !bool {
    var cwd: [max_member_path]u8 = undefined;
    var cwd_len: usize = 0;
    if (std.mem.lastIndexOfScalar(u8, member_path, '/')) |slash| {
        if (slash > cwd.len) return false;
        @memcpy(cwd[0..slash], member_path[0..slash]);
        cwd_len = slash;
    }

    var rest = try gpa.dupe(u8, target);
    defer gpa.free(rest);
    var hops: usize = 0;

    while (rest.len > 0) {
        const cut = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const part = rest[0..cut];
        const after_off = if (cut == rest.len) rest.len else cut + 1;

        if (part.len == 0 or std.mem.eql(u8, part, ".")) {
            try shiftRest(gpa, &rest, after_off);
            continue;
        }
        if (std.mem.eql(u8, part, "..")) {
            if (cwd_len == 0) return false;
            if (std.mem.lastIndexOfScalar(u8, cwd[0..cwd_len], '/')) |slash| {
                cwd_len = slash;
            } else cwd_len = 0;
            try shiftRest(gpa, &rest, after_off);
            continue;
        }

        const part_len = part.len;
        const with_slash = cwd_len != 0;
        if (cwd_len + part_len + @intFromBool(with_slash) > cwd.len) return false;
        if (with_slash) {
            cwd[cwd_len] = '/';
            cwd_len += 1;
        }
        @memcpy(cwd[cwd_len..][0..part_len], part);
        cwd_len += part_len;

        if (tree.seen.get(cwd[0..cwd_len])) |info| {
            if (info.kind == .symlink) {
                hops += 1;
                if (hops > max_symlink_hops) return false;
                const link = info.link orelse return false;
                if (link.len == 0 or link[0] == '/' or std.mem.indexOfAny(u8, link, "\x00\\") != null) {
                    return false;
                }
                cwd_len -= part_len;
                if (with_slash) cwd_len -= 1;
                const after = rest[after_off..];
                const joined = if (after.len == 0)
                    try gpa.dupe(u8, link)
                else
                    try std.fmt.allocPrint(gpa, "{s}/{s}", .{ link, after });
                gpa.free(rest);
                rest = joined;
                continue;
            }
        }
        try shiftRest(gpa, &rest, after_off);
    }
    return true;
}

fn findSymlinkEscape(gpa: Allocator, tree: *Tree) !?[]u8 {
    var it = tree.seen.keyIterator();
    while (it.next()) |k| {
        const member = tree.seen.get(k.*) orelse continue;
        if (member.kind != .symlink) continue;
        const link = member.link orelse {
            return (try failFmt(gpa, "path `{s}` target is not normalized", .{k.*})).err;
        };
        if (!try symlinkResolvesWithin(gpa, tree, k.*, link)) {
            return (try failFmt(gpa, "path `{s}` target escapes the archive root", .{k.*})).err;
        }
    }
    return null;
}

fn displayPath(raw: []const u8) []const u8 {
    // First 256 Unicode scalar values.
    var chars: usize = 0;
    var i: usize = 0;
    while (i < raw.len and chars < 256) {
        const len = std.unicode.utf8ByteSequenceLength(raw[i]) catch 1;
        if (i + len > raw.len) break;
        i += len;
        chars += 1;
    }
    return raw[0..i];
}

fn applyPax(gpa: Allocator, payload: []const u8, target: *Overrides, global: bool) Allocator.Error!bool {
    var index: usize = 0;
    while (index < payload.len) {
        if (payload[index] == 0) {
            return allZero(payload[index..]);
        }
        const rest = payload[index..];
        const space = std.mem.indexOfScalar(u8, rest, ' ') orelse return false;
        const len_text = rest[0..space];
        const length = std.fmt.parseInt(usize, len_text, 10) catch return false;
        const end = std.math.add(usize, index, length) catch return false;
        if (length < space + 2 or end > payload.len) return false;
        const record = payload[index..end];
        if (record[record.len - 1] != '\n') return false;
        const body = record[space + 1 .. record.len - 1];
        const equals = std.mem.indexOfScalar(u8, body, '=') orelse return false;
        const key = body[0..equals];
        const val = body[equals + 1 ..];
        if (!std.unicode.utf8ValidateSlice(key) or !std.unicode.utf8ValidateSlice(val)) return false;

        if (std.mem.eql(u8, key, "path")) {
            if (global) return false;
            const copy = try gpa.dupe(u8, val);
            if (target.path) |old| gpa.free(old);
            target.path = copy;
        } else if (std.mem.eql(u8, key, "linkpath")) {
            if (global) return false;
            const copy = try gpa.dupe(u8, val);
            if (target.link) |old| gpa.free(old);
            target.link = copy;
        } else if (std.mem.eql(u8, key, "size")) {
            if (global) return false;
            target.size = parseDecimalU128(val) orelse return false;
        } else if (std.mem.eql(u8, key, "uid")) {
            target.uid = parseDecimalU128(val) orelse return false;
        } else if (std.mem.eql(u8, key, "gid")) {
            target.gid = parseDecimalU128(val) orelse return false;
        } else if (std.mem.startsWith(u8, key, "GNU.sparse")) {
            // Sparse 1.0 is typeflag '0'; GNU.sparse.name is the extract path.
            return false;
        }
        index = end;
    }
    return true;
}

fn parseDecimalU128(text: []const u8) ?u128 {
    if (text.len == 0) return null;
    for (text) |b| if (b < '0' or b > '9') return null;
    return std.fmt.parseInt(u128, text, 10) catch null;
}

fn metaText(gpa: Allocator, payload: []const u8) (Allocator.Error || error{BadArchive})![]u8 {
    var end = payload.len;
    while (end > 0 and payload[end - 1] == 0) end -= 1;
    if (std.mem.indexOfScalar(u8, payload[0..end], 0) != null) return error.BadArchive;
    if (!std.unicode.utf8ValidateSlice(payload[0..end])) return error.BadArchive;
    return gpa.dupe(u8, payload[0..end]);
}

fn fieldText(gpa: Allocator, field: []const u8) (Allocator.Error || error{NotNormalized})![]u8 {
    const end = std.mem.indexOfScalar(u8, field, 0) orelse field.len;
    if (!std.unicode.utf8ValidateSlice(field[0..end])) return error.NotNormalized;
    return gpa.dupe(u8, field[0..end]);
}

fn headerNumber(field: []const u8) ?u128 {
    if (field.len == 0) return null;
    if (field[0] == 0xff or ((field[0] & 0x80) != 0 and field[0] != 0x80)) return null;
    if (field[0] == 0x80) {
        var value: u128 = 0;
        for (field[1..]) |b| {
            if (value > (std.math.maxInt(u128) >> 8)) return null;
            value = (value << 8) | @as(u128, b);
        }
        return value;
    }
    return parseOctal(field);
}

fn parseOctal(field: []const u8) ?u128 {
    var start: usize = 0;
    while (start < field.len and (field[start] == 0 or field[start] == ' ')) start += 1;
    var end = start;
    while (end < field.len and field[end] != 0 and field[end] != ' ') end += 1;
    for (field[end..]) |b| {
        if (b != 0 and b != ' ') return null;
    }
    const digits = field[start..end];
    if (digits.len == 0) return 0;
    for (digits) |b| {
        if (b < '0' or b > '7') return null;
    }
    return std.fmt.parseInt(u128, digits, 8) catch null;
}

fn headerChecksum(block: *const [512]u8) bool {
    const stored = parseOctal(block[148..156]) orelse return false;
    var sum: u32 = 0;
    for (block, 0..) |b, i| {
        sum += if (i >= 148 and i < 156) @as(u32, ' ') else @as(u32, b);
    }
    return @as(u128, sum) == stored;
}

fn readBlock(stream: ArchiveStream) error{BadArchive}!?[512]u8 {
    var block: [512]u8 = undefined;
    var filled: usize = 0;
    while (filled < block.len) {
        const n = try stream.read(block[filled..]);
        if (n == 0) {
            if (filled == 0) return null;
            return error.BadArchive;
        }
        filled += n;
    }
    return block;
}

fn readMeta(gpa: Allocator, stream: ArchiveStream, size_128: u128) (Allocator.Error || error{BadArchive})![]u8 {
    if (size_128 > max_meta_bytes) return error.BadArchive;
    const size: u64 = @intCast(size_128);
    const len: usize = @intCast(size);
    const payload = try gpa.alloc(u8, len);
    errdefer gpa.free(payload);
    try stream.readExact(payload);
    const padded = paddedSize(size) orelse return error.BadArchive;
    try discardN(stream, padded - size);
    return payload;
}

fn discard(stream: ArchiveStream, size: u64) error{BadArchive}!void {
    const padded = paddedSize(size) orelse return error.BadArchive;
    try discardN(stream, padded);
}

fn discardN(stream: ArchiveStream, total: u64) error{BadArchive}!void {
    var left = total;
    var buf: [8192]u8 = undefined;
    while (left > 0) {
        const chunk: usize = @intCast(@min(left, buf.len));
        try stream.readExact(buf[0..chunk]);
        left -= chunk;
    }
}

fn paddedSize(size: u64) ?u64 {
    const rem = size % 512;
    if (rem == 0) return size;
    return std.math.add(u64, size, 512 - rem) catch null;
}

fn consumeTrailer(stream: ArchiveStream) bool {
    var buf: [512]u8 = undefined;
    while (true) {
        var filled: usize = 0;
        while (filled < buf.len) {
            const n = stream.read(buf[filled..]) catch return false;
            if (n == 0) {
                return allZero(buf[0..filled]);
            }
            filled += n;
        }
        if (!allZero(&buf)) return false;
    }
}

test "normalize and symlinkTargetStaysWithin enforce archive path boundaries" {
    const gpa = std.testing.allocator;
    const ok_dir = try normalize(gpa, "pkg/", true);
    defer gpa.free(ok_dir);
    try std.testing.expectEqualStrings("pkg", ok_dir);
    try std.testing.expectError(error.NotNormalized, normalize(gpa, "../pkg", false));
    try std.testing.expectError(error.NotNormalized, normalize(gpa, "/pkg", false));
    try std.testing.expectError(error.NotNormalized, normalize(gpa, "pkg//file", false));
    try std.testing.expectError(error.NotNormalized, normalize(gpa, "pkg/", false));
    try std.testing.expect(symlinkTargetStaysWithin("a/b/link", "../c"));
    try std.testing.expect(!symlinkTargetStaysWithin("a/link", "../../escape"));
    try std.testing.expect(!symlinkTargetStaysWithin("a/link", "/abs"));
}

test "headerNumber parses octal and base-256 and rejects trailing junk" {
    try std.testing.expectEqual(@as(?u128, 0o644), headerNumber("0000644\x00"));
    try std.testing.expectEqual(@as(?u128, null), headerNumber("1\x00junk!!"));
    const b256 = [_]u8{ 0x80, 0x00, 0x00, 0x00, 0xff, 0xff, 0xff, 0xff };
    try std.testing.expectEqual(@as(?u128, 4294967295), headerNumber(&b256));
}

fn testPutOctal(field: []u8, value: u64) void {
    var buf: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{o}", .{value}) catch unreachable;
    @memset(field, '0');
    field[field.len - 1] = 0;
    const dst_start = (field.len - 1) - s.len;
    @memcpy(field[dst_start .. field.len - 1], s);
}

fn testFinishHeader(block: *[512]u8) void {
    @memcpy(block[257..262], "ustar");
    @memcpy(block[263..265], "00");
    var sum: u32 = 0;
    for (block, 0..) |b, i| {
        sum += if (i >= 148 and i < 156) @as(u32, ' ') else @as(u32, b);
    }
    var cbuf: [16]u8 = undefined;
    const cstr = std.fmt.bufPrint(&cbuf, "{o:0>6}\x00 ", .{sum}) catch unreachable;
    @memcpy(block[148..156], cstr[0..8]);
}

fn testHeader(name: []const u8, typeflag: u8, uid: u64, gid: u64, size: u64) [512]u8 {
    var block: [512]u8 = @splat(0);
    @memcpy(block[0..name.len], name);
    testPutOctal(block[100..108], 0o644);
    testPutOctal(block[108..116], uid);
    testPutOctal(block[116..124], gid);
    testPutOctal(block[124..136], size);
    block[156] = typeflag;
    testFinishHeader(&block);
    return block;
}

fn testAppendFile(gpa: Allocator, out: *std.ArrayList(u8), name: []const u8, uid: u64, gid: u64, payload: []const u8) !void {
    const hdr = testHeader(name, '0', uid, gid, payload.len);
    try out.appendSlice(gpa, &hdr);
    try out.appendSlice(gpa, payload);
    const pad = (512 - (payload.len % 512)) % 512;
    try out.appendNTimes(gpa, 0, pad);
}

fn testAppendDir(gpa: Allocator, out: *std.ArrayList(u8), name: []const u8, uid: u64, gid: u64) !void {
    const with_slash = try std.fmt.allocPrint(gpa, "{s}/", .{name});
    defer gpa.free(with_slash);
    const hdr = testHeader(with_slash, '5', uid, gid, 0);
    try out.appendSlice(gpa, &hdr);
}

fn testGzipCompress(gpa: Allocator, raw: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = try .initCapacity(gpa, 64);
    errdefer aw.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var comp = try flate.Compress.init(&aw.writer, window, .gzip, .default);
    try comp.writer.writeAll(raw);
    try comp.finish();
    return aw.toOwnedSlice();
}

fn testSha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    const digits = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (digest, 0..) |b, i| {
        out[i * 2] = digits[b >> 4];
        out[i * 2 + 1] = digits[b & 0x0f];
    }
    return out;
}

fn testWriteManifestAndArchive(
    gpa: Allocator,
    root: []const u8,
    name: []const u8,
    bytes: []const u8,
    uid_type: []const u8,
    gid_type: []const u8,
) ![]u8 {
    const ingest = try std.fmt.allocPrint(gpa, "{s}/ingest", .{root});
    defer gpa.free(ingest);
    const ingest_z = try gpa.dupeSentinel(u8, ingest, 0);
    defer gpa.free(ingest_z);
    _ = sys.call(linux.mkdirat, .{ fsx.cwd, ingest_z.ptr, @as(linux.mode_t, 0o755) }) catch {};
    const arc_path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ ingest, name });
    defer gpa.free(arc_path);
    {
        const fd = try sys.openat(fsx.cwd, arc_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
        defer sys.close(fd);
        try sys.writeAll(fd, bytes);
    }
    const sha = testSha256Hex(bytes);
    const man_path = try std.fmt.allocPrint(gpa, "{s}/manifest.json", .{root});
    errdefer gpa.free(man_path);
    const json_text = try std.fmt.allocPrint(
        gpa,
        "{{\"directory\":\"ingest\",\"name\":\"{s}\",\"sha256\":\"{s}\",\"uid_type\":\"{s}\",\"gid_type\":\"{s}\"}}\n",
        .{ name, sha, uid_type, gid_type },
    );
    defer gpa.free(json_text);
    {
        const fd = try sys.openat(fsx.cwd, man_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
        defer sys.close(fd);
        try sys.writeAll(fd, json_text);
    }
    return man_path;
}

fn testMkTempDir(gpa: Allocator, tag: []const u8) ![]u8 {
    var rnd: [4]u8 = undefined;
    _ = sys.call(linux.getrandom, .{ &rnd, rnd.len, 0 }) catch {};
    const path = try std.fmt.allocPrint(gpa, "/tmp/eb-cvmfs-archive-test-{s}-{d}-{x:0>8}", .{
        tag,
        linux.getpid(),
        std.mem.readInt(u32, &rnd, .little),
    });
    const z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(z);
    _ = try sys.call(linux.mkdirat, .{ fsx.cwd, z.ptr, @as(linux.mode_t, 0o700) });
    return path;
}

fn testRmTree(gpa: Allocator, root: []const u8) void {
    const ingest = std.fmt.allocPrint(gpa, "{s}/ingest", .{root}) catch return;
    defer gpa.free(ingest);
    for ([_][]const u8{ "cache.tar", "cache.tar.gz", "cache.tgz" }) |n| {
        const p = std.fmt.allocPrint(gpa, "{s}/{s}", .{ ingest, n }) catch continue;
        defer gpa.free(p);
        sys.unlinkat(fsx.cwd, p, 0) catch {};
    }
    sys.unlinkat(fsx.cwd, ingest, sys.AT.REMOVEDIR) catch {};
    const mp = std.fmt.allocPrint(gpa, "{s}/manifest.json", .{root}) catch return;
    defer gpa.free(mp);
    sys.unlinkat(fsx.cwd, mp, 0) catch {};
    sys.unlinkat(fsx.cwd, root, sys.AT.REMOVEDIR) catch {};
}

test "gzip single-member, multi-member, trailing garbage, and magic mismatch" {
    const gpa = std.testing.allocator;
    var tar: std.ArrayList(u8) = .empty;
    defer tar.deinit(gpa);
    try testAppendDir(gpa, &tar, "pkg", 0, 0);
    try testAppendFile(gpa, &tar, "pkg/file", 1000, 1000, "hello");
    try tar.appendNTimes(gpa, 0, 1024);

    // 1. Valid single-member .tar.gz
    const gz = try testGzipCompress(gpa, tar.items);
    defer gpa.free(gz);
    {
        const root = try testMkTempDir(gpa, "gz-ok");
        defer {
            testRmTree(gpa, root);
            gpa.free(root);
        }
        const mp = try testWriteManifestAndArchive(gpa, root, "cache.tar.gz", gz, "i32", "i32");
        defer gpa.free(mp);
        switch (try check(gpa, mp)) {
            .ok => {},
            .err => |msg| {
                defer gpa.free(msg);
                std.debug.print("unexpected error: {s}\n", .{msg});
                return error.TestUnexpectedResult;
            },
        }
    }

    // 2. Valid multi-member concatenated .tar.gz (split tar across two gzip members)
    {
        const half = tar.items.len / 2;
        const gz1 = try testGzipCompress(gpa, tar.items[0..half]);
        defer gpa.free(gz1);
        const gz2 = try testGzipCompress(gpa, tar.items[half..]);
        defer gpa.free(gz2);
        const multi = try std.mem.concat(gpa, u8, &.{ gz1, gz2 });
        defer gpa.free(multi);

        const root = try testMkTempDir(gpa, "gz-multi");
        defer {
            testRmTree(gpa, root);
            gpa.free(root);
        }
        const mp = try testWriteManifestAndArchive(gpa, root, "cache.tgz", multi, "i32", "i32");
        defer gpa.free(mp);
        switch (try check(gpa, mp)) {
            .ok => {},
            .err => |msg| {
                defer gpa.free(msg);
                std.debug.print("unexpected multi-gz error: {s}\n", .{msg});
                return error.TestUnexpectedResult;
            },
        }
    }

    // 3. Trailing non-gzip garbage after gzip member must be rejected
    {
        const extra = try std.mem.concat(gpa, u8, &.{ gz, "junk" });
        defer gpa.free(extra);
        const root = try testMkTempDir(gpa, "gz-extra");
        defer {
            testRmTree(gpa, root);
            gpa.free(root);
        }
        const mp = try testWriteManifestAndArchive(gpa, root, "cache.tar.gz", extra, "i32", "i32");
        defer gpa.free(mp);
        switch (try check(gpa, mp)) {
            .ok => return error.TestUnexpectedResult,
            .err => |msg| {
                defer gpa.free(msg);
                try std.testing.expect(std.mem.indexOf(u8, msg, "unrecognized archive") != null);
            },
        }
    }

    // 4. Plain .tar carrying gzip bytes must be rejected
    {
        const root = try testMkTempDir(gpa, "tar-gzmagic");
        defer {
            testRmTree(gpa, root);
            gpa.free(root);
        }
        const mp = try testWriteManifestAndArchive(gpa, root, "cache.tar", gz, "i32", "i32");
        defer gpa.free(mp);
        switch (try check(gpa, mp)) {
            .ok => return error.TestUnexpectedResult,
            .err => |msg| {
                defer gpa.free(msg);
                try std.testing.expect(std.mem.indexOf(u8, msg, "unrecognized archive") != null);
            },
        }
    }
}
