//! Seed inputs for the fuzz tests.
//! 13 seeds are byte literals and strings in this file.
//! 12 of them contain binary bytes, and `empty.bin` is here because its
//! name ends in `.bin`.
//! The other 31 seeds are plain text and are read from `zig/fuzz_corpus/`.
//! `std.testing.Smith.slice` reads a little-endian `u32` length before the
//! bytes, so each seed is framed with that length.
const std = @import("std");
const Io = std.Io;

/// One named seed input.
pub const Seed = struct {
    /// The name of the corpus file the bytes came from.
    name: []const u8,
    /// The unframed bytes.
    bytes: []const u8,
};

// Bytes placed at offset `at` of a zero-filled buffer.
const Field = struct {
    at: usize,
    bytes: []const u8,
};

// A zero-filled buffer of `len` bytes with each field written at its offset.
fn placed(comptime len: usize, comptime fields: []const Field) []const u8 {
    const filled = comptime filled: {
        var out: [len]u8 = @splat(0);
        for (fields) |f| @memcpy(out[f.at..][0..f.bytes.len], f.bytes);
        break :filled out;
    };
    return &filled;
}

const archive = placed(3072, &[_]Field{
    .{ .at = 0, .bytes = "pkg/" },
    .{ .at = 100, .bytes = "0000755\x000000000\x000000000\x0000000000000\x0000000000000\x00006526\x00 5" },
    .{ .at = 257, .bytes = "ustar\x0000" },
    .{ .at = 512, .bytes = "pkg/file" },
    .{ .at = 612, .bytes = "0000644\x000000000\x000000000\x0000000000005\x0000000000000\x00007363\x00 0" },
    .{ .at = 769, .bytes = "ustar\x0000" },
    .{ .at = 1024, .bytes = "hello" },
    .{ .at = 1536, .bytes = "pkg/alias" },
    .{ .at = 1636, .bytes = "0000644\x000000000\x000000000\x0000000000000\x0000000000000\x00010372\x00 2file" },
    .{ .at = 1793, .bytes = "ustar\x0000" },
});

const archive_escape = placed(2048, &[_]Field{
    .{ .at = 0, .bytes = "pkg/" },
    .{ .at = 100, .bytes = "0000755\x000000000\x000000000\x0000000000000\x0000000000000\x00006526\x00 5" },
    .{ .at = 257, .bytes = "ustar\x0000" },
    .{ .at = 512, .bytes = "pkg/up" },
    .{ .at = 612, .bytes = "0000644\x000000000\x000000000\x0000000000000\x0000000000000\x00010207\x00 2../../etc" },
    .{ .at = 769, .bytes = "ustar\x0000" },
});

const plan = @embedFile("fuzz_corpus/plan.json");

const plan_pair = placed(2 * plan.len + 1, &[_]Field{
    .{ .at = 0, .bytes = plan },
    .{ .at = plan.len + 1, .bytes = plan },
});

/// The seeds written in this file, in bytewise name order.
pub const inline_seeds = [_]Seed{
    .{ .name = "archive-escape.tar", .bytes = archive_escape },
    .{ .name = "archive-truncated.tar", .bytes = archive[0..700] },
    .{ .name = "archive.tar", .bytes = archive },
    .{
        .name = "archive.tar.gz",
        .bytes = &[_]u8{
            0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0xff, 0xed, 0xd4,
            0x31, 0x0e, 0x80, 0x20, 0x0c, 0x05, 0xd0, 0x1e, 0x85, 0x1b, 0x88, 0x40,
            0xe1, 0x3c, 0x0c, 0xa8, 0x44, 0x12, 0x89, 0xe8, 0xfd, 0x6d, 0x1c, 0x89,
            0x71, 0x43, 0x07, 0xfa, 0x96, 0x76, 0xeb, 0xf0, 0xf3, 0x9b, 0xd7, 0x79,
            0x80, 0xc6, 0x24, 0x71, 0x88, 0xf7, 0x24, 0xf5, 0x7c, 0xd8, 0x2d, 0x2a,
            0x0b, 0x02, 0xe1, 0x03, 0x67, 0x39, 0xfc, 0x4e, 0x27, 0xa1, 0x4f, 0x99,
            0xf2, 0x9f, 0x62, 0x0a, 0xad, 0xf3, 0xb7, 0xc6, 0xbc, 0xe4, 0x8f, 0x55,
            0xfe, 0x4e, 0x5b, 0x0d, 0x42, 0x72, 0xfe, 0xcd, 0x2d, 0x21, 0xa5, 0x0d,
            0x18, 0x74, 0xdc, 0x7f, 0x9f, 0xa2, 0x2f, 0xbf, 0xf6, 0xbf, 0xda, 0x47,
            0xa9, 0x9d, 0x02, 0xa1, 0x5a, 0x3f, 0x26, 0xee, 0x3f, 0x63, 0xac, 0x63,
            0x17, 0xef, 0x47, 0xe0, 0xb1, 0x00, 0x0c, 0x00, 0x00,
        },
    },
    .{ .name = "empty.bin", .bytes = "" },
    .{ .name = "env0-duplicate.bin", .bytes = "A=1\x00A=2\x00B=3\x00" },
    .{ .name = "env0.bin", .bytes = "PATH=/usr/bin\x00HOME=/h\x00EMPTY=\x00NOEQ\x00\x00" },
    .{ .name = "flag-bytes.bin", .bytes = "--name=a\xffb" },
    .{ .name = "list-invalid-tail.bin", .bytes = "\xcb\x08\xfa\x92%\x03\xc7\x8a\xb2l@j\xad" },
    .{ .name = "list-nonlead.bin", .bytes = "\xff\x80" },
    .{ .name = "path-nul.bin", .bytes = "in\x00put" },
    .{ .name = "plan-pair.json", .bytes = plan_pair },
    .{ .name = "text-mixed.bin", .bytes = "quote \" back\\ slash\n\t\x00\x1f \xc3\xa9" },
};

/// The seeds read from the plain-text files in `zig/fuzz_corpus/`, in bytewise name order.
pub const file_seeds = [_]Seed{
    .{ .name = "attestation.json", .bytes = @embedFile("fuzz_corpus/attestation.json") },
    .{ .name = "batch-item.json", .bytes = @embedFile("fuzz_corpus/batch-item.json") },
    .{ .name = "batch-report-wide.json", .bytes = @embedFile("fuzz_corpus/batch-report-wide.json") },
    .{ .name = "batch-report.json", .bytes = @embedFile("fuzz_corpus/batch-report.json") },
    .{ .name = "cmdline.txt", .bytes = @embedFile("fuzz_corpus/cmdline.txt") },
    .{ .name = "context.json", .bytes = @embedFile("fuzz_corpus/context.json") },
    .{ .name = "easystack-flow.yml", .bytes = @embedFile("fuzz_corpus/easystack-flow.yml") },
    .{ .name = "easystack.yml", .bytes = @embedFile("fuzz_corpus/easystack.yml") },
    .{ .name = "flag.txt", .bytes = @embedFile("fuzz_corpus/flag.txt") },
    .{ .name = "guest-spec.json", .bytes = @embedFile("fuzz_corpus/guest-spec.json") },
    .{ .name = "hex32.txt", .bytes = @embedFile("fuzz_corpus/hex32.txt") },
    .{ .name = "json-object.json", .bytes = @embedFile("fuzz_corpus/json-object.json") },
    .{ .name = "list-quote.txt", .bytes = @embedFile("fuzz_corpus/list-quote.txt") },
    .{ .name = "list.txt", .bytes = @embedFile("fuzz_corpus/list.txt") },
    .{ .name = "lmod.json", .bytes = @embedFile("fuzz_corpus/lmod.json") },
    .{ .name = "manifest-abs.json", .bytes = @embedFile("fuzz_corpus/manifest-abs.json") },
    .{ .name = "manifest-escape.json", .bytes = @embedFile("fuzz_corpus/manifest-escape.json") },
    .{ .name = "manifest.json", .bytes = @embedFile("fuzz_corpus/manifest.json") },
    .{ .name = "path-abs.txt", .bytes = @embedFile("fuzz_corpus/path-abs.txt") },
    .{ .name = "path-back.txt", .bytes = @embedFile("fuzz_corpus/path-back.txt") },
    .{ .name = "path-child.txt", .bytes = @embedFile("fuzz_corpus/path-child.txt") },
    .{ .name = "path-escape.txt", .bytes = @embedFile("fuzz_corpus/path-escape.txt") },
    .{ .name = "path-link.txt", .bytes = @embedFile("fuzz_corpus/path-link.txt") },
    .{ .name = "path-out.txt", .bytes = @embedFile("fuzz_corpus/path-out.txt") },
    .{ .name = "path-rel.txt", .bytes = @embedFile("fuzz_corpus/path-rel.txt") },
    .{ .name = "path-root.txt", .bytes = @embedFile("fuzz_corpus/path-root.txt") },
    .{ .name = "plan.json", .bytes = @embedFile("fuzz_corpus/plan.json") },
    .{ .name = "resume-log.txt", .bytes = @embedFile("fuzz_corpus/resume-log.txt") },
    .{ .name = "rfc3339-offset.txt", .bytes = @embedFile("fuzz_corpus/rfc3339-offset.txt") },
    .{ .name = "rfc3339.txt", .bytes = @embedFile("fuzz_corpus/rfc3339.txt") },
    .{ .name = "shell.txt", .bytes = @embedFile("fuzz_corpus/shell.txt") },
};

/// Every seed, the inline seeds first.
pub const seeds = inline_seeds ++ file_seeds;

/// The bytes of the seed `name`.
/// An unknown name is a compile error.
pub fn raw(comptime name: []const u8) []const u8 {
    return comptime found: {
        @setEvalBranchQuota(100_000);
        for (seeds) |s| {
            if (std.mem.eql(u8, s.name, name)) break :found s.bytes;
        }
        @compileError("no fuzz seed named " ++ name);
    };
}

/// One corpus entry: each part of `parts` framed as one `Smith.slice`.
pub fn entry(comptime parts: []const []const u8) []const u8 {
    const framed = comptime framed: {
        var total: usize = 0;
        for (parts) |p| total += 4 + p.len;
        var out: [total]u8 = undefined;
        var at: usize = 0;
        for (parts) |p| {
            std.mem.writeInt(u32, out[at..][0..4], @intCast(p.len), .little);
            @memcpy(out[at + 4 ..][0..p.len], p);
            at += 4 + p.len;
        }
        break :framed out;
    };
    return &framed;
}

/// One corpus entry holding the seed `name`.
pub fn seed(comptime name: []const u8) []const u8 {
    return entry(&.{raw(name)});
}

/// One corpus entry holding the seeds `first` and `second`, in that order.
pub fn pair(comptime first: []const u8, comptime second: []const u8) []const u8 {
    return entry(&.{ raw(first), raw(second) });
}

/// Why a corpus file is refused.
pub const FileError = error{ BinaryName, BinaryContent, NotRegularFile };

/// Whether `name` ends in `.bin`, `.gz` or `.tar`, in any letter case.
pub fn binaryName(name: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(name, ".bin") or
        std.ascii.endsWithIgnoreCase(name, ".gz") or
        std.ascii.endsWithIgnoreCase(name, ".tar");
}

/// Whether `bytes` is plain text: valid UTF-8 with no control character
/// other than tab, line feed and carriage return.
pub fn plainText(bytes: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(bytes)) return false;
    var i: usize = 0;
    while (i < bytes.len) {
        const c = bytes[i];
        if (c < 0x20 and c != '\t' and c != '\n' and c != '\r') return false;
        if (c == 0x7f) return false;
        // U+0080 to U+009F are the C1 control characters.
        if (c == 0xc2 and bytes[i + 1] < 0xa0) return false;
        i += 1;
    }
    return true;
}

/// Refuse a corpus file with a binary name or binary content.
pub fn checkFile(name: []const u8, bytes: []const u8) FileError!void {
    if (binaryName(name)) return error.BinaryName;
    if (!plainText(bytes)) return error.BinaryContent;
}

// `checkDir` reads at most this many bytes from one corpus file.
const max_file = 64 * 1024;

/// Check every entry of the corpus directory at `path` and return how many
/// files it holds. `report` prints the name of the refused entry.
pub fn checkDir(gpa: std.mem.Allocator, io: Io, path: []const u8, report: bool) !usize {
    const top = try Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
    if (top.kind != .directory) {
        if (report) std.debug.print("fuzz corpus: {s}: NotDirectory\n", .{path});
        return error.NotDirectory;
    }
    const dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |e| {
        checkEntry(gpa, io, dir, e) catch |err| {
            if (report) std.debug.print("fuzz corpus: {s}/{s}: {s}\n", .{ path, e.name, @errorName(err) });
            return err;
        };
        count += 1;
    }
    return count;
}

fn checkEntry(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, e: Io.Dir.Entry) !void {
    const kind = if (e.kind == .unknown) (try dir.statFile(io, e.name, .{ .follow_symlinks = false })).kind else e.kind;
    if (kind != .file) return error.NotRegularFile;
    const bytes = try dir.readFileAlloc(io, e.name, gpa, .limited(max_file + 1));
    defer gpa.free(bytes);
    try checkFile(e.name, bytes);
}
