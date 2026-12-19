//! Pure-Zig YAML 1.1 (PyYAML) EasyBuild easystack parser and serializer
//! (parity port of `src/easystack.rs`, zero C dependencies, zero shell calls).
//!
//! Each entry in top-level `easyconfigs:` becomes a `list.ListLine` matching
//! EasyBuild 5's `opts_dict_to_eb_opts`: bare names get `.eb`, options are
//! sorted by key name, YAML 1.1 booleans (`yes`/`on`/`no`/`off`/`true`/`false`)
//! and `1`/`1.0`/`null` follow EasyBuild's rules, and PyYAML float/text
//! spellings (`1e0`, `+.5`, `0o20`, Python `str(float)`) match bit-for-bit.
const std = @import("std");
const eb = @import("eb_common");
const list = @import("list");

const Allocator = std.mem.Allocator;

pub const ReadResult = union(enum) {
    ok: []list.ListLine,
    err: []u8,
};

pub const Diagnostic = struct {
    message: []u8,
    line: ?usize = null,
    column: ?usize = null,

    pub fn deinit(self: Diagnostic, gpa: Allocator) void {
        gpa.free(self.message);
    }
};

pub const ParseDiagResult = union(enum) {
    ok: []list.ListLine,
    err: Diagnostic,
};

/// Whether `path` names an easystack (`.yml` or `.yaml`, case-insensitive,
/// matching Rust's `Path::extension()` where a leading-dot filename like `.yml`
/// has no extension).
pub fn isEasystack(path: []const u8) bool {
    const base = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return false;
    if (dot == 0) return false;
    const ext = base[dot + 1 ..];
    return std.ascii.eqlIgnoreCase(ext, "yml") or std.ascii.eqlIgnoreCase(ext, "yaml");
}

/// 1-based `(line, column)` at `offset` in raw bytes (matches `byte_location`).
pub fn byteLocation(bytes: []const u8, offset: usize) struct { line: usize, column: usize } {
    const clamped = @min(offset, bytes.len);
    const before = bytes[0..clamped];
    var line: usize = 1;
    var last_nl: ?usize = null;
    for (before, 0..) |b, idx| {
        if (b == '\n') {
            line += 1;
            last_nl = idx;
        }
    }
    const column = if (last_nl) |nl| clamped - nl else clamped + 1;
    return .{ .line = line, .column = column };
}

fn firstInvalidUtf8(bytes: []const u8) ?usize {
    var i: usize = 0;
    while (i < bytes.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch return i;
        if (i + seq_len > bytes.len) return i;
        _ = std.unicode.utf8Decode(bytes[i .. i + seq_len]) catch return i;
        i += seq_len;
    }
    return null;
}

/// Read and parse an easystack file, formatting diagnostics with
/// `easystack <path>[:<line>:<col>]: <message>`.
pub fn read(gpa: Allocator, path: []const u8) !ReadResult {
    const shown = try eb.displayLossy(gpa, path);
    defer gpa.free(shown);

    const fd = eb.openRegularFile(path) catch |err| {
        const detail = try eb.formatOsError(gpa, err);
        defer gpa.free(detail);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot read list {s}: {s}", .{ shown, detail }) };
    };
    defer eb.sys.close(fd);

    const bytes = eb.fsx.readAll(gpa, fd, 64 << 20) catch |err| {
        const detail: []u8 = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => try gpa.dupe(u8, "file exceeds size limit"),
            else => |sys_err| try eb.formatOsError(gpa, sys_err),
        };
        defer gpa.free(detail);
        return .{ .err = try std.fmt.allocPrint(gpa, "cannot read list {s}: {s}", .{ shown, detail }) };
    };
    defer gpa.free(bytes);

    if (firstInvalidUtf8(bytes)) |bad_at| {
        const loc = byteLocation(bytes, bad_at);
        return .{ .err = try std.fmt.allocPrint(
            gpa,
            "easystack {s}:{d}:{d}: input is not valid UTF-8",
            .{ shown, loc.line, loc.column },
        ) };
    }

    return switch (try parseDiagnostic(gpa, bytes)) {
        .ok => |lines| .{ .ok = lines },
        .err => |diag| blk: {
            defer diag.deinit(gpa);
            if (diag.line) |ln| {
                const col = diag.column orelse 1;
                break :blk .{ .err = try std.fmt.allocPrint(
                    gpa,
                    "easystack {s}:{d}:{d}: {s}",
                    .{ shown, ln, col, diag.message },
                ) };
            }
            break :blk .{ .err = try std.fmt.allocPrint(
                gpa,
                "easystack {s}: {s}",
                .{ shown, diag.message },
            ) };
        },
    };
}

/// Parse easystack YAML text directly into build list lines.
pub fn parse(gpa: Allocator, text: []const u8) !ReadResult {
    return switch (try parseDiagnostic(gpa, text)) {
        .ok => |lines| .{ .ok = lines },
        .err => |diag| .{ .err = diag.message },
    };
}

// ============================================================================
// Pure-Zig YAML 1.1 (PyYAML) AST & Parser
// ============================================================================

const YamlValue = union(enum) {
    null,
    bool: bool,
    int: i128,
    float: f64,
    string: []const u8,
    seq: []YamlValue,
    map: []MapEntry,

    const MapEntry = struct {
        key: YamlValue,
        value: YamlValue,
        is_merge_key: bool = false,
        key_line: usize = 1,
        key_col: usize = 1,
    };

    fn eql(a: YamlValue, b: YamlValue) bool {
        if (@as(std.meta.Tag(YamlValue), a) != @as(std.meta.Tag(YamlValue), b)) return false;
        return switch (a) {
            .null => true,
            .bool => |v| v == b.bool,
            .int => |v| v == b.int,
            .float => |v| if (std.math.isNan(v)) std.math.isNan(b.float) else v == b.float,
            .string => |v| std.mem.eql(u8, v, b.string),
            .seq => |sa| {
                const sb = b.seq;
                if (sa.len != sb.len) return false;
                for (sa, sb) |xa, xb| if (!xa.eql(xb)) return false;
                return true;
            },
            .map => |ma| {
                const mb = b.map;
                if (ma.len != mb.len) return false;
                for (ma) |ea| {
                    var found = false;
                    for (mb) |eb_ent| {
                        if (ea.key.eql(eb_ent.key) and ea.value.eql(eb_ent.value)) {
                            found = true;
                            break;
                        }
                    }
                    if (!found) return false;
                }
                return true;
            },
        };
    }
};

const PathSeg = union(enum) {
    key: []const u8,
    index: usize,
};

const TagKind = enum {
    none,
    str,
    null_tag,
    bool_tag,
    int_tag,
    float_tag,
    map_tag,
    seq_tag,
    other,
};

const NodeProps = struct {
    anchor: ?[]const u8 = null,
    tag: TagKind = .none,
};

const ParseErr = error{
    YamlError,
    OutOfMemory,
};

const YamlParser = struct {
    arena: Allocator,
    src: []const u8,
    pos: usize = 0,
    line: usize = 1,
    col: usize = 1,
    depth: usize = 0,
    anchors: std.StringHashMapUnmanaged(YamlValue) = .empty,
    path: std.ArrayList(PathSeg) = .empty,

    err_msg: ?[]const u8 = null,
    err_line: usize = 1,
    err_col: usize = 1,

    const max_depth: usize = 64;

    fn init(arena: Allocator, raw: []const u8) YamlParser {
        var start: usize = 0;
        if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) {
            start = 3;
        }
        return .{
            .arena = arena,
            .src = raw,
            .pos = start,
            .line = 1,
            .col = 1,
        };
    }

    fn failAt(self: *YamlParser, ln: usize, cl: usize, msg: []const u8) ParseErr {
        if (self.err_msg == null) {
            self.err_msg = msg;
            self.err_line = ln;
            self.err_col = cl;
        }
        return error.YamlError;
    }

    fn failHere(self: *YamlParser, msg: []const u8) ParseErr {
        return self.failAt(self.line, self.col, msg);
    }

    fn failFmtAt(self: *YamlParser, ln: usize, cl: usize, comptime fmt: []const u8, args: anytype) ParseErr {
        const msg = try std.fmt.allocPrint(self.arena, fmt, args);
        return self.failAt(ln, cl, msg);
    }

    fn eof(self: *const YamlParser) bool {
        return self.pos >= self.src.len;
    }

    fn peek(self: *const YamlParser) ?u8 {
        if (self.pos >= self.src.len) return null;
        return self.src[self.pos];
    }

    fn peekAt(self: *const YamlParser, offset: usize) ?u8 {
        if (self.pos + offset >= self.src.len) return null;
        return self.src[self.pos + offset];
    }

    /// Length of line break at `self.src[idx..]`, or 0 if not a line break.
    fn lineBreakLenAt(src: []const u8, idx: usize) usize {
        if (idx >= src.len) return 0;
        const b = src[idx];
        if (b == '\n') return 1;
        if (b == '\r') {
            if (idx + 1 < src.len and src[idx + 1] == '\n') return 2;
            return 1;
        }
        // Unicode NEL (U+0085: C2 85), LS (U+2028: E2 80 A8), PS (U+2029: E2 80 A9).
        if (b == 0xC2 and idx + 1 < src.len and src[idx + 1] == 0x85) return 2;
        if (b == 0xE2 and idx + 2 < src.len and src[idx + 1] == 0x80 and
            (src[idx + 2] == 0xA8 or src[idx + 2] == 0xA9)) return 3;
        return 0;
    }

    fn isLineBreakHere(self: *const YamlParser) bool {
        return lineBreakLenAt(self.src, self.pos) > 0;
    }

    fn consumeLineBreak(self: *YamlParser) bool {
        const n = lineBreakLenAt(self.src, self.pos);
        if (n == 0) return false;
        self.pos += n;
        self.line += 1;
        self.col = 1;
        return true;
    }

    fn advanceByte(self: *YamlParser) void {
        if (self.pos >= self.src.len) return;
        const lb = lineBreakLenAt(self.src, self.pos);
        if (lb > 0) {
            self.pos += lb;
            self.line += 1;
            self.col = 1;
            return;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(self.src[self.pos]) catch 1;
        const step = @min(seq_len, self.src.len - self.pos);
        self.pos += step;
        self.col += 1;
    }

    fn advanceAscii(self: *YamlParser, n: usize) void {
        var k: usize = 0;
        while (k < n and self.pos < self.src.len) : (k += 1) {
            self.pos += 1;
            self.col += 1;
        }
    }

    fn isBlankAt(src: []const u8, idx: usize) bool {
        if (idx >= src.len) return true;
        return src[idx] == ' ' or src[idx] == '\t' or lineBreakLenAt(src, idx) > 0;
    }

    fn skipInlineSpaces(self: *YamlParser) void {
        while (self.pos < self.src.len and (self.src[self.pos] == ' ' or self.src[self.pos] == '\t')) {
            self.pos += 1;
            self.col += 1;
        }
    }

    fn skipCommentToEol(self: *YamlParser) void {
        if (self.peek() == '#') {
            while (!self.eof() and !self.isLineBreakHere()) {
                self.advanceByte();
            }
        }
    }

    fn skipRestOfLine(self: *YamlParser) ParseErr!void {
        self.skipInlineSpaces();
        self.skipCommentToEol();
        if (!self.eof()) {
            if (!self.consumeLineBreak()) {
                return self.failHere("unexpected trailing content on line");
            }
        }
    }

    fn atDocStart(self: *const YamlParser) bool {
        if (self.col != 1) return false;
        if (self.pos + 3 > self.src.len) return false;
        if (!std.mem.eql(u8, self.src[self.pos .. self.pos + 3], "---")) return false;
        return isBlankAt(self.src, self.pos + 3);
    }

    fn atDocEnd(self: *const YamlParser) bool {
        if (self.col != 1) return false;
        if (self.pos + 3 > self.src.len) return false;
        if (!std.mem.eql(u8, self.src[self.pos .. self.pos + 3], "...")) return false;
        return isBlankAt(self.src, self.pos + 3);
    }

    /// Skip blank lines, comment lines, and enforce no-tab indentation in block context.
    /// Leaves `self.pos` at the first non-space token on a content line (or EOF).
    fn skipBlockTrivia(self: *YamlParser) ParseErr!void {
        while (!self.eof()) {
            if (self.col == 1) {
                while (self.pos < self.src.len and self.src[self.pos] == ' ') {
                    self.pos += 1;
                    self.col += 1;
                }
                if (self.peek() == '\t') {
                    // Check if the rest of the line is empty/comment; tabs on blank/comment
                    // lines are tolerated after spaces, but a tab before a block token is invalid!
                    const tab_ln = self.line;
                    const tab_col = self.col;
                    var j = self.pos;
                    while (j < self.src.len and (self.src[j] == ' ' or self.src[j] == '\t')) : (j += 1) {}
                    if (j >= self.src.len or lineBreakLenAt(self.src, j) > 0 or self.src[j] == '#') {
                        while (self.pos < j) {
                            self.pos += 1;
                            self.col += 1;
                        }
                        self.skipCommentToEol();
                        if (!self.consumeLineBreak()) break;
                        continue;
                    }
                    return self.failAt(tab_ln, tab_col, "found character that cannot start any token (tab indentation)");
                }
            } else {
                self.skipInlineSpaces();
            }

            if (self.peek() == '#') {
                self.skipCommentToEol();
                if (!self.consumeLineBreak()) break;
                continue;
            }
            if (self.consumeLineBreak()) continue;
            break;
        }
    }

    /// Skip whitespace and comments in flow context (tabs allowed inside flow).
    fn skipFlowTrivia(self: *YamlParser) void {
        while (!self.eof()) {
            self.skipInlineSpaces();
            if (self.peek() == '#') {
                self.skipCommentToEol();
            }
            if (self.consumeLineBreak()) continue;
            break;
        }
    }

    fn parseDocument(self: *YamlParser) ParseErr!YamlValue {
        while (!self.eof()) {
            try self.skipBlockTrivia();
            if (self.eof()) return .null;
            if (self.col == 1 and self.peek() == '%') {
                // Directive line (%YAML, %TAG)
                while (!self.eof() and !self.isLineBreakHere()) self.advanceByte();
                _ = self.consumeLineBreak();
                continue;
            }
            if (self.atDocStart()) {
                self.advanceAscii(3);
                self.skipInlineSpaces();
                if (self.peek() == '#') self.skipCommentToEol();
                if (self.isLineBreakHere()) {
                    _ = self.consumeLineBreak();
                }
                break;
            }
            break;
        }

        try self.skipBlockTrivia();
        if (self.eof() or self.atDocEnd()) return .null;

        const val = try self.parseBlockNode(0, false);

        try self.skipBlockTrivia();
        if (self.atDocEnd()) {
            self.advanceAscii(3);
            try self.skipRestOfLine();
            try self.skipBlockTrivia();
        }
        if (!self.eof()) {
            return self.failHere("unexpected trailing document or content");
        }
        return val;
    }

    fn parseProps(self: *YamlParser, in_flow: bool) ParseErr!NodeProps {
        var props: NodeProps = .{};
        while (true) {
            if (in_flow) self.skipFlowTrivia() else self.skipInlineSpaces();
            const ch = self.peek() orelse break;
            if (ch == '&') {
                if (props.anchor != null) return self.failHere("duplicate anchor on node");
                self.advanceAscii(1);
                const start = self.pos;
                while (!self.eof()) {
                    const c = self.src[self.pos];
                    if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or
                        c == ',' or c == '[' or c == ']' or c == '{' or c == '}') break;
                    self.advanceByte();
                }
                if (self.pos == start) return self.failHere("empty anchor name");
                props.anchor = self.src[start..self.pos];
                continue;
            }
            if (ch == '!') {
                if (props.tag != .none) return self.failHere("duplicate tag on node");
                const start = self.pos;
                if (self.peekAt(1) == '<') {
                    self.advanceAscii(2);
                    while (!self.eof() and self.src[self.pos] != '>') {
                        if (self.isLineBreakHere()) return self.failHere("unterminated verbatim tag");
                        self.advanceByte();
                    }
                    if (self.eof()) return self.failHere("unterminated verbatim tag");
                    self.advanceAscii(1);
                } else {
                    while (!self.eof()) {
                        const c = self.src[self.pos];
                        if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or
                            c == ',' or c == '[' or c == ']' or c == '{' or c == '}') break;
                        self.advanceByte();
                    }
                }
                props.tag = classifyTag(self.src[start..self.pos]);
                continue;
            }
            break;
        }
        return props;
    }

    fn classifyTag(raw: []const u8) TagKind {
        if (std.mem.eql(u8, raw, "!!") or std.mem.eql(u8, raw, "!")) return .str;
        if (std.mem.eql(u8, raw, "!!str") or std.mem.eql(u8, raw, "!<tag:yaml.org,2002:str>")) return .str;
        if (std.mem.eql(u8, raw, "!!null") or std.mem.eql(u8, raw, "!<tag:yaml.org,2002:null>")) return .null_tag;
        if (std.mem.eql(u8, raw, "!!bool") or std.mem.eql(u8, raw, "!<tag:yaml.org,2002:bool>")) return .bool_tag;
        if (std.mem.eql(u8, raw, "!!int") or std.mem.eql(u8, raw, "!<tag:yaml.org,2002:int>")) return .int_tag;
        if (std.mem.eql(u8, raw, "!!float") or std.mem.eql(u8, raw, "!<tag:yaml.org,2002:float>")) return .float_tag;
        if (std.mem.eql(u8, raw, "!!map") or std.mem.eql(u8, raw, "!<tag:yaml.org,2002:map>")) return .map_tag;
        if (std.mem.eql(u8, raw, "!!seq") or std.mem.eql(u8, raw, "!<tag:yaml.org,2002:seq>")) return .seq_tag;
        return .other;
    }

    fn registerAnchor(self: *YamlParser, props: NodeProps, val: YamlValue) ParseErr!void {
        if (props.anchor) |name| {
            try self.anchors.put(self.arena, name, val);
        }
    }

    fn isBlockSeqMarkerAt(self: *const YamlParser) bool {
        if (self.peek() != '-') return false;
        return isBlankAt(self.src, self.pos + 1);
    }

    fn isExplicitKeyMarkerAt(self: *const YamlParser) bool {
        if (self.peek() != '?') return false;
        return isBlankAt(self.src, self.pos + 1);
    }

    /// Look ahead on the current line to determine if a block mapping entry starts here.
    fn looksLikeBlockMappingKey(self: *const YamlParser) bool {
        const ch = self.peek() orelse return false;
        if (ch == '?') return isBlankAt(self.src, self.pos + 1);
        if (ch == '[' or ch == '{') {
            // Flow collection followed by `:` on same line?
            const end = self.scanFlowCollectionEnd(self.pos) orelse return false;
            var j = end;
            while (j < self.src.len and (self.src[j] == ' ' or self.src[j] == '\t')) : (j += 1) {}
            return j < self.src.len and self.src[j] == ':' and isBlankAt(self.src, j + 1);
        }
        if (ch == '\'' or ch == '"') {
            const end = self.scanQuotedScalarEnd(self.pos) orelse return false;
            var j = end;
            while (j < self.src.len and (self.src[j] == ' ' or self.src[j] == '\t')) : (j += 1) {}
            return j < self.src.len and self.src[j] == ':' and isBlankAt(self.src, j + 1);
        }
        if (ch == '|' or ch == '>') return false;
        if (ch == '-' and isBlankAt(self.src, self.pos + 1)) return false;

        // Plain scalar key on this line followed by `:` + blank/EOF.
        var j = self.pos;
        while (j < self.src.len and lineBreakLenAt(self.src, j) == 0) {
            if (self.src[j] == ':' and isBlankAt(self.src, j + 1)) {
                return true;
            }
            if (self.src[j] == '#' and j > self.pos and (self.src[j - 1] == ' ' or self.src[j - 1] == '\t')) {
                return false;
            }
            j += 1;
        }
        return false;
    }

    fn scanQuotedScalarEnd(self: *const YamlParser, start: usize) ?usize {
        const q = self.src[start];
        var j = start + 1;
        if (q == '\'') {
            while (j < self.src.len) {
                if (self.src[j] == '\'') {
                    if (j + 1 < self.src.len and self.src[j + 1] == '\'') {
                        j += 2;
                        continue;
                    }
                    return j + 1;
                }
                j += 1;
            }
            return null;
        } else {
            while (j < self.src.len) {
                if (self.src[j] == '\\') {
                    j += 2;
                    continue;
                }
                if (self.src[j] == '"') return j + 1;
                j += 1;
            }
            return null;
        }
    }

    fn scanFlowCollectionEnd(self: *const YamlParser, start: usize) ?usize {
        var j = start;
        var depth: usize = 0;
        while (j < self.src.len) {
            const c = self.src[j];
            if (c == '\'' or c == '"') {
                j = self.scanQuotedScalarEnd(j) orelse return null;
                continue;
            }
            if (c == '[' or c == '{') {
                depth += 1;
            } else if (c == ']' or c == '}') {
                if (depth == 0) return null;
                depth -= 1;
                if (depth == 0) return j + 1;
            }
            j += 1;
        }
        return null;
    }

    fn parseBlockNode(self: *YamlParser, min_indent: usize, allow_same_indent_seq: bool) ParseErr!YamlValue {
        if (self.depth >= max_depth) return self.failHere("YAML nesting limit exceeded");
        self.depth += 1;
        defer self.depth -= 1;

        const saved_line = self.line;
        const props = try self.parseProps(false);
        const props_had_content = props.anchor != null or props.tag != .none;

        // If properties were followed by a line break, skip to the actual node on next line.
        if (props_had_content) {
            self.skipInlineSpaces();
            if (self.peek() == '#') self.skipCommentToEol();
            if (self.isLineBreakHere()) {
                try self.skipBlockTrivia();
                if (self.eof() or self.atDocEnd() or self.atDocStart()) {
                    const v: YamlValue = if (props.tag == .str) .{ .string = "" } else .null;
                    try self.registerAnchor(props, v);
                    return v;
                }
                const next_indent = self.col - 1;
                if (next_indent < min_indent or (next_indent == min_indent and !(allow_same_indent_seq and self.isBlockSeqMarkerAt()))) {
                    const v: YamlValue = if (props.tag == .str) .{ .string = "" } else .null;
                    try self.registerAnchor(props, v);
                    return v;
                }
            }
        }
        _ = saved_line;

        if (self.eof() or self.atDocEnd() or self.atDocStart()) {
            const v: YamlValue = if (props.tag == .str) .{ .string = "" } else .null;
            try self.registerAnchor(props, v);
            return v;
        }

        const node_col = self.col;
        const ch = self.peek().?;

        // Alias
        if (ch == '*') {
            if (props.anchor != null or props.tag != .none) {
                return self.failHere("alias node cannot carry an anchor or tag");
            }
            const alias_val = try self.parseAlias();
            // Could an alias be a block mapping key? Check `: ` on same line.
            if (self.peekColonBlank()) {
                return self.parseBlockMappingFromFirstKey(node_col, alias_val, false, self.line, node_col, props);
            }
            return alias_val;
        }

        // Flow collections (may also act as a block mapping key!)
        if (ch == '[' or ch == '{') {
            if (self.looksLikeBlockMappingKey()) {
                return self.parseBlockMapping(node_col, props);
            }
            const val = if (ch == '[') try self.parseFlowSeq() else try self.parseFlowMap();
            try self.registerAnchor(props, val);
            return val;
        }

        // Block sequence
        if (self.isBlockSeqMarkerAt()) {
            return self.parseBlockSeq(node_col, props);
        }

        // Block mapping
        if (self.looksLikeBlockMappingKey()) {
            return self.parseBlockMapping(node_col, props);
        }

        // Block scalar (`|` or `>`)
        if (ch == '|' or ch == '>') {
            const text = try self.parseBlockScalar(min_indent);
            const val = try self.resolveTaggedScalar(text, false, props.tag);
            try self.registerAnchor(props, val);
            return val;
        }

        // Quoted scalar
        if (ch == '\'' or ch == '"') {
            const text = if (ch == '\'') try self.parseSingleQuoted() else try self.parseDoubleQuoted();
            const val = try self.resolveTaggedScalar(text, false, props.tag);
            try self.registerAnchor(props, val);
            return val;
        }

        // Plain scalar (possibly multiline)
        const text = try self.parseBlockPlainScalar(min_indent);
        const val = try self.resolveTaggedScalar(text, true, props.tag);
        try self.registerAnchor(props, val);
        return val;
    }

    fn peekColonBlank(self: *const YamlParser) bool {
        var j = self.pos;
        while (j < self.src.len and (self.src[j] == ' ' or self.src[j] == '\t')) : (j += 1) {}
        return j < self.src.len and self.src[j] == ':' and isBlankAt(self.src, j + 1);
    }

    fn parseAlias(self: *YamlParser) ParseErr!YamlValue {
        const ln = self.line;
        const cl = self.col;
        self.advanceAscii(1); // '*'
        const start = self.pos;
        while (!self.eof()) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or
                c == ',' or c == '[' or c == ']' or c == '{' or c == '}' or c == ':') break;
            self.advanceByte();
        }
        const name = self.src[start..self.pos];
        if (name.len == 0) return self.failAt(ln, cl, "empty alias name");
        return self.anchors.get(name) orelse self.failFmtAt(ln, cl, "unknown alias `*{s}`", .{name});
    }

    fn parseBlockSeq(self: *YamlParser, seq_col: usize, props: NodeProps) ParseErr!YamlValue {
        var items: std.ArrayList(YamlValue) = .empty;
        while (!self.eof()) {
            try self.skipBlockTrivia();
            if (self.eof() or self.atDocEnd() or self.atDocStart()) break;
            if (self.col != seq_col or !self.isBlockSeqMarkerAt()) break;

            const idx = items.items.len;
            try self.path.append(self.arena, .{ .index = idx });
            defer _ = self.path.pop();

            self.advanceAscii(1); // '-'
            self.skipInlineSpaces();
            if (self.peek() == '#') self.skipCommentToEol();

            var item_val: YamlValue = .null;
            if (self.isLineBreakHere() or self.eof()) {
                _ = self.consumeLineBreak();
                try self.skipBlockTrivia();
                if (!self.eof() and !self.atDocEnd() and !self.atDocStart() and self.col > seq_col) {
                    item_val = try self.parseBlockNode(seq_col, true);
                }
            } else {
                // Content on same line as `- `: could be compact block mapping, nested seq, or scalar!
                item_val = try self.parseBlockNode(seq_col, true);
            }
            try items.append(self.arena, item_val);
        }
        const val: YamlValue = .{ .seq = try items.toOwnedSlice(self.arena) };
        try self.registerAnchor(props, val);
        return val;
    }

    fn parseBlockMapping(self: *YamlParser, map_col: usize, props: NodeProps) ParseErr!YamlValue {
        var entries: std.ArrayList(YamlValue.MapEntry) = .empty;
        while (!self.eof()) {
            try self.skipBlockTrivia();
            if (self.eof() or self.atDocEnd() or self.atDocStart()) break;
            if (self.col != map_col) break;
            if (self.isBlockSeqMarkerAt()) break;

            try self.parseOneBlockMappingEntry(map_col, &entries);
        }
        const merged = try self.finalizeMapping(&entries);
        const val: YamlValue = .{ .map = merged };
        try self.registerAnchor(props, val);
        return val;
    }

    fn parseBlockMappingFromFirstKey(
        self: *YamlParser,
        map_col: usize,
        first_key: YamlValue,
        first_is_merge: bool,
        first_ln: usize,
        first_cl: usize,
        props: NodeProps,
    ) ParseErr!YamlValue {
        var entries: std.ArrayList(YamlValue.MapEntry) = .empty;
        const first_val = try self.parseBlockMappingValueAfterColon(map_col, first_key);
        try self.appendMapEntry(&entries, .{
            .key = first_key,
            .value = first_val,
            .is_merge_key = first_is_merge,
            .key_line = first_ln,
            .key_col = first_cl,
        });
        while (!self.eof()) {
            try self.skipBlockTrivia();
            if (self.eof() or self.atDocEnd() or self.atDocStart()) break;
            if (self.col != map_col) break;
            if (self.isBlockSeqMarkerAt()) break;
            try self.parseOneBlockMappingEntry(map_col, &entries);
        }
        const merged = try self.finalizeMapping(&entries);
        const val: YamlValue = .{ .map = merged };
        try self.registerAnchor(props, val);
        return val;
    }

    fn parseOneBlockMappingEntry(
        self: *YamlParser,
        map_col: usize,
        entries: *std.ArrayList(YamlValue.MapEntry),
    ) ParseErr!void {
        var key_val: YamlValue = .null;
        var is_merge: bool = false;
        var key_ln = self.line;
        var key_cl = self.col;

        if (self.isExplicitKeyMarkerAt()) {
            self.advanceAscii(1); // '?'
            self.skipInlineSpaces();
            if (self.peek() == '#') self.skipCommentToEol();
            if (self.isLineBreakHere() or self.eof()) {
                _ = self.consumeLineBreak();
                try self.skipBlockTrivia();
                if (!self.eof() and self.col > map_col and
                    !(self.col == map_col and self.peek() == ':' and isBlankAt(self.src, self.pos + 1)))
                {
                    key_ln = self.line;
                    key_cl = self.col;
                    key_val = try self.parseBlockNode(map_col, true);
                }
            } else {
                key_ln = self.line;
                key_cl = self.col;
                const parsed_k = try self.parseMappingKeyInline(false);
                key_val = parsed_k.value;
                is_merge = parsed_k.is_merge;
            }

            try self.skipBlockTrivia();
            var val: YamlValue = .null;
            if (!self.eof() and self.col == map_col and self.peek() == ':' and isBlankAt(self.src, self.pos + 1)) {
                val = try self.parseBlockMappingValueAfterColon(map_col, key_val);
            }
            try self.appendMapEntry(entries, .{
                .key = key_val,
                .value = val,
                .is_merge_key = is_merge,
                .key_line = key_ln,
                .key_col = key_cl,
            });
            return;
        }

        const key_props = try self.parseProps(false);
        key_ln = self.line;
        key_cl = self.col;
        const parsed_k = try self.parseMappingKeyWithProps(key_props, false);
        key_val = parsed_k.value;
        is_merge = parsed_k.is_merge;

        const val = try self.parseBlockMappingValueAfterColon(map_col, key_val);
        try self.appendMapEntry(entries, .{
            .key = key_val,
            .value = val,
            .is_merge_key = is_merge,
            .key_line = key_ln,
            .key_col = key_cl,
        });
    }

    const ParsedKey = struct {
        value: YamlValue,
        is_merge: bool,
    };

    fn parseMappingKeyInline(self: *YamlParser, in_flow: bool) ParseErr!ParsedKey {
        const props = try self.parseProps(in_flow);
        return self.parseMappingKeyWithProps(props, in_flow);
    }

    fn parseMappingKeyWithProps(self: *YamlParser, props: NodeProps, in_flow: bool) ParseErr!ParsedKey {
        const ch = self.peek() orelse return self.failHere("unexpected end of input while reading mapping key");
        if (ch == '*') {
            const v = try self.parseAlias();
            return .{ .value = v, .is_merge = false };
        }
        if (ch == '[') {
            const v = try self.parseFlowSeq();
            try self.registerAnchor(props, v);
            return .{ .value = v, .is_merge = false };
        }
        if (ch == '{') {
            const v = try self.parseFlowMap();
            try self.registerAnchor(props, v);
            return .{ .value = v, .is_merge = false };
        }
        if (ch == '\'') {
            const text = try self.parseSingleQuoted();
            const v = try self.resolveTaggedScalar(text, false, props.tag);
            try self.registerAnchor(props, v);
            return .{ .value = v, .is_merge = false };
        }
        if (ch == '"') {
            const text = try self.parseDoubleQuoted();
            const v = try self.resolveTaggedScalar(text, false, props.tag);
            try self.registerAnchor(props, v);
            return .{ .value = v, .is_merge = false };
        }
        const text = try self.parsePlainKeyScalar(in_flow);
        const is_merge = (props.tag == .none) and std.mem.eql(u8, text, "<<");
        const v = try self.resolveTaggedScalar(text, true, props.tag);
        try self.registerAnchor(props, v);
        return .{ .value = v, .is_merge = is_merge };
    }

    fn parseBlockMappingValueAfterColon(self: *YamlParser, map_col: usize, key_val: YamlValue) ParseErr!YamlValue {
        self.skipInlineSpaces();
        if (self.peek() != ':') {
            return self.failHere("expected `:` after mapping key");
        }
        self.advanceAscii(1); // ':'
        if (!self.eof() and !isBlankAt(self.src, self.pos)) {
            return self.failHere("expected space or newline after `:` in block mapping");
        }

        const key_seg = try self.formatKeyPathSeg(key_val);
        try self.path.append(self.arena, .{ .key = key_seg });
        defer _ = self.path.pop();

        self.skipInlineSpaces();
        if (self.peek() == '#') self.skipCommentToEol();

        if (self.isLineBreakHere() or self.eof()) {
            _ = self.consumeLineBreak();
            try self.skipBlockTrivia();
            if (self.eof() or self.atDocEnd() or self.atDocStart()) return .null;
            if (self.col > map_col or (self.col == map_col and self.isBlockSeqMarkerAt())) {
                return self.parseBlockNode(map_col, true);
            }
            return .null;
        }

        return self.parseBlockNode(map_col, false);
    }

    fn parseFlowSeq(self: *YamlParser) ParseErr!YamlValue {
        if (self.depth >= max_depth) return self.failHere("YAML nesting limit exceeded");
        self.depth += 1;
        defer self.depth -= 1;

        self.advanceAscii(1); // '['
        var items: std.ArrayList(YamlValue) = .empty;
        while (true) {
            self.skipFlowTrivia();
            if (self.eof()) return self.failHere("unclosed flow sequence `[`");
            if (self.peek() == ']') {
                self.advanceAscii(1);
                return .{ .seq = try items.toOwnedSlice(self.arena) };
            }

            const idx = items.items.len;
            try self.path.append(self.arena, .{ .index = idx });
            defer _ = self.path.pop();

            const item = try self.parseFlowNode(true);
            try items.append(self.arena, item);

            self.skipFlowTrivia();
            if (self.eof()) return self.failHere("unclosed flow sequence `[`");
            if (self.peek() == ',') {
                self.advanceAscii(1);
                continue;
            }
            if (self.peek() == ']') {
                self.advanceAscii(1);
                return .{ .seq = try items.toOwnedSlice(self.arena) };
            }
            return self.failHere("expected `,` or `]` in flow sequence");
        }
    }

    fn parseFlowMap(self: *YamlParser) ParseErr!YamlValue {
        if (self.depth >= max_depth) return self.failHere("YAML nesting limit exceeded");
        self.depth += 1;
        defer self.depth -= 1;

        self.advanceAscii(1); // '{'
        var entries: std.ArrayList(YamlValue.MapEntry) = .empty;
        while (true) {
            self.skipFlowTrivia();
            if (self.eof()) return self.failHere("unclosed flow mapping `{`");
            if (self.peek() == '}') {
                self.advanceAscii(1);
                const merged = try self.finalizeMapping(&entries);
                return .{ .map = merged };
            }

            var key_ln = self.line;
            var key_cl = self.col;
            var key_val: YamlValue = .null;
            var is_merge: bool = false;

            if (self.peek() == '?' and (isBlankAt(self.src, self.pos + 1) or
                self.peekAt(1) == ',' or self.peekAt(1) == '}' or self.peekAt(1) == ':'))
            {
                self.advanceAscii(1); // '?'
                self.skipFlowTrivia();
                if (!self.eof() and self.peek() != ':' and self.peek() != ',' and self.peek() != '}') {
                    key_ln = self.line;
                    key_cl = self.col;
                    const pk = try self.parseMappingKeyInline(true);
                    key_val = pk.value;
                    is_merge = pk.is_merge;
                }
            } else if (self.peek() == ':') {
                // Empty implicit key `{: val}`
                key_val = .null;
            } else {
                const props = try self.parseProps(true);
                key_ln = self.line;
                key_cl = self.col;
                const pk = try self.parseMappingKeyWithProps(props, true);
                key_val = pk.value;
                is_merge = pk.is_merge;
            }

            self.skipFlowTrivia();
            var val: YamlValue = .null;
            if (self.peek() == ':') {
                self.advanceAscii(1);
                self.skipFlowTrivia();
                if (!self.eof() and self.peek() != ',' and self.peek() != '}') {
                    const seg = try self.formatKeyPathSeg(key_val);
                    try self.path.append(self.arena, .{ .key = seg });
                    defer _ = self.path.pop();
                    val = try self.parseFlowNode(false);
                }
            }

            try self.appendMapEntry(&entries, .{
                .key = key_val,
                .value = val,
                .is_merge_key = is_merge,
                .key_line = key_ln,
                .key_col = key_cl,
            });

            self.skipFlowTrivia();
            if (self.eof()) return self.failHere("unclosed flow mapping `{`");
            if (self.peek() == ',') {
                self.advanceAscii(1);
                continue;
            }
            if (self.peek() == '}') {
                self.advanceAscii(1);
                const merged = try self.finalizeMapping(&entries);
                return .{ .map = merged };
            }
            return self.failHere("expected `,` or `}` in flow mapping");
        }
    }

    fn parseFlowNode(self: *YamlParser, allow_single_pair_map: bool) ParseErr!YamlValue {
        self.skipFlowTrivia();
        const props = try self.parseProps(true);
        self.skipFlowTrivia();
        const ch = self.peek() orelse return self.failHere("unexpected end of input in flow collection");

        const start_ln = self.line;
        const start_cl = self.col;

        var val: YamlValue = undefined;
        var is_plain = false;
        var plain_raw: []const u8 = "";

        if (ch == '*') {
            val = try self.parseAlias();
        } else if (ch == '[') {
            val = try self.parseFlowSeq();
            try self.registerAnchor(props, val);
        } else if (ch == '{') {
            val = try self.parseFlowMap();
            try self.registerAnchor(props, val);
        } else if (ch == '\'') {
            const text = try self.parseSingleQuoted();
            val = try self.resolveTaggedScalar(text, false, props.tag);
            try self.registerAnchor(props, val);
        } else if (ch == '"') {
            const text = try self.parseDoubleQuoted();
            val = try self.resolveTaggedScalar(text, false, props.tag);
            try self.registerAnchor(props, val);
        } else if (ch == ',' or ch == ']' or ch == '}') {
            val = if (props.tag == .str) .{ .string = "" } else .null;
            try self.registerAnchor(props, val);
        } else {
            plain_raw = try self.parseFlowPlainScalar();
            is_plain = true;
            val = try self.resolveTaggedScalar(plain_raw, true, props.tag);
            try self.registerAnchor(props, val);
        }

        if (allow_single_pair_map) {
            self.skipFlowTrivia();
            if (self.peek() == ':' and (isBlankAt(self.src, self.pos + 1) or
                self.peekAt(1) == ',' or self.peekAt(1) == ']' or self.peekAt(1) == '}'))
            {
                self.advanceAscii(1);
                self.skipFlowTrivia();
                const seg = try self.formatKeyPathSeg(val);
                try self.path.append(self.arena, .{ .key = seg });
                defer _ = self.path.pop();
                var map_val: YamlValue = .null;
                if (!self.eof() and self.peek() != ',' and self.peek() != ']') {
                    map_val = try self.parseFlowNode(false);
                }
                const pair = try self.arena.alloc(YamlValue.MapEntry, 1);
                pair[0] = .{
                    .key = val,
                    .value = map_val,
                    .is_merge_key = is_plain and props.tag == .none and std.mem.eql(u8, plain_raw, "<<"),
                    .key_line = start_ln,
                    .key_col = start_cl,
                };
                return .{ .map = pair };
            }
        }
        return val;
    }

    fn appendMapEntry(
        self: *YamlParser,
        entries: *std.ArrayList(YamlValue.MapEntry),
        entry_item: YamlValue.MapEntry,
    ) ParseErr!void {
        if (!entry_item.is_merge_key) {
            for (entries.items) |existing| {
                if (!existing.is_merge_key and existing.key.eql(entry_item.key)) {
                    const key_disp = try formatDuplicateKey(self.arena, entry_item.key);
                    const path_prefix = try self.formatCurrentPath();
                    if (path_prefix.len > 0) {
                        return self.failFmtAt(
                            entry_item.key_line,
                            entry_item.key_col,
                            "{s}: duplicate entry with key {s}",
                            .{ path_prefix, key_disp },
                        );
                    }
                    return self.failFmtAt(
                        entry_item.key_line,
                        entry_item.key_col,
                        "duplicate entry with key {s}",
                        .{key_disp},
                    );
                }
            }
        }
        try entries.append(self.arena, entry_item);
    }

    fn finalizeMapping(self: *YamlParser, entries: *std.ArrayList(YamlValue.MapEntry)) ParseErr![]YamlValue.MapEntry {
        var has_merge = false;
        for (entries.items) |e| {
            if (e.is_merge_key) {
                has_merge = true;
                break;
            }
        }
        if (!has_merge) {
            return entries.toOwnedSlice(self.arena);
        }

        // First collect all explicit (non-merge) entries so they take precedence.
        var result: std.ArrayList(YamlValue.MapEntry) = .empty;
        for (entries.items) |e| {
            if (!e.is_merge_key) {
                try result.append(self.arena, e);
            }
        }
        // Then apply merge keys in document order; earlier merged mappings win.
        for (entries.items) |e| {
            if (!e.is_merge_key) continue;
            switch (e.value) {
                .map => |m| try mergeInto(self.arena, &result, m),
                .seq => |seq| {
                    for (seq) |item| {
                        switch (item) {
                            .map => |m| try mergeInto(self.arena, &result, m),
                            else => return self.failAt(e.key_line, e.key_col, "merge key sequence item must be a mapping"),
                        }
                    }
                },
                else => return self.failAt(e.key_line, e.key_col, "merge key value must be a mapping or sequence of mappings"),
            }
        }
        return result.toOwnedSlice(self.arena);
    }

    fn mergeInto(arena: Allocator, dst: *std.ArrayList(YamlValue.MapEntry), src: []const YamlValue.MapEntry) Allocator.Error!void {
        for (src) |cand| {
            var exists = false;
            for (dst.items) |cur| {
                if (cur.key.eql(cand.key)) {
                    exists = true;
                    break;
                }
            }
            if (!exists) {
                try dst.append(arena, cand);
            }
        }
    }

    fn formatKeyPathSeg(self: *YamlParser, key: YamlValue) Allocator.Error![]const u8 {
        return switch (key) {
            .string => |s| s,
            .int => |v| std.fmt.allocPrint(self.arena, "{d}", .{v}),
            .float => |f| pythonFloat(self.arena, f),
            .bool => |b| if (b) "true" else "false",
            .null => "null",
            else => "?",
        };
    }

    fn formatCurrentPath(self: *YamlParser) Allocator.Error![]const u8 {
        if (self.path.items.len == 0) return "";
        var out: std.ArrayList(u8) = .empty;
        for (self.path.items, 0..) |seg, idx| {
            switch (seg) {
                .key => |k| {
                    if (idx > 0) try out.append(self.arena, '.');
                    try out.appendSlice(self.arena, k);
                },
                .index => |i| {
                    try out.print(self.arena, "[{d}]", .{i});
                },
            }
        }
        return out.toOwnedSlice(self.arena);
    }

    fn formatDuplicateKey(arena: Allocator, key: YamlValue) Allocator.Error![]const u8 {
        return switch (key) {
            .string => |s| blk: {
                var out: std.ArrayList(u8) = .empty;
                try out.append(arena, '"');
                for (s) |c| {
                    switch (c) {
                        '"' => try out.appendSlice(arena, "\\\""),
                        '\\' => try out.appendSlice(arena, "\\\\"),
                        '\n' => try out.appendSlice(arena, "\\n"),
                        '\r' => try out.appendSlice(arena, "\\r"),
                        '\t' => try out.appendSlice(arena, "\\t"),
                        else => try out.append(arena, c),
                    }
                }
                try out.append(arena, '"');
                break :blk out.toOwnedSlice(arena);
            },
            .int => |v| std.fmt.allocPrint(arena, "{d}", .{v}),
            .float => |f| pythonFloat(arena, f),
            .bool => |b| if (b) "true" else "false",
            .null => "null",
            else => "?",
        };
    }

    fn parseSingleQuoted(self: *YamlParser) ParseErr![]const u8 {
        const start_ln = self.line;
        const start_cl = self.col;
        self.advanceAscii(1); // opening '\''
        var out: std.ArrayList(u8) = .empty;
        while (!self.eof()) {
            const c = self.src[self.pos];
            if (c == '\'') {
                if (self.peekAt(1) == '\'') {
                    self.advanceAscii(2);
                    try out.append(self.arena, '\'');
                    continue;
                }
                self.advanceAscii(1);
                return out.toOwnedSlice(self.arena);
            }
            if (self.isLineBreakHere()) {
                // Trim trailing spaces before line break, then fold breaks.
                while (out.items.len > 0 and (out.items[out.items.len - 1] == ' ' or out.items[out.items.len - 1] == '\t')) {
                    _ = out.pop();
                }
                var breaks: usize = 0;
                while (self.isLineBreakHere()) {
                    _ = self.consumeLineBreak();
                    breaks += 1;
                    self.skipInlineSpaces();
                }
                if (breaks == 1) {
                    try out.append(self.arena, ' ');
                } else {
                    try out.appendNTimes(self.arena, '\n', breaks - 1);
                }
                continue;
            }
            const seq_len = std.unicode.utf8ByteSequenceLength(c) catch 1;
            const step = @min(seq_len, self.src.len - self.pos);
            try out.appendSlice(self.arena, self.src[self.pos .. self.pos + step]);
            self.advanceByte();
        }
        return self.failAt(start_ln, start_cl, "unterminated single-quoted string");
    }

    fn parseDoubleQuoted(self: *YamlParser) ParseErr![]const u8 {
        const start_ln = self.line;
        const start_cl = self.col;
        self.advanceAscii(1); // opening '"'
        var out: std.ArrayList(u8) = .empty;
        while (!self.eof()) {
            const c = self.src[self.pos];
            if (c == '"') {
                self.advanceAscii(1);
                return out.toOwnedSlice(self.arena);
            }
            if (c == '\\') {
                self.advanceAscii(1);
                if (self.eof()) return self.failAt(start_ln, start_cl, "unterminated escape in double-quoted string");
                if (self.consumeLineBreak()) {
                    self.skipInlineSpaces();
                    continue;
                }
                const esc = self.src[self.pos];
                self.advanceAscii(1);
                switch (esc) {
                    '0' => try out.append(self.arena, 0x00),
                    'a' => try out.append(self.arena, 0x07),
                    'b' => try out.append(self.arena, 0x08),
                    't', '\t' => try out.append(self.arena, '\t'),
                    'n' => try out.append(self.arena, '\n'),
                    'v' => try out.append(self.arena, 0x0B),
                    'f' => try out.append(self.arena, 0x0C),
                    'r' => try out.append(self.arena, '\r'),
                    'e' => try out.append(self.arena, 0x1B),
                    ' ' => try out.append(self.arena, ' '),
                    '"' => try out.append(self.arena, '"'),
                    '/' => try out.append(self.arena, '/'),
                    '\\' => try out.append(self.arena, '\\'),
                    'N' => try out.appendSlice(self.arena, "\xC2\x85"),
                    '_' => try out.appendSlice(self.arena, "\xC2\xA0"),
                    'L' => try out.appendSlice(self.arena, "\xE2\x80\xA8"),
                    'P' => try out.appendSlice(self.arena, "\xE2\x80\xA9"),
                    'x' => try self.appendHexEscape(&out, 2),
                    'u' => try self.appendHexEscape(&out, 4),
                    'U' => try self.appendHexEscape(&out, 8),
                    else => return self.failHere("invalid escape sequence in double-quoted string"),
                }
                continue;
            }
            if (self.isLineBreakHere()) {
                while (out.items.len > 0 and (out.items[out.items.len - 1] == ' ' or out.items[out.items.len - 1] == '\t')) {
                    _ = out.pop();
                }
                var breaks: usize = 0;
                while (self.isLineBreakHere()) {
                    _ = self.consumeLineBreak();
                    breaks += 1;
                    self.skipInlineSpaces();
                }
                if (breaks == 1) {
                    try out.append(self.arena, ' ');
                } else {
                    try out.appendNTimes(self.arena, '\n', breaks - 1);
                }
                continue;
            }
            const seq_len = std.unicode.utf8ByteSequenceLength(c) catch 1;
            const step = @min(seq_len, self.src.len - self.pos);
            try out.appendSlice(self.arena, self.src[self.pos .. self.pos + step]);
            self.advanceByte();
        }
        return self.failAt(start_ln, start_cl, "unterminated double-quoted string");
    }

    fn appendHexEscape(self: *YamlParser, out: *std.ArrayList(u8), count: usize) ParseErr!void {
        if (self.pos + count > self.src.len) return self.failHere("truncated unicode escape");
        const hex = self.src[self.pos .. self.pos + count];
        const cp_u32 = std.fmt.parseInt(u32, hex, 16) catch return self.failHere("invalid hex escape");
        if (cp_u32 > 0x10FFFF or (cp_u32 >= 0xD800 and cp_u32 <= 0xDFFF)) {
            return self.failHere("invalid Unicode scalar value in escape");
        }
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(@intCast(cp_u32), &buf) catch return self.failHere("invalid Unicode scalar value");
        try out.appendSlice(self.arena, buf[0..len]);
        self.advanceAscii(count);
    }

    fn parseBlockScalar(self: *YamlParser, parent_indent: usize) ParseErr![]const u8 {
        const folded = self.src[self.pos] == '>';
        self.advanceAscii(1);
        var chomp: enum { clip, strip, keep } = .clip;
        var explicit_indent: ?usize = null;

        while (!self.eof() and !self.isLineBreakHere()) {
            const c = self.src[self.pos];
            if (c == '-') {
                chomp = .strip;
                self.advanceAscii(1);
            } else if (c == '+') {
                chomp = .keep;
                self.advanceAscii(1);
            } else if (c >= '1' and c <= '9') {
                explicit_indent = c - '0';
                self.advanceAscii(1);
            } else if (c == ' ' or c == '\t') {
                self.skipInlineSpaces();
                self.skipCommentToEol();
                break;
            } else if (c == '#') {
                return self.failHere("comment in block scalar header must follow whitespace");
            } else {
                return self.failHere("invalid block scalar header");
            }
        }
        if (!self.eof() and !self.consumeLineBreak()) {
            return self.failHere("unexpected content after block scalar header");
        }

        const LineRec = struct {
            text: []const u8,
            blank: bool,
            more_indented: bool,
        };
        var lines: std.ArrayList(LineRec) = .empty;
        var content_indent: ?usize = if (explicit_indent) |d| parent_indent + d else null;

        while (!self.eof()) {
            const line_start = self.pos;
            var spaces: usize = 0;
            while (self.pos < self.src.len and self.src[self.pos] == ' ') {
                self.pos += 1;
                self.col += 1;
                spaces += 1;
            }
            const is_blank_line = self.eof() or self.isLineBreakHere();
            if (!is_blank_line) {
                if (content_indent == null) {
                    if (spaces <= parent_indent and parent_indent > 0) {
                        // Dedented before any content line: rewind to line_start.
                        self.pos = line_start;
                        self.col = 1;
                        break;
                    }
                    content_indent = spaces;
                }
                const indent = content_indent.?;
                if (spaces < indent) {
                    self.pos = line_start;
                    self.col = 1;
                    break;
                }
                const text_start = line_start + indent;
                while (!self.eof() and !self.isLineBreakHere()) self.advanceByte();
                const text = self.src[text_start..self.pos];
                try lines.append(self.arena, .{
                    .text = text,
                    .blank = false,
                    .more_indented = spaces > indent,
                });
                _ = self.consumeLineBreak();
            } else {
                // Blank line inside block scalar.
                if (content_indent) |indent| {
                    const extra = if (spaces > indent) self.src[line_start + indent .. self.pos] else "";
                    try lines.append(self.arena, .{
                        .text = extra,
                        .blank = extra.len == 0,
                        .more_indented = false,
                    });
                } else {
                    try lines.append(self.arena, .{
                        .text = "",
                        .blank = true,
                        .more_indented = false,
                    });
                }
                if (!self.consumeLineBreak()) break;
            }
        }

        // Split trailing blank lines for chomping.
        var non_blank_end = lines.items.len;
        while (non_blank_end > 0 and lines.items[non_blank_end - 1].blank) : (non_blank_end -= 1) {}
        const trailing_blanks = lines.items.len - non_blank_end;

        var out: std.ArrayList(u8) = .empty;
        if (non_blank_end == 0) {
            if (chomp == .keep) {
                try out.appendNTimes(self.arena, '\n', trailing_blanks);
            }
            return out.toOwnedSlice(self.arena);
        }

        var i: usize = 0;
        while (i < non_blank_end) : (i += 1) {
            const cur = lines.items[i];
            if (!folded) {
                try out.appendSlice(self.arena, cur.text);
                if (i + 1 < non_blank_end) try out.append(self.arena, '\n');
            } else {
                try out.appendSlice(self.arena, cur.text);
                if (i + 1 < non_blank_end) {
                    const next = lines.items[i + 1];
                    if (cur.blank) {
                        try out.append(self.arena, '\n');
                    } else if (cur.more_indented or next.more_indented) {
                        try out.append(self.arena, '\n');
                    } else if (next.blank) {
                        // A single newline before blank lines is folded into the blank line's newline.
                    } else {
                        try out.append(self.arena, ' ');
                    }
                }
            }
        }

        switch (chomp) {
            .strip => {},
            .clip => try out.append(self.arena, '\n'),
            .keep => {
                try out.append(self.arena, '\n');
                try out.appendNTimes(self.arena, '\n', trailing_blanks);
            },
        }
        return out.toOwnedSlice(self.arena);
    }

    fn parsePlainKeyScalar(self: *YamlParser, in_flow: bool) ParseErr![]const u8 {
        const start = self.pos;
        var end = start;
        while (!self.eof() and !self.isLineBreakHere()) {
            const c = self.src[self.pos];
            if (c == ':' and (isBlankAt(self.src, self.pos + 1) or
                (in_flow and (self.peekAt(1) == ',' or self.peekAt(1) == '}' or self.peekAt(1) == ']'))))
            {
                break;
            }
            if (in_flow and (c == ',' or c == ']' or c == '}' or c == '[' or c == '{')) break;
            if (c == '#' and self.pos > start and (self.src[self.pos - 1] == ' ' or self.src[self.pos - 1] == '\t')) break;
            self.advanceByte();
            if (c != ' ' and c != '\t') end = self.pos;
        }
        return self.src[start..end];
    }

    fn parseFlowPlainScalar(self: *YamlParser) ParseErr![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        while (!self.eof()) {
            const line_start = self.pos;
            var line_end = line_start;
            while (!self.eof() and !self.isLineBreakHere()) {
                const c = self.src[self.pos];
                if (c == ',' or c == ']' or c == '}' or c == '[' or c == '{') break;
                if (c == ':' and (isBlankAt(self.src, self.pos + 1) or
                    self.peekAt(1) == ',' or self.peekAt(1) == ']' or self.peekAt(1) == '}')) break;
                if (c == '#' and self.pos > line_start and (self.src[self.pos - 1] == ' ' or self.src[self.pos - 1] == '\t')) break;
                self.advanceByte();
                if (c != ' ' and c != '\t') line_end = self.pos;
            }
            try out.appendSlice(self.arena, self.src[line_start..line_end]);

            // Check if the plain scalar continues across a line break inside flow context.
            if (!self.isLineBreakHere()) break;
            const save_pos = self.pos;
            const save_ln = self.line;
            const save_col = self.col;
            var breaks: usize = 0;
            while (self.isLineBreakHere()) {
                _ = self.consumeLineBreak();
                breaks += 1;
                self.skipInlineSpaces();
            }
            if (self.eof() or self.peek() == ',' or self.peek() == ']' or self.peek() == '}' or
                self.peek() == '#' or self.peek() == ':')
            {
                self.pos = save_pos;
                self.line = save_ln;
                self.col = save_col;
                break;
            }
            if (breaks == 1) {
                try out.append(self.arena, ' ');
            } else {
                try out.appendNTimes(self.arena, '\n', breaks - 1);
            }
        }
        return out.toOwnedSlice(self.arena);
    }

    fn parseBlockPlainScalar(self: *YamlParser, parent_indent: usize) ParseErr![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        while (!self.eof()) {
            const seg_start = self.pos;
            var seg_end = seg_start;
            while (!self.eof() and !self.isLineBreakHere()) {
                const c = self.src[self.pos];
                if (c == '#' and self.pos > seg_start and (self.src[self.pos - 1] == ' ' or self.src[self.pos - 1] == '\t')) {
                    self.skipCommentToEol();
                    break;
                }
                if (c == ':' and isBlankAt(self.src, self.pos + 1)) {
                    return self.failHere("mapping values are not allowed in this context");
                }
                self.advanceByte();
                if (c != ' ' and c != '\t') seg_end = self.pos;
            }
            try out.appendSlice(self.arena, self.src[seg_start..seg_end]);

            if (!self.isLineBreakHere()) break;
            const save_pos = self.pos;
            const save_ln = self.line;
            const save_col = self.col;
            var breaks: usize = 0;
            while (self.isLineBreakHere()) {
                _ = self.consumeLineBreak();
                breaks += 1;
                while (self.pos < self.src.len and self.src[self.pos] == ' ') {
                    self.pos += 1;
                    self.col += 1;
                }
            }
            const next_indent = self.col - 1;
            if (self.eof() or self.atDocStart() or self.atDocEnd() or
                self.peek() == '#' or next_indent <= parent_indent or
                self.isBlockSeqMarkerAt() or self.looksLikeBlockMappingKey())
            {
                self.pos = save_pos;
                self.line = save_ln;
                self.col = save_col;
                break;
            }
            if (breaks == 1) {
                try out.append(self.arena, ' ');
            } else {
                try out.appendNTimes(self.arena, '\n', breaks - 1);
            }
        }
        return out.toOwnedSlice(self.arena);
    }

    fn resolveTaggedScalar(self: *YamlParser, text: []const u8, plain: bool, tag: TagKind) ParseErr!YamlValue {
        switch (tag) {
            .str => return .{ .string = text },
            .null_tag => return .null,
            .bool_tag => {
                if (parseYaml11Bool(text)) |b| return .{ .bool = b };
                return self.failHere("invalid !!bool scalar");
            },
            .int_tag => {
                if (parsePyyamlInt(text)) |v| return .{ .int = v };
                return self.failHere("invalid !!int scalar");
            },
            .float_tag => {
                if (parsePyyamlFloat(text)) |f| return .{ .float = f };
                return self.failHere("invalid !!float scalar");
            },
            .none, .map_tag, .seq_tag, .other => {
                if (!plain) return .{ .string = text };
                return resolvePlainScalar(text);
            },
        }
    }
};

// ============================================================================
// PyYAML 1.1 Scalar Resolution (exact parity with src/easystack.rs)
// ============================================================================

fn parseYaml11Bool(s: []const u8) ?bool {
    if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "True") or std.mem.eql(u8, s, "TRUE") or
        std.mem.eql(u8, s, "yes") or std.mem.eql(u8, s, "Yes") or std.mem.eql(u8, s, "YES") or
        std.mem.eql(u8, s, "on") or std.mem.eql(u8, s, "On") or std.mem.eql(u8, s, "ON"))
    {
        return true;
    }
    if (std.mem.eql(u8, s, "false") or std.mem.eql(u8, s, "False") or std.mem.eql(u8, s, "FALSE") or
        std.mem.eql(u8, s, "no") or std.mem.eql(u8, s, "No") or std.mem.eql(u8, s, "NO") or
        std.mem.eql(u8, s, "off") or std.mem.eql(u8, s, "Off") or std.mem.eql(u8, s, "OFF"))
    {
        return false;
    }
    return null;
}

fn isYaml11Null(s: []const u8) bool {
    return s.len == 0 or
        std.mem.eql(u8, s, "~") or
        std.mem.eql(u8, s, "null") or
        std.mem.eql(u8, s, "Null") or
        std.mem.eql(u8, s, "NULL");
}

fn pyyamlIntMatch(s: []const u8) bool {
    if (s.len == 0) return false;
    var i: usize = 0;
    if (s[0] == '+' or s[0] == '-') i = 1;
    if (i >= s.len) return false;
    const rest = s[i..];
    if (rest.len > 2 and rest[0] == '0' and rest[1] == 'b') {
        for (rest[2..]) |c| if (c != '0' and c != '1' and c != '_') return false;
        return true;
    }
    if (rest.len > 2 and rest[0] == '0' and rest[1] == 'x') {
        for (rest[2..]) |c| if (!std.ascii.isHex(c) and c != '_') return false;
        return true;
    }
    if (rest.len >= 2 and rest[0] == '0') {
        for (rest[1..]) |c| if ((c < '0' or c > '7') and c != '_') return false;
        return true;
    }
    if (std.mem.eql(u8, rest, "0")) return true;
    if (rest[0] < '1' or rest[0] > '9') return false;
    for (rest[1..]) |c| if (!std.ascii.isDigit(c) and c != '_') return false;
    return true;
}

fn parsePyyamlInt(s: []const u8) ?i128 {
    if (!pyyamlIntMatch(s)) return null;
    var neg = false;
    var i: usize = 0;
    if (s[0] == '+') {
        i = 1;
    } else if (s[0] == '-') {
        neg = true;
        i = 1;
    }
    const rest = s[i..];
    var base: u8 = 10;
    var digits = rest;
    if (rest.len > 2 and rest[0] == '0' and rest[1] == 'b') {
        base = 2;
        digits = rest[2..];
    } else if (rest.len > 2 and rest[0] == '0' and rest[1] == 'x') {
        base = 16;
        digits = rest[2..];
    } else if (rest.len >= 2 and rest[0] == '0') {
        base = 8;
        digits = rest[1..];
    }
    var buf: [128]u8 = undefined;
    var n: usize = 0;
    for (digits) |c| {
        if (c == '_') continue;
        if (n >= buf.len) return null;
        buf[n] = c;
        n += 1;
    }
    if (n == 0) return 0;
    const mag = std.fmt.parseInt(u128, buf[0..n], base) catch return null;
    if (neg) {
        if (mag == (@as(u128, 1) << 127)) return std.math.minInt(i128);
        if (mag > @as(u128, @intCast(std.math.maxInt(i128)))) return null;
        return -@as(i128, @intCast(mag));
    }
    if (mag > @as(u128, @intCast(std.math.maxInt(i128)))) return null;
    return @intCast(mag);
}

fn signedExponent(bytes: []const u8) bool {
    if (bytes.len < 3) return false;
    if (bytes[0] != 'e' and bytes[0] != 'E') return false;
    if (bytes[1] != '+' and bytes[1] != '-') return false;
    for (bytes[2..]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn dotLeadFloat(bytes: []const u8) bool {
    if (bytes.len < 2 or bytes[0] != '.' or !std.ascii.isDigit(bytes[1])) return false;
    var i: usize = 2;
    while (i < bytes.len and (std.ascii.isDigit(bytes[i]) or bytes[i] == '_')) : (i += 1) {}
    return i == bytes.len or signedExponent(bytes[i..]);
}

fn pyyamlFloatMatch(s: []const u8) bool {
    if (s.len == 0) return false;
    const unsigned = if (s[0] == '+' or s[0] == '-') s[1..] else s;
    if (std.mem.eql(u8, unsigned, ".inf") or std.mem.eql(u8, unsigned, ".Inf") or std.mem.eql(u8, unsigned, ".INF")) {
        return true;
    }
    if (std.mem.eql(u8, s, ".nan") or std.mem.eql(u8, s, ".NaN") or std.mem.eql(u8, s, ".NAN")) {
        return true;
    }
    var i: usize = s.len - unsigned.len;
    if (i >= s.len) return false;
    if (s[0] == '.') return dotLeadFloat(s);
    if (s[i] == '.') return false; // `+.5` is text in PyYAML!
    if (!std.ascii.isDigit(s[i])) return false;
    i += 1;
    while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '_')) : (i += 1) {}
    if (i >= s.len or s[i] != '.') return false;
    i += 1;
    while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '_')) : (i += 1) {}
    if (i == s.len) return true;
    return signedExponent(s[i..]);
}

fn parsePyyamlFloat(s: []const u8) ?f64 {
    if (!pyyamlFloatMatch(s)) return null;
    const neg = s.len > 0 and s[0] == '-';
    const unsigned = if (s.len > 0 and (s[0] == '+' or s[0] == '-')) s[1..] else s;
    if (std.mem.eql(u8, unsigned, ".inf") or std.mem.eql(u8, unsigned, ".Inf") or std.mem.eql(u8, unsigned, ".INF")) {
        return if (neg) -std.math.inf(f64) else std.math.inf(f64);
    }
    if (std.mem.eql(u8, s, ".nan") or std.mem.eql(u8, s, ".NaN") or std.mem.eql(u8, s, ".NAN")) {
        return std.math.nan(f64);
    }
    var buf: [256]u8 = undefined;
    var n: usize = 0;
    for (s) |c| {
        if (c == '_') continue;
        if (n >= buf.len) return null;
        buf[n] = c;
        n += 1;
    }
    return std.fmt.parseFloat(f64, buf[0..n]) catch null;
}

fn resolvePlainScalar(s: []const u8) YamlValue {
    if (isYaml11Null(s)) return .null;
    if (parseYaml11Bool(s)) |b| return .{ .bool = b };
    if (parsePyyamlInt(s)) |v| return .{ .int = v };
    if (parsePyyamlFloat(s)) |f| return .{ .float = f };
    return .{ .string = s };
}

// ============================================================================
// EasyBuild Easystack Semantics (`opts_dict_to_eb_opts` + `python_float`)
// ============================================================================

pub fn parseDiagnostic(gpa: Allocator, text: []const u8) !ParseDiagResult {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var parser = YamlParser.init(arena, text);
    const doc = parser.parseDocument() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.YamlError => {
            const msg = try gpa.dupe(u8, parser.err_msg orelse "invalid YAML");
            return .{ .err = .{
                .message = msg,
                .line = parser.err_line,
                .column = parser.err_col,
            } };
        },
    };

    const entries_val = switch (doc) {
        .map => |m| findMapKey(m, "easyconfigs"),
        else => null,
    };
    const entries = if (entries_val) |ev| switch (ev) {
        .seq => |s| s,
        else => return .{ .err = .{
            .message = try gpa.dupe(u8, "`easyconfigs` is not a list; start each entry with `- `"),
        } },
    } else return .{ .err = .{
        .message = try gpa.dupe(u8, "there is no top-level `easyconfigs` key"),
    } };

    var out: std.ArrayList(list.ListLine) = .empty;
    errdefer {
        for (out.items) |*l| l.deinit(gpa);
        out.deinit(gpa);
    }

    for (entries, 0..) |item, idx| {
        switch (try convertEntry(gpa, arena, item)) {
            .ok => |line| {
                out.append(gpa, line) catch |e| {
                    var owned = line;
                    owned.deinit(gpa);
                    return e;
                };
            },
            .err => |msg| {
                defer gpa.free(msg);
                for (out.items) |*l| l.deinit(gpa);
                out.deinit(gpa);
                out = .empty;
                return .{ .err = .{
                    .message = try std.fmt.allocPrint(gpa, "entry {d}: {s}", .{ idx + 1, msg }),
                } };
            },
        }
    }

    return .{ .ok = try out.toOwnedSlice(gpa) };
}

fn findMapKey(m: []const YamlValue.MapEntry, key: []const u8) ?YamlValue {
    for (m) |e| {
        if (e.key == .string and std.mem.eql(u8, e.key.string, key)) {
            return e.value;
        }
    }
    return null;
}

const EntryRes = union(enum) {
    ok: list.ListLine,
    err: []u8,
};

fn convertEntry(gpa: Allocator, arena: Allocator, e: YamlValue) Allocator.Error!EntryRes {
    var name: []const u8 = "";
    var options: ?[]const YamlValue.MapEntry = null;

    switch (e) {
        .string => |s| {
            name = s;
        },
        .map => |m| {
            if (m.len == 1) {
                const k = m[0].key;
                if (k != .string) {
                    const shown = try showValue(arena, k);
                    return .{ .err = try std.fmt.allocPrint(gpa, "the easyconfig name `{s}` is not a string", .{shown}) };
                }
                name = k.string;
                switch (try optionsOf(gpa, arena, name, m[0].value)) {
                    .ok => |opt| options = opt,
                    .err => |msg| return .{ .err = msg },
                }
            } else if (m.len > 1) {
                var keys: std.ArrayList([]const u8) = .empty;
                for (m) |item| try keys.append(arena, try showValue(arena, item.key));
                const joined = try std.mem.join(arena, ", ", keys.items);
                return .{ .err = try std.fmt.allocPrint(
                    gpa,
                    "the entry has {d} keys, {s}: indent `options` under the easyconfig name",
                    .{ m.len, joined },
                ) };
            } else {
                return .{ .err = try gpa.dupe(
                    u8,
                    "an entry is an easyconfig name, or a mapping of one name to its options",
                ) };
            }
        },
        else => {
            return .{ .err = try gpa.dupe(
                u8,
                "an entry is an easyconfig name, or a mapping of one name to its options",
            ) };
        },
    }

    if (name.len == 0) {
        return .{ .err = try gpa.dupe(u8, "the easyconfig name is empty") };
    }
    const easyconfig = if (std.mem.endsWith(u8, name, ".eb"))
        try gpa.dupe(u8, name)
    else
        try std.fmt.allocPrint(gpa, "{s}.eb", .{name});
    errdefer gpa.free(easyconfig);

    const args: [][]u8 = if (options) |o| switch (try ebArgs(gpa, arena, o)) {
        .ok => |a| a,
        .err => |msg| {
            defer gpa.free(msg);
            const full = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ easyconfig, msg });
            gpa.free(easyconfig);
            return .{ .err = full };
        },
    } else try gpa.alloc([]u8, 0);
    errdefer {
        for (args) |a| gpa.free(a);
        gpa.free(args);
    }

    var raw_words: std.ArrayList([]u8) = .empty;
    defer {
        for (raw_words.items) |w| gpa.free(w);
        raw_words.deinit(gpa);
    }
    switch (try list.listWord(gpa, easyconfig)) {
        .ok => |w| raw_words.append(gpa, w) catch |err| {
            gpa.free(w);
            return err;
        },
        .err => |msg| {
            defer gpa.free(msg);
            const full = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ easyconfig, msg });
            for (args) |a| gpa.free(a);
            gpa.free(args);
            gpa.free(easyconfig);
            return .{ .err = full };
        },
    }
    for (args) |arg| {
        switch (try list.listWord(gpa, arg)) {
            .ok => |w| raw_words.append(gpa, w) catch |err| {
                gpa.free(w);
                return err;
            },
            .err => |msg| {
                defer gpa.free(msg);
                const full = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ easyconfig, msg });
                for (args) |a| gpa.free(a);
                gpa.free(args);
                gpa.free(easyconfig);
                return .{ .err = full };
            },
        }
    }
    const raw = try std.mem.join(gpa, " ", raw_words.items);
    return .{ .ok = .{
        .raw = raw,
        .easyconfig = easyconfig,
        .args = args,
    } };
}

const OptionsRes = union(enum) {
    ok: ?[]const YamlValue.MapEntry,
    err: []u8,
};

fn optionsOf(gpa: Allocator, arena: Allocator, name: []const u8, v: YamlValue) Allocator.Error!OptionsRes {
    const spec = switch (v) {
        .null => return .{ .ok = null },
        .map => |m| m,
        else => return .{ .err = try std.fmt.allocPrint(gpa, "{s}: put its options under `options:`", .{name}) },
    };

    var other: std.ArrayList([]const u8) = .empty;
    for (spec) |item| {
        if (item.key == .string and std.mem.eql(u8, item.key.string, "options")) continue;
        try other.append(arena, try showValue(arena, item.key));
    }
    if (other.items.len > 0) {
        std.mem.sort([]const u8, other.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        const joined = try std.mem.join(arena, ", ", other.items);
        return .{ .err = try std.fmt.allocPrint(
            gpa,
            "{s}: only `options` can follow the name, not {s}",
            .{ name, joined },
        ) };
    }

    if (findMapKey(spec, "options")) |opt_val| {
        return switch (opt_val) {
            .null => .{ .ok = null },
            .map => |m| .{ .ok = m },
            else => .{ .err = try std.fmt.allocPrint(
                gpa,
                "{s}: `options` is not a mapping of option names to values",
                .{name},
            ) },
        };
    }
    return .{ .ok = null };
}

const EbArgsRes = union(enum) {
    ok: [][]u8,
    err: []u8,
};

const NamedOpt = struct {
    key: []const u8,
    val: YamlValue,
};

fn ebArgs(gpa: Allocator, arena: Allocator, options: []const YamlValue.MapEntry) Allocator.Error!EbArgsRes {
    var named: std.ArrayList(NamedOpt) = .empty;
    for (options) |item| {
        if (item.key != .string) {
            const shown = try showValue(arena, item.key);
            return .{ .err = try std.fmt.allocPrint(gpa, "the option name `{s}` is not a string", .{shown}) };
        }
        const k = item.key.string;
        if (k.len == 0 or k[0] == '-') {
            return .{ .err = try std.fmt.allocPrint(
                gpa,
                "the option `{s}`: write an option's name without its dashes",
                .{k},
            ) };
        }
        try named.append(arena, .{ .key = k, .val = item.value });
    }
    std.mem.sort(NamedOpt, named.items, {}, struct {
        fn lt(_: void, a: NamedOpt, b: NamedOpt) bool {
            return std.mem.order(u8, a.key, b.key) == .lt;
        }
    }.lt);

    var args: std.ArrayList([]u8) = .empty;
    errdefer {
        for (args.items) |a| gpa.free(a);
        args.deinit(gpa);
    }

    for (named.items) |item| {
        const k = item.key;
        const v = item.val;
        const cp_count = std.unicode.utf8CountCodepoints(k) catch k.len;
        const short = cp_count == 1;
        const opt = if (short)
            try std.fmt.allocPrint(arena, "-{s}", .{k})
        else
            try std.fmt.allocPrint(arena, "--{s}", .{k});

        if (std.mem.eql(u8, k, "amend") or std.mem.eql(u8, k, "try-amend")) {
            if (v == .seq) {
                for (v.seq) |x| {
                    const rendered = switch (try optionText(gpa, arena, k, x)) {
                        .ok => |s| s,
                        .err => |msg| {
                            for (args.items) |a| gpa.free(a);
                            args.deinit(gpa);
                            return .{ .err = msg };
                        },
                    };
                    try keepArg(gpa, &args, try std.fmt.allocPrint(gpa, "{s}={s}", .{ opt, rendered }));
                }
            } else {
                const rendered = switch (try optionText(gpa, arena, k, v)) {
                    .ok => |s| s,
                    .err => |msg| {
                        for (args.items) |a| gpa.free(a);
                        args.deinit(gpa);
                        return .{ .err = msg };
                    },
                };
                try keepArg(gpa, &args, try std.fmt.allocPrint(gpa, "{s}={s}", .{ opt, rendered }));
            }
            continue;
        }

        if (flagValue(v)) |b| {
            if (b) {
                try keepArg(gpa, &args, try gpa.dupe(u8, opt));
            } else if (short) {
                const msg = try std.fmt.allocPrint(
                    gpa,
                    "the option `{s}`: a one-letter option has no --disable- form",
                    .{k},
                );
                for (args.items) |a| gpa.free(a);
                args.deinit(gpa);
                args = .empty;
                return .{ .err = msg };
            } else {
                try keepArg(gpa, &args, try std.fmt.allocPrint(gpa, "--disable-{s}", .{k}));
            }
        } else if (short) {
            const msg = try std.fmt.allocPrint(
                gpa,
                "the option `{s}`: give a one-letter option that takes a value by its long name",
                .{k},
            );
            for (args.items) |a| gpa.free(a);
            args.deinit(gpa);
            args = .empty;
            return .{ .err = msg };
        } else {
            const val_str: []const u8 = if (v == .seq) blk: {
                var parts: std.ArrayList([]const u8) = .empty;
                for (v.seq) |x| {
                    const rendered = switch (try optionText(gpa, arena, k, x)) {
                        .ok => |s| s,
                        .err => |msg| {
                            for (args.items) |a| gpa.free(a);
                            args.deinit(gpa);
                            return .{ .err = msg };
                        },
                    };
                    try parts.append(arena, rendered);
                }
                break :blk try std.mem.join(arena, ",", parts.items);
            } else switch (try optionText(gpa, arena, k, v)) {
                .ok => |s| s,
                .err => |msg| {
                    for (args.items) |a| gpa.free(a);
                    args.deinit(gpa);
                    return .{ .err = msg };
                },
            };
            try keepArg(gpa, &args, try std.fmt.allocPrint(gpa, "{s}={s}", .{ opt, val_str }));
        }
    }

    return .{ .ok = try args.toOwnedSlice(gpa) };
}

fn keepArg(gpa: Allocator, args: *std.ArrayList([]u8), owned: []u8) Allocator.Error!void {
    args.append(gpa, owned) catch |e| {
        gpa.free(owned);
        return e;
    };
}

fn flagValue(v: YamlValue) ?bool {
    return switch (v) {
        .null => true,
        .bool => |b| b,
        .int => |n| if (n == 1) true else null,
        .float => |f| if (f == 1.0) true else null,
        else => null,
    };
}

const OptTextRes = union(enum) {
    ok: []const u8,
    err: []u8,
};

fn optionText(gpa: Allocator, arena: Allocator, k: []const u8, v: YamlValue) Allocator.Error!OptTextRes {
    return switch (v) {
        .string => |s| .{ .ok = s },
        .bool => |b| .{ .ok = if (b) "True" else "False" },
        .null => .{ .ok = "None" },
        .int => |n| .{ .ok = try std.fmt.allocPrint(arena, "{d}", .{n}) },
        .float => |f| .{ .ok = try pythonFloat(arena, f) },
        else => .{ .err = try std.fmt.allocPrint(
            gpa,
            "the option `{s}`: a value is text, a number, a boolean or a list of them",
            .{k},
        ) },
    };
}

/// Format a binary IEEE 754 `f64` identically to CPython's `str(float)`
/// (shortest round-trip decimal via Ryu with ties-to-even).
pub fn pythonFloat(gpa: Allocator, value: f64) Allocator.Error![]u8 {
    if (std.math.isNan(value)) return gpa.dupe(u8, "nan");
    if (std.math.isPositiveInf(value)) return gpa.dupe(u8, "inf");
    if (std.math.isNegativeInf(value)) return gpa.dupe(u8, "-inf");
    if (value == 0.0) {
        return gpa.dupe(u8, if (std.math.signbit(value)) "-0.0" else "0.0");
    }

    var buf: [64]u8 = undefined;
    const sci = std.fmt.bufPrint(&buf, "{e}", .{value}) catch unreachable;
    const e_at = std.mem.indexOfScalar(u8, sci, 'e').?;
    const exp = std.fmt.parseInt(i32, sci[e_at + 1 ..], 10) catch 0;
    const neg = sci[0] == '-';
    const mant = sci[@intFromBool(neg)..e_at];

    var digits: [32]u8 = undefined;
    var nd: usize = 0;
    for (mant) |c| {
        if (c != '.') {
            digits[nd] = c;
            nd += 1;
        }
    }
    while (nd > 1 and digits[nd - 1] == '0') : (nd -= 1) {}

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (neg) try out.append(gpa, '-');

    if (exp < -4 or exp >= 16) {
        try out.append(gpa, digits[0]);
        if (nd > 1) {
            try out.append(gpa, '.');
            try out.appendSlice(gpa, digits[1..nd]);
        }
        var exp_buf: [16]u8 = undefined;
        const es = std.fmt.bufPrint(&exp_buf, "e{c}{d:0>2}", .{
            @as(u8, if (exp < 0) '-' else '+'),
            @abs(exp),
        }) catch unreachable;
        try out.appendSlice(gpa, es);
    } else if (exp < 0) {
        try out.appendSlice(gpa, "0.");
        try out.appendNTimes(gpa, '0', @intCast(-exp - 1));
        try out.appendSlice(gpa, digits[0..nd]);
    } else {
        const decimal: usize = @intCast(exp + 1);
        if (nd <= decimal) {
            try out.appendSlice(gpa, digits[0..nd]);
            try out.appendNTimes(gpa, '0', decimal - nd);
            try out.appendSlice(gpa, ".0");
        } else {
            try out.appendSlice(gpa, digits[0..decimal]);
            try out.append(gpa, '.');
            try out.appendSlice(gpa, digits[decimal..nd]);
        }
    }
    return out.toOwnedSlice(gpa);
}

fn showValue(arena: Allocator, v: YamlValue) Allocator.Error![]const u8 {
    return switch (v) {
        .string => |s| s,
        .bool => |b| if (b) "true" else "false",
        .null => "null",
        .int => |n| std.fmt.allocPrint(arena, "{d}", .{n}),
        .float => |f| pythonFloat(arena, f),
        else => "?",
    };
}

// ============================================================================
// YAML 1.1 Serializer Helpers (for `eb-retry-list --node` generated easystacks)
// ============================================================================

/// Write a YAML double-quoted string safe for both PyYAML 1.1 and YAML 1.2.
pub fn writeYamlQuoted(out: *std.ArrayList(u8), gpa: Allocator, s: []const u8) Allocator.Error!void {
    try out.append(gpa, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F, 0x7F => {
                var buf: [4]u8 = undefined;
                const esc = std.fmt.bufPrint(&buf, "\\x{x:0>2}", .{c}) catch unreachable;
                try out.appendSlice(gpa, esc);
            },
            else => try out.append(gpa, c),
        }
    }
    try out.append(gpa, '"');
}

// ============================================================================
// Unit Tests
// ============================================================================

test "isEasystack matches .yml and .yaml case-insensitively and ignores dotfiles" {
    try std.testing.expect(isEasystack("stack.yml"));
    try std.testing.expect(isEasystack("/a/b/stack.YAML"));
    try std.testing.expect(!isEasystack(".yml"));
    try std.testing.expect(!isEasystack("build.list"));
    try std.testing.expect(!isEasystack("stack.yml.bak"));
}

test "parse handles easyconfig names, options sorting, YAML 1.1 booleans, and merge keys" {
    const gpa = std.testing.allocator;
    const text =
        \\defaults: &base
        \\  rebuild: yes
        \\  f: on
        \\easyconfigs:
        \\  - b-1.0
        \\  - a-1.0.eb:
        \\      options:
        \\        <<: *base
        \\        robot: off
        \\        try-amend:
        \\          - versionsuffix=-a
        \\          - toolchain=foss,2025a
        \\        parallel: 4
        \\        custom-list: [yes, 1]
        \\  - c-1.0.eb:
        \\
    ;
    const lines = switch (try parse(gpa, text)) {
        .ok => |l| l,
        .err => |e| {
            defer gpa.free(e);
            std.debug.print("unexpected error: {s}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
    defer list.freeLines(gpa, lines);

    try std.testing.expectEqual(@as(usize, 3), lines.len);
    try std.testing.expectEqualStrings("b-1.0.eb", lines[0].raw);
    try std.testing.expectEqualStrings(
        "a-1.0.eb --custom-list=True,1 -f --parallel=4 --rebuild --disable-robot --try-amend=versionsuffix=-a --try-amend=toolchain=foss,2025a",
        lines[1].raw,
    );
    try std.testing.expectEqualStrings("c-1.0.eb", lines[2].raw);
}

test "PyYAML text spellings stay strings instead of YAML 1.2 numbers" {
    const gpa = std.testing.allocator;
    const text =
        \\easyconfigs:
        \\  - x.eb:
        \\      options:
        \\        aa: 1e0
        \\        bb: +.5
        \\        cc: 0o20
        \\        dd: 1.0
        \\        ee: 0.5
        \\
    ;
    const lines = switch (try parse(gpa, text)) {
        .ok => |l| l,
        .err => |e| {
            defer gpa.free(e);
            std.debug.print("unexpected error: {s}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
    defer list.freeLines(gpa, lines);
    try std.testing.expectEqualStrings(
        "x.eb --aa=1e0 --bb=+.5 --cc=0o20 --dd --ee=0.5",
        lines[0].raw,
    );
}

test "duplicate key and syntax error locations match Rust diagnostics" {
    const gpa = std.testing.allocator;
    const dup_nested =
        "easyconfigs:\n  - First-1.0.eb:\n      options:\n        rebuild: true\n" ++
        "  - Second-2.0.eb:\n      options:\n        rebuild: true\n        rebuild: false\n";
    switch (try parseDiagnostic(gpa, dup_nested)) {
        .ok => |l| {
            list.freeLines(gpa, l);
            return error.TestUnexpectedResult;
        },
        .err => |d| {
            defer d.deinit(gpa);
            try std.testing.expectEqual(@as(?usize, 8), d.line);
            try std.testing.expectEqual(@as(?usize, 9), d.column);
            try std.testing.expectEqualStrings(
                "easyconfigs[1].Second-2.0.eb.options: duplicate entry with key \"rebuild\"",
                d.message,
            );
        },
    }

    const tab_err = "easyconfigs:\n\t- x.eb\n";
    switch (try parseDiagnostic(gpa, tab_err)) {
        .ok => |l| {
            list.freeLines(gpa, l);
            return error.TestUnexpectedResult;
        },
        .err => |d| {
            defer d.deinit(gpa);
            try std.testing.expectEqual(@as(?usize, 2), d.line);
            try std.testing.expectEqual(@as(?usize, 1), d.column);
        },
    }

    const unclosed = "easyconfigs:\n  - x.eb:\n      options:\n        rebuild: [\n";
    switch (try parseDiagnostic(gpa, unclosed)) {
        .ok => |l| {
            list.freeLines(gpa, l);
            return error.TestUnexpectedResult;
        },
        .err => |d| {
            defer d.deinit(gpa);
            try std.testing.expectEqual(@as(?usize, 5), d.line);
            try std.testing.expectEqual(@as(?usize, 1), d.column);
        },
    }
}

test "pythonFloat matches CPython str(float)" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { f: f64, want: []const u8 }{
        .{ .f = 0.0, .want = "0.0" },
        .{ .f = -0.0, .want = "-0.0" },
        .{ .f = 2.0, .want = "2.0" },
        .{ .f = 0.5, .want = "0.5" },
        .{ .f = 0.0001, .want = "0.0001" },
        .{ .f = 1.5e-5, .want = "1.5e-05" },
        .{ .f = 1e16, .want = "1e+16" },
        .{ .f = std.math.inf(f64), .want = "inf" },
        .{ .f = -std.math.inf(f64), .want = "-inf" },
        .{ .f = std.math.nan(f64), .want = "nan" },
    };
    for (cases) |c| {
        const got = try pythonFloat(gpa, c.f);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(c.want, got);
    }
}
