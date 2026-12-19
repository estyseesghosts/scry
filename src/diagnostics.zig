//! Error kinds, hint rendering and exit-code mapping for scry.
//!
//! Every user-facing failure is a `Diagnostic`: one `Kind`, one one-line
//! message, and at most `hints_max` hint lines. `Diagnostic.render` writes the
//! canonical stderr shape:
//!
//!     scry: <message>
//!     hint: <text>
//!
//! Rendering is deterministic and carries no color; `--color` styling is
//! applied later, outside this module. The hint helpers take plain strings, so
//! this file depends on neither the address grammar nor the JSON engine.

const std = @import("std");

/// The category of a diagnostic.
pub const Kind = enum {
    /// A bad command line: unknown verb or flag, or a missing argument.
    /// Pair it with `nearestSpelling` to suggest the nearest valid spelling.
    usage,
    /// The input file could not be opened, read or spooled.
    file,
    /// The input does not parse as its detected format.
    format,
    /// An address was malformed, did not resolve, or was ambiguous.
    address,
    /// A regular expression did not compile. Pair it with `regexHint`.
    regex,
    /// A query named a field the records do not have. Pair it with
    /// `querySchemaHint`.
    query,
};

/// Process exit codes.
///
/// Errors of every kind exit with `err`. `no_matches` belongs to `find`
/// alone: the search ran cleanly but matched nothing. `success` covers a
/// clean run, including a `find` that matched at least once.
pub const ExitCode = enum(u8) {
    success = 0,
    /// `find` ran cleanly and matched nothing. No other verb returns it.
    no_matches = 1,
    /// Every error, from every verb.
    err = 2,
};

/// Maps a finished `find` run to its exit code: `no_matches` when `matches`
/// is zero, `success` otherwise. Errors never reach this; they use `err`.
pub fn findExitCode(matches: usize) ExitCode {
    return if (matches == 0) .no_matches else .success;
}

/// The most hints a `Diagnostic` keeps, and the most `render` writes.
pub const hints_max = 3;

/// The errors `render` and the hint helpers return: the writer's own set.
pub const RenderError = std.Io.Writer.Error;

/// One user-facing error: a category, a one-line message, and up to
/// `hints_max` hints.
///
/// The hint slices are borrowed and must outlive the diagnostic.
pub const Diagnostic = struct {
    kind: Kind,
    message: []const u8,
    hints: [hints_max]?[]const u8 = .{ null, null, null },

    /// Returns a diagnostic of `kind` with `message` and no hints.
    pub fn init(kind: Kind, message: []const u8) Diagnostic {
        return .{ .kind = kind, .message = message };
    }

    /// Returns a copy of `self` with `hint` appended. Once all `hints_max`
    /// slots are full, further hints are dropped: the first three win.
    pub fn withHint(self: Diagnostic, hint: []const u8) Diagnostic {
        var copy = self;
        for (&copy.hints) |*slot| {
            if (slot.* == null) {
                slot.* = hint;
                break;
            }
        }
        return copy;
    }

    /// Returns the number of stored hints.
    pub fn hintCount(self: Diagnostic) usize {
        var count: usize = 0;
        for (self.hints) |slot| {
            if (slot == null) break;
            count += 1;
        }
        return count;
    }

    /// Writes `scry: <message>` and one `hint: <text>` line per stored hint.
    ///
    /// Returns `error.WriteFailed` when the writer fails; the output is then
    /// partially written.
    pub fn render(self: Diagnostic, writer: *std.Io.Writer) RenderError!void {
        try writer.print("scry: {s}\n", .{self.message});
        for (self.hints) |slot| {
            const hint = slot orelse break;
            try writer.print("hint: {s}\n", .{hint});
        }
    }
};

/// The longest string `nearestSpelling` compares. Longer needles and
/// candidates are skipped, never silently truncated.
pub const spelling_max = 256;

/// Returns the candidate nearest to `needle` by Levenshtein distance, or null
/// when none is close enough.
///
/// Ties break by shortest distance first, then lexicographic order of the
/// candidate, so the result does not depend on the order of `candidates`. A
/// best distance above `max(2, needle.len / 3)` counts as a miss. Needles and
/// candidates longer than `spelling_max` are never suggested. The comparison
/// uses a fixed stack row, so this function never allocates.
pub fn nearestSpelling(needle: []const u8, candidates: []const []const u8) ?[]const u8 {
    if (needle.len == 0 or needle.len > spelling_max) return null;

    var best: ?[]const u8 = null;
    var best_distance: usize = std.math.maxInt(usize);
    for (candidates) |candidate| {
        if (candidate.len == 0 or candidate.len > spelling_max) continue;
        const distance = editDistance(needle, candidate);
        if (distance < best_distance) {
            best = candidate;
            best_distance = distance;
        } else if (distance == best_distance and std.mem.lessThan(u8, candidate, best.?)) {
            best = candidate;
        }
    }
    return if (best_distance <= spellingThreshold(needle.len)) best else null;
}

/// The largest edit distance still worth suggesting for a `needle` of
/// `needle_len` bytes: two edits, or a third of the length when that is more.
fn spellingThreshold(needle_len: usize) usize {
    return @max(2, needle_len / 3);
}

/// Returns the Levenshtein distance between `a` and `b`.
///
/// Asserts that both slices fit in `spelling_max` bytes. Uses one stack row of
/// `spelling_max + 1` counters, so it never allocates.
fn editDistance(a: []const u8, b: []const u8) usize {
    std.debug.assert(a.len <= spelling_max);
    std.debug.assert(b.len <= spelling_max);

    // The distance is symmetric, so walk along the shorter string to keep the
    // row as small as possible.
    const short, const long = if (a.len <= b.len) .{ a, b } else .{ b, a };

    var row: [spelling_max + 1]usize = undefined;
    for (0..short.len + 1) |index| row[index] = index;

    for (long, 0..) |long_byte, long_index| {
        var diagonal = row[0];
        row[0] = long_index + 1;
        for (short, 0..) |short_byte, short_index| {
            const above = row[short_index + 1];
            const substitution = diagonal + @intFromBool(long_byte != short_byte);
            const deletion = above + 1;
            const insertion = row[short_index] + 1;
            diagonal = above;
            row[short_index + 1] = @min(substitution, @min(deletion, insertion));
        }
    }
    return row[short.len];
}

/// The most bytes of a schema `querySchemaHint` echoes before truncating.
pub const schema_max = 120;

/// Writes `hint: first record: <schema>`, trimming surrounding whitespace and
/// keeping at most `schema_max` bytes of the schema, with `...` appended when
/// it was cut.
///
/// `first_record` is the caller's preformatted schema of the first record, so
/// this module stays independent of the JSON engine. Truncation backs off to a
/// UTF-8 boundary and never splits a sequence.
pub fn querySchemaHint(writer: *std.Io.Writer, first_record: []const u8) RenderError!void {
    const schema = std.mem.trim(u8, first_record, " \t\r\n");
    const shown = truncateUtf8(schema, schema_max);
    try writer.writeAll("hint: first record: ");
    try writer.writeAll(shown);
    if (shown.len < schema.len) try writer.writeAll("...");
    try writer.writeAll("\n");
}

/// Returns the longest prefix of `text` that is at most `max` bytes and ends
/// on a UTF-8 sequence boundary.
fn truncateUtf8(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and (text[end] & 0xc0) == 0x80) end -= 1;
    return text[0..end];
}

/// Writes two hint lines for a regex error at byte `offset` in `pattern`: the
/// offending line of the pattern, then a caret under the offset.
///
///     hint: a(b[c
///     hint:    ^
///
/// `offset` is clamped to `pattern.len`; an offset at the end of a line puts
/// the caret one column past its last byte. For a multiline pattern the line
/// containing the offset is shown. Tabs are copied into the caret line so the
/// caret stays aligned; alignment counts bytes, which matches columns for
/// ASCII patterns.
pub fn regexHint(writer: *std.Io.Writer, pattern: []const u8, offset: usize) RenderError!void {
    const clamped = @min(offset, pattern.len);
    const line_start = if (std.mem.lastIndexOfScalar(u8, pattern[0..clamped], '\n')) |nl|
        nl + 1
    else
        0;
    const line_end = std.mem.indexOfScalarPos(u8, pattern, clamped, '\n') orelse pattern.len;
    const line = pattern[line_start..line_end];
    const column = clamped - line_start;

    try writer.writeAll("hint: ");
    try writer.writeAll(line);
    try writer.writeAll("\n");

    try writer.writeAll("hint: ");
    for (line[0..column]) |byte| {
        try writer.writeAll(if (byte == '\t') "\t" else " ");
    }
    try writer.writeAll("^\n");
}

test "render writes one line for a plain error" {
    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    const diagnostic = Diagnostic.init(.file, "no such file: missing.json");
    try diagnostic.render(&writer);
    try std.testing.expectEqualStrings("scry: no such file: missing.json\n", writer.buffered());
}

test "render writes every hint up to the maximum" {
    var buf: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    const diagnostic = Diagnostic.init(.address, "$.msg: no such key at $.messages[3]")
        .withHint("keys here: role (string), content (array, 12), model (string)")
        .withHint("try: scry slice f.json '$.messages[3]'")
        .withHint("see also: scry outline f.json --addr '$.messages'");
    try diagnostic.render(&writer);
    try std.testing.expectEqualStrings(
        "scry: $.msg: no such key at $.messages[3]\n" ++
            "hint: keys here: role (string), content (array, 12), model (string)\n" ++
            "hint: try: scry slice f.json '$.messages[3]'\n" ++
            "hint: see also: scry outline f.json --addr '$.messages'\n",
        writer.buffered(),
    );
}

test "withHint drops hints past the maximum" {
    var diagnostic = Diagnostic.init(.usage, "unknown flag: --jsn");
    for ([_][]const u8{ "h1", "h2", "h3", "h4", "h5" }) |hint| {
        diagnostic = diagnostic.withHint(hint);
    }
    try std.testing.expectEqual(@as(usize, 3), diagnostic.hintCount());

    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try diagnostic.render(&writer);
    try std.testing.expectEqualStrings(
        "scry: unknown flag: --jsn\nhint: h1\nhint: h2\nhint: h3\n",
        writer.buffered(),
    );
}

test "nearestSpelling breaks ties lexicographically" {
    try std.testing.expectEqualStrings(
        "abb",
        nearestSpelling("abc", &.{ "abe", "abd", "abb" }).?,
    );
    // The same candidates in another order give the same answer.
    try std.testing.expectEqualStrings(
        "abb",
        nearestSpelling("abc", &.{ "abb", "abe", "abd" }).?,
    );
}

test "nearestSpelling prefers the shortest distance" {
    try std.testing.expectEqualStrings(
        "slices",
        nearestSpelling("slice", &.{ "aaa", "slices" }).?,
    );
}

test "nearestSpelling returns null on a miss" {
    try std.testing.expect(nearestSpelling("xyzzy", &.{ "outline", "slice" }) == null);
}

test "nearestSpelling returns null with no candidates" {
    try std.testing.expect(nearestSpelling("outline", &.{}) == null);
}

test "regexHint puts the caret at offset 0" {
    try expectRegexSnippet("hint: a(b[c\nhint: ^\n", "a(b[c", 0);
}

test "regexHint puts the caret under the offset" {
    try expectRegexSnippet("hint: a(b[c\nhint:    ^\n", "a(b[c", 3);
}

test "regexHint puts the caret past the last byte at the end offset" {
    try expectRegexSnippet("hint: a(b[c\nhint:      ^\n", "a(b[c", "a(b[c".len);
}

test "regexHint clamps an offset past the pattern" {
    try expectRegexSnippet("hint: a(b[c\nhint:      ^\n", "a(b[c", 999);
}

test "regexHint shows the line containing a multiline offset" {
    try expectRegexSnippet("hint: cd(ef\nhint:   ^\n", "ab\ncd(ef", 5);
}

test "regexHint copies tabs into the caret line" {
    try expectRegexSnippet("hint: \ta\nhint: \t^\n", "\ta", 1);
}

test "querySchemaHint renders the trimmed schema" {
    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try querySchemaHint(&writer, "  { role: string }\n");
    try std.testing.expectEqualStrings("hint: first record: { role: string }\n", writer.buffered());
}

test "querySchemaHint truncates a long schema" {
    var schema: [schema_max + 40]u8 = undefined;
    @memset(schema[0..], 'a');

    var buf: [schema_max + 64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try querySchemaHint(&writer, &schema);
    const rendered = writer.buffered();

    const prefix = "hint: first record: ";
    try std.testing.expect(std.mem.startsWith(u8, rendered, prefix));
    try std.testing.expect(std.mem.endsWith(u8, rendered, "...\n"));
    try std.testing.expectEqual(prefix.len + schema_max + "...\n".len, rendered.len);
}

test "querySchemaHint truncates on a UTF-8 boundary" {
    // The schema is 119 'a's then "é"; the 120-byte cut would land inside it.
    var schema: [schema_max + 1]u8 = undefined;
    @memset(schema[0 .. schema_max - 1], 'a');
    schema[schema_max - 1] = 0xc3;
    schema[schema_max] = 0xa9;

    var buf: [schema_max + 64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try querySchemaHint(&writer, &schema);
    const rendered = writer.buffered();

    const prefix = "hint: first record: ";
    const shown = rendered[prefix.len .. rendered.len - "...\n".len];
    try std.testing.expect(shown.len < schema_max);
    try std.testing.expect(std.unicode.utf8ValidateSlice(shown));
}

test "exit codes carry their documented numbers" {
    try std.testing.expectEqual(@as(u8, 0), @backingInt(ExitCode.success));
    try std.testing.expectEqual(@as(u8, 1), @backingInt(ExitCode.no_matches));
    try std.testing.expectEqual(@as(u8, 2), @backingInt(ExitCode.err));
}

test "findExitCode maps an empty result to no_matches" {
    try std.testing.expectEqual(ExitCode.no_matches, findExitCode(0));
    try std.testing.expectEqual(ExitCode.success, findExitCode(1));
}

/// Renders `regexHint` for `pattern` at `offset` and compares the bytes.
fn expectRegexSnippet(expected: []const u8, pattern: []const u8, offset: usize) !void {
    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try regexHint(&writer, pattern, offset);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}
