//! Fuzz tests for the text, JSON and command-line parsers and encoders of
//! eb-pipeline: flags, JSON strings, timestamps, batch items and reports,
//! attestations, easystacks, environments, guest command lines, build lists,
//! completion shells and Lmod output.
const std = @import("std");
const testing = std.testing;
const Smith = testing.Smith;
const corpus = @import("fuzz_corpus.zig");
const eb = @import("eb_common");
const list = @import("list");
const easystack = @import("easystack");
const batch = @import("batch.zig");
const attest = @import("attest.zig");
const eessi = @import("eessi.zig");
const guest = @import("guest.zig");
const completions = @import("completions.zig");
const exec = @import("exec.zig");

const max_input = 4096;

const text_seeds = [_][]const u8{
    corpus.seed("flag.txt"),
    corpus.seed("flag-bytes.bin"),
    corpus.seed("rfc3339.txt"),
    corpus.seed("rfc3339-offset.txt"),
    corpus.seed("text-mixed.bin"),
    corpus.seed("hex32.txt"),
    corpus.seed("shell.txt"),
    corpus.seed("empty.bin"),
};

const json_seeds = [_][]const u8{
    corpus.seed("json-object.json"),
    corpus.seed("batch-item.json"),
    corpus.seed("batch-report.json"),
    corpus.seed("batch-report-wide.json"),
    corpus.seed("attestation.json"),
    corpus.seed("lmod.json"),
    corpus.seed("guest-spec.json"),
    corpus.seed("context.json"),
    corpus.seed("empty.bin"),
};

const list_seeds = [_][]const u8{
    corpus.seed("list.txt"),
    corpus.seed("list-invalid-tail.bin"),
    corpus.seed("list-nonlead.bin"),
    corpus.seed("list-quote.txt"),
    corpus.seed("easystack.yml"),
    corpus.seed("easystack-flow.yml"),
    corpus.seed("env0.bin"),
    corpus.seed("env0-duplicate.bin"),
    corpus.seed("cmdline.txt"),
    corpus.seed("text-mixed.bin"),
    corpus.seed("empty.bin"),
};

const words_seeds = list_seeds ++ [_][]const u8{
    corpus.seed("shell.txt"),
    corpus.seed("lmod.json"),
};

fn plainToken(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (c <= 0x20 or c >= 0x7f) return false;
        if (c == '\'' or c == '"') return false;
    }
    return true;
}

fn input(smith: *Smith, buf: *[max_input]u8) []const u8 {
    const n = smith.slice(buf);
    return buf[0..n];
}

fn fuzzCommon(_: void, smith: *Smith) anyerror!void {
    const gpa = testing.allocator;
    var buf: [max_input]u8 = undefined;
    const raw = input(smith, &buf);

    if (eb.splitOsFlagValue(raw)) |fv| {
        try testing.expect(fv.flag.len >= 2 and std.mem.startsWith(u8, fv.flag, "--"));
        try testing.expect(std.unicode.utf8ValidateSlice(fv.flag));
        try testing.expectEqual(raw.len, fv.flag.len + 1 + fv.value.len);
        try testing.expectEqual(@as(u8, '='), raw[fv.flag.len]);
        try testing.expectEqualStrings(raw[fv.flag.len + 1 ..], fv.value);
    }

    if (eb.parseRfc3339Seconds(raw)) |secs| {
        try testing.expect(std.math.isFinite(secs));
        try testing.expect(raw.len >= 20);
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try eb.writeJsonString(&out, gpa, raw);
    try testing.expect(out.items.len >= 2);
    try testing.expectEqual(@as(u8, '"'), out.items[0]);
    try testing.expectEqual(@as(u8, '"'), out.items[out.items.len - 1]);
    for (out.items) |c| try testing.expect(c >= 0x20);
    if (std.unicode.utf8ValidateSlice(raw)) {
        const parsed = try std.json.parseFromSlice([]const u8, gpa, out.items, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings(raw, parsed.value);
    }
}

test "fuzz splitOsFlagValue, parseRfc3339Seconds and writeJsonString accept any bytes" {
    try testing.fuzz({}, fuzzCommon, .{ .corpus = &text_seeds });
}

fn fuzzBatch(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const raw = input(smith, &buf);

    if (std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{})) |v| {
        switch (try batch.parseItem(a, v, "spec.json")) {
            .ok => |item| {
                try testing.expect(item.stem.len > 0);
                try testing.expect(std.mem.indexOfScalar(u8, item.stem, '/') == null);
            },
            .err => |msg| try testing.expect(msg.len > 0),
        }
    } else |_| {}

    if (try batch.parseReport(a, raw)) |report| {
        const again = try batch.serializeReport(a, report.items, report.reason);
        const back = (try batch.parseReport(a, again)) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(report.items.len, back.items.len);
        for (report.items, back.items) |x, y| {
            try testing.expectEqualStrings(x.stem, y.stem);
            try testing.expectEqual(x.exit_code, y.exit_code);
            try testing.expectEqual(x.duration_ms, y.duration_ms);
        }
        try testing.expectEqual(report.reason == null, back.reason == null);
        if (report.reason) |text| try testing.expectEqualStrings(text, back.reason.?);
    }
}

test "fuzz parseItem and parseReport read any bytes and a report round trips" {
    try testing.fuzz({}, fuzzBatch, .{ .corpus = &json_seeds });
}

fn fuzzAttest(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const raw = input(smith, &buf);

    if (attest.fromHex32(raw)) |bytes| {
        const back = attest.hex32(&bytes);
        try testing.expectEqualStrings(raw, &back);
    }
    if (raw.len >= 32) {
        const bytes: [32]u8 = raw[0..32].*;
        const text = attest.hex32(&bytes);
        const back = attest.fromHex32(&text) orelse return error.TestUnexpectedResult;
        try testing.expectEqualSlices(u8, &bytes, &back);
    }

    const v = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{ .parse_numbers = false }) catch return;
    switch (try attest.parseInputAttestation(a, v)) {
        .ok => |att| {
            var out: std.ArrayList(u8) = .empty;
            const indent = raw.len % 4;
            try attest.writeAttestationJson(&out, a, &att, indent);
            const again = try std.json.parseFromSliceLeaky(std.json.Value, a, out.items, .{ .parse_numbers = false });
            switch (try attest.parseInputAttestation(a, again)) {
                .ok => |back| try testing.expectEqualStrings(att.record_sha256, back.record_sha256),
                .err => return error.TestUnexpectedResult,
            }
        },
        .err => |msg| try testing.expect(msg.len > 0),
    }
}

test "fuzz fromHex32, parseInputAttestation and writeAttestationJson round trip" {
    try testing.fuzz({}, fuzzAttest, .{ .corpus = &json_seeds });
}

fn fuzzLists(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const raw = input(smith, &buf);

    const gpa = testing.allocator;
    switch (try list.splitArgs(gpa, raw)) {
        .ok => |words| {
            defer {
                for (words) |w| gpa.free(w);
                gpa.free(words);
            }
            for (words) |w| try testing.expect(w.len <= raw.len);
            if (plainToken(raw)) {
                try testing.expectEqual(@as(usize, 1), words.len);
                try testing.expectEqualSlices(u8, raw, words[0]);
            }
        },
        .err => |msg| {
            defer gpa.free(msg);
            try testing.expect(msg.len > 0);
            try testing.expect(!plainToken(raw));
        },
    }
    switch (try list.parseList(a, raw)) {
        .ok => |lines| for (lines) |line| {
            try testing.expect(line.raw.len > 0);
            try testing.expect(line.raw[0] != '#');
        },
        .err => |msg| try testing.expect(msg.len > 0),
    }
    switch (try easystack.parse(a, raw)) {
        .ok => |lines| for (lines) |line| try testing.expect(line.easyconfig.len > 0),
        .err => |msg| try testing.expect(msg.len > 0),
    }
}

test "fuzz splitArgs, parseList and easystack parse read any bytes" {
    try testing.fuzz({}, fuzzLists, .{ .corpus = &list_seeds });
}

/// The crash input saved by the fuzzer: a little-endian length 13 and 13 bytes
/// that end in the continuation byte 0xAD.
const invalid_tail_crash = [_]u8{ 0x0d, 0x00, 0x00, 0x00, 0xcb, 0x08, 0xfa, 0x92, 0x25, 0x03, 0xc7, 0x8a, 0xb2, 0x6c, 0x40, 0x6a, 0xad };

test "parseList replays the invalid UTF-8 tail seed" {
    const framed = corpus.seed("list-invalid-tail.bin");
    try testing.expectEqualSlices(u8, &invalid_tail_crash, framed);
    var listed = false;
    for (list_seeds) |s| {
        if (std.mem.eql(u8, s, framed)) listed = true;
    }
    try testing.expect(listed);

    const seed = corpus.raw("list-invalid-tail.bin");
    try testing.expectEqualStrings(seed, list.trimUnicode(seed));
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    switch (try list.parseList(arena_state.allocator(), seed)) {
        .ok => |lines| {
            try testing.expectEqual(@as(usize, 1), lines.len);
            try testing.expectEqualStrings(seed, lines[0].raw);
        },
        .err => return error.TestUnexpectedResult,
    }
}

fn fuzzWords(_: void, smith: *Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [max_input]u8 = undefined;
    const raw = input(smith, &buf);

    if (completions.Shell.parse(raw)) |shell| {
        try testing.expectEqualStrings(raw, @tagName(shell));
    }

    const env = try eessi.parseEnv0(a, raw);
    var it = env.map.iterator();
    while (it.next()) |e| {
        try testing.expect(std.mem.indexOfScalar(u8, e.key_ptr.*, '=') == null);
        try testing.expect(std.mem.indexOfScalar(u8, e.key_ptr.*, 0) == null);
        try testing.expect(std.mem.indexOfScalar(u8, e.value_ptr.*, 0) == null);
    }

    switch (try guest.parseCmdline(a, raw)) {
        .ok => |params| {
            var p = params;
            p.deinit();
        },
        .err => |msg| try testing.expect(msg.len > 0),
    }

    switch (try exec.parseLmodJson(a, raw)) {
        .ok => |change| for (change.env) |e| try testing.expect(e.name.len <= raw.len),
        .err => |msg| try testing.expect(msg.len > 0),
    }
}

test "fuzz completions parse, parseEnv0, parseCmdline and parseLmodJson read any bytes" {
    try testing.fuzz({}, fuzzWords, .{ .corpus = &words_seeds });
}

test "Shell.parse and parseLmodJson accept the committed shell and Lmod seeds" {
    const shell = corpus.raw("shell.txt");
    const lmod = corpus.raw("lmod.json");
    var shell_listed = false;
    var lmod_listed = false;
    for (words_seeds) |s| {
        if (std.mem.eql(u8, s, corpus.seed("shell.txt"))) shell_listed = true;
        if (std.mem.eql(u8, s, corpus.seed("lmod.json"))) lmod_listed = true;
    }
    try testing.expect(shell_listed and lmod_listed);

    try testing.expectEqual(completions.Shell.bash, completions.Shell.parse(shell).?);
    try testing.expectEqual(completions.Shell.zsh, completions.Shell.parse("zsh").?);
    try testing.expectEqual(completions.Shell.fish, completions.Shell.parse("fish").?);
    try testing.expect(completions.Shell.parse("tcsh") == null);

    const gpa = testing.allocator;
    switch (try exec.parseLmodJson(gpa, lmod)) {
        .ok => |change| {
            defer change.deinit(gpa);
            try testing.expectEqual(@as(usize, 2), change.env.len);
            try testing.expectEqual(@as(usize, 1), change.unset.len);
        },
        .err => |msg| {
            gpa.free(msg);
            return error.TestUnexpectedResult;
        },
    }
}

fn fuzzEnv0(_: void, smith: *Smith) anyerror!void {
    const gpa = testing.allocator;
    var buf: [max_input]u8 = undefined;
    const raw = input(smith, &buf);
    var env = try eessi.parseEnv0(gpa, raw);
    defer env.deinit(gpa);

    var it = std.mem.splitScalar(u8, raw, 0);
    while (it.next()) |kv| {
        if (kv.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        const key = kv[0..eq];
        var latest = kv[eq + 1 ..];
        var rest = std.mem.splitScalar(u8, raw, 0);
        while (rest.next()) |later| {
            if (later.len == 0) continue;
            const at = std.mem.indexOfScalar(u8, later, '=') orelse continue;
            if (std.mem.eql(u8, later[0..at], key)) latest = later[at + 1 ..];
        }
        const got = env.get(key) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(latest, got);
    }
}

test "fuzz parseEnv0 releases replaced copies of a duplicate key" {
    try testing.fuzz({}, fuzzEnv0, .{ .corpus = &list_seeds });
}

test "parseEnv0 keeps the last value of a duplicate key" {
    const gpa = testing.allocator;
    const seed = corpus.raw("env0-duplicate.bin");
    var env = try eessi.parseEnv0(gpa, seed);
    defer env.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), env.count());
    try testing.expectEqualStrings("2", env.get("A").?);
    try testing.expectEqualStrings("3", env.get("B").?);
}

test "parseReport refuses an exit_code outside the 32-bit range" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const wide = [_][]const u8{
        corpus.raw("batch-report-wide.json"),
        "{\"items\":[{\"stem\":\"a\",\"exit_code\":-2147483649,\"duration_ms\":0}]}",
    };
    for (wide) |text| try testing.expect((try batch.parseReport(a, text)) == null);
    const edges =
        \\{"items":[{"stem":"a","exit_code":2147483647,"duration_ms":0},{"stem":"b","exit_code":-2147483648,"duration_ms":0}]}
    ;
    const report = (try batch.parseReport(a, edges)) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(i32, std.math.maxInt(i32)), report.items[0].exit_code);
    try testing.expectEqual(@as(i32, std.math.minInt(i32)), report.items[1].exit_code);
}
