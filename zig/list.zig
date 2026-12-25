//! Build list line parser and word quoting (parity port of `src/util.rs::parse_list`,
//! `split_args`, and `list_word`).
const std = @import("std");

const Allocator = std.mem.Allocator;

/// One line of a build list (or rendered easystack entry).
pub const ListLine = struct {
    /// The line as written, trimmed.
    raw: []u8,
    /// Easyconfig file name or path.
    easyconfig: []u8,
    /// Remaining easybuild arguments.
    args: [][]u8,

    pub fn deinit(self: *ListLine, gpa: Allocator) void {
        gpa.free(self.raw);
        gpa.free(self.easyconfig);
        for (self.args) |a| gpa.free(a);
        gpa.free(self.args);
    }
};

pub fn freeLines(gpa: Allocator, lines: []ListLine) void {
    for (lines) |*line| line.deinit(gpa);
    gpa.free(lines);
}

pub const SplitResult = union(enum) {
    ok: [][]u8,
    err: []u8,
};

pub const WordResult = union(enum) {
    ok: []u8,
    err: []u8,
};

pub const ParseResult = union(enum) {
    ok: []ListLine,
    err: []u8,
};

/// Unicode whitespace matching Rust's `char::is_whitespace()`.
pub fn isUnicodeWhitespace(cp: u21) bool {
    return switch (cp) {
        0x0009...0x000D,
        0x0020,
        0x0085,
        0x00A0,
        0x1680,
        0x2000...0x200A,
        0x2028,
        0x2029,
        0x202F,
        0x205F,
        0x3000,
        => true,
        else => false,
    };
}

/// Trim leading and trailing Unicode whitespace (matches Rust `str::trim`).
pub fn trimUnicode(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[start]) catch break;
        if (start + len > s.len) break;
        const cp = std.unicode.utf8Decode(s[start .. start + len]) catch break;
        if (!isUnicodeWhitespace(cp)) break;
        start += len;
    }
    var end: usize = s.len;
    while (end > start) {
        // utf8Decode asserts unless the slice length matches a real lead byte.
        // An invalid tail is not whitespace, so trimming stops there.
        var prev = end - 1;
        while (prev > start and (s[prev] & 0xC0) == 0x80) : (prev -= 1) {}
        const len = std.unicode.utf8ByteSequenceLength(s[prev]) catch break;
        if (prev + len != end) break;
        const cp = std.unicode.utf8Decode(s[prev..end]) catch break;
        if (!isUnicodeWhitespace(cp)) break;
        end = prev;
    }
    return s[start..end];
}

/// Split a string on Unicode whitespace, honouring single and double quotes
/// (matches `util::split_args`).
pub fn splitArgs(gpa: Allocator, s: []const u8) Allocator.Error!SplitResult {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |w| gpa.free(w);
        out.deinit(gpa);
    }
    var cur: std.ArrayList(u8) = .empty;
    defer cur.deinit(gpa);

    var quote: ?u8 = null;
    var have: bool = false;

    var i: usize = 0;
    while (i < s.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + seq_len, s.len);
        const slice = s[i..end];
        const cp: u21 = if (seq_len == end - i)
            (std.unicode.utf8Decode(slice) catch s[i])
        else
            s[i];
        i = end;

        if (quote) |q| {
            if (cp == q) {
                quote = null;
            } else {
                try cur.appendSlice(gpa, slice);
            }
        } else if (cp == '\'' or cp == '"') {
            quote = @intCast(cp);
            have = true;
        } else if (isUnicodeWhitespace(cp)) {
            if (have or cur.items.len > 0) {
                try out.append(gpa, try cur.toOwnedSlice(gpa));
                have = false;
            }
        } else {
            try cur.appendSlice(gpa, slice);
        }
    }

    if (quote != null) {
        for (out.items) |w| gpa.free(w);
        out.deinit(gpa);
        return .{ .err = try std.fmt.allocPrint(gpa, "unterminated quote in `{s}`", .{s}) };
    }
    if (have or cur.items.len > 0) {
        try out.append(gpa, try cur.toOwnedSlice(gpa));
    }
    return .{ .ok = try out.toOwnedSlice(gpa) };
}

fn isBareListWord(word: []const u8) bool {
    if (std.mem.startsWith(u8, word, "#")) return false;
    var i: usize = 0;
    while (i < word.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(word[i]) catch 1;
        const end = @min(i + seq_len, word.len);
        const cp: u21 = if (seq_len == end - i)
            (std.unicode.utf8Decode(word[i..end]) catch word[i])
        else
            word[i];
        if (isUnicodeWhitespace(cp) or cp == '\'' or cp == '"') return false;
        i = end;
    }
    return true;
}

/// Quote one word of a build list line so `parseList` reads it back unchanged
/// (matches `util::list_word`).
pub fn listWord(gpa: Allocator, word: []const u8) Allocator.Error!WordResult {
    if (std.mem.indexOfAny(u8, word, "\n\r") != null) {
        return .{ .err = try gpa.dupe(u8, "a build list word holds a line break, which one line cannot hold") };
    }
    if (word.len == 0) {
        return .{ .ok = try gpa.dupe(u8, "''") };
    }
    if (isBareListWord(word)) {
        return .{ .ok = try gpa.dupe(u8, word) };
    }
    if (std.mem.indexOfScalar(u8, word, '\'') == null) {
        return .{ .ok = try std.fmt.allocPrint(gpa, "'{s}'", .{word}) };
    }
    if (std.mem.indexOfScalar(u8, word, '"') == null) {
        return .{ .ok = try std.fmt.allocPrint(gpa, "\"{s}\"", .{word}) };
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < word.len) {
        const quote: u8 = if (word[i] == '\'') '"' else '\'';
        try out.append(gpa, quote);
        while (i < word.len and word[i] != quote) : (i += 1) {
            try out.append(gpa, word[i]);
        }
        try out.append(gpa, quote);
    }
    return .{ .ok = try out.toOwnedSlice(gpa) };
}

/// Read build list lines: blank lines and `#` comments are skipped
/// (matches `util::parse_list`).
pub fn parseList(gpa: Allocator, text_in: []const u8) Allocator.Error!ParseResult {
    const text = if (std.mem.startsWith(u8, text_in, "\xef\xbb\xbf")) text_in[3..] else text_in;
    var out: std.ArrayList(ListLine) = .empty;
    errdefer {
        for (out.items) |*l| l.deinit(gpa);
        out.deinit(gpa);
    }

    var start: usize = 0;
    while (start < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        var line = text[start..nl];
        if (line.len > 0 and line[line.len - 1] == '\r') {
            line = line[0 .. line.len - 1];
        }
        start = if (nl < text.len) nl + 1 else text.len;

        const trimmed = trimUnicode(line);
        if (trimmed.len == 0 or trimmed[0] == '#') continue;

        const parts = switch (try splitArgs(gpa, trimmed)) {
            .ok => |p| p,
            .err => |msg| {
                for (out.items) |*l| l.deinit(gpa);
                out.deinit(gpa);
                return .{ .err = msg };
            },
        };
        if (parts.len == 0) {
            gpa.free(parts);
            continue;
        }
        const easyconfig = parts[0];
        const rest_len = parts.len - 1;
        const rest = try gpa.alloc([]u8, rest_len);
        @memcpy(rest, parts[1..]);
        gpa.free(parts);

        const raw = try gpa.dupe(u8, trimmed);
        try out.append(gpa, .{
            .raw = raw,
            .easyconfig = easyconfig,
            .args = rest,
        });
    }
    return .{ .ok = try out.toOwnedSlice(gpa) };
}

test "listWord round-trips through parseList for bare, quoted, and mixed quotes" {
    const gpa = std.testing.allocator;
    const words = [_][]const u8{
        "Foo-1.0.eb",
        "--try-amend=toolchain=foss,2025a",
        "--amend=a=b c",
        "--amend=it's",
        "--amend=both'and\"quotes",
        "#hash",
        "",
    };
    for (words) |w| {
        const quoted = switch (try listWord(gpa, w)) {
            .ok => |s| s,
            .err => |e| {
                gpa.free(e);
                return error.TestUnexpectedResult;
            },
        };
        defer gpa.free(quoted);
        const line_text = try std.fmt.allocPrint(gpa, "x.eb {s}\n", .{quoted});
        defer gpa.free(line_text);
        const parsed = switch (try parseList(gpa, line_text)) {
            .ok => |l| l,
            .err => |e| {
                gpa.free(e);
                return error.TestUnexpectedResult;
            },
        };
        defer freeLines(gpa, parsed);
        try std.testing.expectEqual(@as(usize, 1), parsed.len);
        try std.testing.expectEqual(@as(usize, 1), parsed[0].args.len);
        try std.testing.expectEqualStrings(w, parsed[0].args[0]);
    }
}

test "trimUnicode keeps an invalid UTF-8 tail and still trims Unicode whitespace" {
    try std.testing.expectEqualStrings("a\x80", trimUnicode("a\x80"));
    try std.testing.expectEqualStrings("\x80a", trimUnicode("\x80a"));
    try std.testing.expectEqualStrings("a", trimUnicode("\xc2\xa0a\xc2\xa0"));
    const nonlead = @embedFile("fuzz_corpus/list-nonlead.bin");
    try std.testing.expectEqualStrings(nonlead, trimUnicode(nonlead));
    try std.testing.expectEqualStrings(nonlead, trimUnicode(" \xff\x80 "));
    const crash = @embedFile("fuzz_corpus/list-invalid-tail.bin");
    try std.testing.expectEqualStrings(crash, trimUnicode(crash));
    switch (try parseList(std.testing.allocator, crash)) {
        .ok => |lines| freeLines(std.testing.allocator, lines),
        .err => |msg| std.testing.allocator.free(msg),
    }
}

test "parseList skips BOM, comments, blank lines, and rejects unterminated quotes" {
    const gpa = std.testing.allocator;
    const ok = switch (try parseList(gpa, "\xef\xbb\xbf# comment\n\r\n  A-1.0.eb --robot 'a b'\r\nB-2.0.eb\n")) {
        .ok => |l| l,
        .err => |e| {
            gpa.free(e);
            return error.TestUnexpectedResult;
        },
    };
    defer freeLines(gpa, ok);
    try std.testing.expectEqual(@as(usize, 2), ok.len);
    try std.testing.expectEqualStrings("A-1.0.eb", ok[0].easyconfig);
    try std.testing.expectEqualStrings("--robot", ok[0].args[0]);
    try std.testing.expectEqualStrings("a b", ok[0].args[1]);
    try std.testing.expectEqualStrings("B-2.0.eb", ok[1].easyconfig);

    switch (try parseList(gpa, "A.eb 'unterminated\n")) {
        .ok => |l| {
            freeLines(gpa, l);
            return error.TestUnexpectedResult;
        },
        .err => |e| {
            defer gpa.free(e);
            try std.testing.expect(std.mem.indexOf(u8, e, "unterminated quote") != null);
        },
    }
}
