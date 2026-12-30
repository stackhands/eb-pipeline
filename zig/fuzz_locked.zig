//! Fuzz test for the plan comparison of `run --locked`.
const std = @import("std");
const testing = std.testing;
const Smith = testing.Smith;
const corpus = @import("fuzz_corpus.zig");
const locked = @import("locked.zig");

const max_input = 8192;

const seeds = [_][]const u8{
    corpus.seed("plan.json"),
    corpus.seed("plan-pair.json"),
    corpus.seed("json-object.json"),
    corpus.seed("attestation.json"),
    corpus.seed("empty.bin"),
};

fn fuzzLocked(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const n = smith.slice(&buf);
    const raw = buf[0..n];
    const half = std.mem.indexOfScalar(u8, raw, 0) orelse n;
    const left = raw[0..half];
    const right = if (half < n) raw[half + 1 ..] else raw[half..];

    const sv = switch (try locked.parse(a, "plan.json", left)) {
        .ok => |v| v,
        .err => return,
    };
    try testing.expect(locked.samePlan(sv.doc, sv.doc));
    try testing.expect(locked.differingKey(sv.doc, sv.doc) == null);
    try testing.expectEqualStrings(sv.run_id, locked.identity(null, null, &sv, "20000101_000000").run_id);
    try testing.expectEqualStrings(sv.log_stamp, locked.identity(null, null, &sv, "20000101_000000").log_stamp);
    try testing.expectEqual(locked.Verdict.proceed, locked.decide(false, false, false));

    const other = switch (try locked.parse(a, "other.json", right)) {
        .ok => |v| v,
        .err => return,
    };
    const lr = locked.samePlan(sv.doc, other.doc);
    const rl = locked.samePlan(other.doc, sv.doc);
    try testing.expectEqual(lr, rl);
    try testing.expectEqual(lr, locked.differingKey(sv.doc, other.doc) == null);
    if (lr) {
        try testing.expectEqualStrings(sv.run_id, other.run_id);
        try testing.expectEqualStrings(sv.log_stamp, other.log_stamp);
    }
}

test "fuzz the locked plan comparison" {
    try testing.fuzz({}, fuzzLocked, .{ .corpus = &seeds });
}
