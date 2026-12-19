//! Format detection and dispatch: names a source's format, then builds its
//! root unit with the adapter that knows it.
//!
//! Detection is extension first, content second, because the same bytes can
//! be a markdown document or a log depending on the name. The sniffing order
//! is documented on `detect`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const binary = @import("formats/binary.zig");
const code = @import("formats/code.zig");
const csv = @import("formats/csv.zig");
const json_tree = @import("formats/json_tree.zig");
const jsonl = @import("formats/jsonl.zig");
const log = @import("formats/log.zig");
const markdown = @import("formats/markdown.zig");
const text = @import("formats/text.zig");
const transcript = @import("formats/transcript.zig");
const Source = @import("Source.zig");
const unit = @import("Unit.zig");
const Unit = unit.Unit;

/// Every format scry can name, whether or not an adapter exists yet.
pub const Format = enum {
    /// Plain text: no structure beyond lines.
    text,
    /// Markdown: headings, frontmatter, fenced code.
    markdown,
    /// JSON documents.
    json,
    /// Newline-delimited JSON.
    jsonl,
    /// Comma- or tab-separated records.
    csv,
    /// Application logs.
    log,
    /// Chat or tool transcripts.
    transcript,
    /// Programming language source.
    code,
    /// Anything that is not readable text.
    binary,
};

/// Failures from building a root unit: allocation, a JSON scan error, or a
/// code source whose extension names no vendored grammar.
pub const BuildError = Allocator.Error || error{UnsupportedFormat} || json_tree.BuildError ||
    code.BuildError;

/// Minimum share of printable bytes, in percent, for valid UTF-8 to count as
/// text rather than binary.
const printable_percent_min = 90;

/// Extension to format, matched case-insensitively. Any other extension falls
/// through to content sniffing.
const extension_table = [_]struct { extension: []const u8, format: Format }{
    .{ .extension = ".json", .format = .json },
    .{ .extension = ".jsonl", .format = .jsonl },
    .{ .extension = ".ndjson", .format = .jsonl },
    .{ .extension = ".md", .format = .markdown },
    .{ .extension = ".markdown", .format = .markdown },
    .{ .extension = ".csv", .format = .csv },
    .{ .extension = ".tsv", .format = .csv },
    .{ .extension = ".log", .format = .log },
    .{ .extension = ".txt", .format = .text },
    .{ .extension = ".transcript", .format = .transcript },
    .{ .extension = ".zig", .format = .code },
    .{ .extension = ".c", .format = .code },
    .{ .extension = ".h", .format = .code },
    .{ .extension = ".rs", .format = .code },
    .{ .extension = ".py", .format = .code },
    .{ .extension = ".ts", .format = .code },
    .{ .extension = ".tsx", .format = .code },
    .{ .extension = ".js", .format = .code },
    .{ .extension = ".go", .format = .code },
};

/// Returns the format of `content`, which was read from `path`.
///
/// Resolution order:
///
/// 1. The file extension, matched case-insensitively against the known table.
///    A `.txt` extension still yields a transcript when the content has role
///    prefixes.
/// 2. The first non-whitespace byte after an optional BOM: `{` is JSONL when
///    every non-blank line starts with `{` and there are at least two, and
///    JSON otherwise; `[` is JSON; `#` is markdown.
/// 3. Valid UTF-8 with at least `printable_percent_min` percent printable
///    bytes is a transcript when role prefixes are present, and text
///    otherwise; empty content counts as text.
/// 4. Everything else is binary.
pub fn detect(path: []const u8, content: []const u8) Format {
    if (formatFromExtension(path)) |format| {
        if (format == .text and transcript.looksLikeTranscript(content)) return .transcript;
        return format;
    }
    const body = bodyAfterPrefix(content);
    if (body.len > 0) {
        switch (body[0]) {
            '{' => return if (looksLikeJsonl(content)) .jsonl else .json,
            '[' => return .json,
            '#' => return .markdown,
            else => {},
        }
    }
    if (!Source.isUtf8(content)) return .binary;
    if (printablePercent(content) >= printable_percent_min) {
        if (transcript.looksLikeTranscript(content)) return .transcript;
        return .text;
    }
    return .binary;
}

/// Builds the root unit for `src`, dispatching on its format.
///
/// `format_override` wins over detection when it is not null. The returned
/// unit and everything reachable from it live in `arena`; `src` must outlive
/// them. A code source whose extension names no vendored grammar returns
/// `error.UnsupportedLanguage`.
pub fn buildRoot(
    arena: Allocator,
    src: *const Source,
    format_override: ?Format,
) BuildError!Unit {
    const index = try Source.LineIndex.init(arena, src.bytes());
    return buildRootWithIndex(arena, src, format_override, index);
}

/// `buildRoot` over an already-built line index.
///
/// The index must have been built over `src.bytes()`. The command layer
/// builds it once, from the sidecar when possible, and shares it with the
/// adapter, so a cache hit skips the scan everywhere rather than only at the
/// command level.
pub fn buildRootWithIndex(
    arena: Allocator,
    src: *const Source,
    format_override: ?Format,
    index: Source.LineIndex,
) BuildError!Unit {
    const format = format_override orelse detect(src.path(), src.bytes());
    return switch (format) {
        .text => text.buildRootWithIndex(arena, src, index),
        .markdown => markdown.buildRootWithIndex(arena, src, index),
        .json => json_tree.buildRootWithIndex(arena, src, index),
        .jsonl => jsonl.buildRootWithIndex(arena, src, index),
        .csv => csv.buildRootWithIndex(arena, src, index),
        .log => log.buildRootWithIndex(arena, src, index),
        .transcript => transcript.buildRootWithIndex(arena, src, index),
        .code => code.buildRootWithIndex(arena, src, index),
        .binary => binary.buildRootWithIndex(arena, src, index),
    };
}

/// Returns the format named by `path`'s extension, or null when it is absent
/// or unknown.
fn formatFromExtension(path: []const u8) ?Format {
    const extension = std.fs.path.extension(path);
    for (extension_table) |entry| {
        if (std.ascii.eqlIgnoreCase(extension, entry.extension)) return entry.format;
    }
    return null;
}

/// Returns whether `content` looks like newline-delimited JSON: at least two
/// non-blank lines, each starting with `{`.
///
/// This is the content half of JSONL detection and deliberately weak: it only
/// separates the common object-per-line files from a single pretty-printed
/// JSON object. The extension still wins, and full validation is the
/// adapter's job.
fn looksLikeJsonl(content: []const u8) bool {
    const after_bom = if (std.mem.startsWith(u8, content, Source.bom))
        content[Source.bom.len..]
    else
        content;
    var lines: usize = 0;
    var rest = after_bom;
    while (rest.len > 0) {
        const newline = std.mem.indexOfScalar(u8, rest, '\n');
        const line = if (newline) |position| rest[0..position] else rest;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) {
            if (trimmed[0] != '{') return false;
            lines += 1;
        }
        rest = if (newline) |position| rest[position + 1 ..] else rest[rest.len..];
    }
    return lines >= 2;
}

/// Skips an optional BOM and leading ASCII whitespace.
fn bodyAfterPrefix(content: []const u8) []const u8 {
    const after_bom = if (std.mem.startsWith(u8, content, Source.bom))
        content[Source.bom.len..]
    else
        content;
    return std.mem.trimStart(u8, after_bom, " \t\r\n");
}

/// Returns the truncated percentage of printable bytes in `content`.
///
/// Every non-ASCII byte counts as printable here; UTF-8 validity is checked
/// apart. Empty content is 100 percent printable.
fn printablePercent(content: []const u8) u32 {
    if (content.len == 0) return 100;
    var printable: usize = 0;
    for (content) |byte| {
        if (isPrintable(byte)) printable += 1;
    }
    // The quotient is at most 100, so the narrowing cast cannot fail.
    return @intCast(@as(u128, printable) * 100 / content.len);
}

/// Returns whether `byte` is printable or ordinary whitespace.
fn isPrintable(byte: u8) bool {
    if (byte >= 0x80) return true;
    if (byte == '\t' or byte == '\n' or byte == '\r') return true;
    return byte >= 0x20 and byte != 0x7f;
}

/// Returns a source over an arena-owned copy of `content` for a test.
fn testSource(arena: Allocator, path: []const u8, content: []const u8) !Source {
    return .{
        .path_name = path,
        .bom_len = 0,
        .storage = .{ .owned = try arena.dupe(u8, content) },
    };
}

test "detect prefers a known extension" {
    const cases = [_]struct { path: []const u8, content: []const u8, format: Format }{
        .{ .path = "a.json", .content = "# not markdown", .format = .json },
        .{ .path = "a.jsonl", .content = "", .format = .jsonl },
        .{ .path = "a.ndjson", .content = "", .format = .jsonl },
        .{ .path = "a.md", .content = "{}", .format = .markdown },
        .{ .path = "a.markdown", .content = "", .format = .markdown },
        .{ .path = "a.csv", .content = "", .format = .csv },
        .{ .path = "a.tsv", .content = "", .format = .csv },
        .{ .path = "a.log", .content = "", .format = .log },
        .{ .path = "a.transcript", .content = "", .format = .transcript },
        .{ .path = "a.txt", .content = "\xFF", .format = .text },
        .{ .path = "a.zig", .content = "", .format = .code },
        .{ .path = "a.tsx", .content = "", .format = .code },
        .{ .path = "A.JSON", .content = "", .format = .json },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.format, detect(case.path, case.content));
    }
}

test "detect sniffs content when the extension is unknown" {
    const cases = [_]struct { content: []const u8, format: Format }{
        .{ .content = "{\"a\": 1}", .format = .json },
        .{ .content = "{\"a\": 1}\n{\"b\": 2}\n", .format = .jsonl },
        .{ .content = "{}\n\n{}", .format = .jsonl },
        .{ .content = "{\n  \"a\": 1\n}", .format = .json },
        .{ .content = "  [1, 2]", .format = .json },
        .{ .content = "\xEF\xBB\xBF{\"a\": 1}", .format = .json },
        .{ .content = "# Title", .format = .markdown },
        .{ .content = "\n\t# Title", .format = .markdown },
        .{ .content = "plain words\n", .format = .text },
        .{ .content = "", .format = .text },
        .{ .content = "h\xC3\xA9llo", .format = .text },
        .{ .content = "\x00\x01\x02", .format = .binary },
        .{ .content = "\xFF text", .format = .binary },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.format, detect("-", case.content));
    }
}

test "buildRoot dispatches every format" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "notes.txt", "# not markdown by name\n");

    const text_root = try buildRoot(arena, &src, null);
    try std.testing.expectEqual(unit.UnitKind.file, text_root.kind);
    try std.testing.expectEqual(.none, std.meta.activeTag(text_root.children.eager[0].children));

    const markdown_root = try buildRoot(arena, &src, .markdown);
    const first_heading = markdown_root.children.eager[0];
    try std.testing.expectEqual(unit.UnitKind.heading, first_heading.kind);
    try std.testing.expectEqualStrings("not markdown by name", first_heading.label);

    var json_src = try testSource(arena, "a.json", "{\"a\":1}");
    const json_root = try buildRoot(arena, &json_src, null);
    try std.testing.expectEqual(unit.UnitKind.object, json_root.kind);

    var jsonl_src = try testSource(arena, "a.jsonl", "{\"a\":1}\n{\"b\":2}\n");
    const jsonl_root = try buildRoot(arena, &jsonl_src, null);
    try std.testing.expectEqual(unit.UnitKind.array, jsonl_root.kind);
    try std.testing.expectEqual(@as(?u64, 2), jsonl_root.meta.element_count);

    var csv_src = try testSource(arena, "a.csv", "name,v\n1,2\n");
    const csv_root = try buildRoot(arena, &csv_src, null);
    try std.testing.expectEqual(unit.UnitKind.array, csv_root.kind);
    try std.testing.expectEqual(@as(?u64, 1), csv_root.meta.element_count);

    var log_src = try testSource(arena, "a.log", "2026-12-19T08:00:04Z INFO started\n");
    const log_root = try buildRoot(arena, &log_src, null);
    try std.testing.expectEqual(unit.UnitKind.file, log_root.kind);
    try std.testing.expectEqual(@as(?u64, 1), log_root.meta.element_count);

    var transcript_src = try testSource(arena, "a.transcript", "user: hi\nassistant: hello\n");
    const transcript_root = try buildRoot(arena, &transcript_src, null);
    try std.testing.expectEqual(unit.UnitKind.file, transcript_root.kind);
    try std.testing.expectEqual(@as(?u64, 2), transcript_root.meta.element_count);

    var binary_src = try testSource(arena, "a.bin", "\x89PNG\r\n\x1a\n");
    const binary_root = try buildRoot(arena, &binary_src, null);
    try std.testing.expectEqual(unit.UnitKind.file, binary_root.kind);
    try std.testing.expectEqualStrings("png", binary_root.meta.type_name.?);

    var code_src = try testSource(arena, "a.zig", "pub fn f() void {}\n");
    const code_root = try buildRoot(arena, &code_src, null);
    try std.testing.expectEqual(unit.UnitKind.file, code_root.kind);
    try std.testing.expectEqualStrings("zig", code_root.meta.type_name.?);
    try std.testing.expectEqual(@as(?u64, 1), code_root.meta.element_count);

    // A code extension with no vendored grammar is reported, not guessed at.
    try std.testing.expectError(error.UnsupportedLanguage, buildRoot(arena, &src, .code));
}

test "detect sniffs transcripts before the text fallback" {
    const transcript_text = "user: hi\nassistant: hello\n";
    try std.testing.expectEqual(Format.transcript, detect("-", transcript_text));
    try std.testing.expectEqual(Format.transcript, detect("notes.txt", transcript_text));
    try std.testing.expectEqual(Format.text, detect("-", "plain words\n"));
}

test {
    // The adapter files live under `formats/`, so referencing them here is
    // what includes their tests when this file is the test root.
    _ = @import("formats/binary.zig");
    _ = @import("formats/code.zig");
    _ = @import("formats/csv.zig");
    _ = @import("formats/json_tree.zig");
    _ = @import("formats/jsonl.zig");
    _ = @import("formats/log.zig");
    _ = @import("formats/markdown.zig");
    _ = @import("formats/text.zig");
    _ = @import("formats/transcript.zig");
}
