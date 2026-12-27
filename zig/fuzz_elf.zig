//! Fuzz test for the ELF inspection of `--verify-elf`.
const std = @import("std");
const testing = std.testing;
const Smith = testing.Smith;
const elf = @import("elf_check.zig");

const max_input = 4096;

fn fuzzElf(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const n = smith.slice(&buf);
    const raw = buf[0..n];
    const roots = [_][]const u8{elf.default_root};

    var out: std.ArrayList(elf.Finding) = .empty;
    const seen = try elf.inspect(a, "fuzz", raw, &roots, &out);
    if (!seen) try testing.expectEqual(@as(usize, 0), out.items.len);

    const img = try elf.fixture(a, raw, raw);
    const parsed = try elf.parse(a, img);
    if (std.mem.indexOfScalar(u8, raw, 0) == null) {
        try testing.expect(parsed == .elf);
        try testing.expectEqualStrings(raw, parsed.elf.interp.?);
    }

    if (elf.interpreterAllowed(raw, &roots)) {
        try testing.expect(raw.len > 0 and raw[0] == '/');
        try testing.expect(elf.libraryAllowed(raw, &roots));
    }

    const key = try elf.ebRootName(a, raw);
    try testing.expect(std.mem.startsWith(u8, key, "EBROOT"));
    const name = if (std.mem.indexOfScalar(u8, raw, '/')) |i| raw[0..i] else raw;
    var want: std.ArrayList(u8) = .empty;
    try want.appendSlice(a, "EBROOT");
    for (name) |c| {
        switch (c) {
            '+' => try want.appendSlice(a, "PLUS"),
            '-' => try want.appendSlice(a, "MIN"),
            '.' => {},
            else => try want.append(a, std.ascii.toUpper(c)),
        }
    }
    try testing.expectEqualStrings(want.items, key);
}

test "fuzz the ELF inspection" {
    try testing.fuzz({}, fuzzElf, .{});
}
