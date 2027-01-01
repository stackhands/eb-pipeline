//! Fuzz test for the approval list and the digest check of
//! run --site-approvals.
const std = @import("std");
const testing = std.testing;
const Smith = testing.Smith;
const corpus = @import("fuzz_corpus.zig");
const approval = @import("site_approval.zig");

const max_input = 4096;
const abc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
const empty = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";

const seeds = [_][]const u8{
    corpus.entry(&.{abc ++ "  site.toml\n"}),
    corpus.entry(&.{"# approved\n\n" ++ empty ++ " *a.toml\n" ++ abc}),
    corpus.entry(&.{abc ++ "\r\n"}),
    corpus.entry(&.{abc ++ "\n" ++ "BA78" ++ abc[4..] ++ "  upper.toml\n"}),
    corpus.entry(&.{abc ++ " one-space.toml\n"}),
    corpus.entry(&.{"kind = \"site\"\n[site]\nname = \"example\"\n"}),
};

const hex = "0123456789abcdef";

/// An independent reading of one line: true when the line is an entry.
fn entryOk(line: []const u8) bool {
    if (line.len < 64) return false;
    for (line[0..64]) |c| {
        if (std.mem.indexOfScalar(u8, hex, c) == null) return false;
    }
    const rest = line[64..];
    if (rest.len == 0) return true;
    if (!std.mem.startsWith(u8, rest, "  ") and !std.mem.startsWith(u8, rest, " *")) return false;
    const label = rest[2..];
    if (label.len == 0) return false;
    for (label) |c| {
        if (std.ascii.isControl(c)) return false;
    }
    return true;
}

fn fuzzApproval(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const n = smith.slice(&buf);
    const raw = buf[0..n];

    var want: std.ArrayList([]const u8) = .empty;
    var bad: usize = 0;
    var number: usize = 0;
    var at: usize = 0;
    while (at <= raw.len) {
        const end = std.mem.indexOfScalarPos(u8, raw, at, '\n') orelse raw.len;
        const line = raw[at..end];
        number += 1;
        at = end + 1;
        if (line.len == 0 or std.mem.startsWith(u8, line, "#")) continue;
        if (!entryOk(line)) {
            bad = number;
            break;
        }
        try want.append(a, line[0..64]);
    }

    switch (try approval.parse(a, raw)) {
        .bad_line => |got| try testing.expectEqual(bad, got),
        .ok => |got| {
            try testing.expectEqual(@as(usize, 0), bad);
            try testing.expectEqual(want.items.len, got.len);
            for (want.items, got) |w, g| try testing.expectEqualStrings(w, &g);
        },
    }

    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &sum, .{});
    var text: [64]u8 = undefined;
    for (sum, 0..) |b, i| {
        text[2 * i] = hex[b / 16];
        text[2 * i + 1] = hex[b % 16];
    }
    const list = try std.fmt.allocPrint(a, "# list\n{s}  site.toml\n", .{&text});
    const approved = (try approval.parse(a, list)).ok;
    switch (approval.check(approved, raw)) {
        .approved => |got| {
            try testing.expect(got.ptr == raw.ptr);
            try testing.expectEqual(raw.len, got.len);
        },
        .refused => return error.TestUnexpectedResult,
    }
    const longer = try std.mem.concat(a, u8, &.{ raw, "\n" });
    try testing.expect(approval.check(approved, longer) == .refused);
    const none = approval.check(&.{}, raw);
    try testing.expect(none == .refused);
    try testing.expectEqualStrings(&text, &none.refused);
}

test "fuzz the approval list of run --site-approvals" {
    try testing.fuzz({}, fuzzApproval, .{ .corpus = &seeds });
}
