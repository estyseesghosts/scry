//! `scry query`: aggregate records without printing them.
//!
//! The one-pass engine lives in `src/query.zig`; this file maps the parsed
//! flags onto its options, decides whether the input is a record format, and
//! renders the deterministic text or JSON summary. The engine reads JSONL
//! records only, so JSONL is the one record format accepted: CSV and every
//! other format are rejected with a diagnostic until the engine learns them.
//!
//! Rendering is deterministic: aggregates print in one fixed order, distinct
//! values arrive already sorted by the engine, and no color or timestamp ever
//! reaches the output.

const std = @import("std");
const Allocator = std.mem.Allocator;

const cli = @import("../cli.zig");
const diagnostics = @import("../diagnostics.zig");
const format = @import("../format.zig");
const json_spans = @import("../formats/json_spans.zig");
const query = @import("../query.zig");
const Source = @import("../Source.zig");
const common = @import("common.zig");

const Diagnostic = diagnostics.Diagnostic;

/// Most distinct values the text renderer lists before it summarizes the
/// rest. JSON always carries every value the engine kept.
const text_values_max: usize = 20;

/// Runs `scry query` and returns its exit code.
///
/// One arena per command, as in `outline`; the source is released before the
/// arena goes away because the engine's value slices borrow its bytes.
pub fn run(arena: Allocator, io: std.Io, command: cli.Query) common.RunError!u8 {
    var buffer: [8192]u8 = undefined;
    var writer = std.Io.File.stdout().writer(io, &buffer);
    const stdout = &writer.interface;
    const code = try execute(arena, io, command, stdout);
    try stdout.flush();
    return code;
}

/// Runs the query and renders it to `stdout`, returning the exit code.
///
/// Split from `run` so a test can capture the output with a fixed writer
/// instead of writing to the process's real stdout.
fn execute(
    arena: Allocator,
    io: std.Io,
    command: cli.Query,
    stdout: *std.Io.Writer,
) common.RunError!u8 {
    var source = Source.open(arena, io, command.file) catch |err| {
        return common.reportOpenFailure(arena, io, command.file, err);
    };
    defer source.deinit(arena, io);

    const override: ?format.Format = if (command.global.format) |tag|
        common.formatFromTag(tag)
    else
        null;
    const actual = override orelse format.detect(source.path(), source.bytes());
    switch (actual) {
        .jsonl => {},
        // The CSV adapter exists, but the engine cannot read its rows yet;
        // remove this prong once src/query.zig learns CSV.
        .csv => return unsupportedRecords(arena, io, command.file, actual),
        .text, .markdown, .json, .log, .transcript, .code, .binary => {
            return needsRecords(arena, io, command.file, actual);
        },
    }

    const options = queryOptions(command);
    var engine_diagnostics: query.Diagnostics = .{};
    const result = query.run(
        arena,
        source.bytes(),
        options,
        &engine_diagnostics,
    ) catch |err| switch (err) {
        error.MissingField => return reportMissingField(io, command, engine_diagnostics),
        error.OutOfMemory => return error.OutOfMemory,
        else => return common.fail(
            io,
            .format,
            try std.fmt.allocPrint(
                arena,
                "{s}: cannot read records: {s}",
                .{ command.file, @errorName(err) },
            ),
            &.{},
        ),
    };

    if (command.global.json) {
        try renderJson(result, command.file, @tagName(actual), stdout);
    } else {
        try renderText(result, options, stdout);
    }
    return 0;
}

/// Maps the parsed flags onto the engine's options.
fn queryOptions(command: cli.Query) query.Options {
    return .{
        .count = command.count,
        .unique = command.unique,
        .range = command.range,
        .nulls = command.nulls,
        .by = command.by,
        .where = if (command.where) |where| .{
            .path = where.path,
            .op = where.op,
            .value = where.value,
        } else null,
        .top = command.top,
    };
}

/// Reports that the input is a record format the engine cannot read yet and
/// returns exit code 2.
fn unsupportedRecords(
    arena: Allocator,
    io: std.Io,
    file: []const u8,
    actual: format.Format,
) common.RunError!u8 {
    return common.fail(
        io,
        .format,
        try std.fmt.allocPrint(
            arena,
            "{s}: query supports JSONL only for now, got {s}",
            .{ file, @tagName(actual) },
        ),
        &.{"try: scry outline FILE"},
    );
}

/// Reports that the input is not a record format and returns exit code 2.
fn needsRecords(
    arena: Allocator,
    io: std.Io,
    file: []const u8,
    actual: format.Format,
) common.RunError!u8 {
    return common.fail(
        io,
        .format,
        try std.fmt.allocPrint(
            arena,
            "{s}: query needs a record format, got {s}",
            .{ file, @tagName(actual) },
        ),
        &.{"try: scry outline FILE"},
    );
}

/// Reports a path that never resolved, with the first record's schema, and
/// returns exit code 2.
fn reportMissingField(
    io: std.Io,
    command: cli.Query,
    engine_diagnostics: query.Diagnostics,
) common.RunError!u8 {
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.File.stderr().writer(io, &buffer);
    const stderr = &writer.interface;

    const diagnostic = Diagnostic.init(.query, "no matching record has the requested field");
    try diagnostic.render(stderr);
    try diagnostics.querySchemaHint(stderr, engine_diagnostics.first_record);
    if (firstFieldPath(engine_diagnostics.first_record)) |path| {
        try stderr.print("hint: try: scry query {s} --unique '{s}'\n", .{
            command.file,
            path,
        });
    } else {
        try stderr.print("hint: try: scry outline {s}\n", .{command.file});
    }
    try stderr.flush();
    return @backingInt(diagnostics.ExitCode.err);
}

/// Returns the first top-level field name of `record`, or null when it is not
/// an object or the key needs unescaping.
///
/// Only used for a hint, so an escaped key is skipped rather than decoded: a
/// plain name is guaranteed to work in a `--unique` path.
fn firstFieldPath(record: []const u8) ?[]const u8 {
    if (record.len == 0 or record[0] != '{') return null;
    var cursor: u64 = 1;
    const child = json_spans.nextChild(record, &cursor, null) catch return null;
    const key = if (child) |item| item.key else null;
    const raw = key orelse return null;
    if (raw.end > record.len or raw.start >= raw.end) return null;
    const text = record[@intCast(raw.start)..@intCast(raw.end)];
    if (text.len < 2 or text[0] != '"' or text[text.len - 1] != '"') return null;
    const inner = text[1 .. text.len - 1];
    if (std.mem.indexOfScalar(u8, inner, '\\') != null) return null;
    return inner;
}

/// Writes the text summary: one meta line, then each requested aggregate in a
/// fixed order, then the distinct-cap notice when a map overflowed.
fn renderText(
    result: query.Result,
    options: query.Options,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    try writer.print("# records {d} . matched {d} . bad {d}\n", .{
        result.records,
        result.matched,
        result.bad_records,
    });
    if (options.count) {
        try writer.print("count {d}\n", .{result.count orelse result.matched});
    }
    if (options.unique) |path| {
        if (result.unique) |unique| try renderUnique(writer, path, unique);
    }
    if (options.range) |path| {
        if (result.range) |range| try renderRange(writer, path, range);
    }
    if (options.nulls) |path| {
        if (result.nulls) |nulls| try renderNulls(writer, path, nulls);
    }
    if (options.by) |path| {
        try writer.print("by {s}:\n", .{path});
        for (result.groups) |group| {
            try writer.print("  {s} {d}\n", .{ group.value, group.count });
        }
    }
    if (result.overflowed) {
        try writer.writeAll("# distinct cap reached; counts are lower bounds\n");
    }
}

/// Writes `--unique`: the distinct count, then the busiest values.
fn renderUnique(
    writer: *std.Io.Writer,
    path: []const u8,
    unique: query.UniqueResult,
) std.Io.Writer.Error!void {
    try writer.print("unique {s}: {d} distinct\n", .{ path, unique.distinct });
    const shown = @min(unique.values.len, text_values_max);
    for (unique.values[0..shown]) |item| {
        try writer.print("  {s} {d}\n", .{ item.value, item.count });
    }
    if (unique.values.len > shown) {
        try writer.print("  ... {d} more\n", .{unique.values.len - shown});
    }
}

/// Writes `--range`: the numeric bounds and how many values were not numbers.
fn renderRange(
    writer: *std.Io.Writer,
    path: []const u8,
    range: query.RangeResult,
) std.Io.Writer.Error!void {
    try writer.print("range {s}: ", .{path});
    try writeBound(writer, range.min);
    try writer.writeAll(" .. ");
    try writeBound(writer, range.max);
    try writer.print(" (numeric {d}, non-numeric {d})\n", .{
        range.numeric,
        range.non_numeric,
    });
}

/// Writes one range bound, or `none` when no value was numeric.
fn writeBound(writer: *std.Io.Writer, value: ?f64) std.Io.Writer.Error!void {
    if (value) |number| {
        try writer.print("{d}", .{number});
    } else {
        try writer.writeAll("none");
    }
}

/// Writes `--nulls`: null and present counts, with their total.
fn renderNulls(
    writer: *std.Io.Writer,
    path: []const u8,
    nulls: query.NullResult,
) std.Io.Writer.Error!void {
    try writer.print("nulls {s}: {d} null of {d}\n", .{
        path,
        nulls.nulls,
        nulls.nulls + nulls.present,
    });
}

/// Writes the JSON summary as one compact object with a fixed field order.
fn renderJson(
    result: query.Result,
    path: []const u8,
    format_tag: []const u8,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    try writer.writeAll("{\"v\":1,\"path\":");
    try writeJsonString(writer, path);
    try writer.writeAll(",\"format\":");
    try writeJsonString(writer, format_tag);
    try writer.print(",\"records\":{d},\"bad_records\":{d},\"matched\":{d},\"count\":", .{
        result.records,
        result.bad_records,
        result.matched,
    });
    if (result.count) |count| {
        try writer.print("{d}", .{count});
    } else {
        try writer.writeAll("null");
    }

    try writer.writeAll(",\"unique\":");
    if (result.unique) |unique| {
        try renderJsonUnique(writer, unique);
    } else {
        try writer.writeAll("null");
    }

    try writer.writeAll(",\"range\":");
    if (result.range) |range| {
        try renderJsonRange(writer, range);
    } else {
        try writer.writeAll("null");
    }

    try writer.writeAll(",\"nulls\":");
    if (result.nulls) |nulls| {
        try writer.print("{{\"nulls\":{d},\"present\":{d}}}", .{
            nulls.nulls,
            nulls.present,
        });
    } else {
        try writer.writeAll("null");
    }

    try writer.writeAll(",\"groups\":[");
    for (result.groups, 0..) |group, index| {
        if (index != 0) try writer.writeByte(',');
        try writer.writeAll("{\"value\":");
        try writeJsonString(writer, group.value);
        try writer.print(",\"count\":{d}}}", .{group.count});
    }
    try writer.writeAll("],\"overflowed\":");
    try writer.writeAll(boolText(result.overflowed));
    try writer.writeAll("}\n");
}

/// Writes the JSON `--unique` object: every kept value, the distinct count and
/// the overflow flag.
fn renderJsonUnique(
    writer: *std.Io.Writer,
    unique: query.UniqueResult,
) std.Io.Writer.Error!void {
    try writer.writeAll("{\"values\":[");
    for (unique.values, 0..) |item, index| {
        if (index != 0) try writer.writeByte(',');
        try writer.writeAll("{\"value\":");
        try writeJsonString(writer, item.value);
        try writer.print(",\"count\":{d}}}", .{item.count});
    }
    try writer.print("],\"distinct\":{d},\"overflowed\":{s}}}", .{
        unique.distinct,
        boolText(unique.overflowed),
    });
}

/// Writes the JSON `--range` object.
fn renderJsonRange(
    writer: *std.Io.Writer,
    range: query.RangeResult,
) std.Io.Writer.Error!void {
    try writer.writeAll("{\"min\":");
    try writeJsonBound(writer, range.min);
    try writer.writeAll(",\"max\":");
    try writeJsonBound(writer, range.max);
    try writer.print(",\"numeric\":{d},\"non_numeric\":{d}}}", .{
        range.numeric,
        range.non_numeric,
    });
}

/// Writes a range bound as a JSON number, or null when it is absent or not
/// finite: JSON has no infinity or NaN.
fn writeJsonBound(writer: *std.Io.Writer, value: ?f64) std.Io.Writer.Error!void {
    if (value) |number| {
        if (std.math.isFinite(number)) {
            try writer.print("{d}", .{number});
            return;
        }
    }
    try writer.writeAll("null");
}

/// Returns the JSON literal for `value`.
fn boolText(value: bool) []const u8 {
    return if (value) "true" else "false";
}

/// Writes `text` as a quoted JSON string.
///
/// `output.writeJsonString` is private to `src/output.zig`, so this is the
/// same escaping switch kept local rather than a new public API there.
fn writeJsonString(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try writer.writeByte('"');
    for (text) |byte| {
        switch (byte) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            0x08 => try writer.writeAll("\\b"),
            0x0C => try writer.writeAll("\\f"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0x00...0x07, 0x0B, 0x0E...0x1F => try writer.print("\\u{x:0>4}", .{byte}),
            else => try writer.writeByte(byte),
        }
    }
    try writer.writeByte('"');
}

const expectEqualStrings = std.testing.expectEqualStrings;

/// A result exercising every aggregate, as the engine would return it.
fn sampleResult() query.Result {
    return .{
        .records = 8,
        .bad_records = 1,
        .matched = 6,
        .count = 6,
        .unique = .{
            .values = &.{
                .{ .value = "user", .count = 4 },
                .{ .value = "assistant", .count = 2 },
            },
            .distinct = 2,
            .overflowed = false,
        },
        .range = .{ .min = 5, .max = 30, .numeric = 4, .non_numeric = 1 },
        .nulls = .{ .nulls = 1, .present = 5 },
        .groups = &.{
            .{ .value = "user", .count = 4 },
            .{ .value = "assistant", .count = 2 },
        },
        .overflowed = false,
    };
}

/// Renders `result` as text and compares it with `expected`.
fn expectText(
    result: query.Result,
    options: query.Options,
    expected: []const u8,
) !void {
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try renderText(result, options, &writer);
    try expectEqualStrings(expected, writer.buffered());
}

/// Renders `result` as JSON and compares it with `expected`.
fn expectJson(
    result: query.Result,
    path: []const u8,
    format_tag: []const u8,
    expected: []const u8,
) !void {
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try renderJson(result, path, format_tag, &writer);
    try expectEqualStrings(expected, writer.buffered());
}

test "text count renders records, matches and bad lines" {
    try expectText(sampleResult(), .{ .count = true },
        \\# records 8 . matched 6 . bad 1
        \\count 6
        \\
    );
}

test "text unique lists the busiest values" {
    try expectText(sampleResult(), .{ .unique = "type" },
        \\# records 8 . matched 6 . bad 1
        \\unique type: 2 distinct
        \\  user 4
        \\  assistant 2
        \\
    );
}

test "text unique caps the list and counts the rest" {
    var values: [text_values_max + 2]query.ValueCount = undefined;
    for (&values, 0..) |*item, index| {
        item.* = .{ .value = "x", .count = @intCast(values.len - index) };
    }
    var result = sampleResult();
    result.unique = .{
        .values = &values,
        .distinct = values.len,
        .overflowed = false,
    };
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try renderText(result, .{ .unique = "x" }, &writer);
    const rendered = writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, rendered, "  ... 2 more\n") != null);
    // One value line per shown value, each starting with two spaces and "x".
    var lines: usize = 0;
    var iter = std.mem.splitScalar(u8, rendered, '\n');
    while (iter.next()) |line| {
        if (std.mem.startsWith(u8, line, "  x ")) lines += 1;
    }
    try std.testing.expectEqual(text_values_max, lines);
}

test "text range prints bounds and the numeric split" {
    try expectText(sampleResult(), .{ .range = "score" },
        \\# records 8 . matched 6 . bad 1
        \\range score: 5 .. 30 (numeric 4, non-numeric 1)
        \\
    );
}

test "text range prints none when nothing was numeric" {
    var result = sampleResult();
    result.range = .{ .min = null, .max = null, .numeric = 0, .non_numeric = 5 };
    try expectText(result, .{ .range = "score" },
        \\# records 8 . matched 6 . bad 1
        \\range score: none .. none (numeric 0, non-numeric 5)
        \\
    );
}

test "text nulls prints null and present totals" {
    try expectText(sampleResult(), .{ .nulls = "score" },
        \\# records 8 . matched 6 . bad 1
        \\nulls score: 1 null of 6
        \\
    );
}

test "text by prints the groups the engine kept" {
    var result = sampleResult();
    result.groups = &.{.{ .value = "user", .count = 4 }};
    try expectText(result, .{ .by = "type", .top = 1 },
        \\# records 8 . matched 6 . bad 1
        \\by type:
        \\  user 4
        \\
    );
}

test "text combined flags print in a fixed order" {
    const options: query.Options = .{
        .count = true,
        .unique = "type",
        .range = "score",
        .nulls = "score",
        .by = "type",
    };
    try expectText(sampleResult(), options,
        \\# records 8 . matched 6 . bad 1
        \\count 6
        \\unique type: 2 distinct
        \\  user 4
        \\  assistant 2
        \\range score: 5 .. 30 (numeric 4, non-numeric 1)
        \\nulls score: 1 null of 6
        \\by type:
        \\  user 4
        \\  assistant 2
        \\
    );
}

test "text overflow ends with the lower-bound notice" {
    var result = sampleResult();
    result.overflowed = true;
    result.unique.?.overflowed = true;
    try expectText(result, .{ .unique = "type" },
        \\# records 8 . matched 6 . bad 1
        \\unique type: 2 distinct
        \\  user 4
        \\  assistant 2
        \\# distinct cap reached; counts are lower bounds
        \\
    );
}

test "text empty result prints zeroes" {
    const empty: query.Result = .{
        .records = 0,
        .bad_records = 0,
        .matched = 0,
        .count = 0,
        .unique = null,
        .range = null,
        .nulls = null,
        .groups = &.{},
        .overflowed = false,
    };
    try expectText(empty, .{ .count = true },
        \\# records 0 . matched 0 . bad 0
        \\count 0
        \\
    );
}

test "json renders the golden object in field order" {
    const expected =
        "{\"v\":1,\"path\":\"lines.jsonl\",\"format\":\"jsonl\",\"records\":8," ++
        "\"bad_records\":1,\"matched\":6,\"count\":6," ++
        "\"unique\":{\"values\":[{\"value\":\"user\",\"count\":4}," ++
        "{\"value\":\"assistant\",\"count\":2}],\"distinct\":2,\"overflowed\":false}," ++
        "\"range\":{\"min\":5,\"max\":30,\"numeric\":4,\"non_numeric\":1}," ++
        "\"nulls\":{\"nulls\":1,\"present\":5},\"groups\":[{\"value\":\"user\"," ++
        "\"count\":4},{\"value\":\"assistant\",\"count\":2}],\"overflowed\":false}\n";
    try expectJson(sampleResult(), "lines.jsonl", "jsonl", expected);
}

test "json empty result renders nulls and an empty group list" {
    const empty: query.Result = .{
        .records = 0,
        .bad_records = 0,
        .matched = 0,
        .count = null,
        .unique = null,
        .range = null,
        .nulls = null,
        .groups = &.{},
        .overflowed = false,
    };
    const expected =
        "{\"v\":1,\"path\":\"empty.jsonl\",\"format\":\"jsonl\",\"records\":0," ++
        "\"bad_records\":0,\"matched\":0,\"count\":null,\"unique\":null," ++
        "\"range\":null,\"nulls\":null,\"groups\":[],\"overflowed\":false}\n";
    try expectJson(empty, "empty.jsonl", "jsonl", expected);
}

test "json escapes paths and values" {
    var result = sampleResult();
    result.groups = &.{.{ .value = "a\"b\\c\nd", .count = 1 }};
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try renderJson(result, "odd\"name\\x.jsonl", "jsonl", &writer);
    try std.testing.expect(std.mem.indexOf(
        u8,
        writer.buffered(),
        "\"path\":\"odd\\\"name\\\\x.jsonl\"",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        writer.buffered(),
        "\"groups\":[{\"value\":\"a\\\"b\\\\c\\nd\",\"count\":1}]",
    ) != null);
}

test "json range turns a non-finite bound into null" {
    var result = sampleResult();
    result.range = .{
        .min = 1,
        .max = std.math.inf(f64),
        .numeric = 2,
        .non_numeric = 0,
    };
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try renderJson(result, "f.jsonl", "jsonl", &writer);
    try std.testing.expect(std.mem.indexOf(
        u8,
        writer.buffered(),
        "\"range\":{\"min\":1,\"max\":null,\"numeric\":2,\"non_numeric\":0}",
    ) != null);
}

test "execute aggregates a fixture file end to end" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const contents =
        \\{"type":"user","score":1}
        \\{"type":"user","score":2}
        \\{"type":"assistant","score":null}
        \\not json
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "records.jsonl", .data = contents });
    const file_path = try std.fs.path.join(gpa, &.{
        ".zig-cache",
        "tmp",
        &tmp.sub_path,
        "records.jsonl",
    });
    defer gpa.free(file_path);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    const code = try execute(arena_state.allocator(), io, .{
        .file = file_path,
        .count = true,
        .unique = null,
        .range = null,
        .nulls = null,
        .by = "type",
        .where = .{ .path = "type", .op = "=", .value = "user" },
        .top = 1,
        .global = .{},
    }, &writer);

    try std.testing.expectEqual(@as(u8, 0), code);
    try expectEqualStrings(
        \\# records 3 . matched 2 . bad 1
        \\count 2
        \\by type:
        \\  "user" 2
        \\
    , writer.buffered());
}

test "firstFieldPath reads a plain top-level key" {
    try expectEqualStrings("type", firstFieldPath("{\"type\":\"user\",\"id\":1}").?);
    try std.testing.expect(firstFieldPath("[1,2]") == null);
    try std.testing.expect(firstFieldPath("{\"a\\\"b\":1}") == null);
}
