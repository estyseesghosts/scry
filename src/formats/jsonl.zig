//! The JSONL adapter: newline-delimited JSON as a lazy unit tree, plus
//! schema inference across records.
//!
//! A JSONL document is a sequence of lines, each holding one JSON value. Blank
//! lines are skipped and never count as records. The root unit is addressed
//! `$`, has kind `.array`, and its children are one unit per non-blank line in
//! document order: a `.record` unit for a line that parses as exactly one JSON
//! value, or a `.lines` unit labelled "bad json" addressed `L<n>-<n+1>` for a
//! line that does not. Bad lines are never dropped silently: they stay in the
//! tree, and `countBadRecords` returns how many there are without allocating.
//!
//! # Addresses
//!
//! Two numbering schemes meet here. The JSON path `$[N]` is the 0-based
//! position of a line among the non-blank lines, the same index the JSON
//! adapter gives array elements, so `Tree`'s positional lookup finds it.
//! The record address is the half-open range `rec:N-N+1` over the valid
//! records only, with `N` also 0-based: matching `$[N]` keeps one number
//! meaningful across both address kinds, and the half-open form matches how
//! lines and byte ranges are spelled. In a file with no bad lines the two
//! agree; after a bad line they diverge, because `$[N]` still counts the bad
//! line and `rec:N` does not.
//!
//! A record's fields are addressed as `$[N].key`, extending the line's JSON
//! path, and nested values continue with `[i]` or `.key`. A field path
//! resolves through `Tree.resolve` whenever the line at `N` is a valid JSON
//! container; on a bad line `$[N]` resolves to the bad-json unit, which has no
//! children.
//!
//! # Schema inference
//!
//! `inferSchema` merges one `FieldSummary` per field across every valid
//! record: the union of value types, how many records had the field, how many
//! of those were null, numeric min/max, and a few distinct sample values.
//! Object members nest by dotted path (`message.role`); arrays are summarized
//! as arrays without descending into their elements. The field table is
//! capped at `field_cap_max` entries: past that, every dropped field merges
//! into one `<other>` summary so the truncation stays visible. Samples are
//! capped at `sample_cap_max` distinct values and borrow the source text.
//! Memory is bounded by those caps and by JSON nesting depth, never by the
//! file size.

const std = @import("std");
const Allocator = std.mem.Allocator;

const address = @import("../Address.zig");
const Source = @import("../Source.zig");
const Tree = @import("../Tree.zig");
const unit = @import("../Unit.zig");
const json_spans = @import("json_spans.zig");

const Unit = unit.Unit;

/// Failures from building a JSONL root: allocation only.
///
/// A line that is not valid JSON is data, not an error: it becomes a bad-json
/// unit in the tree and is counted by `inferSchema`.
pub const BuildError = Allocator.Error;

/// Maximum distinct field summaries `inferSchema` keeps before the overflow
/// summary absorbs the rest. Bounded so a large file cannot grow the table
/// without limit.
pub const field_cap_max: usize = 100_000;

/// Maximum distinct sample values kept per field.
pub const sample_cap_max: usize = 8;

/// Name of the summary that absorbs fields past the cap.
///
/// It only appears when the cap was reached, always as the last entry of
/// `Schema.fields`, and its `present` counts every dropped field occurrence.
/// A real key spelled the same way would sit next to it as its own summary.
pub const overflow_field_name = "<other>";

/// The set of JSON value types a field held, one bit each.
///
/// The bits follow the packed struct's field order: `null` is the lowest and
/// `object` the highest. Unknown type names are ignored.
pub const TypeSet = packed struct(u6) {
    null: bool = false,
    boolean: bool = false,
    number: bool = false,
    string: bool = false,
    array: bool = false,
    object: bool = false,

    /// Returns a copy of the set with the bit for `type_name` set.
    pub fn with(self: TypeSet, type_name: []const u8) TypeSet {
        var result = self;
        if (std.mem.eql(u8, type_name, "null")) {
            result.null = true;
        } else if (std.mem.eql(u8, type_name, "boolean")) {
            result.boolean = true;
        } else if (std.mem.eql(u8, type_name, "number")) {
            result.number = true;
        } else if (std.mem.eql(u8, type_name, "string")) {
            result.string = true;
        } else if (std.mem.eql(u8, type_name, "array")) {
            result.array = true;
        } else if (std.mem.eql(u8, type_name, "object")) {
            result.object = true;
        }
        return result;
    }

    /// Returns whether no type bit is set.
    pub fn isEmpty(self: TypeSet) bool {
        return !self.null and !self.boolean and !self.number and
            !self.string and !self.array and !self.object;
    }
};

/// Merged facts about one field across every record.
pub const FieldSummary = struct {
    /// The field name: a top-level key, or a dotted path for a nested object
    /// member. Keys are decoded, so a key containing a dot is
    /// indistinguishable from nesting.
    name: []const u8,
    /// Union of the value types seen for this field, null included.
    types: TypeSet = .{},
    /// Records in which the key appeared, null values included.
    present: u64 = 0,
    /// Occurrences of a JSON null as the field's value.
    nulls: u64 = 0,
    /// Smallest numeric value, kept only when every non-null value was a
    /// number; null otherwise.
    min: ?f64 = null,
    /// Largest numeric value, under the same rule as `min`.
    max: ?f64 = null,
    /// Up to `sample_cap_max` distinct non-null scalar values, as raw JSON
    /// text borrowed from the source.
    samples: []const []const u8 = &.{},
};

/// The merged schema of a JSONL document.
pub const Schema = struct {
    /// One summary per field, in first-seen order, capped at `field_cap_max`
    /// plus the optional overflow summary.
    fields: []const FieldSummary,
    /// Lines that parsed as exactly one JSON value.
    records: u64,
    /// Lines that did not. Together with `records` this is the non-blank line
    /// count, which is the root's `element_count`.
    bad_records: u64,
};

/// Builds the root unit for a JSONL source.
///
/// The root is addressed `$`, has kind `.array`, spans the whole document
/// (minus a BOM), and reports the non-blank line count as `element_count`.
/// Its children are lazy: each is a record or a bad-json unit, materialized
/// only when a walk visits it. Record `N` is addressed `rec:N-N+1` and its
/// fields `$[N].key`; bad lines are addressed by their 1-based line range.
///
/// Everything returned lives in `arena`; `src` must outlive it because spans
/// and labels borrow its bytes.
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
    const text = src.bytes();
    var line: u64 = 1;
    var records: u64 = 0;
    while (nextNonBlankLine(index, text, &line)) |_| records += 1;

    const resolver = try arena.create(RootResolver);
    resolver.* = .{ .text = text, .index = index };
    return .{
        .addr = .{ .json_path = "$" },
        .kind = .array,
        .label = src.path(),
        .span = spanOf(index, @intCast(src.bom_len), text.len),
        .meta = .{ .type_name = "jsonl", .element_count = records, .level = 0 },
        .children = .{ .lazy = .{ .context = resolver, .next_fn = RootResolver.next } },
    };
}

/// Counts the non-blank lines that are not exactly one JSON value.
///
/// Allocates nothing, so it is usable without an arena, and rescans the
/// source instead of sharing state with `buildRoot`. Saturates at
/// `maxInt(u32)`, the line-number ceiling.
pub fn countBadRecords(src: *const Source) u32 {
    const text = src.bytes();
    var count: u32 = 0;
    var offset: usize = src.bom_len;
    while (offset < text.len) {
        const newline = std.mem.indexOfScalar(u8, text[offset..], '\n');
        const end = if (newline) |position| offset + position else text.len;
        var line_end = end;
        if (line_end > offset and text[line_end - 1] == '\r') line_end -= 1;
        if (!isBlank(text, offset, line_end) and
            recordValueSpan(text, offset, line_end) == null)
        {
            count +|= 1;
        }
        offset = end + 1;
    }
    return count;
}

/// Infers a merged schema over every valid record in `src`.
///
/// One `FieldSummary` per field name, in first-seen order. `records` counts
/// valid records and `bad_records` counts lines that were not JSON; together
/// they are the non-blank line count that `buildRoot` puts in the root's
/// `element_count`. Only object records contribute fields. All returned
/// slices are arena-owned except `samples`, which borrow the source text.
pub fn inferSchema(arena: Allocator, src: *const Source) InferError!Schema {
    return inferSchemaWithOptions(arena, src, .{});
}

/// Failures from `inferSchema`: allocation, or a scan error from bytes that
/// already passed validation (impossible in practice).
pub const InferError = Allocator.Error || json_spans.ScanError;

/// Settings for `inferSchemaWithOptions`, which tests use to exercise the cap.
const InferOptions = struct {
    /// Maximum distinct field summaries, before the overflow summary.
    field_cap: usize = field_cap_max,
};

/// `inferSchema` with an explicit field cap, clamped so every index fits in a
/// `u32`.
fn inferSchemaWithOptions(
    arena: Allocator,
    src: *const Source,
    options: InferOptions,
) InferError!Schema {
    const text = src.bytes();
    const index = try Source.LineIndex.init(arena, text);
    var state: InferState = .{
        .arena = arena,
        .text = text,
        .field_cap = @intCast(@min(options.field_cap, std.math.maxInt(u32) - 1)),
    };
    var line: u64 = 1;
    while (nextNonBlankLine(index, text, &line)) |line_number| {
        const span = index.span(line_number);
        const value = recordValueSpan(text, span.start, span.end) orelse {
            state.bad_records += 1;
            continue;
        };
        state.records += 1;
        try state.record(value);
    }
    return state.finish();
}

/// Builds a unit span from byte offsets, mapping them through `index`.
///
/// The line range is half-open. A zero-width span covers no line, so its start
/// and end line are equal.
fn spanOf(index: Source.LineIndex, start: u64, end: u64) unit.Span {
    const line_start = index.lineOf(start);
    if (end <= start) {
        return .{ .start = start, .end = end, .line_start = line_start, .line_end = line_start };
    }
    return .{
        .start = start,
        .end = end,
        .line_start = line_start,
        .line_end = index.lineOf(end - 1) +| 1,
    };
}

/// Returns whether `[start, end)` holds only spaces, tabs and carriage
/// returns.
fn isBlank(text: []const u8, start: u64, end: u64) bool {
    return std.mem.trim(u8, text[@intCast(start)..@intCast(end)], " \t\r").len == 0;
}

/// Returns whether `byte` is JSON whitespace.
fn isSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

/// Returns the span of the single JSON value on the line `[start, end)`, or
/// null when the line is not exactly one valid JSON value.
///
/// The value must end inside the line: a container left open on one line and
/// closed on the next is a bad record, not a record spanning lines.
fn recordValueSpan(text: []const u8, start: u64, end: u64) ?json_spans.Span {
    const value_end = json_spans.skipValue(text, start, null) catch return null;
    if (value_end > end) return null;
    const rest = text[@intCast(value_end)..@intCast(end)];
    if (std.mem.trim(u8, rest, " \t\r").len != 0) return null;
    var value_start = start;
    while (value_start < end and isSpace(text[@intCast(value_start)])) value_start += 1;
    return .{ .start = value_start, .end = value_end };
}

/// Finds the next non-blank line at or after `cursor.*`, advances the cursor
/// past it, and returns its 1-based number, or null at the end of the source.
///
/// The cursor is a `u64` so advancing past the last `u32` line cannot
/// overflow.
fn nextNonBlankLine(index: Source.LineIndex, text: []const u8, cursor: *u64) ?u32 {
    while (cursor.* <= index.count()) {
        const line: u32 = @intCast(cursor.*);
        cursor.* += 1;
        const span = index.span(line);
        if (!isBlank(text, span.start, span.end)) return line;
    }
    return null;
}

/// Returns the unit kind of a container type name, or null for a scalar.
fn containerKind(type_name: []const u8) ?unit.UnitKind {
    if (std.mem.eql(u8, type_name, "object")) return .object;
    if (std.mem.eql(u8, type_name, "array")) return .array;
    return null;
}

/// Failures materializing one unit: allocation, or bytes that are malformed
/// despite line validation.
const ChildError = Allocator.Error || json_spans.ScanError;

/// Walks the non-blank lines in order, yielding one unit per line: a record
/// for valid JSON, a bad-json lines unit otherwise.
const RootResolver = struct {
    text: []const u8,
    index: Source.LineIndex,
    /// Next 1-based line to inspect.
    line: u64 = 1,
    /// Ordinal of the next valid record, 0-based.
    record: u64 = 0,
    /// Position of the next non-blank line, 0-based, which is `$[N]`.
    position: u64 = 0,

    fn next(context: *anyopaque, arena: Allocator) ChildError!?Unit {
        // The lazy contract stores this resolver behind a type-erased pointer,
        // so the cast restores the type it was created with.
        const self: *RootResolver = @ptrCast(@alignCast(context));
        while (nextNonBlankLine(self.index, self.text, &self.line)) |line| {
            const span = self.index.span(line);
            const position = self.position;
            self.position += 1;
            if (recordValueSpan(self.text, span.start, span.end)) |value| {
                const ordinal = self.record;
                self.record += 1;
                return try recordUnit(
                    arena,
                    self.text,
                    self.index,
                    span,
                    value,
                    ordinal,
                    position,
                );
            }
            return badUnit(self.index, line, span);
        }
        return null;
    }
};

/// Builds the unit for one valid record: address `rec:N`, kind `.record`,
/// span of the whole line, and lazy children over the JSON value when it is a
/// container.
fn recordUnit(
    arena: Allocator,
    text: []const u8,
    index: Source.LineIndex,
    line_span: Source.Span,
    value: json_spans.Span,
    ordinal: u64,
    position: u64,
) ChildError!Unit {
    const type_name = json_spans.typeOf(text, value) orelse return error.UnexpectedByte;
    var children: unit.Children = .none;
    if (containerKind(type_name)) |kind| {
        const path = try std.fmt.allocPrint(arena, "$[{d}]", .{position});
        children = try lazyChildren(arena, .{
            .text = text,
            .index = index,
            .span = value,
            .path = path,
            .level = 2,
            .is_object = kind == .object,
        });
    }
    return .{
        .addr = .{ .record = .{ .start = ordinal, .end = ordinal + 1 } },
        .kind = .record,
        .label = type_name,
        .span = spanOf(index, line_span.start, line_span.end),
        .meta = .{ .type_name = type_name, .level = 1 },
        .children = children,
    };
}

/// Builds the unit for a line that is not one JSON value: kind `.lines`,
/// label "bad json", addressed by its 1-based line range.
fn badUnit(index: Source.LineIndex, line: u32, line_span: Source.Span) Unit {
    return .{
        .addr = .{ .line = .{ .start = line, .end = line +| 1 } },
        .kind = .lines,
        .label = "bad json",
        .span = spanOf(index, line_span.start, line_span.end),
        .meta = .{ .level = 1 },
        .children = .none,
    };
}

/// Everything one lazy container needs to enumerate its children.
const Container = struct {
    text: []const u8,
    index: Source.LineIndex,
    span: json_spans.Span,
    /// The container's own path, which child paths extend.
    path: []const u8,
    /// `meta.level` for the children this resolver yields.
    level: u32,
    is_object: bool,
};

/// Allocates a resolver in `arena` for `container`'s children.
fn lazyChildren(arena: Allocator, container: Container) Allocator.Error!unit.Children {
    const resolver = try arena.create(ContainerResolver);
    resolver.* = .{
        .text = container.text,
        .index = container.index,
        .cursor = container.span.start + 1,
        .path = container.path,
        .level = container.level,
        .is_object = container.is_object,
    };
    return .{ .lazy = .{ .context = resolver, .next_fn = ContainerResolver.next } };
}

/// Enumerates the members of one JSON container as lazy units, extending a
/// path prefix: object members get `.key` or `["quoted key"]`, array
/// elements get `[i]`.
const ContainerResolver = struct {
    text: []const u8,
    index: Source.LineIndex,
    /// Scan position: just inside the opener, then past each yielded child.
    cursor: u64,
    path: []const u8,
    level: u32,
    is_object: bool,
    /// Position of the next array element.
    element_index: u64 = 0,

    fn next(context: *anyopaque, arena: Allocator) ChildError!?Unit {
        // The lazy contract stores this resolver behind a type-erased pointer,
        // so the cast restores the type it was created with.
        const self: *ContainerResolver = @ptrCast(@alignCast(context));
        const child = (try json_spans.nextChild(self.text, &self.cursor, null)) orelse
            return null;
        return try self.childUnit(arena, child);
    }

    /// Builds one child unit from a span pair, with its own lazy children when
    /// the value is a container.
    fn childUnit(
        self: *ContainerResolver,
        arena: Allocator,
        child: json_spans.ChildSpan,
    ) ChildError!Unit {
        const type_name = json_spans.typeOf(self.text, child.value) orelse
            return error.UnexpectedByte;
        const kind: unit.UnitKind = containerKind(type_name) orelse .field;

        var label: []const u8 = undefined;
        var path: []const u8 = undefined;
        if (self.is_object) {
            const key_span = child.key orelse return error.UnexpectedByte;
            const raw = self.text[@intCast(key_span.start)..@intCast(key_span.end)];
            label = try keyLabel(arena, raw);
            path = try objectPath(arena, self.path, label);
        } else {
            const position = self.element_index;
            self.element_index += 1;
            label = try std.fmt.allocPrint(arena, "{d}", .{position});
            path = try std.fmt.allocPrint(arena, "{s}[{d}]", .{ self.path, position });
        }

        var children: unit.Children = .none;
        if (containerKind(type_name)) |container_kind| {
            children = try lazyChildren(arena, .{
                .text = self.text,
                .index = self.index,
                .span = child.value,
                .path = path,
                .level = self.level + 1,
                .is_object = container_kind == .object,
            });
        }
        return .{
            .addr = .{ .json_path = path },
            .kind = kind,
            .label = label,
            .span = spanOf(self.index, child.value.start, child.value.end),
            .meta = .{ .type_name = type_name, .level = self.level },
            .children = children,
        };
    }
};

/// Decodes a raw JSON key string, quotes included, into label text.
///
/// A key without escapes borrows the source; otherwise the decoded copy is
/// allocated in `arena`. The tokenizer has already validated the escapes, but
/// malformed input still returns `error.InvalidString` rather than panicking.
fn keyLabel(arena: Allocator, raw: []const u8) ChildError![]const u8 {
    if (raw.len < 2) return error.InvalidString;
    const content = raw[1 .. raw.len - 1];
    if (std.mem.indexOfScalar(u8, content, '\\') == null) return content;
    var out: std.ArrayList(u8) = .empty;
    try decodeKeyContent(arena, &out, content);
    return out.toOwnedSlice(arena);
}

/// Extends `parent` with one object key, quoting it when the path grammar
/// needs it. The result is allocated in `arena`.
fn objectPath(arena: Allocator, parent: []const u8, key: []const u8) Allocator.Error![]const u8 {
    if (!needsQuotedKey(key)) return std.fmt.allocPrint(arena, "{s}.{s}", .{ parent, key });
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, parent);
    try out.appendSlice(arena, "[\"");
    try appendQuotedKey(arena, &out, key);
    try out.appendSlice(arena, "\"]");
    return out.toOwnedSlice(arena);
}

/// Returns whether `key` cannot be written as a bare `.key` step.
///
/// The same rule as the JSON adapter: a key is bare when it is non-empty and
/// holds none of `.`, `[`, `]`, `"`, `\` or a control byte.
fn needsQuotedKey(key: []const u8) bool {
    if (key.len == 0) return true;
    for (key) |c| {
        switch (c) {
            '.', '[', ']', '"', '\\' => return true,
            else => if (c < 0x20) return true,
        }
    }
    return false;
}

/// Writes `key` escaped for the inside of a `["..."]` path step.
fn appendQuotedKey(
    arena: Allocator,
    out: *std.ArrayList(u8),
    key: []const u8,
) Allocator.Error!void {
    const hex = "0123456789abcdef";
    for (key) |c| switch (c) {
        '"' => try out.appendSlice(arena, "\\\""),
        '\\' => try out.appendSlice(arena, "\\\\"),
        0x08 => try out.appendSlice(arena, "\\b"),
        0x0c => try out.appendSlice(arena, "\\f"),
        '\n' => try out.appendSlice(arena, "\\n"),
        '\r' => try out.appendSlice(arena, "\\r"),
        '\t' => try out.appendSlice(arena, "\\t"),
        0x00...0x07, 0x0b, 0x0e...0x1f => {
            try out.appendSlice(arena, "\\u00");
            try out.append(arena, hex[c >> 4]);
            try out.append(arena, hex[c & 0xf]);
        },
        else => try out.append(arena, c),
    };
}

/// Failures decoding a JSON string's content: malformed escapes or
/// allocation.
const KeyError = Allocator.Error || error{InvalidString};

/// Appends the decoded text of a JSON string's content, quotes excluded.
///
/// Mirrors the JSON adapter's key decoding: short escapes, `\uXXXX` with
/// surrogate pairs, and `error.InvalidString` for anything malformed.
fn decodeKeyContent(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    content: []const u8,
) KeyError!void {
    var i: usize = 0;
    while (i < content.len) {
        const byte = content[i];
        if (byte != '\\') {
            try out.append(gpa, byte);
            i += 1;
            continue;
        }
        if (i + 1 >= content.len) return error.InvalidString;
        const escape = content[i + 1];
        switch (escape) {
            '"' => {
                try out.append(gpa, '"');
                i += 2;
            },
            '\\' => {
                try out.append(gpa, '\\');
                i += 2;
            },
            '/' => {
                try out.append(gpa, '/');
                i += 2;
            },
            'b' => {
                try out.append(gpa, 0x08);
                i += 2;
            },
            'f' => {
                try out.append(gpa, 0x0c);
                i += 2;
            },
            'n' => {
                try out.append(gpa, '\n');
                i += 2;
            },
            'r' => {
                try out.append(gpa, '\r');
                i += 2;
            },
            't' => {
                try out.append(gpa, '\t');
                i += 2;
            },
            'u' => {
                const code = try hex4(content, i + 2);
                var codepoint: u21 = code;
                var consumed: usize = 6;
                if (code >= 0xd800 and code <= 0xdbff) {
                    // A high surrogate must pair with a following low one.
                    if (i + 12 > content.len or
                        content[i + 6] != '\\' or content[i + 7] != 'u')
                    {
                        return error.InvalidString;
                    }
                    const low = try hex4(content, i + 8);
                    if (low < 0xdc00 or low > 0xdfff) return error.InvalidString;
                    codepoint = 0x10000 +
                        (@as(u21, code - 0xd800) << 10) +
                        (low - 0xdc00);
                    consumed = 12;
                } else if (code >= 0xdc00 and code <= 0xdfff) {
                    return error.InvalidString;
                }
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(codepoint, &buf) catch
                    return error.InvalidString;
                try out.appendSlice(gpa, buf[0..len]);
                i += consumed;
            },
            else => return error.InvalidString,
        }
    }
}

/// Reads four hex digits at `start`, which must end by the content's end.
fn hex4(content: []const u8, start: usize) error{InvalidString}!u16 {
    if (start + 4 > content.len) return error.InvalidString;
    var value: u16 = 0;
    for (content[start .. start + 4]) |c| {
        const digit: u16 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return error.InvalidString,
        };
        value = value * 16 + digit;
    }
    return value;
}

/// One level of the object walk: an open container and the length of its path
/// prefix in `InferState.path_buf`.
const Frame = struct {
    cursor: u64,
    path_len: usize,
};

/// The samples kept for one field, allocated only once a sample arrives.
const Samples = struct {
    /// Only `items[0..len]` is ever read.
    items: [sample_cap_max][]const u8 = undefined,
    len: usize = 0,
};

/// Mutable state of one schema inference pass.
///
/// Every allocation goes through the arena, so the pass is freed at once. The
/// field table and the per-field sample buffers are the only structures that
/// grow with the number of fields, and both stop at their cap.
const InferState = struct {
    arena: Allocator,
    text: []const u8,
    field_cap: u32,
    fields: std.ArrayList(FieldSummary) = .empty,
    /// `true` while every non-null value of the field was a number.
    all_numeric: std.ArrayList(bool) = .empty,
    /// Samples per field, allocated on the first sample.
    sample_bufs: std.ArrayList(?*Samples) = .empty,
    by_name: std.StringHashMapUnmanaged(u32) = .empty,
    /// Path of the object currently being walked; frames index into it.
    path_buf: std.ArrayList(u8) = .empty,
    /// Reused buffer for decoding escaped keys.
    key_buf: std.ArrayList(u8) = .empty,
    records: u64 = 0,
    bad_records: u64 = 0,
    /// Index of the overflow summary, once it exists.
    overflow: ?u32 = null,

    /// Merges one record's object fields. Non-object records contribute
    /// nothing; arrays are recorded as arrays and not descended.
    fn record(self: *InferState, value: json_spans.Span) InferError!void {
        const type_name = json_spans.typeOf(self.text, value) orelse return;
        if (!std.mem.eql(u8, type_name, "object")) return;
        self.path_buf.clearRetainingCapacity();
        var stack: [json_spans.depth_max]Frame = undefined;
        stack[0] = .{ .cursor = value.start + 1, .path_len = 0 };
        var depth: usize = 1;
        while (depth > 0) {
            const frame = &stack[depth - 1];
            self.path_buf.shrinkRetainingCapacity(frame.path_len);
            const child = (try json_spans.nextChild(self.text, &frame.cursor, null)) orelse {
                depth -= 1;
                continue;
            };
            const key_span = child.key orelse continue;
            const raw_key = self.text[@intCast(key_span.start)..@intCast(key_span.end)];
            try self.appendPath(frame.path_len, raw_key);
            const child_type = json_spans.typeOf(self.text, child.value) orelse continue;
            const field_index = try self.field(self.path_buf.items);
            try self.merge(field_index, child.value, child_type);
            if (std.mem.eql(u8, child_type, "object") and depth < stack.len) {
                stack[depth] = .{
                    .cursor = child.value.start + 1,
                    .path_len = self.path_buf.items.len,
                };
                depth += 1;
            }
        }
    }

    /// Appends `raw_key` (quoted JSON text) to the path after `parent_len`,
    /// with a dot separator below the top level.
    fn appendPath(
        self: *InferState,
        parent_len: usize,
        raw_key: []const u8,
    ) Allocator.Error!void {
        if (parent_len > 0) try self.path_buf.append(self.arena, '.');
        const content = if (raw_key.len >= 2) raw_key[1 .. raw_key.len - 1] else raw_key;
        if (std.mem.indexOfScalar(u8, content, '\\') == null) {
            try self.path_buf.appendSlice(self.arena, content);
            return;
        }
        self.key_buf.clearRetainingCapacity();
        // The tokenizer already validated the escapes; a rejection here is
        // impossible for a record that passed validation, so fall back to the
        // raw bytes rather than failing inference on a key.
        decodeKeyContent(self.arena, &self.key_buf, content) catch {
            try self.path_buf.appendSlice(self.arena, content);
            return;
        };
        try self.path_buf.appendSlice(self.arena, self.key_buf.items);
    }

    /// Returns the summary index for `name`, creating it or folding it into
    /// the overflow summary when the table is full.
    fn field(self: *InferState, name: []const u8) Allocator.Error!u32 {
        if (self.by_name.get(name)) |existing| return existing;
        if (self.fields.items.len >= self.field_cap) return self.overflowField();
        const index: u32 = @intCast(self.fields.items.len);
        const owned = try self.arena.dupe(u8, name);
        try self.fields.append(self.arena, .{ .name = owned });
        try self.all_numeric.append(self.arena, true);
        try self.sample_bufs.append(self.arena, null);
        try self.by_name.put(self.arena, owned, index);
        return index;
    }

    /// Returns the index of the overflow summary, creating it at the end of the
    /// table on first use.
    fn overflowField(self: *InferState) Allocator.Error!u32 {
        if (self.overflow) |index| return index;
        // The cap is below maxInt(u32), so the index always fits.
        const index: u32 = @intCast(self.fields.items.len);
        try self.fields.append(self.arena, .{ .name = overflow_field_name });
        try self.all_numeric.append(self.arena, false);
        try self.sample_bufs.append(self.arena, null);
        self.overflow = index;
        return index;
    }

    /// Folds one value into the summary at `index`.
    fn merge(
        self: *InferState,
        index: u32,
        value: json_spans.Span,
        type_name: []const u8,
    ) Allocator.Error!void {
        const summary = &self.fields.items[index];
        summary.present += 1;
        summary.types = summary.types.with(type_name);
        if (std.mem.eql(u8, type_name, "null")) {
            summary.nulls += 1;
            return;
        }
        const numeric = &self.all_numeric.items[index];
        if (std.mem.eql(u8, type_name, "number")) {
            if (numeric.*) {
                const raw = self.text[@intCast(value.start)..@intCast(value.end)];
                if (std.fmt.parseFloat(f64, raw)) |number| {
                    summary.min = if (summary.min) |current| @min(current, number) else number;
                    summary.max = if (summary.max) |current| @max(current, number) else number;
                } else |_| {
                    numeric.* = false;
                }
            }
        } else {
            numeric.* = false;
        }
        if (isSampled(type_name)) try self.addSample(index, value);
    }

    /// Keeps `value`'s raw text as a distinct sample of the field, up to the
    /// cap.
    fn addSample(
        self: *InferState,
        index: u32,
        value: json_spans.Span,
    ) Allocator.Error!void {
        const sample = self.text[@intCast(value.start)..@intCast(value.end)];
        const slot = &self.sample_bufs.items[index];
        if (slot.* == null) {
            const buffer = try self.arena.create(Samples);
            buffer.* = .{};
            slot.* = buffer;
        }
        const buffer = slot.*.?;
        for (buffer.items[0..buffer.len]) |existing| {
            if (std.mem.eql(u8, existing, sample)) return;
        }
        if (buffer.len >= sample_cap_max) return;
        buffer.items[buffer.len] = sample;
        buffer.len += 1;
    }

    /// Finalizes the summaries and returns the schema.
    fn finish(self: *InferState) Allocator.Error!Schema {
        for (self.fields.items, 0..) |*summary, index| {
            if (!self.all_numeric.items[index] or !summary.types.number) {
                summary.min = null;
                summary.max = null;
            }
            if (self.sample_bufs.items[index]) |buffer| {
                summary.samples = buffer.items[0..buffer.len];
            }
        }
        return .{
            .fields = try self.fields.toOwnedSlice(self.arena),
            .records = self.records,
            .bad_records = self.bad_records,
        };
    }
};

/// Returns whether a scalar value of this type is kept as a sample. Nulls are
/// counted separately, and containers are never sampled.
fn isSampled(type_name: []const u8) bool {
    return std.mem.eql(u8, type_name, "string") or
        std.mem.eql(u8, type_name, "number") or
        std.mem.eql(u8, type_name, "boolean");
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

/// Checks that `item` carries the JSON path `expected`.
fn expectPath(item: Unit, expected: []const u8) !void {
    switch (item.addr) {
        .json_path => |path| try expectEqualStrings(expected, path),
        else => return error.TestUnexpectedResult,
    }
}

/// Materializes every immediate child of `parent` into `arena`.
fn collectChildren(arena: Allocator, parent: Unit) ![]Unit {
    var holder = parent;
    var iterator = holder.children.iterate();
    var items: std.ArrayList(Unit) = .empty;
    while (try iterator.next(arena)) |child| try items.append(arena, child);
    return items.toOwnedSlice(arena);
}

/// Returns the summary named `name`, or null.
fn findField(schema: Schema, name: []const u8) ?FieldSummary {
    for (schema.fields) |field| {
        if (std.mem.eql(u8, field.name, name)) return field;
    }
    return null;
}

test "records, blank lines and a trailing line without a newline" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "\n{\"a\":1}\n   \n[2]\n{\"b\":3}";
    var src = try testSource(arena, "mixed.jsonl", text);
    const root = try buildRoot(arena, &src);

    try expectPath(root, "$");
    try expectEqual(unit.UnitKind.array, root.kind);
    try expectEqual(@as(?u64, 3), root.meta.element_count);
    try expectEqual(@as(?u32, 0), root.meta.level);
    try expectEqual(@as(u64, 0), root.span.start);
    try expectEqual(@as(u64, text.len), root.span.end);

    const children = try collectChildren(arena, root);
    try expectEqual(@as(usize, 3), children.len);
    try expectEqual(unit.UnitKind.record, children[0].kind);
    try expectEqualStrings("object", children[0].label);
    try expectEqual(@as(u64, 1), children[0].span.start);
    try expectEqual(@as(u64, 8), children[0].span.end);
    try expectEqual(unit.UnitKind.record, children[1].kind);
    try expectEqualStrings("array", children[1].label);
    try expectEqual(unit.UnitKind.record, children[2].kind);
    try expectEqual(@as(u64, text.len), children[2].span.end);

    // rec:N is half-open and 0-based over valid records.
    try expectEqual(@as(u64, 0), children[0].addr.record.start);
    try expectEqual(@as(u64, 1), children[0].addr.record.end);
    try expectEqual(@as(u64, 2), children[2].addr.record.start);
    try expectEqual(@as(u64, 3), children[2].addr.record.end);
}

test "record kinds follow the JSON value" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "{\"a\":1}\n[1,2]\n\"text\"\n42\nnull\ntrue\n";
    var src = try testSource(arena, "shapes.jsonl", text);
    const root = try buildRoot(arena, &src);
    const children = try collectChildren(arena, root);

    const expected = [_][]const u8{
        "object", "array", "string", "number", "null", "boolean",
    };
    try expectEqual(expected.len, children.len);
    for (children, expected, 0..) |child, label, index| {
        try expectEqual(unit.UnitKind.record, child.kind);
        try expectEqualStrings(label, child.label);
        try expectEqual(@as(u64, index), child.addr.record.start);
        try expectEqual(@as(u64, index + 1), child.addr.record.end);
    }
}

test "bad records become line units and are counted" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "{\"a\":1}\n{oops}\n{\"c\":3}\n";
    var src = try testSource(arena, "bad.jsonl", text);
    const root = try buildRoot(arena, &src);

    try expectEqual(@as(?u64, 3), root.meta.element_count);
    try expectEqual(@as(u32, 1), countBadRecords(&src));

    const children = try collectChildren(arena, root);
    try expectEqual(@as(usize, 3), children.len);
    try expectEqual(unit.UnitKind.record, children[0].kind);
    try expectEqual(unit.UnitKind.lines, children[1].kind);
    try expectEqualStrings("bad json", children[1].label);
    try expectEqual(@as(u64, 2), children[1].addr.line.start);
    try expectEqual(@as(u64, 3), children[1].addr.line.end);
    try expectEqual(unit.UnitKind.record, children[2].kind);
    // The bad line does not consume a record number.
    try expectEqual(@as(u64, 1), children[2].addr.record.start);

    // $[N] indexes every non-blank line, so $[1] is the bad one. A fresh root
    // is needed because lazy children are single-pass.
    var fresh_src = try testSource(arena, "bad.jsonl", text);
    const fresh_root = try buildRoot(arena, &fresh_src);
    var tree = Tree.init(std.testing.allocator, fresh_root);
    defer tree.deinit();
    const bad = try tree.resolve(try address.parse("$[1]"), null);
    try expectEqual(unit.UnitKind.lines, bad.unit.kind);
}

test "record fields use json paths with quoted odd keys" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "{\"odd.key\":1,\"plain\":2}";
    var src = try testSource(arena, "keys.jsonl", text);
    const root = try buildRoot(arena, &src);

    const children = try collectChildren(arena, root);
    try expectEqual(@as(usize, 1), children.len);
    const fields = try collectChildren(arena, children[0]);
    try expectEqual(@as(usize, 2), fields.len);
    try expectPath(fields[0], "$[0][\"odd.key\"]");
    try expectEqualStrings("odd.key", fields[0].label);
    try expectPath(fields[1], "$[0].plain");
    try expectEqualStrings("plain", fields[1].label);

    // Both paths resolve through Tree, each against a fresh root.
    const paths = [_][]const u8{ "$[0][\"odd.key\"]", "$[0].plain" };
    for (paths) |path| {
        var fresh_src = try testSource(arena, "keys.jsonl", text);
        const fresh_root = try buildRoot(arena, &fresh_src);
        var tree = Tree.init(std.testing.allocator, fresh_root);
        defer tree.deinit();
        const resolved = try tree.resolve(try address.parse(path), null);
        switch (resolved.unit.addr) {
            .json_path => |resolved_path| try expectEqualStrings(path, resolved_path),
            else => return error.TestUnexpectedResult,
        }
    }
}

test "schema merges types, presence and nulls" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "{\"a\":\"x\",\"b\":1}\n{\"a\":2}\n{\"a\":null,\"c\":true}\n{oops}\n";
    var src = try testSource(arena, "schema.jsonl", text);
    const schema = try inferSchema(arena, &src);

    try expectEqual(@as(u64, 3), schema.records);
    try expectEqual(@as(u64, 1), schema.bad_records);
    try expectEqual(@as(usize, 3), schema.fields.len);

    const a = findField(schema, "a").?;
    try expectEqual(@as(u64, 3), a.present);
    try expectEqual(@as(u64, 1), a.nulls);
    try expect(a.types.string);
    try expect(a.types.number);
    try expect(a.types.null);
    try expect(!a.types.object);
    try expect(!a.types.isEmpty());
    // Mixed types clear min/max.
    try expectEqual(@as(?f64, null), a.min);

    const b = findField(schema, "b").?;
    try expectEqual(@as(u64, 1), b.present);
    try expectEqual(@as(?f64, 1), b.min);
    try expectEqual(@as(?f64, 1), b.max);

    const c = findField(schema, "c").?;
    try expect(c.types.boolean);
    try expectEqual(@as(u64, 0), c.nulls);
}

test "schema tracks numeric min and max" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "{\"n\":3}\n{\"n\":-1}\n{\"n\":2.5}\n";
    var src = try testSource(arena, "range.jsonl", text);
    const schema = try inferSchema(arena, &src);

    const n = findField(schema, "n").?;
    try expectEqual(@as(u64, 3), n.present);
    try expectEqual(@as(?f64, -1), n.min);
    try expectEqual(@as(?f64, 3), n.max);
}

test "schema samples are distinct and capped" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var document: std.ArrayList(u8) = .empty;
    var line_buf: [64]u8 = undefined;
    for (0..10) |i| {
        var writer: std.Io.Writer = .fixed(&line_buf);
        try writer.print("{{\"s\":\"v{d}\"}}\n", .{i});
        try document.appendSlice(arena, writer.buffered());
    }
    // A repeated value adds no sample.
    try document.appendSlice(arena, "{\"s\":\"v0\"}\n");
    var src = try testSource(arena, "samples.jsonl", document.items);
    const schema = try inferSchema(arena, &src);

    const s = findField(schema, "s").?;
    try expectEqual(@as(u64, 11), s.present);
    try expectEqual(sample_cap_max, s.samples.len);
    try expectEqualStrings("\"v0\"", s.samples[0]);
    try expectEqualStrings("\"v7\"", s.samples[7]);
}

test "schema summarizes nested objects by dotted path" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        "{\"message\":{\"role\":\"user\"},\"tags\":[1]}\n" ++
        "{\"message\":{\"role\":\"assistant\",\"len\":2}}\n";
    var src = try testSource(arena, "nested.jsonl", text);
    const schema = try inferSchema(arena, &src);

    const message = findField(schema, "message").?;
    try expectEqual(@as(u64, 2), message.present);
    try expect(message.types.object);

    const role = findField(schema, "message.role").?;
    try expectEqual(@as(u64, 2), role.present);
    try expect(role.types.string);

    const len = findField(schema, "message.len").?;
    try expectEqual(@as(u64, 1), len.present);
    try expect(len.types.number);

    // Arrays are summarized as arrays, not descended.
    const tags = findField(schema, "tags").?;
    try expect(tags.types.array);
    try expect(findField(schema, "tags.0") == null);
}

test "inference stays bounded over 10k records" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var document: std.ArrayList(u8) = .empty;
    defer document.deinit(gpa);
    var line_buf: [128]u8 = undefined;
    for (0..10_000) |i| {
        var writer: std.Io.Writer = .fixed(&line_buf);
        try writer.print("{{\"id\":{d},\"name\":\"user{d}\",\"ok\":true}}\n", .{ i, i });
        try document.appendSlice(gpa, writer.buffered());
    }
    var src = try testSource(arena, "many.jsonl", document.items);

    const schema = try inferSchema(arena, &src);
    try expectEqual(@as(u64, 10_000), schema.records);
    try expectEqual(@as(u64, 0), schema.bad_records);
    try expectEqual(@as(usize, 3), schema.fields.len);

    // 10k distinct names, still only the capped handful of samples.
    const name = findField(schema, "name").?;
    try expectEqual(sample_cap_max, name.samples.len);

    // A small cap proves the overflow path: the third field folds into one
    // summary instead of growing the table.
    const capped = try inferSchemaWithOptions(arena, &src, .{ .field_cap = 2 });
    try expectEqual(@as(usize, 3), capped.fields.len);
    try expectEqualStrings(overflow_field_name, capped.fields[2].name);
    try expectEqual(@as(u64, 10_000), capped.fields[2].present);
}

/// Appends one random JSON value, container depth at most two.
fn appendRandomValue(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    random: std.Random,
    depth: u32,
) !void {
    const choices: u8 = if (depth >= 2) 6 else 8;
    switch (random.uintLessThan(u8, choices)) {
        0 => {
            try out.append(gpa, '{');
            const count = random.uintLessThan(u8, 4);
            for (0..count) |i| {
                if (i > 0) try out.append(gpa, ',');
                const keys = [_][]const u8{
                    "\"a\"",
                    "\"b\"",
                    "\"odd.key\"",
                    "\"quote\\\"key\"",
                    "\"back\\\\key\"",
                    "\"\"",
                };
                try out.appendSlice(gpa, keys[random.uintLessThan(usize, keys.len)]);
                try out.append(gpa, ':');
                try appendRandomValue(gpa, out, random, depth + 1);
            }
            try out.append(gpa, '}');
        },
        1 => {
            try out.append(gpa, '[');
            const count = random.uintLessThan(u8, 4);
            for (0..count) |i| {
                if (i > 0) try out.append(gpa, ',');
                try appendRandomValue(gpa, out, random, depth + 1);
            }
            try out.append(gpa, ']');
        },
        2 => try out.appendSlice(gpa, "\"plain\""),
        3 => try out.appendSlice(gpa, "-2.5e3"),
        4 => try out.appendSlice(gpa, "true"),
        5 => try out.appendSlice(gpa, "null"),
        6 => try out.appendSlice(gpa, "{}"),
        else => try out.appendSlice(gpa, "[1,2]"),
    }
}

/// Builds a random JSONL document: valid records, bad lines and blank lines.
fn generateDocument(gpa: Allocator, out: *std.ArrayList(u8), random: std.Random) !void {
    const bad = [_][]const u8{ "{bad}", "[", "[1,", "nope", "01", "{} x", "\"open" };
    const line_count = random.intRangeAtMost(u32, 1, 6);
    for (0..line_count) |_| {
        switch (random.uintLessThan(u8, 5)) {
            0 => try out.appendSlice(gpa, "\n"),
            1 => try out.appendSlice(gpa, "   \n"),
            2 => {
                try out.appendSlice(gpa, bad[random.uintLessThan(usize, bad.len)]);
                try out.append(gpa, '\n');
            },
            else => {
                try appendRandomValue(gpa, out, random, 0);
                try out.append(gpa, '\n');
            },
        }
    }
    // Half the documents end without a trailing newline.
    if (random.boolean() and out.items.len > 0) _ = out.pop();
}

test "property: every record address parses and resolves" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x5c7a_4c01);
    const random = prng.random();
    var total_records: usize = 0;
    var round: u32 = 0;
    while (round < 10) : (round += 1) {
        var document: std.ArrayList(u8) = .empty;
        defer document.deinit(gpa);
        try generateDocument(gpa, &document, random);
        const text = document.items;

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        var src = try testSource(arena_state.allocator(), "prop.jsonl", text);
        const root = try buildRoot(arena_state.allocator(), &src);

        const Seen = struct { range: address.Range, span: unit.Span };
        var seen: std.ArrayList(Seen) = .empty;
        defer seen.deinit(gpa);
        {
            var tree = Tree.init(gpa, root);
            defer tree.deinit();
            var walk = tree.iterator();
            defer walk.deinit();
            while (try walk.next()) |item| {
                switch (item.addr) {
                    .record => |range| try seen.append(gpa, .{ .range = range, .span = item.span }),
                    else => {},
                }
            }
        }

        total_records += seen.items.len;
        for (seen.items) |entry| {
            var buffer: [64]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&buffer);
            try (address.Address{ .record = entry.range }).format(&writer);
            const parsed = try address.parse(writer.buffered());

            // Lazy children are single-pass, so each address gets a fresh tree.
            var fresh_state: std.heap.ArenaAllocator = .init(gpa);
            defer fresh_state.deinit();
            var fresh_src = try testSource(fresh_state.allocator(), "prop.jsonl", text);
            const fresh_root = try buildRoot(fresh_state.allocator(), &fresh_src);
            var fresh_tree = Tree.init(gpa, fresh_root);
            defer fresh_tree.deinit();

            const resolved = try fresh_tree.resolve(parsed, null);
            try expectEqual(entry.span.start, resolved.span.start);
            try expectEqual(entry.span.end, resolved.span.end);
        }
    }
    // The generator produced records, so the property was not checked
    // vacuously.
    try expect(total_records > 0);
}
