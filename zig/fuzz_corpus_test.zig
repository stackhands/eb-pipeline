//! Tests for the fuzz seeds in `zig/fuzz_corpus.zig` and for the check that
//! keeps binary files out of `zig/fuzz_corpus/`.
const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const Smith = testing.Smith;
const corpus = @import("fuzz_corpus.zig");
const Scratch = @import("fuzz_scratch.zig").Scratch;

/// SHA-256 of the 44 seeds in name order, each framed as one `Smith.slice`.
const seed_digest = "f81144e67181001dfd6ae25d0406f0969cc4822f08b6f78f639f66a7a0f850b9";

fn byName(_: void, a: corpus.Seed, b: corpus.Seed) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

test "the fuzz seeds keep their bytes" {
    try testing.expectEqual(@as(usize, 13), corpus.inline_seeds.len);
    try testing.expectEqual(@as(usize, 31), corpus.file_seeds.len);
    inline for (corpus.seeds) |s| try testing.expectEqualSlices(u8, s.bytes, corpus.raw(s.name));
    for ([_][]const corpus.Seed{ &corpus.inline_seeds, &corpus.file_seeds }) |group| {
        for (group[0 .. group.len - 1], group[1..]) |before, s| try testing.expect(byName({}, before, s));
    }
    var sorted = corpus.seeds;
    std.mem.sort(corpus.Seed, &sorted, {}, byName);
    try testing.expectEqual(@as(usize, 44), sorted.len);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    for (sorted, 0..) |s, i| {
        if (i > 0) try testing.expect(!std.mem.eql(u8, sorted[i - 1].name, s.name));
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(s.bytes.len), .little);
        hasher.update(&len);
        hasher.update(s.bytes);
    }
    const got = std.fmt.bytesToHex(hasher.finalResult(), .lower);
    try testing.expectEqualStrings(seed_digest, &got);
}

test "seed and pair frame inline and file seeds alike" {
    try testing.expectEqualSlices(u8, "\x06\x00\x00\x00in\x00put", corpus.seed("path-nul.bin"));
    try testing.expectEqualSlices(u8, "\x03\x00\x00\x00d/b", corpus.seed("path-child.txt"));
    try testing.expectEqualSlices(u8, "\x00\x00\x00\x00", corpus.seed("empty.bin"));
    try testing.expectEqualSlices(u8, "\x03\x00\x00\x00d/b\x02\x00\x00\x00\xff\x80", corpus.pair("path-child.txt", "list-nonlead.bin"));
}

test "every file seed is plain text" {
    for (corpus.file_seeds) |s| try corpus.checkFile(s.name, s.bytes);
}

test "checkFile refuses binary names and binary content" {
    try corpus.checkFile("a.txt", "plain\ttext\r\ncaf\xc3\xa9");
    try corpus.checkFile("a.txt", "");
    try testing.expectError(error.BinaryName, corpus.checkFile("a.bin", "plain"));
    try testing.expectError(error.BinaryName, corpus.checkFile("a.Bin", "plain"));
    try testing.expectError(error.BinaryName, corpus.checkFile("a.GZ", "plain"));
    try testing.expectError(error.BinaryName, corpus.checkFile("a.Tar", "plain"));
    try testing.expect(!corpus.binaryName("a.binary"));
    try testing.expect(!corpus.binaryName("notes.gz.txt"));
    try testing.expectError(error.BinaryContent, corpus.checkFile("a.txt", "a\x00b"));
    try testing.expectError(error.BinaryContent, corpus.checkFile("a.txt", "\xff"));
    try testing.expectError(error.BinaryContent, corpus.checkFile("a.txt", "\x7f"));
    try testing.expectError(error.BinaryContent, corpus.checkFile("a.txt", "\xc2\x85"));
}

test "checkDir refuses a binary file, a directory and a symlink" {
    const gpa = testing.allocator;
    const io = testing.io;
    const s = try Scratch.init(gpa, "corpus");
    defer s.deinit();
    const path = (try s.join(gpa, "ingest")).?;
    defer gpa.free(path);
    const dir = try Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);

    try dir.writeFile(io, .{ .sub_path = "a.txt", .data = "plain" });
    try testing.expectEqual(@as(usize, 1), try corpus.checkDir(gpa, io, path, false));

    try dir.writeFile(io, .{ .sub_path = "b.txt", .data = corpus.raw("archive.tar.gz") });
    try testing.expectError(error.BinaryContent, corpus.checkDir(gpa, io, path, false));
    try dir.deleteFile(io, "b.txt");

    try dir.writeFile(io, .{ .sub_path = "c.bin", .data = "plain" });
    try testing.expectError(error.BinaryName, corpus.checkDir(gpa, io, path, false));
    try dir.deleteFile(io, "c.bin");

    try dir.writeFile(io, .{ .sub_path = "notes.GZ", .data = "plain" });
    try testing.expectError(error.BinaryName, corpus.checkDir(gpa, io, path, false));
    try dir.deleteFile(io, "notes.GZ");

    try dir.writeFile(io, .{ .sub_path = "pkg.tar", .data = "plain" });
    try testing.expectError(error.BinaryName, corpus.checkDir(gpa, io, path, false));
    try dir.deleteFile(io, "pkg.tar");

    try dir.createDirPath(io, "d");
    try testing.expectError(error.NotRegularFile, corpus.checkDir(gpa, io, path, false));
    try dir.deleteDir(io, "d");

    try dir.symLink(io, "a.txt", "link.txt", .{});
    try testing.expectError(error.NotRegularFile, corpus.checkDir(gpa, io, path, false));
    try dir.deleteFile(io, "link.txt");

    const file_path = (try s.join(gpa, "ingest/a.txt")).?;
    defer gpa.free(file_path);
    try testing.expectError(error.NotDirectory, corpus.checkDir(gpa, io, file_path, false));

    try testing.expectEqual(@as(usize, 1), try corpus.checkDir(gpa, io, path, false));
}

fn plainTextReference(bytes: []const u8) bool {
    const view = std.unicode.Utf8View.init(bytes) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        switch (cp) {
            '\t', '\n', '\r' => {},
            0...0x08, 0x0b, 0x0c, 0x0e...0x1f, 0x7f...0x9f => return false,
            else => {},
        }
    }
    return true;
}

fn fuzzCheckFile(_: void, smith: *Smith) anyerror!void {
    var name_buf: [32]u8 = undefined;
    var body_buf: [256]u8 = undefined;
    const name = name_buf[0..smith.slice(&name_buf)];
    const body = body_buf[0..smith.slice(&body_buf)];

    var lower: [32]u8 = undefined;
    const folded = std.ascii.lowerString(&lower, name);
    const named = std.mem.endsWith(u8, folded, ".bin") or
        std.mem.endsWith(u8, folded, ".gz") or
        std.mem.endsWith(u8, folded, ".tar");
    const text = plainTextReference(body);
    try testing.expectEqual(text, corpus.plainText(body));
    try testing.expectEqual(named, corpus.binaryName(name));
    if (named) {
        try testing.expectError(error.BinaryName, corpus.checkFile(name, body));
    } else if (!text) {
        try testing.expectError(error.BinaryContent, corpus.checkFile(name, body));
    } else {
        try corpus.checkFile(name, body);
    }
}

const check_seeds = [_][]const u8{
    corpus.entry(&.{ "a.json", corpus.raw("context.json") }),
    corpus.entry(&.{ "a.txt", corpus.raw("list.txt") }),
    corpus.entry(&.{ "a.bin", corpus.raw("rfc3339.txt") }),
    corpus.entry(&.{ "a.GZ", corpus.raw("empty.bin") }),
    corpus.entry(&.{ "a.tar", corpus.raw("shell.txt") }),
    corpus.entry(&.{ "a.txt", corpus.raw("archive.tar.gz") }),
    corpus.entry(&.{ "a.txt", corpus.raw("text-mixed.bin") }),
    corpus.entry(&.{ "a.txt", corpus.raw("list-invalid-tail.bin") }),
    corpus.entry(&.{ "a.txt", corpus.raw("env0.bin") }),
    corpus.entry(&.{ ".bin", "x" }),
};

test "fuzz checkFile accepts only plain text under a plain name" {
    try testing.fuzz({}, fuzzCheckFile, .{ .corpus = &check_seeds });
}
