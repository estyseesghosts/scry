//! The CSV adapter: delimiter-separated rows as record units, with the
//! column schema summarized at the root.
//!
//! A CSV document is a sequence of physical lines, each one row. The
//! delimiter is detected from the first non-blank line: comma or tab,
//! counted outside quoted fields, and comma wins every tie (including a line
//! with neither), so a plain `a,b` file stays CSV and only a line with
//! strictly more tabs becomes TSV.
//!
//! # Rows and the header
//!
//! Blank lines are skipped and produce no unit. A field may be quoted with
//! `"`: inside quotes the delimiter is literal, `""` is one quote, and a
//! quoted field must close on the same line. A row whose quote never closes
//! is malformed. CRLF line endings are tolerated because `Source.LineIndex`
//! excludes them from every line span.
//!
//! The first non-blank row is a header when all of the following hold:
//!
//! 1. It parses (every quote closes).
//! 2. At least one of its cells is non-empty and not a number.
//! 3. Every remaining non-blank row parses with the same cell count.
//!
//! Rule 3 is deliberately strict: a single malformed row means no header is
//! claimed, and the first row is treated as data. That keeps the guess
//! deterministic and avoids naming columns from a row that may itself be
//! data.
//!
//! # Addresses
//!
//! Records are numbered `rec:N`, 0-based and half-open, exactly like JSONL:
//! `rec:N` is the (N+1)th well-formed data row, and a bad row does not
//! consume a number. The root is the range `rec:0-M` over every record. A
//! file with no records uses the smallest valid range, `rec:0-1`, with a
//! zero-width span, mirroring how `text` spells an empty file as `L1-2`
//! because the grammar has no empty range.
//!
//! Rows with the expected cell count are `.record` units. A row with a
//! different count, or an unterminated quote, is a `.lines` unit labelled
//! "bad row" at its 1-based line address `L<n>-<n+1>`; it is never dropped,
//! but it is not a record. The root's `meta.element_count` counts every data
//! row, bad ones included, while the root address covers only the records;
//! the two agree when every row is well formed.
//!
//! # Fields
//!
//! v1 does not make fields child units. The address grammar has no CSV field
//! address, and inventing one would break the round-trip invariant, so a row
//! unit is a leaf carrying its cell count in `meta.element_count`, and the
//! column schema (header names plus inferred types) is available from
//! `inferSchema` at the root level. Row children are `.none`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const address = @import("../Address.zig");
const Source = @import("../Source.zig");
const Tree = @import("../Tree.zig");
const unit = @import("../Unit.zig");

const Unit = unit.Unit;

/// Failures from building a CSV root: allocation only.
///
/// A malformed row is data, not an error: it becomes a "bad row" unit.
pub const BuildError = Allocator.Error;

/// Failures from inferring the column schema: allocation only.
pub const SchemaError = Allocator.Error;

/// One column of the document, named from the header or its index.
pub const Column = struct {
    /// Header text with quotes decoded, or the decimal column index when
    /// there is no header or the header cell is empty.
    name: []const u8,
    /// "number", "bool", "string" or "empty", inferred from the data cells.
    type_name: []const u8,
};

/// The delimiter a document uses.
pub const Delimiter = enum {
    comma,
    tab,

    /// Returns the delimiter as a byte.
    pub fn byte(self: Delimiter) u8 {
        return switch (self) {
            .comma => ',',
            .tab => '\t',
        };
    }
};

/// Builds the root unit for a CSV source.
///
/// The root is a `.array` addressed `rec:0-M` for M records, spanning the
/// whole document, with `meta.element_count` equal to the number of data
/// rows (the header excluded, bad rows included) and `meta.type_name`
/// "csv" or "tsv". Its children are eager row units in line order:
/// `.record` units for well-formed rows and "bad row" `.lines` units for
/// the rest.
///
/// Everything returned lives in `arena`; `src` must outlive it because
/// spans and labels borrow its bytes.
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
    const layout = try inspect(arena, index, text);

    var rows: std.ArrayList(Unit) = .empty;
    var cells: std.ArrayList([]const u8) = .empty;
    var cursor: u64 = 1;
    var seen_first = false;
    var ordinal: u64 = 0;
    while (nextNonBlankLine(index, text, &cursor)) |line| {
        if (!seen_first) {
            seen_first = true;
            if (layout.header != null) continue;
        }
        const line_span = index.span(line);
        const split = try splitRow(
            arena,
            lineText(text, line_span),
            layout.delimiter.byte(),
            &cells,
        );
        if (split.valid and split.count == layout.columns) {
            try rows.append(arena, recordUnit(index, line_span, ordinal));
            ordinal += 1;
        } else {
            try rows.append(arena, badUnit(index, line, line_span, split.count));
        }
    }

    return .{
        .addr = .{ .record = recordRange(layout.record_rows) },
        .kind = .array,
        .label = src.path(),
        .span = .{
            .start = src.bom_len,
            .end = text.len,
            .line_start = 1,
            .line_end = index.count() +| 1,
        },
        .meta = .{
            .type_name = if (layout.delimiter == .tab) "tsv" else "csv",
            .element_count = layout.data_rows,
            .level = 0,
        },
        .children = if (rows.items.len == 0) .none else .{ .eager = try rows.toOwnedSlice(arena) },
    };
}

/// Infers the column schema of `src`.
///
/// One `Column` per column, in order, named from the header or the decimal
/// index, with the type merged over every well-formed data row: a column is
/// "number" or "bool" only when every non-empty cell was one, "string" when
/// they disagreed or any was a string, and "empty" when no cell had text.
/// Quoted cells are classified by their text with the surrounding quotes
/// removed, but `""` escapes are not decoded here.
///
/// Caller owns the returned slice and its strings through `arena`.
pub fn inferSchema(arena: Allocator, src: *const Source) SchemaError![]const Column {
    const text = src.bytes();
    const index = try Source.LineIndex.init(arena, text);
    const layout = try inspect(arena, index, text);

    const masks = try arena.alloc(CellType, layout.columns);
    @memset(masks, .empty);

    var cells: std.ArrayList([]const u8) = .empty;
    var cursor: u64 = 1;
    var seen_first = false;
    while (nextNonBlankLine(index, text, &cursor)) |line| {
        if (!seen_first) {
            seen_first = true;
            if (layout.header != null) continue;
        }
        const line_span = index.span(line);
        const split = try splitRow(
            arena,
            lineText(text, line_span),
            layout.delimiter.byte(),
            &cells,
        );
        if (!split.valid or split.count != layout.columns) continue;
        for (cells.items, 0..) |raw, column| {
            masks[column] = masks[column].merge(classify(raw));
        }
    }

    const columns = try arena.alloc(Column, layout.columns);
    for (columns, 0..) |*column, index_number| {
        column.* = .{
            .name = if (layout.header) |header|
                header[index_number]
            else
                try indexName(arena, index_number),
            .type_name = masks[index_number].typeName(),
        };
    }
    return columns;
}

/// What one pass over the rows learned about the document's shape.
const Layout = struct {
    delimiter: Delimiter,
    /// Decoded header names, or null when the first row is data.
    header: ?[]const []const u8,
    /// Cell count every well-formed row must have: the header's when there
    /// is one, otherwise the first row's.
    columns: u64,
    /// Rows after the header, well formed or not.
    data_rows: u64,
    /// Data rows with the expected cell count, which are the records.
    record_rows: u64,
};

/// Scans the document's lines to choose the delimiter and the header.
fn inspect(
    arena: Allocator,
    index: Source.LineIndex,
    text: []const u8,
) Allocator.Error!Layout {
    var cursor: u64 = 1;
    const first = nextNonBlankLine(index, text, &cursor) orelse return .{
        .delimiter = .comma,
        .header = null,
        .columns = 0,
        .data_rows = 0,
        .record_rows = 0,
    };
    const first_span = index.span(first);
    const delimiter = detectDelimiter(lineText(text, first_span));

    var cells: std.ArrayList([]const u8) = .empty;
    const first_split = try splitRow(
        arena,
        lineText(text, first_span),
        delimiter.byte(),
        &cells,
    );
    // The buffer is reused for every later row, so the first row's cells are
    // copied out before the agreement scan overwrites them.
    const first_cells = try arena.dupe([]const u8, cells.items);

    var agrees = first_split.valid;
    while (nextNonBlankLine(index, text, &cursor)) |line| {
        const line_span = index.span(line);
        const split = try splitRow(arena, lineText(text, line_span), delimiter.byte(), &cells);
        if (!split.valid or split.count != first_split.count) {
            agrees = false;
            break;
        }
    }

    var header: ?[]const []const u8 = null;
    if (agrees and first_split.valid and hasNonNumeric(first_cells)) {
        header = try headerNames(arena, first_cells);
    }
    const columns = if (header) |names| names.len else first_split.count;

    var data_rows: u64 = 0;
    var record_rows: u64 = 0;
    var second_cursor: u64 = 1;
    var seen_first = false;
    while (nextNonBlankLine(index, text, &second_cursor)) |line| {
        if (!seen_first) {
            seen_first = true;
            if (header != null) continue;
        }
        data_rows += 1;
        const line_span = index.span(line);
        const split = try splitRow(arena, lineText(text, line_span), delimiter.byte(), &cells);
        if (split.valid and split.count == columns) record_rows += 1;
    }

    return .{
        .delimiter = delimiter,
        .header = header,
        .columns = columns,
        .data_rows = data_rows,
        .record_rows = record_rows,
    };
}

/// Returns the range a root address uses for `records` records.
///
/// An empty document still needs a valid address, so it gets `rec:0-1`, the
/// smallest range the grammar accepts, with a zero-width span.
fn recordRange(records: u64) address.Range {
    if (records == 0) return .{ .start = 0, .end = 1 };
    return .{ .start = 0, .end = records };
}

/// Builds one record unit: `rec:N`, kind `.record`, the row's span and its
/// cell count.
fn recordUnit(index: Source.LineIndex, line_span: Source.Span, ordinal: u64) Unit {
    const split_span = spanOf(index, line_span.start, line_span.end);
    return .{
        .addr = .{ .record = .{ .start = ordinal, .end = ordinal + 1 } },
        .kind = .record,
        .label = "",
        .span = split_span,
        .meta = .{ .level = 1 },
        .children = .none,
    };
}

/// Builds one bad-row unit: a `.lines` unit labelled "bad row" at the row's
/// 1-based line address.
fn badUnit(index: Source.LineIndex, line: u32, line_span: Source.Span, cells: u64) Unit {
    return .{
        .addr = .{ .line = .{ .start = line, .end = line +| 1 } },
        .kind = .lines,
        .label = "bad row",
        .span = spanOf(index, line_span.start, line_span.end),
        .meta = .{ .element_count = cells, .level = 1 },
        .children = .none,
    };
}

/// Builds a unit span from byte offsets, mapping them through `index`.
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

/// Returns the text of one line span.
fn lineText(text: []const u8, span: Source.Span) []const u8 {
    return text[@intCast(span.start)..@intCast(span.end)];
}

/// Finds the next non-blank line at or after `cursor.*`, advances the cursor
/// past it, and returns its 1-based number, or null at the end.
fn nextNonBlankLine(index: Source.LineIndex, text: []const u8, cursor: *u64) ?u32 {
    while (cursor.* <= index.count()) {
        const line: u32 = @intCast(cursor.*);
        cursor.* += 1;
        const span = index.span(line);
        if (std.mem.trim(u8, lineText(text, span), " \t\r").len != 0) return line;
    }
    return null;
}

/// Chooses the delimiter for `line`: tab only when it occurs strictly more
/// often than comma outside quotes; comma otherwise.
fn detectDelimiter(line: []const u8) Delimiter {
    var commas: u64 = 0;
    var tabs: u64 = 0;
    var in_quotes = false;
    var i: usize = 0;
    while (i < line.len) {
        const byte = line[i];
        if (in_quotes) {
            if (byte == '"') {
                if (i + 1 < line.len and line[i + 1] == '"') {
                    i += 2;
                    continue;
                }
                in_quotes = false;
            }
            i += 1;
            continue;
        }
        switch (byte) {
            '"' => in_quotes = true,
            ',' => commas += 1,
            '\t' => tabs += 1,
            else => {},
        }
        i += 1;
    }
    return if (tabs > commas) .tab else .comma;
}

/// One row's shape.
const RowSplit = struct {
    /// Cells found, at least one even for an empty line.
    count: u64,
    /// False when a quoted field never closed on this line.
    valid: bool,
};

/// Splits one row into `cells`, reusing its buffer.
///
/// Quotes group delimiters, `""` inside quotes is one quote, and an
/// unclosed quote makes the row invalid while keeping the cells found so
/// far. The cell slices borrow `line`.
fn splitRow(
    arena: Allocator,
    line: []const u8,
    delimiter: u8,
    cells: *std.ArrayList([]const u8),
) Allocator.Error!RowSplit {
    cells.clearRetainingCapacity();
    var start: usize = 0;
    var i: usize = 0;
    var in_quotes = false;
    while (i < line.len) {
        const byte = line[i];
        if (in_quotes) {
            if (byte == '"') {
                if (i + 1 < line.len and line[i + 1] == '"') {
                    i += 2;
                    continue;
                }
                in_quotes = false;
            }
            i += 1;
            continue;
        }
        if (byte == delimiter) {
            try cells.append(arena, line[start..i]);
            i += 1;
            start = i;
            continue;
        }
        if (byte == '"') in_quotes = true;
        i += 1;
    }
    try cells.append(arena, line[start..]);
    return .{ .count = @intCast(cells.items.len), .valid = !in_quotes };
}

/// Returns whether any cell has text that is not a number.
fn hasNonNumeric(cells: []const []const u8) bool {
    for (cells) |cell| {
        const text = std.mem.trim(u8, cell, " \t");
        if (text.len != 0 and !isNumeric(text)) return true;
    }
    return false;
}

/// Returns whether `text` is a decimal number.
///
/// Only digits and the number's own punctuation are accepted, so `parseFloat`
/// cannot turn "nan" or "inf" into a number.
fn isNumeric(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| {
        if (!std.ascii.isDigit(byte) and byte != '+' and byte != '-' and
            byte != '.' and byte != 'e' and byte != 'E')
        {
            return false;
        }
    }
    _ = std.fmt.parseFloat(f64, text) catch return false;
    return true;
}

/// Returns whether `text` is "true" or "false", case-insensitively.
fn isBool(text: []const u8) bool {
    return std.ascii.eqlIgnoreCase(text, "true") or std.ascii.eqlIgnoreCase(text, "false");
}

/// Builds the decoded header names, falling back to the column index for an
/// empty cell.
fn headerNames(
    arena: Allocator,
    cells: []const []const u8,
) Allocator.Error![]const []const u8 {
    const names = try arena.alloc([]const u8, cells.len);
    for (cells, 0..) |raw, column| {
        names[column] = try headerName(arena, raw, column);
    }
    return names;
}

/// Decodes one header cell: surrounding quotes are removed, `""` becomes
/// `"`, and an empty result becomes the column index.
fn headerName(
    arena: Allocator,
    raw: []const u8,
    column: usize,
) Allocator.Error![]const u8 {
    const text = std.mem.trim(u8, raw, " \t");
    if (text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"') {
        const inner = text[1 .. text.len - 1];
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < inner.len) {
            if (inner[i] == '"' and i + 1 < inner.len and inner[i + 1] == '"') {
                try out.append(arena, '"');
                i += 2;
            } else {
                try out.append(arena, inner[i]);
                i += 1;
            }
        }
        if (out.items.len == 0) return indexName(arena, column);
        return out.toOwnedSlice(arena);
    }
    if (text.len == 0) return indexName(arena, column);
    return text;
}

/// Formats `column` as a decimal name.
fn indexName(arena: Allocator, column: usize) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{d}", .{column});
}

/// The merged type of one column's data cells.
const CellType = enum {
    empty,
    boolean,
    number,
    string,

    /// Folds one more cell into the column's type.
    fn merge(self: CellType, next: CellType) CellType {
        if (next == .empty) return self;
        if (self == .empty) return next;
        if (self == next) return self;
        return .string;
    }

    /// Returns the type name the schema reports.
    fn typeName(self: CellType) []const u8 {
        return switch (self) {
            .empty => "empty",
            .boolean => "bool",
            .number => "number",
            .string => "string",
        };
    }
};

/// Classifies one raw cell, looking past surrounding quotes but not
/// decoding `""` escapes.
fn classify(raw: []const u8) CellType {
    var text = std.mem.trim(u8, raw, " \t");
    if (text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"') {
        text = text[1 .. text.len - 1];
    }
    if (text.len == 0) return .empty;
    if (isNumeric(text)) return .number;
    if (isBool(text)) return .boolean;
    return .string;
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

test "quoted fields keep embedded delimiters and escaped quotes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "name,note\n\"Doe, Jane\",\"said \"\"hi\"\"\"\n";
    var src = try testSource(arena, "people.csv", text);
    const root = try buildRoot(arena, &src);

    try expectEqual(unit.UnitKind.array, root.kind);
    try expectEqual(@as(?u64, 1), root.meta.element_count);
    try expectEqual(@as(u64, 0), root.addr.record.start);
    try expectEqual(@as(u64, 1), root.addr.record.end);
    try expectEqualStrings("csv", root.meta.type_name.?);

    const rows = try collectChildren(arena, root);
    try expectEqual(@as(usize, 1), rows.len);
    try expectEqual(unit.UnitKind.record, rows[0].kind);
    try expectEqual(@as(u64, 0), rows[0].addr.record.start);
    // The row span excludes the line ending.
    try expectEqual(@as(u64, 10), rows[0].span.start);
    try expectEqual(@as(u64, text.len - 1), rows[0].span.end);

    const schema = try inferSchema(arena, &src);
    try expectEqual(@as(usize, 2), schema.len);
    try expectEqualStrings("name", schema[0].name);
    try expectEqualStrings("string", schema[0].type_name);
    try expectEqualStrings("note", schema[1].name);
    try expectEqualStrings("string", schema[1].type_name);
}

test "tab delimiter, CRLF endings and numeric columns" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "id\tvalue\r\n1\t2.5\r\n2\t-3\r\n";
    var src = try testSource(arena, "data.tsv", text);
    const root = try buildRoot(arena, &src);

    try expectEqualStrings("tsv", root.meta.type_name.?);
    try expectEqual(@as(?u64, 2), root.meta.element_count);

    const rows = try collectChildren(arena, root);
    try expectEqual(@as(usize, 2), rows.len);
    // "id\tvalue\r\n" is 10 bytes, so row 2 starts at 10.
    try expectEqual(@as(u64, 10), rows[0].span.start);
    try expectEqual(@as(u64, 15), rows[0].span.end);

    const schema = try inferSchema(arena, &src);
    try expectEqualStrings("id", schema[0].name);
    try expectEqualStrings("number", schema[0].type_name);
    try expectEqualStrings("value", schema[1].name);
    try expectEqualStrings("number", schema[1].type_name);
}

test "a tie between comma and tab stays comma" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "tie.csv", "a\tb,c\n1\t2,3\n");
    const root = try buildRoot(arena, &src);
    try expectEqualStrings("csv", root.meta.type_name.?);
}

test "rows with the wrong cell count stay as bad row units" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "1,2\n3\n4,5\n";
    var src = try testSource(arena, "ragged.csv", text);
    const root = try buildRoot(arena, &src);

    // No header: the first row is numeric.
    try expectEqual(@as(?u64, 3), root.meta.element_count);
    try expectEqual(@as(u64, 2), root.addr.record.end);

    const rows = try collectChildren(arena, root);
    try expectEqual(@as(usize, 3), rows.len);
    try expectEqual(unit.UnitKind.record, rows[0].kind);
    try expectEqual(unit.UnitKind.lines, rows[1].kind);
    try expectEqualStrings("bad row", rows[1].label);
    try expectEqual(@as(u64, 2), rows[1].addr.line.start);
    try expectEqual(@as(u64, 3), rows[1].addr.line.end);
    // The bad row does not consume a record number.
    try expectEqual(unit.UnitKind.record, rows[2].kind);
    try expectEqual(@as(u64, 1), rows[2].addr.record.start);
}

test "a bad row prevents header detection" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Row 3 disagrees, so the strict header rule keeps "a,b" as data.
    var src = try testSource(arena, "mixed.csv", "a,b\n1,2\n3\n");
    const schema = try inferSchema(arena, &src);
    try expectEqual(@as(usize, 2), schema.len);
    try expectEqualStrings("0", schema[0].name);
    try expectEqualStrings("string", schema[0].type_name);
}

test "empty input keeps a valid root address" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "empty.csv", "");
    const root = try buildRoot(arena, &src);
    try expectEqual(@as(u64, 0), root.addr.record.start);
    try expectEqual(@as(u64, 1), root.addr.record.end);
    try expectEqual(@as(?u64, 0), root.meta.element_count);
    try expectEqual(.none, std.meta.activeTag(root.children));
}

test "mixed column types merge to string" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "mixed.csv", "v\n1\nx\n");
    const schema = try inferSchema(arena, &src);
    try expectEqualStrings("v", schema[0].name);
    try expectEqualStrings("string", schema[0].type_name);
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

test "property: every row address parses" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x5c7a_c501);
    const random = prng.random();
    const cell_samples = [_][]const u8{ "1", "x", "\"a,b\"", "\"q\"\"q\"", "", "true" };
    const delimiters = [_]u8{ ',', '\t' };
    var round: u32 = 0;
    while (round < 50) : (round += 1) {
        var document: std.ArrayList(u8) = .empty;
        defer document.deinit(gpa);
        const delimiter = delimiters[random.uintLessThan(usize, delimiters.len)];
        const row_count = random.intRangeAtMost(u32, 1, 5);
        for (0..row_count) |_| {
            const cell_count = random.intRangeAtMost(u32, 0, 4);
            for (0..cell_count) |cell| {
                if (cell > 0) try document.append(gpa, delimiter);
                const sample = cell_samples[random.uintLessThan(usize, cell_samples.len)];
                try document.appendSlice(gpa, sample);
            }
            if (random.boolean()) try document.append(gpa, '\r');
            try document.append(gpa, '\n');
        }
        const text = document.items;

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        var src = try testSource(arena_state.allocator(), "prop.csv", text);
        const root = try buildRoot(arena_state.allocator(), &src);
        try expectAddressesParse(gpa, root);
    }
}
