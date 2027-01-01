//! The approval list that run --site-approvals FILE reads, and the check of
//! a site file's bytes against it. An approval is the SHA-256 of those bytes.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The largest approval list that is read, in bytes.
pub const max_list_bytes: usize = 1024 * 1024;

/// A SHA-256 digest as 64 lowercase hexadecimal digits.
pub const Digest = [64]u8;

/// The result of parsing an approval list.
pub const Parsed = union(enum) {
    /// The approved digests, in file order.
    ok: []const Digest,
    /// The number, from 1, of the first malformed line.
    bad_line: usize,
};

/// The outcome of checking a site file's bytes against the approved digests.
pub const Verdict = union(enum) {
    /// The same slice that was hashed. Callers parse this slice.
    approved: []const u8,
    /// The digest of the bytes, which no entry lists.
    refused: Digest,
};

/// The SHA-256 of bytes.
pub fn digestOf(bytes: []const u8) Digest {
    var raw: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &raw, .{});
    return std.fmt.bytesToHex(raw, .lower);
}

fn isLowerHex(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
}

/// The digest of one entry: 64 lowercase hexadecimal digits, alone or
/// followed by two spaces or by a space and an asterisk and then a label.
/// Null when the line is not an entry.
pub fn parseEntry(line: []const u8) ?Digest {
    if (line.len < 64) return null;
    for (line[0..64]) |c| {
        if (!isLowerHex(c)) return null;
    }
    if (line.len > 64) {
        if (line.len < 67) return null;
        if (line[64] != ' ') return null;
        if (line[65] != ' ' and line[65] != '*') return null;
        for (line[66..]) |c| {
            if (c < 0x20 or c == 0x7f) return null;
        }
    }
    return line[0..64].*;
}

/// Parse an approval list. Lines end at a line feed. Empty lines and lines
/// that start with '#' are skipped. One malformed line refuses the list.
pub fn parse(a: Allocator, text: []const u8) Allocator.Error!Parsed {
    var out: std.ArrayList(Digest) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    while (it.next()) |line| {
        number += 1;
        if (line.len == 0 or line[0] == '#') continue;
        const d = parseEntry(line) orelse return .{ .bad_line = number };
        try out.append(a, d);
    }
    return .{ .ok = try out.toOwnedSlice(a) };
}

/// True when approved lists d.
pub fn listed(approved: []const Digest, d: Digest) bool {
    for (approved) |e| {
        if (std.mem.eql(u8, &e, &d)) return true;
    }
    return false;
}

/// Hash bytes once and look the digest up in approved.
pub fn check(approved: []const Digest, bytes: []const u8) Verdict {
    const d = digestOf(bytes);
    if (listed(approved, d)) return .{ .approved = bytes };
    return .{ .refused = d };
}

const abc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
const empty = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";

test "the digest is the SHA-256 of the bytes" {
    const d = digestOf("abc");
    const e = digestOf("");
    try std.testing.expectEqualStrings(abc, &d);
    try std.testing.expectEqualStrings(empty, &e);
}

test "an approval list takes bare digests and sha256sum lines" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = "# approved\n\n" ++ abc ++ "\n" ++ empty ++ "  site.toml\n" ++ abc ++ " *dir/site file.toml";
    const got = (try parse(a, text)).ok;
    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expectEqualStrings(abc, &got[0]);
    try std.testing.expectEqualStrings(empty, &got[1]);
    try std.testing.expectEqualStrings(abc, &got[2]);
    try std.testing.expectEqual(@as(usize, 0), (try parse(a, "")).ok.len);
    try std.testing.expectEqual(@as(usize, 0), (try parse(a, "# none\n\n")).ok.len);
}

test "a malformed line refuses the whole approval list" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const bad = [_][]const u8{
        "abc",
        abc[0..63],
        abc ++ "0",
        "B" ++ abc[1..],
        "g" ++ abc[1..],
        " " ++ abc,
        "\\" ++ abc ++ "  site.toml",
        abc ++ "\r",
        abc ++ " site.toml",
        abc ++ "  ",
        abc ++ "\t site.toml",
        abc ++ "  site\r",
        " ",
    };
    for (bad) |line| {
        const text = try std.mem.concat(a, u8, &.{ abc, "\n# note\n", line, "\n", empty, "\n" });
        try std.testing.expectEqual(@as(usize, 3), (try parse(a, text)).bad_line);
    }
}

test "only listed bytes are approved, and the approved slice is the hashed one" {
    const approved = [_]Digest{ empty.*, abc.* };
    const bytes: []const u8 = "abc";
    const got = check(&approved, bytes).approved;
    try std.testing.expect(got.ptr == bytes.ptr);
    try std.testing.expectEqual(bytes.len, got.len);
    const none = check(&.{}, bytes).refused;
    try std.testing.expectEqualStrings(abc, &none);
    try std.testing.expect(check(&approved, "abc\n") == .refused);
    try std.testing.expect(check(&approved, "abd") == .refused);
    var near: [1]Digest = .{abc.*};
    near[0][63] = '0';
    try std.testing.expect(!listed(&near, abc.*));
}
