//! Fuzz test for the duration reading and formatting of `status --durations`.
const std = @import("std");
const testing = std.testing;
const Smith = testing.Smith;
const summary = @import("summary.zig");

const max_input = 4096;

const prefix =
    "{\"schema_version\":1,\"kind\":\"summary\",\"tool\":\"t\",\"site\":\"s\",\"run\":\"20260102_000000\",\"updated_at\":\"u\",\"exit_code\":0,\"status\":\"success\",\"targets\":[{\"name\":\"cpu\",\"command\":\"run\",\"build_type\":\"production\",\"run_id\":\"r\",\"list\":\"l\",\"log_dir\":\"d\",\"started_at\":\"a\",\"ended_at\":\"b\",\"duration_seconds\":";
const middle =
    ",\"exit_code\":0,\"status\":\"success\",\"counts\":{},\"phases\":[{\"name\":\"build\",\"status\":\"ok\",\"duration_seconds\":";
const suffix = "}],\"packages\":[]}]}";

fn checkText(a: std.mem.Allocator, secs: ?f64) !void {
    const text = try summary.stepDurationText(a, secs);
    try testing.expect(text.len > 0);
    try testing.expect(std.mem.indexOfScalar(u8, text, '\n') == null);
    switch (summary.stepDuration(secs)) {
        .missing => try testing.expectEqualStrings("-", text),
        .invalid => try testing.expectEqualStrings("invalid", text),
        .known => {
            try testing.expectEqualStrings(try summary.durationText(a, secs.?), text);
            try testing.expect(!std.mem.eql(u8, text, "-") and !std.mem.eql(u8, text, "invalid"));
        },
    }
}

fn checkDocument(a: std.mem.Allocator, raw: []const u8) !void {
    const text = try summary.durationsFromBytes(a, raw, false, false);
    const json = try summary.durationsFromBytes(a, raw, true, true);
    try testing.expectEqual(text == null, json == null);
    const t = text orelse return;
    try testing.expect(std.mem.endsWith(u8, t, "\n"));
    var steps: usize = 0;
    var it = std.mem.splitScalar(u8, t, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "    step ")) steps += 1;
    }
    const doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, json.?, .{})).object;
    const targets = doc.get("runs").?.array.items[0].object.get("summary").?.object.get("targets").?.array.items;
    var listed: usize = 0;
    for (targets) |target| {
        const durations = target.object.get("durations").?.array.items;
        try testing.expectEqual(target.object.get("phases").?.array.items.len, durations.len);
        for (durations) |d| {
            const label = d.object.get("duration").?.string;
            const value = d.object.get("duration_seconds").?;
            const unknown = std.mem.eql(u8, label, "-") or std.mem.eql(u8, label, "invalid");
            try testing.expectEqual(unknown, value == .null);
        }
        listed += durations.len;
    }
    try testing.expectEqual(listed, steps);
}

fn fuzzDurations(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const n = smith.slice(&buf);
    const raw = buf[0..n];

    var bits: u64 = 0;
    for (raw[0..@min(raw.len, 8)], 0..) |b, i| bits |= @as(u64, b) << @intCast(i * 8);
    const secs: f64 = @bitCast(bits);
    try checkText(a, null);
    try checkText(a, secs);
    try checkText(a, -secs);

    try checkDocument(a, raw);

    const half = raw.len / 2;
    const left = raw[0..half];
    const right = raw[half..];
    const doc = try std.mem.concat(a, u8, &.{ prefix, left, middle, right, suffix });
    try checkDocument(a, doc);
}

test "fuzz the duration reading and formatting of status --durations" {
    try testing.fuzz({}, fuzzDurations, .{});
}
