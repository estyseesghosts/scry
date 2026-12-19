//! Streaming JSON span tokenizer.
//!
//! One O(depth) pass over JSON bytes yields every structural token with its
//! exact byte span: object and array brackets, keys, values, commas and
//! colons. Nothing here allocates and nothing builds a tree. A `Tokenizer`
//! keeps only a cursor and the open-container stack, which is a fixed array
//! of `depth_max` entries, so a 500 MB minified document costs the same as a
//! small one.
//!
//! Container children are enumerated by resuming the scan at a span:
//! `nextChild` reads one member or element at a time from a cursor just
//! inside a container, and `skipValue` returns the end of any value without
//! materializing it.
//!
//! This file is std-only on purpose. It imports nothing from scry, so it can
//! be tested as its own root with `zig test src/formats/json_spans.zig`.

const std = @import("std");
const assert = std.debug.assert;

/// Maximum nesting depth, matching the plan's memory bound. The open-container
/// stack is a fixed array of this many entries, so scan memory is O(depth).
pub const depth_max = 256;

/// A half-open byte range, `[start, end)`.
///
/// Mirrors the byte fields of `Unit.Span`; the line fields live with the unit
/// model, which this std-only file cannot import.
pub const Span = struct {
    start: u64,
    end: u64,
};

/// What a token is.
pub const Kind = enum {
    object_start,
    object_end,
    array_start,
    array_end,
    key,
    string,
    number,
    boolean,
    null,
    comma,
    colon,
};

/// One structural token and the bytes it covers.
///
/// A bracket, comma or colon token spans exactly that one byte. A key or
/// string token spans the raw quoted string, escapes included. A number or
/// literal token spans the value text.
pub const Token = struct {
    kind: Kind,
    span: Span,
};

/// Why scanning failed.
pub const ScanError = error{
    /// The input ended in the middle of a token or document.
    UnexpectedEnd,
    /// A byte cannot appear where it was found, including a closer that does
    /// not match the open container.
    UnexpectedByte,
    /// A container opened beyond `depth_max`.
    DepthExceeded,
    /// A string escape, surrogate pair or raw control byte is invalid.
    InvalidString,
    /// A number does not follow the JSON number grammar.
    InvalidNumber,
    /// A `true`, `false` or `null` literal is misspelled.
    InvalidLiteral,
};

/// Where scanning failed.
///
/// `offset` is always filled on failure. `line` and `column` stay 0 until the
/// caller asks for them with `locate`, because computing them costs a second
/// scan over the prefix of the document.
pub const Diagnostics = struct {
    offset: u64 = 0,
    line: u32 = 0,
    column: u32 = 0,

    /// Fills `line` and `column` (both 1-based, column counted in bytes)
    /// from `offset`. Offsets past the end of `text` clamp to the end.
    pub fn locate(self: *Diagnostics, text: []const u8) void {
        const end = @min(self.offset, @as(u64, text.len));
        var line: u64 = 1;
        var column: u64 = 1;
        var i: u64 = 0;
        while (i < end) : (i += 1) {
            if (text[@intCast(i)] == '\n') {
                line += 1;
                column = 1;
            } else {
                column += 1;
            }
        }
        self.line = @intCast(@min(line, std.math.maxInt(u32)));
        self.column = @intCast(@min(column, std.math.maxInt(u32)));
    }
};

/// One child of a container, as found by `nextChild`.
pub const ChildSpan = struct {
    /// The raw key string span for an object member, null in an array.
    key: ?Span,
    /// The child value's byte span. Its `end` is the child's end offset.
    value: Span,
};

/// The kinds of container on the open stack.
const Container = enum { object, array };

/// What the scanner expects at the cursor.
const Expect = enum {
    /// A value is required (root, object value, array element after a comma).
    value,
    /// A value or the array's `]` (just after `[`).
    value_or_end,
    /// A key is required (after a comma in an object).
    key,
    /// A key or the object's `}` (just after `{`).
    key_or_end,
    /// The colon after a key.
    colon,
    /// A comma or the matching closer after a value.
    comma_or_end,
    /// The root value is complete.
    done,
};

/// A streaming tokenizer over one JSON document.
///
/// The tokenizer borrows `text`, never allocates, and keeps O(depth) state.
/// It is single-pass and not thread-safe.
pub const Tokenizer = struct {
    /// The document being scanned, borrowed from the caller.
    text: []const u8,
    /// Offset of the next unscanned byte.
    index: u64 = 0,
    /// Number of open containers.
    depth: u32 = 0,
    /// What the scanner expects at `index`.
    expect: Expect = .value,
    // Only entries below `depth` are read, and each is written on push.
    stack: [depth_max]Container = undefined,

    /// Starts a scan at the beginning of `text`.
    ///
    /// The tokenizer borrows `text`, which must outlive it.
    pub fn init(text: []const u8) Tokenizer {
        return .{ .text = text };
    }

    /// Returns the next structural token, or null at the end of the document.
    ///
    /// Empty or whitespace-only input yields no tokens. On failure returns a
    /// `ScanError` and, if `diagnostics` is not null, stores the failing byte
    /// offset in it.
    pub fn next(self: *Tokenizer, diagnostics: ?*Diagnostics) ScanError!?Token {
        self.skipWhitespace();
        if (self.at(self.index) == null) {
            if (self.expect == .done) return null;
            // Depth 0 with a value still expected means nothing was scanned:
            // an empty document has no tokens rather than an error.
            if (self.expect == .value and self.depth == 0) return null;
            return fail(diagnostics, self.index, error.UnexpectedEnd);
        }
        const byte = self.at(self.index).?;
        const start = self.index;
        switch (self.expect) {
            .done => return fail(diagnostics, start, error.UnexpectedByte),
            .key_or_end, .key => {
                if (byte == '}') {
                    // After a comma a closer would be a trailing comma.
                    if (self.expect == .key) return fail(diagnostics, start, error.UnexpectedByte);
                    return self.closeContainer(.object, .object_end);
                }
                if (byte != '"') return fail(diagnostics, start, error.UnexpectedByte);
                const span = try self.parseString(diagnostics);
                self.expect = .colon;
                return .{ .kind = .key, .span = span };
            },
            .colon => {
                if (byte != ':') return fail(diagnostics, start, error.UnexpectedByte);
                self.index += 1;
                self.expect = .value;
                return .{ .kind = .colon, .span = .{ .start = start, .end = self.index } };
            },
            .value_or_end, .value => {
                if (byte == ']' and self.expect == .value_or_end) {
                    return self.closeContainer(.array, .array_end);
                }
                return try self.scanValue(diagnostics);
            },
            .comma_or_end => {
                switch (byte) {
                    ',' => {
                        self.index += 1;
                        self.expect = if (self.top() == .object) .key else .value;
                        return .{
                            .kind = .comma,
                            .span = .{ .start = start, .end = self.index },
                        };
                    },
                    '}', ']' => {
                        const container: Container = if (byte == '}') .object else .array;
                        if (self.top() != container) {
                            return fail(diagnostics, start, error.UnexpectedByte);
                        }
                        const kind: Kind = if (container == .object) .object_end else .array_end;
                        return self.closeContainer(container, kind);
                    },
                    else => return fail(diagnostics, start, error.UnexpectedByte),
                }
            },
        }
    }

    /// Returns the byte at `offset`, or null past the end of the document.
    fn at(self: *const Tokenizer, offset: u64) ?u8 {
        if (offset >= self.text.len) return null;
        return self.text[@intCast(offset)];
    }

    /// Advances the cursor over JSON whitespace.
    fn skipWhitespace(self: *Tokenizer) void {
        while (self.at(self.index)) |byte| {
            if (!isWhitespace(byte)) return;
            self.index += 1;
        }
    }

    /// Scans one value at the cursor and returns its token.
    fn scanValue(self: *Tokenizer, diagnostics: ?*Diagnostics) ScanError!Token {
        const start = self.index;
        const byte = self.at(start) orelse return fail(diagnostics, start, error.UnexpectedEnd);
        switch (byte) {
            '{' => {
                try self.push(.object, diagnostics);
                self.index += 1;
                self.expect = .key_or_end;
                return .{
                    .kind = .object_start,
                    .span = .{ .start = start, .end = self.index },
                };
            },
            '[' => {
                try self.push(.array, diagnostics);
                self.index += 1;
                self.expect = .value_or_end;
                return .{
                    .kind = .array_start,
                    .span = .{ .start = start, .end = self.index },
                };
            },
            '"' => {
                const span = try self.parseString(diagnostics);
                self.expect = self.afterValue();
                return .{ .kind = .string, .span = span };
            },
            't' => {
                try self.parseLiteral(diagnostics, "true");
                self.expect = self.afterValue();
                return .{ .kind = .boolean, .span = .{ .start = start, .end = self.index } };
            },
            'f' => {
                try self.parseLiteral(diagnostics, "false");
                self.expect = self.afterValue();
                return .{ .kind = .boolean, .span = .{ .start = start, .end = self.index } };
            },
            'n' => {
                try self.parseLiteral(diagnostics, "null");
                self.expect = self.afterValue();
                return .{ .kind = .null, .span = .{ .start = start, .end = self.index } };
            },
            '-', '0'...'9' => {
                const span = try self.parseNumber(diagnostics);
                self.expect = self.afterValue();
                return .{ .kind = .number, .span = span };
            },
            else => return fail(diagnostics, start, error.UnexpectedByte),
        }
    }

    /// The expectation after a complete value: the root is done, and a value
    /// inside a container is followed by a comma or its closer.
    fn afterValue(self: *const Tokenizer) Expect {
        return if (self.depth == 0) .done else .comma_or_end;
    }

    /// Opens a container, enforcing `depth_max`.
    fn push(self: *Tokenizer, container: Container, diagnostics: ?*Diagnostics) ScanError!void {
        if (self.depth >= depth_max) {
            return fail(diagnostics, self.index, error.DepthExceeded);
        }
        self.stack[@intCast(self.depth)] = container;
        self.depth += 1;
    }

    /// Returns the innermost open container. Asserts one is open.
    fn top(self: *const Tokenizer) Container {
        assert(self.depth > 0);
        return self.stack[@intCast(self.depth - 1)];
    }

    /// Consumes the matching closer and returns its token.
    fn closeContainer(self: *Tokenizer, container: Container, kind: Kind) Token {
        assert(self.depth > 0);
        assert(self.top() == container);
        self.index += 1;
        self.depth -= 1;
        self.expect = if (self.depth == 0) .done else .comma_or_end;
        return .{ .kind = kind, .span = .{ .start = self.index - 1, .end = self.index } };
    }

    /// Scans a quoted string at the cursor and returns its raw span.
    ///
    /// Escapes are decoded only to validate them, including `\u` surrogate
    /// pairs; the returned span still covers the original bytes. Raw bytes
    /// are not checked for UTF-8 validity, which belongs to the source
    /// boundary.
    fn parseString(self: *Tokenizer, diagnostics: ?*Diagnostics) ScanError!Span {
        const start = self.index;
        assert(self.at(start) == '"');
        self.index += 1;
        while (true) {
            const rest = self.text[@intCast(self.index)..];
            // Jump over the plain run to the next byte that needs attention:
            // the closing quote, an escape's backslash, or a raw control
            // byte, which JSON forbids unescaped.
            self.index += indexOfStringStop(rest) orelse rest.len;
            const byte = self.at(self.index) orelse {
                return fail(diagnostics, self.index, error.UnexpectedEnd);
            };
            switch (byte) {
                '"' => {
                    self.index += 1;
                    return .{ .start = start, .end = self.index };
                },
                '\\' => try self.parseEscape(diagnostics),
                // The scan stops at nothing else, so this is a control byte.
                else => return fail(diagnostics, self.index, error.InvalidString),
            }
        }
    }

    /// Validates one escape sequence at the cursor's backslash and advances.
    fn parseEscape(self: *Tokenizer, diagnostics: ?*Diagnostics) ScanError!void {
        assert(self.at(self.index) == '\\');
        const escape = self.at(self.index + 1) orelse {
            return fail(diagnostics, self.index + 1, error.UnexpectedEnd);
        };
        switch (escape) {
            '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => self.index += 2,
            'u' => try self.parseUnicodeEscape(diagnostics),
            else => return fail(diagnostics, self.index + 1, error.InvalidString),
        }
    }

    /// Validates a `\uXXXX` escape, pairing surrogates, and advances past it.
    fn parseUnicodeEscape(self: *Tokenizer, diagnostics: ?*Diagnostics) ScanError!void {
        assert(self.at(self.index) == '\\');
        assert(self.at(self.index + 1) == 'u');
        const code = try self.hex4(self.index + 2, diagnostics);
        var after = self.index + 6;
        if (code >= 0xd800 and code <= 0xdbff) {
            // A high surrogate must be followed by a low one.
            if (self.at(after) != '\\' or self.at(after + 1) != 'u') {
                return fail(diagnostics, after, error.InvalidString);
            }
            const low = try self.hex4(after + 2, diagnostics);
            if (low < 0xdc00 or low > 0xdfff) {
                return fail(diagnostics, after + 2, error.InvalidString);
            }
            after += 6;
        } else if (code >= 0xdc00 and code <= 0xdfff) {
            // A lone low surrogate has no meaning.
            return fail(diagnostics, self.index + 2, error.InvalidString);
        }
        self.index = after;
    }

    /// Reads four hex digits at `offset` as a UTF-16 code unit.
    fn hex4(self: *const Tokenizer, offset: u64, diagnostics: ?*Diagnostics) ScanError!u16 {
        var value: u16 = 0;
        var i: u64 = 0;
        while (i < 4) : (i += 1) {
            const byte = self.at(offset + i) orelse {
                return fail(diagnostics, offset + i, error.UnexpectedEnd);
            };
            const digit: u16 = switch (byte) {
                '0'...'9' => byte - '0',
                'a'...'f' => byte - 'a' + 10,
                'A'...'F' => byte - 'A' + 10,
                else => return fail(diagnostics, offset + i, error.InvalidString),
            };
            value = value * 16 + digit;
        }
        return value;
    }

    /// Matches one of the three JSON literals and advances past it.
    fn parseLiteral(
        self: *Tokenizer,
        diagnostics: ?*Diagnostics,
        literal: []const u8,
    ) ScanError!void {
        for (literal, 0..) |expected, offset| {
            const position = self.index + offset;
            const actual = self.at(position) orelse {
                return fail(diagnostics, position, error.UnexpectedEnd);
            };
            if (actual != expected) {
                return fail(diagnostics, position, error.InvalidLiteral);
            }
        }
        self.index += literal.len;
    }

    /// Scans a JSON number at the cursor and returns its span.
    fn parseNumber(self: *Tokenizer, diagnostics: ?*Diagnostics) ScanError!Span {
        const start = self.index;
        var i = self.index;
        if (self.at(i) == '-') i += 1;
        const first = self.at(i) orelse return fail(diagnostics, i, error.UnexpectedEnd);
        if (first == '0') {
            i += 1;
            // A leading zero may not be followed by another digit.
            if (isDigit(self.at(i))) return fail(diagnostics, i, error.InvalidNumber);
        } else if (first >= '1' and first <= '9') {
            i += 1;
            while (isDigit(self.at(i))) i += 1;
        } else {
            return fail(diagnostics, i, error.InvalidNumber);
        }
        if (self.at(i) == '.') {
            i += 1;
            if (!isDigit(self.at(i))) return self.digitError(i, diagnostics);
            while (isDigit(self.at(i))) i += 1;
        }
        if (self.at(i) == 'e' or self.at(i) == 'E') {
            i += 1;
            if (self.at(i) == '+' or self.at(i) == '-') i += 1;
            if (!isDigit(self.at(i))) return self.digitError(i, diagnostics);
            while (isDigit(self.at(i))) i += 1;
        }
        self.index = i;
        return .{ .start = start, .end = i };
    }

    /// Classifies a missing digit: end of input is truncation, anything else
    /// is a malformed number.
    fn digitError(self: *const Tokenizer, offset: u64, diagnostics: ?*Diagnostics) ScanError {
        if (self.at(offset) == null) return fail(diagnostics, offset, error.UnexpectedEnd);
        return fail(diagnostics, offset, error.InvalidNumber);
    }
};

/// Returns the next child of the container the cursor sits inside and
/// advances `cursor` past that child's value.
///
/// The caller positions `cursor` just after a container's opening `{` or `[`
/// (whitespace between the opener and the cursor is fine) and calls this
/// repeatedly. For an object member the returned `key` is the raw key string
/// span and `value` starts after the colon; for an array element `key` is
/// null. It returns null at the container's closer, leaving `cursor` just
/// past it, so the container's end is `cursor` at that point.
///
/// A string followed by a colon is a key and anything else is a value, which
/// is unambiguous in valid JSON and needs no opener lookup. The helper is
/// single-pass: it skips a comma between children and rejects a missing one,
/// but it validates only the part it reads; `Tokenizer` validates the whole
/// document. On failure it returns a `ScanError` and fills `diagnostics`.
pub fn nextChild(text: []const u8, cursor: *u64, diagnostics: ?*Diagnostics) ScanError!?ChildSpan {
    var tokenizer = Tokenizer.init(text);
    tokenizer.index = cursor.*;
    tokenizer.skipWhitespace();

    // The closer ends the enumeration; check it before any comma so an
    // empty container and the last child both land here.
    if (tokenizer.at(tokenizer.index) == '}' or tokenizer.at(tokenizer.index) == ']') {
        cursor.* = tokenizer.index + 1;
        return null;
    }

    // Every child but the first is preceded by a comma. The nearest
    // non-whitespace byte before the cursor tells them apart without
    // rescanning the container.
    if (!isFirstChild(text, cursor.*)) {
        if (tokenizer.at(tokenizer.index) != ',') {
            return fail(diagnostics, tokenizer.index, error.UnexpectedByte);
        }
        tokenizer.index += 1;
        tokenizer.skipWhitespace();
    }

    var key: ?Span = null;
    if (tokenizer.at(tokenizer.index) == '"') {
        const string = try tokenizer.parseString(diagnostics);
        tokenizer.skipWhitespace();
        // A colon after the string makes it an object key; otherwise the
        // string is the child value itself.
        if (tokenizer.at(tokenizer.index) == ':') {
            key = string;
            tokenizer.index += 1;
            tokenizer.skipWhitespace();
        } else {
            cursor.* = string.end;
            return .{ .key = null, .value = string };
        }
    }

    const value_start = tokenizer.index;
    const value_end = try skipValue(text, value_start, diagnostics);
    cursor.* = value_end;
    return .{ .key = key, .value = .{ .start = value_start, .end = value_end } };
}

/// Returns the end offset (exclusive) of the JSON value starting at `start`.
///
/// Leading whitespace is skipped. The value is scanned with the same
/// depth-bounded tokenizer, so nested containers cost O(depth) and stop at
/// `depth_max`. On failure it returns a `ScanError` and fills `diagnostics`;
/// an offset with no value at all is `error.UnexpectedEnd`.
pub fn skipValue(text: []const u8, start: u64, diagnostics: ?*Diagnostics) ScanError!u64 {
    var tokenizer = Tokenizer.init(text);
    tokenizer.index = start;
    while (true) {
        const token = try tokenizer.next(diagnostics);
        if (token == null) return fail(diagnostics, tokenizer.index, error.UnexpectedEnd);
        if (tokenizer.expect == .done) return tokenizer.index;
    }
}

/// Classifies the value in `span` by its first non-whitespace byte.
///
/// Returns "object", "array", "string", "number", "boolean" or "null", or
/// null when the span is empty or starts with something else. This is a
/// cheap guess for dispatch; `Tokenizer` is what actually validates.
pub fn typeOf(text: []const u8, span: Span) ?[]const u8 {
    var i = span.start;
    while (i < span.end) : (i += 1) {
        if (i >= text.len) return null;
        switch (text[@intCast(i)]) {
            ' ', '\t', '\n', '\r' => continue,
            '{' => return "object",
            '[' => return "array",
            '"' => return "string",
            '-', '0'...'9' => return "number",
            't', 'f' => return "boolean",
            'n' => return "null",
            else => return null,
        }
    }
    return null;
}

/// Records the failing offset in `diagnostics`, when given, and returns `err`.
fn fail(diagnostics: ?*Diagnostics, offset: u64, err: ScanError) ScanError {
    if (diagnostics) |d| d.* = .{ .offset = offset };
    return err;
}

/// Returns whether `byte` is JSON whitespace.
fn isWhitespace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
}

/// Returns whether `byte` holds an ASCII digit, treating null as false.
fn isDigit(byte: ?u8) bool {
    const value = byte orelse return false;
    return value >= '0' and value <= '9';
}

/// Returns the offset of the first byte that ends a plain run inside a JSON
/// string: the closing quote, an escape's backslash, or a raw control byte
/// (below 0x20), which JSON forbids unescaped. Returns null if there is none.
///
/// Scans one machine word at a time. A zero byte is found with the classic
/// `haszero` mask, and a byte below 0x20 with the `hasless` one: subtracting
/// 0x20 borrows into a byte's high bit exactly when it was below 0x20 and had
/// that bit clear. A word that trips any mask is rescanned byte by byte for
/// the exact offset, so the masks only have to be exact about which word.
fn indexOfStringStop(bytes: []const u8) ?usize {
    const word_len = @sizeOf(usize);
    const ones = std.math.maxInt(usize) / 255;
    const high = ones * 128;
    var offset: usize = 0;
    while (offset + word_len <= bytes.len) : (offset += word_len) {
        const word = std.mem.readInt(usize, bytes[offset..][0..word_len], .little);
        const control = (word -% ones * 0x20) & ~word & high;
        const quote = zeroBytes(word ^ ones * 0x22);
        const backslash = zeroBytes(word ^ ones * 0x5c);
        if (control | quote | backslash != 0) break;
    }
    while (offset < bytes.len) : (offset += 1) {
        const byte = bytes[offset];
        if (byte == '"' or byte == '\\' or byte < 0x20) return offset;
    }
    return null;
}

/// Returns a word mask with the high bit of every zero byte of `word` set.
fn zeroBytes(word: usize) usize {
    const ones = std.math.maxInt(usize) / 255;
    return (word -% ones) & ~word & ones * 128;
}

/// Returns whether the cursor is at a container's first child, judged by
/// whether the nearest significant byte before it is an opener.
fn isFirstChild(text: []const u8, cursor: u64) bool {
    var probe = cursor;
    while (probe > 0) {
        probe -= 1;
        if (isWhitespace(text[@intCast(probe)])) continue;
        return text[@intCast(probe)] == '{' or text[@intCast(probe)] == '[';
    }
    return false;
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

fn expectSpan(expected: Span, actual: Span) !void {
    try expectEqual(expected.start, actual.start);
    try expectEqual(expected.end, actual.end);
}

fn spanText(text: []const u8, span: Span) []const u8 {
    return text[@intCast(span.start)..@intCast(span.end)];
}

fn tokenText(text: []const u8, token: Token) []const u8 {
    return spanText(text, token.span);
}

fn drain(tokenizer: *Tokenizer) ScanError!void {
    while (try tokenizer.next(null)) |_| {}
}

fn drainText(text: []const u8) ScanError!void {
    var tokenizer = Tokenizer.init(text);
    return drain(&tokenizer);
}

fn drainWith(tokenizer: *Tokenizer, diagnostics: ?*Diagnostics) ScanError!void {
    while (try tokenizer.next(diagnostics)) |_| {}
}

fn expectScanError(result: ScanError!void) !void {
    if (result) |_| return error.TestUnexpectedResult else |_| {}
}

/// Tokenizes `text` and checks the stream invariants: spans are ordered and
/// non-overlapping, and every non-whitespace byte is covered exactly once.
/// Returns the tokens, owned by the caller.
fn checkTokenStream(gpa: std.mem.Allocator, text: []const u8) ![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    errdefer tokens.deinit(gpa);
    var tokenizer = Tokenizer.init(text);
    while (try tokenizer.next(null)) |token| try tokens.append(gpa, token);

    const covered = try gpa.alloc(bool, text.len);
    defer gpa.free(covered);
    @memset(covered, false);

    var previous_end: u64 = 0;
    for (tokens.items) |token| {
        try expect(token.span.start >= previous_end);
        try expect(token.span.end > token.span.start);
        try expect(token.span.end <= text.len);
        previous_end = token.span.end;
        var offset = token.span.start;
        while (offset < token.span.end) : (offset += 1) {
            const index: usize = @intCast(offset);
            try expect(!covered[index]);
            covered[index] = true;
        }
    }
    for (text, 0..) |byte, index| {
        if (isWhitespace(byte)) continue;
        try expect(covered[index]);
    }
    return tokens.toOwnedSlice(gpa);
}

/// Checks that container openers and closers balance.
fn checkNesting(tokens: []const Token) !void {
    var depth: i64 = 0;
    for (tokens) |token| {
        switch (token.kind) {
            .object_start, .array_start => depth += 1,
            .object_end, .array_end => {
                depth -= 1;
                try expect(depth >= 0);
            },
            else => {},
        }
    }
    try expectEqual(@as(i64, 0), depth);
}

/// Returns the index of the token that closes the container opened at
/// `start`.
fn findClose(tokens: []const Token, start: usize) !usize {
    var depth: u32 = 0;
    var i = start;
    while (i < tokens.len) : (i += 1) {
        switch (tokens[i].kind) {
            .object_start, .array_start => depth += 1,
            .object_end, .array_end => {
                if (depth == 0) return error.TestUnexpectedResult;
                depth -= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
    }
    return error.TestUnexpectedResult;
}

/// For every container in `tokens`, enumerates its children with `nextChild`
/// and checks they match the direct children read off the token stream.
fn checkChildren(gpa: std.mem.Allocator, text: []const u8, tokens: []const Token) !void {
    for (tokens, 0..) |token, token_index| {
        if (token.kind != .object_start and token.kind != .array_start) continue;

        var expected: std.ArrayList(ChildSpan) = .empty;
        defer expected.deinit(gpa);
        var depth: u32 = 0;
        var pending_key: ?Span = null;
        var i = token_index + 1;
        while (i < tokens.len) : (i += 1) {
            const current = tokens[i];
            switch (current.kind) {
                .object_start, .array_start => {
                    if (depth == 0) {
                        const close = try findClose(tokens, i);
                        try expected.append(gpa, .{
                            .key = pending_key,
                            .value = .{
                                .start = current.span.start,
                                .end = tokens[close].span.end,
                            },
                        });
                        pending_key = null;
                        i = close;
                        continue;
                    }
                    depth += 1;
                },
                .object_end, .array_end => {
                    if (depth == 0) break;
                    depth -= 1;
                },
                .key => pending_key = current.span,
                .string, .number, .boolean, .null => {
                    if (depth == 0) {
                        try expected.append(gpa, .{ .key = pending_key, .value = current.span });
                        pending_key = null;
                    }
                },
                .comma, .colon => {},
            }
        }

        var cursor: u64 = token.span.start + 1;
        var index: usize = 0;
        while (try nextChild(text, &cursor, null)) |child| {
            try expect(index < expected.items.len);
            const want = expected.items[index];
            if (want.key) |key| {
                const got_key = child.key orelse return error.TestUnexpectedResult;
                try expectSpan(key, got_key);
            } else {
                try expect(child.key == null);
            }
            try expectSpan(want.value, child.value);
            index += 1;
        }
        try expectEqual(expected.items.len, index);
        const close = try findClose(tokens, token_index);
        try expectEqual(tokens[close].span.end, cursor);
    }
}

/// Builds random valid JSON into `out`.
const Generator = struct {
    random: std.Random,
    gpa: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,

    fn value(self: *Generator, depth: u32) std.mem.Allocator.Error!void {
        // Containers stop at depth 3 so generation always terminates.
        const choices: u8 = if (depth >= 3) 6 else 8;
        switch (self.random.uintLessThan(u8, choices)) {
            0 => try self.object(depth),
            1 => try self.array(depth),
            2 => try self.string(),
            3 => try self.number(),
            4 => try self.out.appendSlice(self.gpa, "true"),
            5 => try self.out.appendSlice(self.gpa, "false"),
            6 => try self.out.appendSlice(self.gpa, "null"),
            else => try self.array(depth),
        }
    }

    fn object(self: *Generator, depth: u32) std.mem.Allocator.Error!void {
        try self.out.append(self.gpa, '{');
        const count = self.random.uintLessThan(u8, 4);
        for (0..count) |i| {
            if (i > 0) try self.out.append(self.gpa, ',');
            try self.whitespace();
            try self.string();
            try self.whitespace();
            try self.out.append(self.gpa, ':');
            try self.whitespace();
            try self.value(depth + 1);
            try self.whitespace();
        }
        try self.out.append(self.gpa, '}');
    }

    fn array(self: *Generator, depth: u32) std.mem.Allocator.Error!void {
        try self.out.append(self.gpa, '[');
        const count = self.random.uintLessThan(u8, 4);
        for (0..count) |i| {
            if (i > 0) try self.out.append(self.gpa, ',');
            try self.whitespace();
            try self.value(depth + 1);
            try self.whitespace();
        }
        try self.out.append(self.gpa, ']');
    }

    fn string(self: *Generator) std.mem.Allocator.Error!void {
        const samples = [_][]const u8{
            "\"\"",
            "\"plain\"",
            "\"quote\\\"slash\\\\\"",
            "\"\\u00e9\"",
            "\"\\ud83d\\ude00\"",
            "\"tab\\tnewline\\n\"",
            "\"snowman \\u2603\"",
        };
        try self.out.appendSlice(self.gpa, samples[self.random.uintLessThan(usize, samples.len)]);
    }

    fn number(self: *Generator) std.mem.Allocator.Error!void {
        const samples = [_][]const u8{
            "0",    "-0.5",    "42",   "-17", "3.14159",
            "1e10", "-2.5E-3", "1E+2",
        };
        try self.out.appendSlice(self.gpa, samples[self.random.uintLessThan(usize, samples.len)]);
    }

    fn whitespace(self: *Generator) std.mem.Allocator.Error!void {
        const samples = " \t\n\r";
        var count = self.random.uintLessThan(u8, 3);
        while (count > 0) : (count -= 1) {
            try self.out.append(self.gpa, samples[self.random.uintLessThan(usize, samples.len)]);
        }
    }
};

test "minified document yields every structural token" {
    const text = "{\"a\":1,\"b\":[true,null],\"c\":{}}";
    const expected = [_]struct { kind: Kind, raw: []const u8 }{
        .{ .kind = .object_start, .raw = "{" },
        .{ .kind = .key, .raw = "\"a\"" },
        .{ .kind = .colon, .raw = ":" },
        .{ .kind = .number, .raw = "1" },
        .{ .kind = .comma, .raw = "," },
        .{ .kind = .key, .raw = "\"b\"" },
        .{ .kind = .colon, .raw = ":" },
        .{ .kind = .array_start, .raw = "[" },
        .{ .kind = .boolean, .raw = "true" },
        .{ .kind = .comma, .raw = "," },
        .{ .kind = .null, .raw = "null" },
        .{ .kind = .array_end, .raw = "]" },
        .{ .kind = .comma, .raw = "," },
        .{ .kind = .key, .raw = "\"c\"" },
        .{ .kind = .colon, .raw = ":" },
        .{ .kind = .object_start, .raw = "{" },
        .{ .kind = .object_end, .raw = "}" },
        .{ .kind = .object_end, .raw = "}" },
    };
    var tokenizer = Tokenizer.init(text);
    for (expected) |want| {
        const token = (try tokenizer.next(null)) orelse return error.TestUnexpectedResult;
        try expectEqual(want.kind, token.kind);
        try expectEqualStrings(want.raw, tokenText(text, token));
    }
    try expect((try tokenizer.next(null)) == null);
}

test "pretty document keeps exact spans" {
    const text = "{\n  \"name\": \"scry\",\n  \"items\": [\n    1,\n    2\n  ]\n}";
    const gpa = std.testing.allocator;
    const tokens = try checkTokenStream(gpa, text);
    defer gpa.free(tokens);

    try expectSpan(.{ .start = 0, .end = 1 }, tokens[0].span);
    try expectEqual(Kind.key, tokens[1].kind);
    try expectEqualStrings("\"name\"", tokenText(text, tokens[1]));
    try expectEqual(Kind.string, tokens[3].kind);
    try expectEqualStrings("\"scry\"", tokenText(text, tokens[3]));
}

test "strings validate escapes and surrogate pairs" {
    const text = "[\"a\\\"b\\\\c\\/d\\b\\f\\n\\r\\t\",\"\\u00e9\\ud83d\\ude00\"]";
    const expected = [_][]const u8{
        "\"a\\\"b\\\\c\\/d\\b\\f\\n\\r\\t\"",
        "\"\\u00e9\\ud83d\\ude00\"",
    };
    var tokenizer = Tokenizer.init(text);
    var index: usize = 0;
    while (try tokenizer.next(null)) |token| {
        if (token.kind != .string) continue;
        try expectEqualStrings(expected[index], tokenText(text, token));
        index += 1;
    }
    try expectEqual(expected.len, index);
}

test "invalid strings are rejected" {
    const invalid = [_][]const u8{
        "\"\\ud83d\"", // High surrogate alone.
        "\"\\ude00\"", // Low surrogate alone.
        "\"\\ud83d\\u0041\"", // High surrogate without a low one.
        "\"\\u12g4\"", // Non-hex digit.
        "\"\\q\"", // Unknown escape.
        "\"a\nb\"", // Raw control byte.
    };
    for (invalid) |text| try expectError(error.InvalidString, drainText(text));
    try expectError(error.UnexpectedEnd, drainText("\"\\u12"));
}

test "long plain string round-trips" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.append(gpa, '"');
    try text.appendNTimes(gpa, 'a', 4096);
    try text.append(gpa, '"');
    var tokenizer = Tokenizer.init(text.items);
    const token = (try tokenizer.next(null)) orelse return error.TestUnexpectedResult;
    try expectEqual(Kind.string, token.kind);
    try expectEqualStrings(text.items, tokenText(text.items, token));
}

test "escapes interrupt long runs and still parse" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.append(gpa, '"');
    try text.appendNTimes(gpa, 'a', 200);
    try text.appendSlice(gpa, "\\\"");
    try text.appendNTimes(gpa, 'b', 200);
    try text.appendSlice(gpa, "\\\\");
    try text.appendNTimes(gpa, 'c', 200);
    try text.appendSlice(gpa, "\\n");
    try text.appendNTimes(gpa, 'd', 200);
    try text.appendSlice(gpa, "\\ud83d\\ude00");
    try text.appendNTimes(gpa, 'e', 200);
    try text.append(gpa, '"');
    var tokenizer = Tokenizer.init(text.items);
    const token = (try tokenizer.next(null)) orelse return error.TestUnexpectedResult;
    try expectEqual(Kind.string, token.kind);
    try expectEqualStrings(text.items, tokenText(text.items, token));
}

test "raw control byte in a skipped run is rejected" {
    const gpa = std.testing.allocator;
    const prefixes = [_]usize{ 0, 7, 8, 9, 63, 64, 100 };
    for (prefixes) |prefix| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        try text.append(gpa, '"');
        try text.appendNTimes(gpa, 'a', prefix);
        try text.append(gpa, 0x01);
        try text.appendNTimes(gpa, 'a', 20);
        try text.append(gpa, '"');
        var diagnostics: Diagnostics = .{};
        var tokenizer = Tokenizer.init(text.items);
        try expectError(error.InvalidString, tokenizer.next(&diagnostics));
        try expectEqual(@as(u64, prefix + 1), diagnostics.offset);
    }
}

test "unterminated long string is rejected" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.append(gpa, '"');
    try text.appendNTimes(gpa, 'a', 4096);
    try expectError(error.UnexpectedEnd, drainText(text.items));
}

test "numbers with signs, fractions and exponents" {
    const text = "[0,-1,3.14,-2.5e10,1E+3,1e-3]";
    const expected = [_][]const u8{ "0", "-1", "3.14", "-2.5e10", "1E+3", "1e-3" };
    var tokenizer = Tokenizer.init(text);
    var index: usize = 0;
    while (try tokenizer.next(null)) |token| {
        if (token.kind != .number) continue;
        try expectEqualStrings(expected[index], tokenText(text, token));
        index += 1;
    }
    try expectEqual(expected.len, index);
}

test "malformed numbers are rejected" {
    const malformed = [_][]const u8{
        "01", "+1", ".5", "1.", "1e", "-", "1e+", "1..2", "0x1",
    };
    for (malformed) |text| try expectScanError(drainText(text));
}

test "nested empty containers" {
    const text = "[{},[]]";
    const expected = [_]Kind{
        .array_start, .object_start, .object_end, .comma,
        .array_start, .array_end,    .array_end,
    };
    var tokenizer = Tokenizer.init(text);
    for (expected) |kind| {
        const token = (try tokenizer.next(null)) orelse return error.TestUnexpectedResult;
        try expectEqual(kind, token.kind);
    }
    try expect((try tokenizer.next(null)) == null);

    var cursor: u64 = 1;
    const first = (try nextChild(text, &cursor, null)) orelse return error.TestUnexpectedResult;
    try expect(first.key == null);
    try expectSpan(.{ .start = 1, .end = 3 }, first.value);
    const second = (try nextChild(text, &cursor, null)) orelse return error.TestUnexpectedResult;
    try expectSpan(.{ .start = 4, .end = 6 }, second.value);
    try expect((try nextChild(text, &cursor, null)) == null);
    try expectEqual(@as(u64, text.len), cursor);
}

test "depth is capped at 256" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.appendNTimes(gpa, '[', depth_max);
    try text.appendNTimes(gpa, ']', depth_max);
    try drainText(text.items);

    try text.insert(gpa, depth_max, '[');
    try expectError(error.DepthExceeded, drainText(text.items));
}

test "truncated input reports unexpected end" {
    const cases = [_][]const u8{
        "\"", "[", "{", "{\"a\"", "{\"a\":", "[1,", "\"abc", "tru", "1e", "1.",
    };
    for (cases) |text| try expectError(error.UnexpectedEnd, drainText(text));
}

test "every proper prefix of a valid document is an error" {
    const text = "{\"a\":[1,\"x\\u00e9\",{}]}";
    var length: usize = 1;
    while (length < text.len) : (length += 1) {
        try expectScanError(drainText(text[0..length]));
    }
}

test "invalid literals" {
    try expectError(error.InvalidLiteral, drainText("trux"));
    try expectError(error.InvalidLiteral, drainText("nulx"));
    try expectError(error.InvalidLiteral, drainText("falsy"));
    try expectError(error.UnexpectedByte, drainText("truex"));
}

test "mismatched closers" {
    const cases = [_][]const u8{ "[}", "{]", "[1}", "{\"a\":1]", "[[}]" };
    for (cases) |text| try expectError(error.UnexpectedByte, drainText(text));
}

test "diagnostics report the failing offset and locate it on demand" {
    var diagnostics: Diagnostics = .{};
    var tokenizer = Tokenizer.init("[1, x]");
    try expectError(error.UnexpectedByte, drainWith(&tokenizer, &diagnostics));
    try expectEqual(@as(u64, 4), diagnostics.offset);
    try expectEqual(@as(u32, 0), diagnostics.line);
    diagnostics.locate("[1, x]");
    try expectEqual(@as(u32, 1), diagnostics.line);
    try expectEqual(@as(u32, 5), diagnostics.column);

    var multiline: Diagnostics = .{ .offset = 7 };
    multiline.locate("ab\ncde\nf");
    try expectEqual(@as(u32, 3), multiline.line);
    try expectEqual(@as(u32, 1), multiline.column);
}

test "nextChild enumerates object members with keys" {
    const text = "{\"a\":1,\"b\":[2,3],\"c\":{}}";
    var cursor: u64 = 1;

    const a = (try nextChild(text, &cursor, null)) orelse return error.TestUnexpectedResult;
    try expectEqualStrings("\"a\"", spanText(text, a.key.?));
    try expectSpan(.{ .start = 5, .end = 6 }, a.value);

    const b = (try nextChild(text, &cursor, null)) orelse return error.TestUnexpectedResult;
    try expectEqualStrings("\"b\"", spanText(text, b.key.?));
    try expectSpan(.{ .start = 11, .end = 16 }, b.value);

    const c = (try nextChild(text, &cursor, null)) orelse return error.TestUnexpectedResult;
    try expectEqualStrings("\"c\"", spanText(text, c.key.?));
    try expectSpan(.{ .start = 21, .end = 23 }, c.value);

    try expect((try nextChild(text, &cursor, null)) == null);
    try expectEqual(@as(u64, text.len), cursor);
}

test "nextChild enumerates array elements and rejects a missing comma" {
    const text = "[1, [2], {\"x\":3}]";
    var cursor: u64 = 1;

    const first = (try nextChild(text, &cursor, null)) orelse return error.TestUnexpectedResult;
    try expect(first.key == null);
    try expectSpan(.{ .start = 1, .end = 2 }, first.value);

    const second = (try nextChild(text, &cursor, null)) orelse return error.TestUnexpectedResult;
    try expectSpan(.{ .start = 4, .end = 7 }, second.value);

    const third = (try nextChild(text, &cursor, null)) orelse return error.TestUnexpectedResult;
    try expectSpan(.{ .start = 9, .end = 16 }, third.value);

    try expect((try nextChild(text, &cursor, null)) == null);
    try expectEqual(@as(u64, text.len), cursor);

    var bad_cursor: u64 = 1;
    _ = (try nextChild("[1 2]", &bad_cursor, null)) orelse return error.TestUnexpectedResult;
    try expectError(error.UnexpectedByte, nextChild("[1 2]", &bad_cursor, null));
}

test "skipValue finds the end of each value" {
    const text = "  {\"a\":[1,2]}  tail";
    try expectEqual(@as(u64, 13), try skipValue(text, 0, null));
    try expectEqual(@as(u64, 2), try skipValue("12,34", 0, null));
    try expectError(error.UnexpectedEnd, skipValue("   ", 0, null));
}

test "typeOf classifies by first byte" {
    try expectEqualStrings("object", typeOf("{}", .{ .start = 0, .end = 2 }).?);
    try expectEqualStrings("array", typeOf(" [1]", .{ .start = 0, .end = 4 }).?);
    try expectEqualStrings("string", typeOf("\"s\"", .{ .start = 0, .end = 3 }).?);
    try expectEqualStrings("number", typeOf("-1.5e2", .{ .start = 0, .end = 6 }).?);
    try expectEqualStrings("boolean", typeOf("true", .{ .start = 0, .end = 4 }).?);
    try expectEqualStrings("boolean", typeOf("false", .{ .start = 0, .end = 5 }).?);
    try expectEqualStrings("null", typeOf("null", .{ .start = 0, .end = 4 }).?);
    try expect(typeOf("x", .{ .start = 0, .end = 1 }) == null);
    try expect(typeOf("", .{ .start = 0, .end = 0 }) == null);
}

test "random documents tokenize into ordered covering spans and rebuild from children" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5eed_1234);
    const random = prng.random();
    var round: u32 = 0;
    while (round < 50) : (round += 1) {
        var generator: Generator = .{ .random = random, .gpa = gpa };
        defer generator.out.deinit(gpa);
        try generator.value(0);
        const text = generator.out.items;
        const tokens = try checkTokenStream(gpa, text);
        defer gpa.free(tokens);
        try checkNesting(tokens);
        try checkChildren(gpa, text, tokens);
    }
}
