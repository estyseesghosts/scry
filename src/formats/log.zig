//! The log adapter: lines grouped by a masked template, with a level
//! histogram and a time range summarized at the root.
//!
//! Logs have no grammar, so this adapter is heuristic and deterministic, and
//! every rule is written down here. Nothing depends on the wall clock, the
//! hash-map iteration order, or the file name.
//!
//! # Timestamps
//!
//! A timestamp is recognized only at the start of a line, after optional
//! spaces or tabs, in one of three shapes:
//!
//! 1. ISO 8601: `YYYY-MM-DD` followed by `T` or a space, `HH:MM`, an optional
//!    `:SS`, an optional fraction, and an optional `Z` or `+HH:MM` / `-HH:MM`
//!    offset. The text is matched as written; no calendar validation is done.
//! 2. A bracketed clock, `[HH:MM:SS]`, reported without its brackets.
//! 3. A leading epoch: a maximal digit run of exactly 10 or 13 digits.
//!
//! ISO wins over the other shapes, then the bracketed clock, then epoch.
//!
//! # Levels
//!
//! The level words are TRACE, DEBUG, INFO, WARN, WARNING, ERROR, FATAL and
//! CRITICAL, matched case-insensitively as whole words anywhere in the line,
//! bracketed or bare (`[INFO]` and `INFO` both match). WARNING is folded into
//! WARN; the other words keep their own names. The first match in the line
//! wins.
//!
//! # Template masking
//!
//! Each line is masked into a template, so lines that differ only in values
//! group together. Scanning left to right, the first rule that applies at a
//! position wins, in this order:
//!
//! 1. A quoted string, `"..."` or `'...'`, with backslash escapes skipped,
//!    becomes `<str>`; an unclosed quote is left as a literal character.
//! 2. A UUID, eight-four-four-four-twelve hex digits with hyphens, bounded by
//!    non-alphanumerics, becomes `<uuid>`.
//! 3. `0x` or `0X` followed by hex digits becomes `<hex>`.
//! 4. A run starting with `/` of at least two path characters
//!    (alphanumerics or `._~/-+@%`) becomes `<path>`. Only Unix-style paths
//!    are recognized.
//! 5. A maximal run of at least eight hex digits, bounded by
//!    non-alphanumerics and containing at least one letter and one digit,
//!    becomes `<hex>`.
//! 6. A run of digits becomes `<n>`.
//!
//! Everything else is copied unchanged.
//!
//! # Units
//!
//! The root is a `.file` spanning every line, addressed `L1-(N+1)`, with
//! `meta.element_count` equal to the number of template groups. Every group
//! is a `.lines` child addressed at its first occurrence, `L<a>-<a+1>`,
//! labelled with the masked template bounded to 80 bytes, and carrying its
//! occurrence count in `meta.element_count`. A group is addressed by its
//! first line because a line address must be one contiguous range, and a
//! group's lines are usually scattered through the file.
//!
//! `summarize` reports the facts the outline prints without inventing units:
//! the level histogram, the template counts, the first and last recognized
//! timestamps in document order (mixed timestamp shapes are not comparable,
//! so they are not sorted), and how many lines had neither a timestamp nor a
//! level.

const std = @import("std");
const Allocator = std.mem.Allocator;

const address = @import("../Address.zig");
const Source = @import("../Source.zig");
const Tree = @import("../Tree.zig");
const unit = @import("../Unit.zig");

const Unit = unit.Unit;

/// Failures from building a log root: allocation only.
pub const BuildError = Allocator.Error;

/// Failures from summarizing a log: allocation only.
pub const SummarizeError = Allocator.Error;

/// One level and how many lines carried it.
pub const LevelCount = struct {
    /// Canonical level name, uppercase: "TRACE", "DEBUG", "INFO", "WARN",
    /// "ERROR", "FATAL" or "CRITICAL".
    level: []const u8,
    count: u64,
};

/// One template and how many lines matched it.
pub const TemplateCount = struct {
    /// The masked template, arena-owned.
    template: []const u8,
    count: u64,
};

/// What `summarize` reports about a log.
///
/// `levels` and `templates` are arena-owned. `first_time` and `last_time`
/// borrow the source text and stay valid only while it does; they are null
/// when no line had a timestamp.
pub const Summary = struct {
    /// Levels seen, in the fixed order TRACE, DEBUG, INFO, WARN, ERROR,
    /// FATAL, CRITICAL; absent levels are omitted.
    levels: []const LevelCount,
    /// Template groups in first-seen order.
    templates: []const TemplateCount,
    /// First recognized timestamp text, in document order.
    first_time: ?[]const u8,
    /// Last recognized timestamp text, in document order.
    last_time: ?[]const u8,
    /// Lines with neither a timestamp nor a level word.
    unparsed: u64,
};

/// Canonical level names, in histogram order.
const level_names = [_][]const u8{
    "TRACE",
    "DEBUG",
    "INFO",
    "WARN",
    "ERROR",
    "FATAL",
    "CRITICAL",
};

/// Level words as they appear, and the canonical name each maps to.
const level_aliases = [_]struct { word: []const u8, canonical: []const u8 }{
    .{ .word = "TRACE", .canonical = "TRACE" },
    .{ .word = "DEBUG", .canonical = "DEBUG" },
    .{ .word = "INFO", .canonical = "INFO" },
    .{ .word = "WARN", .canonical = "WARN" },
    .{ .word = "WARNING", .canonical = "WARN" },
    .{ .word = "ERROR", .canonical = "ERROR" },
    .{ .word = "FATAL", .canonical = "FATAL" },
    .{ .word = "CRITICAL", .canonical = "CRITICAL" },
};

/// Longest template label, in bytes.
const label_max: usize = 80;

/// Builds the root unit for a log source.
///
/// The root is a `.file` addressed `L1-(N+1)`, or `L1-2` for an empty file,
/// with one eager `.lines` child per template group. Everything lives in
/// `arena`, and `src` must outlive it because labels and spans borrow its
/// bytes.
pub fn buildRoot(arena: Allocator, src: *const Source) BuildError!Unit {
    const index = try Source.LineIndex.init(arena, src.bytes());
    return buildRootWithIndex(arena, src, index);
}

/// `buildRoot` over an already-built line index.
///
/// The index must have been built over `src.bytes()`; sharing it lets the
/// command layer reuse one index, cached or scanned, for the whole run.
pub fn buildRootWithIndex(
    arena: Allocator,
    src: *const Source,
    index: Source.LineIndex,
) BuildError!Unit {
    const analysis = try analyzeWithIndex(arena, src, index);
    const children = try arena.alloc(Unit, analysis.groups.len);
    for (analysis.groups, children) |group, *child| {
        child.* = .{
            .addr = .{ .line = .{ .start = group.first_line, .end = group.first_line +| 1 } },
            .kind = .lines,
            .label = group.label,
            .span = .{
                .start = group.first_span.start,
                .end = group.first_span.end,
                .line_start = group.first_line,
                .line_end = group.first_line +| 1,
            },
            .meta = .{ .element_count = group.count, .level = 1 },
            .children = .none,
        };
    }
    return .{
        .addr = .{ .line = .{ .start = 1, .end = lineAddressEnd(analysis.line_count) } },
        .kind = .file,
        .label = src.path(),
        .span = .{
            .start = src.bom_len,
            .end = src.bytes().len,
            .line_start = 1,
            .line_end = if (analysis.line_count == 0) 1 else analysis.line_count +| 1,
        },
        .meta = .{ .type_name = "log", .element_count = analysis.groups.len, .level = 0 },
        .children = if (children.len == 0) .none else .{ .eager = children },
    };
}

/// Summarizes a log without building units.
///
/// Rescans the source; the result is the same facts `buildRoot` groups by.
/// `first_time` and `last_time` in the result borrow `src`.
pub fn summarize(arena: Allocator, src: *const Source) SummarizeError!Summary {
    const analysis = try analyze(arena, src);
    const templates = try arena.alloc(TemplateCount, analysis.groups.len);
    for (analysis.groups, templates) |group, *entry| {
        entry.* = .{ .template = group.template, .count = group.count };
    }
    return .{
        .levels = analysis.levels,
        .templates = templates,
        .first_time = analysis.first_time,
        .last_time = analysis.last_time,
        .unparsed = analysis.unparsed,
    };
}

/// One template group, with the location of its first line.
const Group = struct {
    template: []const u8,
    label: []const u8,
    first_line: u32,
    first_span: Source.Span,
    count: u64,
};

/// The shared result of one pass over a log.
const Analysis = struct {
    groups: []const Group,
    levels: []const LevelCount,
    first_time: ?[]const u8,
    last_time: ?[]const u8,
    unparsed: u64,
    line_count: u32,
};

/// The end of the root's line range: `N+1`, or 2 for an empty file so the
/// address stays valid.
fn lineAddressEnd(line_count: u32) u64 {
    if (line_count == 0) return 2;
    return @as(u64, line_count) + 1;
}

/// Scans every line once, grouping templates and counting levels.
fn analyze(arena: Allocator, src: *const Source) Allocator.Error!Analysis {
    const index = try Source.LineIndex.init(arena, src.bytes());
    return analyzeWithIndex(arena, src, index);
}

/// `analyze` over an already-built line index.
fn analyzeWithIndex(
    arena: Allocator,
    src: *const Source,
    index: Source.LineIndex,
) Allocator.Error!Analysis {
    const text = src.bytes();

    var groups: std.ArrayList(Group) = .empty;
    var by_template: std.StringHashMapUnmanaged(u64) = .empty;
    // One scratch buffer for every line's template, instead of a fresh
    // list per line; only first-seen templates are copied out of it.
    var mask_buffer: std.ArrayList(u8) = .empty;
    defer mask_buffer.deinit(arena);
    var level_counts: [level_names.len]u64 = undefined;
    @memset(level_counts[0..], 0);
    var first_time: ?[]const u8 = null;
    var last_time: ?[]const u8 = null;
    var unparsed: u64 = 0;

    var line: u32 = 1;
    while (line <= index.count()) : (line += 1) {
        const line_span = index.span(line);
        const content = text[@intCast(line_span.start)..@intCast(line_span.end)];

        const timestamp = findTimestamp(content);
        const level = findLevel(content);
        if (timestamp) |stamp| {
            // Borrowed from the source text, which outlives the summary;
            // only the first and last are kept, so copying each one is waste.
            if (first_time == null) first_time = stamp;
            last_time = stamp;
        } else if (level == null) {
            unparsed += 1;
        }
        if (level) |name| {
            for (level_names, 0..) |canonical, position| {
                if (std.mem.eql(u8, canonical, name)) level_counts[position] += 1;
            }
        }

        try maskInto(arena, &mask_buffer, content);
        const template = mask_buffer.items;
        if (by_template.get(template)) |group_index| {
            groups.items[group_index].count += 1;
        } else {
            // A map key must own its bytes, so a first-seen template is
            // copied once; a hit reuses the key already in the map.
            const owned = try arena.dupe(u8, template);
            const group_index: u64 = @intCast(groups.items.len);
            try groups.append(arena, .{
                .template = owned,
                .label = try boundedLabel(arena, owned),
                .first_line = line,
                .first_span = line_span,
                .count = 1,
            });
            try by_template.put(arena, owned, group_index);
        }
    }

    var level_list: std.ArrayList(LevelCount) = .empty;
    for (level_names, level_counts) |name, count| {
        if (count > 0) try level_list.append(arena, .{ .level = name, .count = count });
    }

    return .{
        .groups = try groups.toOwnedSlice(arena),
        .levels = try level_list.toOwnedSlice(arena),
        .first_time = first_time,
        .last_time = last_time,
        .unparsed = unparsed,
        .line_count = index.count(),
    };
}

/// Returns the timestamp text at the start of `line`, or null.
fn findTimestamp(line: []const u8) ?[]const u8 {
    var start: usize = 0;
    while (start < line.len and (line[start] == ' ' or line[start] == '\t')) start += 1;
    const rest = line[start..];
    if (isoTimestampLen(rest)) |length| return rest[0..length];
    if (bracketedClockLen(rest)) |length| return rest[1 .. 1 + length];
    if (epochLen(rest)) |length| return rest[0..length];
    return null;
}

/// Returns the length of an ISO 8601 timestamp at the start of `text`.
fn isoTimestampLen(text: []const u8) ?usize {
    if (text.len < 16) return null;
    if (!hasDigits(text, 0, 4) or text[4] != '-') return null;
    if (!hasDigits(text, 5, 2) or text[7] != '-') return null;
    if (!hasDigits(text, 8, 2)) return null;
    if (text[10] != 'T' and text[10] != ' ') return null;
    if (!hasDigits(text, 11, 2) or text[13] != ':') return null;
    if (!hasDigits(text, 14, 2)) return null;
    var end: usize = 16;
    if (end + 3 <= text.len and text[end] == ':' and hasDigits(text, end + 1, 2)) end += 3;
    if (end < text.len and text[end] == '.') {
        var digits_end = end + 1;
        while (digits_end < text.len and std.ascii.isDigit(text[digits_end])) digits_end += 1;
        if (digits_end == end + 1) return null;
        end = digits_end;
    }
    if (end < text.len and text[end] == 'Z') return end + 1;
    if (end + 6 <= text.len and (text[end] == '+' or text[end] == '-') and
        hasDigits(text, end + 1, 2) and text[end + 3] == ':' and hasDigits(text, end + 4, 2))
    {
        return end + 6;
    }
    return end;
}

/// Returns 8 when `text` starts with `[HH:MM:SS]`, the length inside the
/// brackets.
fn bracketedClockLen(text: []const u8) ?usize {
    if (text.len < 10 or text[0] != '[' or text[9] != ']') return null;
    if (!hasDigits(text, 1, 2) or text[3] != ':') return null;
    if (!hasDigits(text, 4, 2) or text[6] != ':') return null;
    if (!hasDigits(text, 7, 2)) return null;
    return 8;
}

/// Returns the length of a 10- or 13-digit epoch at the start of `text`.
fn epochLen(text: []const u8) ?usize {
    var end: usize = 0;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    if (end == 10 or end == 13) return end;
    return null;
}

/// Returns whether `text` holds `count` digits at `start`.
fn hasDigits(text: []const u8, start: usize, count: usize) bool {
    if (start + count > text.len) return false;
    for (text[start .. start + count]) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }
    return true;
}

/// Returns the canonical level of the first level word in `line`, or null.
fn findLevel(line: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (i > 0 and std.ascii.isAlphanumeric(line[i - 1])) continue;
        for (level_aliases) |alias| {
            if (i + alias.word.len > line.len) continue;
            if (!std.ascii.eqlIgnoreCase(alias.word, line[i .. i + alias.word.len])) continue;
            const after = i + alias.word.len;
            if (after < line.len and std.ascii.isAlphanumeric(line[after])) continue;
            return alias.canonical;
        }
    }
    return null;
}

/// Masks one line into `out`, reusing its capacity; the rules are listed
/// in the file comment. `out` is cleared first and holds the template on
/// return.
fn maskInto(arena: Allocator, out: *std.ArrayList(u8), line: []const u8) Allocator.Error!void {
    out.clearRetainingCapacity();
    var i: usize = 0;
    while (i < line.len) {
        const byte = line[i];
        if (byte == '"' or byte == '\'') {
            if (quotedEnd(line, i)) |end| {
                try out.appendSlice(arena, "<str>");
                i = end;
                continue;
            }
        }
        if (uuidLen(line, i)) |length| {
            try out.appendSlice(arena, "<uuid>");
            i += length;
            continue;
        }
        if (byte == '0' and i + 2 < line.len and
            (line[i + 1] == 'x' or line[i + 1] == 'X') and isHex(line[i + 2]))
        {
            var end = i + 2;
            while (end < line.len and isHex(line[end])) end += 1;
            try out.appendSlice(arena, "<hex>");
            i = end;
            continue;
        }
        if (byte == '/') {
            if (pathEnd(line, i)) |end| {
                try out.appendSlice(arena, "<path>");
                i = end;
                continue;
            }
        }
        if (isHex(byte)) {
            if (hexIdEnd(line, i)) |end| {
                try out.appendSlice(arena, "<hex>");
                i = end;
                continue;
            }
        }
        if (std.ascii.isDigit(byte)) {
            var end = i;
            while (end < line.len and std.ascii.isDigit(line[end])) end += 1;
            try out.appendSlice(arena, "<n>");
            i = end;
            continue;
        }
        try out.append(arena, byte);
        i += 1;
    }
}

/// Returns the end of a quoted string starting at `start`, or null when the
/// quote never closes. Backslash escapes are skipped.
fn quotedEnd(line: []const u8, start: usize) ?usize {
    const quote = line[start];
    var i = start + 1;
    while (i < line.len) {
        if (line[i] == '\\' and i + 1 < line.len) {
            i += 2;
            continue;
        }
        if (line[i] == quote) return i + 1;
        i += 1;
    }
    return null;
}

/// Returns 36 when a bounded UUID starts at `start`, or null.
fn uuidLen(line: []const u8, start: usize) ?usize {
    if (start + 36 > line.len) return null;
    if (start > 0 and std.ascii.isAlphanumeric(line[start - 1])) return null;
    if (start + 36 < line.len and std.ascii.isAlphanumeric(line[start + 36])) return null;
    for (line[start .. start + 36], 0..) |byte, offset| {
        const hyphen = offset == 8 or offset == 13 or offset == 18 or offset == 23;
        if (hyphen) {
            if (byte != '-') return null;
        } else if (!isHex(byte)) {
            return null;
        }
    }
    return 36;
}

/// Returns the end of a Unix-style path starting at `start`, or null.
fn pathEnd(line: []const u8, start: usize) ?usize {
    var end = start;
    while (end < line.len and isPathChar(line[end])) end += 1;
    if (end - start < 2) return null;
    return end;
}

/// Returns the end of a bare hex id at `start`, or null.
///
/// The id must be a maximal alphanumeric-bounded run of at least eight hex
/// digits holding both a letter and a digit.
fn hexIdEnd(line: []const u8, start: usize) ?usize {
    if (start > 0 and std.ascii.isAlphanumeric(line[start - 1])) return null;
    var end = start;
    var has_letter = false;
    var has_digit = false;
    while (end < line.len and isHex(line[end])) : (end += 1) {
        const byte = line[end];
        if (std.ascii.isDigit(byte)) has_digit = true else has_letter = true;
    }
    if (end - start < 8) return null;
    if (!has_letter or !has_digit) return null;
    if (end < line.len and std.ascii.isAlphanumeric(line[end])) return null;
    return end;
}

/// Returns whether `byte` is a hex digit.
fn isHex(byte: u8) bool {
    return std.ascii.isDigit(byte) or (byte >= 'a' and byte <= 'f') or
        (byte >= 'A' and byte <= 'F');
}

/// Returns whether `byte` may appear in a masked path.
fn isPathChar(byte: u8) bool {
    if (std.ascii.isAlphanumeric(byte)) return true;
    return switch (byte) {
        '.', '_', '~', '/', '-', '+', '@', '%' => true,
        else => false,
    };
}

/// Returns `template` bounded to `label_max` bytes, marked with "..." when
/// it was cut. The cut backs off to a UTF-8 character boundary.
fn boundedLabel(arena: Allocator, template: []const u8) Allocator.Error![]const u8 {
    if (template.len <= label_max) return template;
    var end = label_max - 3;
    while (end > 0 and (template[end] & 0xc0) == 0x80) end -= 1;
    return std.fmt.allocPrint(arena, "{s}...", .{template[0..end]});
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Returns a source over an arena-owned copy of `content` for a test.
fn testSource(arena: Allocator, path: []const u8, content: []const u8) !Source {
    return .{
        .path_name = path,
        .bom_len = 0,
        .storage = .{ .owned = try arena.dupe(u8, content) },
    };
}

/// Materializes every immediate child of `parent` into `arena`.
fn collectChildren(arena: Allocator, parent: Unit) ![]Unit {
    var holder = parent;
    var iterator = holder.children.iterate();
    var items: std.ArrayList(Unit) = .empty;
    while (try iterator.next(arena)) |child| try items.append(arena, child);
    return items.toOwnedSlice(arena);
}

test "each timestamp shape is recognized" {
    const cases = [_][]const u8{
        "2026-12-19T08:00:04Z rest",
        "2026-12-19 08:00:04.123+01:30 rest",
        "2026-12-19T08:00 rest",
        "[08:00:05] rest",
        "1699999999 rest",
        "1699999999123 rest",
    };
    for (cases) |line| {
        try expect(findTimestamp(line) != null);
    }
    try expectEqualStrings("08:00:05", findTimestamp("[08:00:05] rest").?);
    try expect(findTimestamp("2026-12-19 rest") == null);
    try expect(findTimestamp("12345 rest") == null);
}

test "level words are case-insensitive and WARNING folds into WARN" {
    try expectEqualStrings("INFO", findLevel("[INFO] started").?);
    try expectEqualStrings("WARN", findLevel("warning: slow").?);
    try expectEqualStrings("ERROR", findLevel("an Error happened").?);
    try expect(findLevel("information only") == null);
}

/// Masks `line` with a reusable buffer and copies the result into `arena`.
fn maskOwned(arena: Allocator, line: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(arena);
    try maskInto(arena, &out, line);
    return arena.dupe(u8, out.items);
}

test "masking groups lines that differ only in values" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first = try maskOwned(arena, "request 123 took 5 ms from /srv/a.log");
    const second = try maskOwned(arena, "request 456 took 7 ms from /srv/b.log");
    try expectEqualStrings("request <n> took <n> ms from <path>", first);
    try expectEqualStrings(first, second);

    try expectEqualStrings(
        "id <uuid> hex <hex> quoted <str>",
        try maskOwned(
            arena,
            "id 550e8400-e29b-41d4-a716-446655440000 hex 0xdead quoted \"hi there\"",
        ),
    );
}

test "mask output is exact for a mixed fixture" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try expectEqualStrings(
        "<n>-<n>-<n>T<n>:<n>:<n>Z INFO request <n> took <n> ms id <uuid> at <path>",
        try maskOwned(
            arena,
            "2026-12-19T08:00:04Z INFO request 123 took 5 ms id " ++
                "550e8400-e29b-41d4-a716-446655440000 at /srv/a.log",
        ),
    );
    try expectEqualStrings(
        "[<n>:<n>:<n>] WARN <hex>",
        try maskOwned(arena, "[08:00:05] WARN 0xdead"),
    );
    try expectEqualStrings(
        "<n> hex <hex> quoted <str>",
        try maskOwned(arena, "1699999999 hex a1b2c3d4 quoted 'x y'"),
    );
}

test "template counts group repeated lines" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        "INFO a 1\n" ++
        "INFO a 2\n" ++
        "INFO a 3\n" ++
        "WARN b\n";
    var src = try testSource(arena, "counts.log", text);
    const summary = try summarize(arena, &src);

    try expectEqual(@as(usize, 2), summary.templates.len);
    try expectEqualStrings("INFO a <n>", summary.templates[0].template);
    try expectEqual(@as(u64, 3), summary.templates[0].count);
    try expectEqualStrings("WARN b", summary.templates[1].template);
    try expectEqual(@as(u64, 1), summary.templates[1].count);
}

test "first and last timestamps follow document order" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        "[08:00:05] INFO one\n" ++
        "2026-12-19T08:00:04Z DEBUG two\n" ++
        "[09:30:00] WARN three\n";
    var src = try testSource(arena, "times.log", text);
    const summary = try summarize(arena, &src);
    try expectEqualStrings("08:00:05", summary.first_time.?);
    try expectEqualStrings("09:30:00", summary.last_time.?);

    var untimed = try testSource(arena, "untimed.log", "INFO no clocks here\n");
    const no_times = try summarize(arena, &untimed);
    try expect(no_times.first_time == null);
    try expect(no_times.last_time == null);
}

test "a single-line log works" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "one.log", "2026-12-19T08:00:04Z INFO only line 42\n");
    const summary = try summarize(arena, &src);
    try expectEqual(@as(usize, 1), summary.templates.len);
    try expectEqual(@as(u64, 1), summary.templates[0].count);
    try expectEqual(@as(usize, 1), summary.levels.len);
    try expectEqualStrings("INFO", summary.levels[0].level);
    try expectEqualStrings("2026-12-19T08:00:04Z", summary.first_time.?);
    try expectEqualStrings("2026-12-19T08:00:04Z", summary.last_time.?);

    const root = try buildRoot(arena, &src);
    try expectEqual(@as(u64, 2), root.addr.line.end);
    const groups = try collectChildren(arena, root);
    try expectEqual(@as(usize, 1), groups.len);
    try expectEqual(@as(?u64, 1), groups[0].meta.element_count);
}

test "summary reports levels, templates and the time range" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        "2026-12-19T08:00:04Z INFO started\n" ++
        "[08:00:05] WARN retry 3 for /var/log/app.log\n" ++
        "1699999999 ERROR id 550e8400-e29b-41d4-a716-446655440000 failed\n" ++
        "2026-12-19T08:00:06+01:00 DEBUG \"hello world\"\n" ++
        "nothing to parse here\n" ++
        "INFO request 123 took 5 ms\n" ++
        "INFO request 456 took 7 ms\n";
    var src = try testSource(arena, "app.log", text);
    const summary = try summarize(arena, &src);

    try expectEqual(@as(usize, 4), summary.levels.len);
    try expectEqualStrings("DEBUG", summary.levels[0].level);
    try expectEqual(@as(u64, 1), summary.levels[0].count);
    try expectEqualStrings("INFO", summary.levels[1].level);
    try expectEqual(@as(u64, 3), summary.levels[1].count);
    try expectEqualStrings("WARN", summary.levels[2].level);
    try expectEqualStrings("ERROR", summary.levels[3].level);

    try expectEqual(@as(usize, 6), summary.templates.len);
    try expectEqual(@as(u64, 2), summary.templates[5].count);
    try expectEqualStrings("INFO request <n> took <n> ms", summary.templates[5].template);

    try expectEqualStrings("2026-12-19T08:00:04Z", summary.first_time.?);
    try expectEqualStrings("2026-12-19T08:00:06+01:00", summary.last_time.?);
    try expectEqual(@as(u64, 1), summary.unparsed);
}

test "groups are addressed at their first line" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "INFO a 1\nINFO a 2\nINFO b 3\n";
    var src = try testSource(arena, "app.log", text);
    const root = try buildRoot(arena, &src);

    try expectEqual(unit.UnitKind.file, root.kind);
    try expectEqual(@as(?u64, 2), root.meta.element_count);
    try expectEqual(@as(u64, 1), root.addr.line.start);
    try expectEqual(@as(u64, 4), root.addr.line.end);

    const groups = try collectChildren(arena, root);
    try expectEqual(@as(usize, 2), groups.len);
    try expectEqual(@as(u64, 1), groups[0].addr.line.start);
    try expectEqual(@as(u64, 2), groups[0].addr.line.end);
    try expectEqual(@as(?u64, 2), groups[0].meta.element_count);
    try expectEqual(@as(u64, 3), groups[1].addr.line.start);
}

test "empty input keeps a valid root address" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "empty.log", "");
    const root = try buildRoot(arena, &src);
    try expectEqual(@as(u64, 1), root.addr.line.start);
    try expectEqual(@as(u64, 2), root.addr.line.end);
    try expectEqual(.none, std.meta.activeTag(root.children));
}

/// Checks that every unit address under `root` parses with `Address.parse`.
fn expectAddressesParse(gpa: Allocator, root: Unit) !void {
    var tree = Tree.init(gpa, root);
    defer tree.deinit();
    var walk = tree.iterator();
    defer walk.deinit();
    var count: usize = 0;
    while (try walk.next()) |item| {
        var buffer: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try item.addr.format(&writer);
        _ = try address.parse(writer.buffered());
        count += 1;
    }
    try expect(count > 0);
}

test "property: every group address parses" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x5c7a_1060);
    const random = prng.random();
    const samples = [_][]const u8{
        "INFO started",
        "[08:00:05] WARN retry 3",
        "1699999999 ERROR boom",
        "2026-12-19T08:00:04Z DEBUG x",
        "plain line",
        "request 123 took 5 ms",
        "request 456 took 7 ms",
    };
    var round: u32 = 0;
    while (round < 50) : (round += 1) {
        var document: std.ArrayList(u8) = .empty;
        defer document.deinit(gpa);
        const line_count = random.intRangeAtMost(u32, 1, 8);
        for (0..line_count) |_| {
            try document.appendSlice(gpa, samples[random.uintLessThan(usize, samples.len)]);
            try document.append(gpa, '\n');
        }
        const text = document.items;

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        var src = try testSource(arena_state.allocator(), "prop.log", text);
        const root = try buildRoot(arena_state.allocator(), &src);
        try expectAddressesParse(gpa, root);
    }
}
