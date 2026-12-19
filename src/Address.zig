//! Address grammar for scry: one spelling for every unit a command can name.
//!
//! Every range is half-open, `[start, end)`, matching `Span` and the JSON path
//! `[N:M]`. `L120-180` covers lines 120 through 179, `L120` is shorthand for
//! `L120-121`, and `L120+60` is shorthand for `L120-180`. Line numbers are
//! 1-based, as they are printed; byte offsets are 0-based.
//!
//! Parsing validates and borrows, it never allocates: every slice in an
//! `Address` points into the text passed to `parse`, which must outlive it.
//! JSON paths are kept in the spelling they were parsed from, so `$.a` and
//! `$["a"]` name the same node but print as they came in.
//!
//! `format` prints the canonical spelling, and `parse` of that output returns
//! an address equal to the original under `eql`.

const std = @import("std");

/// Reasons an address text is rejected.
pub const ParseError = error{
    /// The text is empty.
    Empty,
    /// The text does not start with a known address kind.
    UnknownKind,
    /// A number is missing, is not decimal digits, or does not fit in `u64`.
    InvalidNumber,
    /// A range is empty or reversed, or its end overflows `u64`.
    InvalidRange,
    /// The JSON path does not follow the grammar.
    InvalidPath,
    /// The markdown heading number or slug is malformed.
    InvalidMarkdown,
    /// The symbol name or its line suffix is malformed.
    InvalidSymbol,
};

/// Reasons a needle does not name exactly one candidate.
pub const ResolveError = error{
    /// No candidate equals the needle and none starts with it.
    NotFound,
    /// Several candidates start with the needle and none equals it.
    Ambiguous,
};

/// A half-open range of lines, bytes, records or turns: `[start, end)`.
pub const Range = struct {
    start: u64,
    end: u64,
};

/// A markdown heading, named either by its dotted number or by its slug.
pub const MarkdownRef = union(enum) {
    /// A dotted heading number such as `2.1`, printed as `md:2.1`.
    heading: []const u8,
    /// A heading slug such as `installation`, printed as `md:installation`.
    /// Slugs are resolved by prefix with `resolve`.
    slug: []const u8,
};

/// A code symbol, optionally pinned to the line that disambiguates it.
pub const SymbolRef = struct {
    /// A qualified name such as `Parser.parse`.
    name: []const u8,
    /// The 1-based line, printed as `@L120`; set when a name is duplicated.
    line: ?u64 = null,
};

/// One named unit in a file.
///
/// Every slice borrows from the text `parse` was given; the address is valid
/// only while that text is.
pub const Address = union(enum) {
    /// A line range, `L<start>-<end>`, half-open and 1-based.
    line: Range,
    /// A byte range, `B<start>-<end>`, half-open and 0-based.
    byte: Range,
    /// A JSON path such as `$.events[100:120]`, in its source spelling.
    json_path: []const u8,
    /// A record range, `rec:<start>-<end>`, half-open.
    record: Range,
    /// A markdown heading, by number or by slug.
    markdown: MarkdownRef,
    /// A code symbol, optionally pinned to a line.
    symbol: SymbolRef,
    /// A transcript turn range, `turn:<start>-<end>`, half-open.
    turn: Range,

    /// Writes the canonical spelling to `writer`.
    ///
    /// For every address `a`, parsing this output returns an address equal
    /// to `a` under `eql`.
    pub fn format(self: Address, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .line => |range| try formatRange(writer, "L", range),
            .byte => |range| try formatRange(writer, "B", range),
            .record => |range| try formatRange(writer, "rec:", range),
            .turn => |range| try formatRange(writer, "turn:", range),
            .json_path => |path| try writer.writeAll(path),
            .markdown => |reference| {
                try writer.writeAll("md:");
                switch (reference) {
                    .heading => |number| try writer.writeAll(number),
                    .slug => |slug| try writer.writeAll(slug),
                }
            },
            .symbol => |reference| {
                try writer.writeAll("sym:");
                try writer.writeAll(reference.name);
                if (reference.line) |line| try writer.print("@L{d}", .{line});
            },
        }
    }
};

/// Parses one address from `text`.
///
/// Borrows from `text`: the returned address is valid only while `text` is.
/// `text` is not trimmed; surrounding whitespace is part of the address and
/// is rejected.
pub fn parse(text: []const u8) ParseError!Address {
    if (text.len == 0) return error.Empty;
    if (text[0] == 'L') return .{ .line = try parseRange(text[1..]) };
    if (text[0] == 'B') return .{ .byte = try parseRange(text[1..]) };
    if (text[0] == '$') {
        try validateJsonPath(text);
        return .{ .json_path = text };
    }
    if (std.mem.startsWith(u8, text, "rec:")) {
        return .{ .record = try parseRange(text["rec:".len..]) };
    }
    if (std.mem.startsWith(u8, text, "turn:")) {
        return .{ .turn = try parseRange(text["turn:".len..]) };
    }
    if (std.mem.startsWith(u8, text, "md:")) {
        return .{ .markdown = try parseMarkdown(text["md:".len..]) };
    }
    if (std.mem.startsWith(u8, text, "sym:")) {
        return .{ .symbol = try parseSymbol(text["sym:".len..]) };
    }
    return error.UnknownKind;
}

/// Resolves `needle` against `candidates`: an exact match wins, otherwise a
/// unique prefix match.
///
/// Returns a slice borrowed from `candidates`. On `error.Ambiguous` the
/// caller prints the candidate list; this function allocates nothing and
/// carries no list. An empty `needle` always returns `error.NotFound`.
pub fn resolve(needle: []const u8, candidates: []const []const u8) ResolveError![]const u8 {
    if (needle.len == 0) return error.NotFound;
    for (candidates) |candidate| {
        if (std.mem.eql(u8, candidate, needle)) return candidate;
    }
    var match: ?[]const u8 = null;
    for (candidates) |candidate| {
        if (!std.mem.startsWith(u8, candidate, needle)) continue;
        if (match != null) return error.Ambiguous;
        match = candidate;
    }
    return match orelse error.NotFound;
}

/// Returns true when `a` and `b` name the same address, comparing the
/// borrowed slices by content rather than by pointer.
pub fn eql(a: Address, b: Address) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .line => |range| range.start == b.line.start and range.end == b.line.end,
        .byte => |range| range.start == b.byte.start and range.end == b.byte.end,
        .record => |range| range.start == b.record.start and range.end == b.record.end,
        .turn => |range| range.start == b.turn.start and range.end == b.turn.end,
        .json_path => |path| std.mem.eql(u8, path, b.json_path),
        .markdown => |reference| markdownEql(reference, b.markdown),
        .symbol => |reference| symbolEql(reference, b.symbol),
    };
}

/// Parses `<start>`, `<start>-<end>` or `<start>+<count>` into a non-empty
/// half-open range.
fn parseRange(text: []const u8) ParseError!Range {
    if (text.len == 0) return error.InvalidNumber;
    if (std.mem.indexOfAny(u8, text, "-+")) |separator| {
        const start = try parseNumber(text[0..separator]);
        const tail = try parseNumber(text[separator + 1 ..]);
        const end = if (text[separator] == '-')
            tail
        else
            std.math.add(u64, start, tail) catch return error.InvalidRange;
        if (end <= start) return error.InvalidRange;
        return .{ .start = start, .end = end };
    }
    const start = try parseNumber(text);
    const end = std.math.add(u64, start, 1) catch return error.InvalidRange;
    return .{ .start = start, .end = end };
}

/// Parses a non-empty run of ASCII decimal digits as a `u64`.
fn parseNumber(text: []const u8) ParseError!u64 {
    if (text.len == 0) return error.InvalidNumber;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return error.InvalidNumber;
    }
    // Every byte is a digit, so only overflow can still fail.
    return std.fmt.parseInt(u64, text, 10) catch return error.InvalidNumber;
}

/// Checks `text` against the JSON path grammar: `$`, then any number of
/// `.key`, `["quoted key"]`, `[N]`, `[N:M]` or `[*]` steps.
fn validateJsonPath(text: []const u8) ParseError!void {
    if (text.len == 0 or text[0] != '$') return error.InvalidPath;
    var i: usize = 1;
    while (i < text.len) {
        switch (text[i]) {
            '.' => {
                i += 1;
                const start = i;
                while (i < text.len and text[i] != '.' and text[i] != '[') : (i += 1) {
                    const c = text[i];
                    if (c < 0x20 or c == ']' or c == '"') return error.InvalidPath;
                }
                if (i == start) return error.InvalidPath;
            },
            '[' => {
                i += 1;
                if (i < text.len and text[i] == '"') {
                    i += 1;
                    while (true) {
                        if (i >= text.len) return error.InvalidPath;
                        switch (text[i]) {
                            '\\' => i += 2,
                            '"' => {
                                i += 1;
                                break;
                            },
                            else => |c| {
                                if (c < 0x20) return error.InvalidPath;
                                i += 1;
                            },
                        }
                    }
                    if (i >= text.len or text[i] != ']') return error.InvalidPath;
                    i += 1;
                } else if (i < text.len and text[i] == '*') {
                    i += 1;
                    if (i >= text.len or text[i] != ']') return error.InvalidPath;
                    i += 1;
                } else {
                    const first = try scanPathIndex(text, &i);
                    if (i < text.len and text[i] == ':') {
                        i += 1;
                        const last = try scanPathIndex(text, &i);
                        if (last <= first) return error.InvalidPath;
                    }
                    if (i >= text.len or text[i] != ']') return error.InvalidPath;
                    i += 1;
                }
            },
            else => return error.InvalidPath,
        }
    }
}

/// Scans a decimal index at `i`, advances past it, and returns its value.
fn scanPathIndex(text: []const u8, i: *usize) ParseError!u64 {
    const start = i.*;
    while (i.* < text.len and std.ascii.isDigit(text[i.*])) i.* += 1;
    if (i.* == start) return error.InvalidPath;
    return std.fmt.parseInt(u64, text[start..i.*], 10) catch return error.InvalidPath;
}

/// Parses the text after `md:`: a dotted heading number when it starts with
/// a digit, otherwise a slug.
fn parseMarkdown(text: []const u8) ParseError!MarkdownRef {
    if (text.len == 0) return error.InvalidMarkdown;
    if (std.ascii.isDigit(text[0])) {
        try validateHeadingNumber(text);
        return .{ .heading = text };
    }
    for (text) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidMarkdown;
    }
    return .{ .slug = text };
}

/// Checks `text` as `component(.component)*`, each component of digits with
/// no leading zero.
fn validateHeadingNumber(text: []const u8) ParseError!void {
    var i: usize = 0;
    while (true) {
        const start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        const component = text[start..i];
        if (component.len == 0) return error.InvalidMarkdown;
        if (component.len > 1 and component[0] == '0') return error.InvalidMarkdown;
        if (i == text.len) return;
        if (text[i] != '.') return error.InvalidMarkdown;
        i += 1;
    }
}

/// Parses the text after `sym:`: a dotted identifier, optionally followed by
/// `@L<line>`.
fn parseSymbol(text: []const u8) ParseError!SymbolRef {
    var name = text;
    var line: ?u64 = null;
    if (std.mem.indexOfScalar(u8, text, '@')) |at| {
        name = text[0..at];
        const suffix = text[at + 1 ..];
        if (suffix.len < 2 or suffix[0] != 'L') return error.InvalidSymbol;
        line = parseNumber(suffix[1..]) catch return error.InvalidSymbol;
    }
    try validateSymbolName(name);
    return .{ .name = name, .line = line };
}

/// Checks `name` as `identifier(.identifier)*`.
fn validateSymbolName(name: []const u8) ParseError!void {
    if (name.len == 0) return error.InvalidSymbol;
    var at_segment_start = true;
    for (name) |c| {
        if (at_segment_start) {
            if (!std.ascii.isAlphabetic(c) and c != '_') return error.InvalidSymbol;
            at_segment_start = false;
        } else if (c == '.') {
            at_segment_start = true;
        } else if (!std.ascii.isAlphanumeric(c) and c != '_') {
            return error.InvalidSymbol;
        }
    }
    if (at_segment_start) return error.InvalidSymbol;
}

/// Writes `prefix`, the start, a dash and the end.
fn formatRange(writer: *std.Io.Writer, prefix: []const u8, range: Range) std.Io.Writer.Error!void {
    try writer.print("{s}{d}-{d}", .{ prefix, range.start, range.end });
}

/// Returns true when two markdown references have the same tag and text.
fn markdownEql(a: MarkdownRef, b: MarkdownRef) bool {
    return switch (a) {
        .heading => |number| switch (b) {
            .heading => |other| std.mem.eql(u8, number, other),
            .slug => false,
        },
        .slug => |slug| switch (b) {
            .heading => false,
            .slug => |other| std.mem.eql(u8, slug, other),
        },
    };
}

/// Returns true when two symbol references have the same name and line.
fn symbolEql(a: SymbolRef, b: SymbolRef) bool {
    if (!std.mem.eql(u8, a.name, b.name)) return false;
    return a.line == b.line;
}

/// Formats `address` and checks it against `expected`.
fn expectFormat(address: Address, expected: []const u8) !void {
    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try address.format(&writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

test parse {
    const canonical = [_][]const u8{
        "L120-180",
        "B0-4096",
        "$",
        "$.events[100:120]",
        "$[\"odd.key\"]",
        "$.a[0][*]",
        "rec:100-120",
        "md:2.1",
        "md:installation",
        "sym:Parser.parse",
        "sym:Parser.parse@L120",
        "turn:45-60",
    };
    for (canonical) |text| {
        try expectFormat(try parse(text), text);
    }
}

test "alternate spellings print canonically" {
    const cases = [_]struct { text: []const u8, canonical: []const u8 }{
        .{ .text = "L120", .canonical = "L120-121" },
        .{ .text = "L120+60", .canonical = "L120-180" },
        .{ .text = "B0", .canonical = "B0-1" },
        .{ .text = "rec:100", .canonical = "rec:100-101" },
        .{ .text = "turn:45", .canonical = "turn:45-46" },
    };
    for (cases) |case| {
        try expectFormat(try parse(case.text), case.canonical);
    }
}

test "parse rejects malformed addresses" {
    const cases = [_]struct { text: []const u8, expected: ParseError }{
        .{ .text = "", .expected = error.Empty },
        .{ .text = "X1", .expected = error.UnknownKind },
        .{ .text = "address", .expected = error.UnknownKind },
        .{ .text = "L", .expected = error.InvalidNumber },
        .{ .text = "Lx", .expected = error.InvalidNumber },
        .{ .text = "L1x", .expected = error.InvalidNumber },
        .{ .text = "L120-", .expected = error.InvalidNumber },
        .{ .text = "L-120", .expected = error.InvalidNumber },
        .{ .text = "L99999999999999999999999", .expected = error.InvalidNumber },
        .{ .text = "L120-120", .expected = error.InvalidRange },
        .{ .text = "L180-120", .expected = error.InvalidRange },
        .{ .text = "L120+0", .expected = error.InvalidRange },
        .{ .text = "L120+18446744073709551615", .expected = error.InvalidRange },
        .{ .text = "B", .expected = error.InvalidNumber },
        .{ .text = "rec:", .expected = error.InvalidNumber },
        .{ .text = "rec:1-2-3", .expected = error.InvalidNumber },
        .{ .text = "turn:", .expected = error.InvalidNumber },
        .{ .text = "md:", .expected = error.InvalidMarkdown },
        .{ .text = "md:2.", .expected = error.InvalidMarkdown },
        .{ .text = "md:2..1", .expected = error.InvalidMarkdown },
        .{ .text = "md:02", .expected = error.InvalidMarkdown },
        .{ .text = "md:has space", .expected = error.InvalidMarkdown },
        .{ .text = "md:.2", .expected = error.InvalidMarkdown },
        .{ .text = "sym:", .expected = error.InvalidSymbol },
        .{ .text = "sym:@L1", .expected = error.InvalidSymbol },
        .{ .text = "sym:a..b", .expected = error.InvalidSymbol },
        .{ .text = "sym:a.", .expected = error.InvalidSymbol },
        .{ .text = "sym:a@", .expected = error.InvalidSymbol },
        .{ .text = "sym:a@120", .expected = error.InvalidSymbol },
        .{ .text = "sym:a@L", .expected = error.InvalidSymbol },
        .{ .text = "sym:a@Lx", .expected = error.InvalidSymbol },
        .{ .text = "$x", .expected = error.InvalidPath },
        .{ .text = "$.", .expected = error.InvalidPath },
        .{ .text = "$.a[", .expected = error.InvalidPath },
        .{ .text = "$[]", .expected = error.InvalidPath },
        .{ .text = "$[a]", .expected = error.InvalidPath },
        .{ .text = "$[1:0]", .expected = error.InvalidPath },
        .{ .text = "$[1:1]", .expected = error.InvalidPath },
        .{ .text = "$[\"unterminated]", .expected = error.InvalidPath },
        .{ .text = "$.a]", .expected = error.InvalidPath },
        .{ .text = "$.a.", .expected = error.InvalidPath },
    };
    for (cases) |case| {
        try std.testing.expectError(case.expected, parse(case.text));
    }
}

test "resolve prefers an exact match" {
    const candidates = [_][]const u8{ "ab", "abc" };
    try std.testing.expectEqualStrings("ab", try resolve("ab", &candidates));
}

test "resolve accepts a unique prefix" {
    const candidates = [_][]const u8{ "installation", "intro" };
    try std.testing.expectEqualStrings("installation", try resolve("inst", &candidates));
}

test "resolve rejects an ambiguous prefix" {
    const candidates = [_][]const u8{ "installation", "install-guide" };
    try std.testing.expectError(error.Ambiguous, resolve("install", &candidates));
}

test "resolve rejects an unknown needle" {
    const candidates = [_][]const u8{ "installation", "intro" };
    try std.testing.expectError(error.NotFound, resolve("nope", &candidates));
}

test "resolve rejects an empty needle" {
    const candidates = [_][]const u8{"a"};
    try std.testing.expectError(error.NotFound, resolve("", &candidates));
}

test "eql compares borrowed slices by content" {
    const first = [_]u8{ 's', 'y', 'm', ':', 'a' };
    const second = [_]u8{ 's', 'y', 'm', ':', 'a' };
    try std.testing.expect(eql(try parse(&first), try parse(&second)));
    try std.testing.expect(!eql(try parse("L1-2"), try parse("B1-2")));
}

const test_json_paths = [_][]const u8{
    "$",
    "$.a",
    "$.events[100:120]",
    "$[\"odd.key\"][*]",
    "$.a[0].b",
};

const test_heading_numbers = [_][]const u8{ "0", "1", "2.1", "12.3.4" };

const test_slugs = [_][]const u8{ "installation", "install-guide", "intro" };

const test_symbols = [_][]const u8{ "main", "Parser.parse", "a.b.c" };

test "property: canonical addresses parse back to themselves" {
    var prng: std.Random.DefaultPrng = .init(0x5c7a_110e);
    const random = prng.random();
    for (0..1000) |_| {
        const address = randomAddress(random);
        var buf: [512]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try address.format(&writer);
        const canonical = writer.buffered();
        const reparsed = try parse(canonical);
        try std.testing.expect(eql(address, reparsed));
    }
}

/// Builds a valid address of a random kind.
fn randomAddress(random: std.Random) Address {
    const start = random.intRangeAtMost(u64, 0, 1_000_000);
    const length = random.intRangeAtMost(u64, 1, 1_000);
    const range: Range = .{ .start = start, .end = start + length };
    switch (random.uintLessThan(u8, 7)) {
        0 => return .{ .line = range },
        1 => return .{ .byte = range },
        2 => return .{ .record = range },
        3 => return .{ .turn = range },
        4 => return .{ .json_path = pick(random, &test_json_paths) },
        5 => {
            if (random.boolean()) {
                return .{ .markdown = .{ .heading = pick(random, &test_heading_numbers) } };
            }
            return .{ .markdown = .{ .slug = pick(random, &test_slugs) } };
        },
        6 => {
            const line = if (random.boolean()) random.intRangeAtMost(u64, 0, 5_000) else null;
            return .{ .symbol = .{ .name = pick(random, &test_symbols), .line = line } };
        },
        // `uintLessThan(u8, 7)` returns 0 through 6, one per address kind.
        else => unreachable,
    }
}

/// Returns a random element of `options`.
fn pick(random: std.Random, options: []const []const u8) []const u8 {
    return options[random.uintLessThan(usize, options.len)];
}
