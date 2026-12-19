//! Output envelopes for scry: the human text stream and the versioned JSON
//! object.
//!
//! Text mode prefixes meta lines with `#` and leaves content undecorated, so the
//! content stays copy-pastable. JSON mode writes one compact object followed by
//! a newline: compact (no spaces) keeps the encoding canonical and the byte
//! count predictable, and every field is emitted in a fixed order so the same
//! envelope always produces the same bytes.
//!
//! Both renderers only write to the `std.Io.Writer` they are given. Nothing here
//! allocates, and human text and JSON never mix on the same stream.
//!
//! `Unit` carries facts, not values: a field has a label and a type, but no
//! value text. The text envelope therefore prints each unit's canonical address
//! followed by the facts it has, rather than the plan's illustrative
//! `model: "..."` value preview, which no layer supplies yet.

const std = @import("std");

const address = @import("Address.zig");
const unit = @import("Unit.zig");

const Address = address.Address;
const Unit = unit.Unit;
const UnitKind = unit.UnitKind;

/// Deeper levels are clamped so a malformed level cannot make the renderer
/// loop for billions of iterations. The plan caps JSON tree depth at 256, so
/// 256 is the widest indent worth printing.
const max_indent_depth = 256;

/// The continuation offered after a truncated output.
pub const Next = struct {
    /// First omitted unit.
    addr: Address,
    /// Exact command that fetches it.
    command: []const u8,
};

/// Everything one command prints about its run.
pub const Envelope = struct {
    /// File name as the user passed it.
    path: []const u8,
    /// Detected format tag, such as "json".
    format: []const u8,
    /// Size of the whole file in bytes.
    file_bytes: u64,
    /// Line count of the whole file.
    file_lines: u32,
    /// Units shown, in document order.
    units: []const Unit,
    /// Bytes the shown units cover.
    shown_bytes: u64,
    /// Units in the whole file, when known.
    total_units: ?u64,
    /// Per-unit walk depths, parallel to `units`. When present, `renderText`
    /// indents by these instead of each unit's `meta.level`.
    depths: ?[]const u32 = null,
    /// Slice content: the exact bytes `slice` printed, already escaped for
    /// display unless `--raw` was given. Null for every command that prints
    /// a summary instead of a unit's bytes, and for a slice that printed
    /// nothing.
    content: ?[]const u8 = null,
    /// One-line caveat about the output, such as a recovered parse. Printed
    /// as `# note: <text>` after the header in text mode and as `"note"`
    /// immediately before `"next"` in JSON mode. Null when there is nothing
    /// to say, and the output is then byte-identical to one from before the
    /// field existed.
    note: ?[]const u8 = null,
    /// First omitted unit and how to fetch it, when something was omitted.
    next: ?Next,
    /// Whether output was cut short.
    truncated: bool,
};

/// Writes the human text envelope: a `#`-prefixed header and footer around one
/// summary line per unit.
///
/// The header carries the exact file byte count with thousands separators;
/// the footer carries rounded human sizes. Each unit line starts with its
/// canonical address and indents two spaces per nesting level when
/// `Meta.level` is present. The label is not printed in text mode: the
/// address is the canonical name, and JSON mode carries the label for
/// consumers that want it.
pub fn renderText(envelope: Envelope, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("# ");
    try writer.writeAll(envelope.path);
    try writer.writeAll(" . ");
    try writer.writeAll(envelope.format);
    try writer.writeAll(" . ");
    try writeGrouped(writer, envelope.file_bytes);
    try writer.writeAll(" B . ");
    try writer.print("{d} {s}\n", .{
        envelope.file_lines,
        plural(envelope.file_lines, "line", "lines"),
    });
    if (envelope.note) |note| {
        try writer.writeAll("# note: ");
        try writer.writeAll(note);
        try writer.writeByte('\n');
    }

    for (envelope.units, 0..) |item, index| {
        // The walk depth, when the selection carries it, is the true nesting:
        // breadth-first order interleaves branches, so a unit's own
        // `meta.level` can belong to an unrelated branch.
        const depth: ?u32 = if (envelope.depths) |depths|
            (if (index < depths.len) depths[index] else null)
        else
            null;
        try renderTextUnit(item, depth, writer);
    }

    try renderTextFooter(envelope, writer);
}

/// Writes the versioned JSON envelope as one compact object and a newline.
///
/// The field order is fixed: `v`, `path`, `format`, `file`, `shown`, `units`,
/// `content` and `note` when present, `next`, `truncated`. There are no
/// timestamps and no map iteration, so the same envelope always produces the
/// same bytes.
pub fn renderJson(envelope: Envelope, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("{\"v\":1,\"path\":");
    try writeJsonString(writer, envelope.path);
    try writer.writeAll(",\"format\":");
    try writeJsonString(writer, envelope.format);
    try writer.writeAll(",\"file\":{\"bytes\":");
    try writer.print("{d}", .{envelope.file_bytes});
    try writer.writeAll(",\"lines\":");
    try writer.print("{d}", .{envelope.file_lines});
    try writer.writeAll("},\"shown\":{\"units\":");
    try writer.print("{d}", .{envelope.units.len});
    try writer.writeAll(",\"bytes\":");
    try writer.print("{d}", .{envelope.shown_bytes});
    try writer.writeAll("},\"units\":[");
    for (envelope.units, 0..) |item, index| {
        if (index != 0) try writer.writeByte(',');
        try renderJsonUnit(item, writer);
    }
    try writer.writeAll("],");
    if (envelope.content) |content| {
        try writer.writeAll("\"content\":");
        try writeJsonString(writer, content);
        try writer.writeByte(',');
    }
    if (envelope.note) |note| {
        try writer.writeAll("\"note\":");
        try writeJsonString(writer, note);
        try writer.writeByte(',');
    }
    try writer.writeAll("\"next\":");
    if (envelope.next) |next| {
        try writer.writeAll("{\"addr\":");
        try writeJsonAddress(writer, next.addr);
        try writer.writeAll(",\"command\":");
        try writeJsonString(writer, next.command);
        try writer.writeByte('}');
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\"truncated\":");
    try writer.writeAll(if (envelope.truncated) "true" else "false");
    try writer.writeAll("}\n");
}

/// Writes one unit's summary line and its indentation.
///
/// `depth` is the nesting level to indent by; null falls back to the unit's
/// own `meta.level`, and a unit with neither prints flush left.
fn renderTextUnit(
    item: Unit,
    depth: ?u32,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    const level = @min(depth orelse item.meta.level orelse 0, max_indent_depth);
    for (0..level) |_| try writer.writeAll("  ");
    try item.addr.format(writer);
    try writer.writeAll(" (");
    var first = true;
    try writeFact(writer, &first, "{s}", .{describeKind(item)});
    if (item.meta.element_count) |count| {
        try writeFact(writer, &first, "{d} {s}", .{
            count,
            countNoun(item.kind, count),
        });
    }
    if (item.meta.null_count) |nulls| {
        try writeFact(writer, &first, "{d} {s}", .{ nulls, plural(nulls, "null", "nulls") });
    }
    if (item.meta.role) |role| {
        try writeFact(writer, &first, "role {s}", .{role});
    }
    // A malformed span can have its end before its start; saturate instead of
    // letting unsigned subtraction trip a safety check.
    try writeFact(writer, &first, "{d} B", .{item.span.end -| item.span.start});
    try writer.writeAll(")\n");
}

/// Writes one comma-separated fact, adding the separator after the first.
fn writeFact(
    writer: *std.Io.Writer,
    first: *bool,
    comptime format: []const u8,
    args: anytype,
) std.Io.Writer.Error!void {
    if (!first.*) try writer.writeAll(", ");
    first.* = false;
    try writer.print(format, args);
}

/// Writes the footer: shown and total units, rounded byte sizes, and either
/// the next command or a statement that nothing was omitted.
fn renderTextFooter(envelope: Envelope, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("# shown ");
    try writer.print("{d}", .{envelope.units.len});
    if (envelope.total_units) |total| {
        try writer.print(" of {d} units", .{total});
    } else {
        const count: u64 = envelope.units.len;
        try writer.print(" {s}", .{plural(count, "unit", "units")});
    }
    try writer.writeAll(" . ");
    try writeHumanSize(writer, envelope.shown_bytes);
    try writer.writeAll(" of ");
    try writeHumanSize(writer, envelope.file_bytes);
    if (envelope.next) |next| {
        try writer.writeAll(" . next: ");
        try writer.writeAll(next.command);
    } else {
        try writer.writeAll(" . no units omitted");
    }
    try writer.writeByte('\n');
}

/// Writes one JSON unit object with the fixed field order.
fn renderJsonUnit(item: Unit, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("{\"addr\":");
    try writeJsonAddress(writer, item.addr);
    try writer.writeAll(",\"kind\":");
    try writeJsonString(writer, describeKind(item));
    try writer.writeAll(",\"label\":");
    try writeJsonString(writer, item.label);
    try writer.print(",\"lines\":[{d},{d}],\"bytes\":", .{
        item.span.line_start,
        item.span.line_end,
    });
    try writer.print("{d}", .{item.span.end -| item.span.start});
    try writer.writeAll(",\"children\":");
    if (item.meta.element_count) |count| {
        try writer.print("{d}", .{count});
    } else {
        try writer.writeAll("null");
    }
    try writer.writeByte('}');
}

/// Returns the exact number of bytes `renderTextUnit` prints for `item`
/// without a walk depth: its address, indented by `meta.level`.
///
/// Used as `outline`'s cost model, so the budget bounds the summary lines it
/// prints. When the renderer indents by a walk depth instead of `meta.level`,
/// the real line differs only by the indentation delta.
pub fn unitTextCost(item: Unit) u64 {
    var counter: CountingWriter = .init();
    // The counting writer's drain always succeeds, so rendering cannot fail.
    renderTextUnit(item, null, &counter.writer) catch unreachable;
    return counter.count;
}

/// Returns the exact number of bytes `renderJsonUnit` prints for `item`.
pub fn unitJsonCost(item: Unit) u64 {
    var counter: CountingWriter = .init();
    // Same as unitTextCost: counting never fails.
    renderJsonUnit(item, &counter.writer) catch unreachable;
    return counter.count;
}

/// A zero-buffer writer that only counts the bytes written through it.
///
/// With no buffer every write goes straight to `drain`, which accepts it all
/// without copying, so rendering into it costs no memory and yields the exact
/// byte count.
const CountingWriter = struct {
    count: u64 = 0,
    writer: std.Io.Writer,

    fn init() CountingWriter {
        return .{ .writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} } };
    }

    fn drain(
        w: *std.Io.Writer,
        data: []const []const u8,
        splat: usize,
    ) std.Io.Writer.Error!usize {
        // The vtable is only reachable through the embedded writer, so the
        // containing struct is recovered from it; the cast restores the
        // alignment the field already has.
        const self: *CountingWriter = @alignCast(@fieldParentPtr("writer", w));
        const count = std.Io.Writer.countSplat(data, splat);
        self.count += count;
        return count;
    }
};

/// Returns the type name the format supplied, or the unit kind's tag name.
fn describeKind(item: Unit) []const u8 {
    return item.meta.type_name orelse @tagName(item.kind);
}

/// Returns the noun for a container count: keys for objects, elements else.
fn countNoun(kind: UnitKind, count: u64) []const u8 {
    return switch (kind) {
        .object => plural(count, "key", "keys"),
        else => plural(count, "element", "elements"),
    };
}

/// Returns the singular or plural spelling for a count.
fn plural(count: anytype, singular: []const u8, many: []const u8) []const u8 {
    return if (count == 1) singular else many;
}

/// Writes `value` in decimal with commas every three digits.
fn writeGrouped(writer: *std.Io.Writer, value: u64) std.Io.Writer.Error!void {
    var buffer: [20]u8 = undefined;
    // Twenty bytes holds any u64 in decimal.
    const digits = std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable;
    for (digits, 0..) |digit, index| {
        if (index != 0 and (digits.len - index) % 3 == 0) try writer.writeByte(',');
        try writer.writeByte(digit);
    }
}

/// Writes a rounded human size: binary units, one decimal below ten, whole
/// numbers above, so 511,596 bytes prints as "500 KB".
fn writeHumanSize(writer: *std.Io.Writer, bytes: u64) std.Io.Writer.Error!void {
    if (bytes < 1024) {
        try writer.print("{d} B", .{bytes});
        return;
    }
    const unit_names = [_][]const u8{ "KB", "MB", "GB", "TB", "PB", "EB" };
    var divisor: u64 = 1024;
    var name_index: usize = 0;
    while (bytes / divisor >= 1024 and name_index + 1 < unit_names.len) {
        divisor *= 1024;
        name_index += 1;
    }
    // u128 keeps the scaling exact for the largest u64.
    const tenths = (@as(u128, bytes) * 10 + divisor / 2) / divisor;
    if (tenths < 100) {
        try writer.print("{d}.{d} {s}", .{ tenths / 10, tenths % 10, unit_names[name_index] });
    } else {
        try writer.print("{d} {s}", .{ (tenths + 5) / 10, unit_names[name_index] });
    }
}

/// Writes a JSON string with quotes, backslashes and control characters
/// escaped. Valid UTF-8, including multi-byte sequences, passes through.
fn writeJsonString(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try writer.writeByte('"');
    try writeJsonStringChars(writer, text);
    try writer.writeByte('"');
}

/// Writes JSON-escaped string contents without the surrounding quotes.
fn writeJsonStringChars(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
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
}

/// Writes an address as a JSON string, escaping its canonical spelling.
fn writeJsonAddress(writer: *std.Io.Writer, addr: Address) std.Io.Writer.Error!void {
    try writer.writeByte('"');
    var adapter: JsonAddressWriter = .init(writer);
    try addr.format(&adapter.writer);
    try writer.writeByte('"');
}

/// A zero-buffer writer that JSON-escapes everything formatted through it and
/// forwards the result to `parent`.
const JsonAddressWriter = struct {
    parent: *std.Io.Writer,
    writer: std.Io.Writer,

    /// Builds an adapter that writes escaped bytes to `parent`.
    fn init(parent: *std.Io.Writer) JsonAddressWriter {
        return .{
            .parent = parent,
            .writer = .{
                .vtable = &.{ .drain = drain },
                // No buffer: every byte reaches `drain` immediately, so the
                // caller never has to flush before closing the JSON string.
                .buffer = &.{},
            },
        };
    }

    /// Escapes `data` into the parent writer and reports it all consumed.
    fn drain(
        w: *std.Io.Writer,
        data: []const []const u8,
        splat: usize,
    ) std.Io.Writer.Error!usize {
        // The adapter's `writer` field is embedded in a `JsonAddressWriter`, and
        // the vtable is only reachable through that field, so the parent
        // pointer is recovered from it. The cast restores the containing
        // type's alignment.
        const self: *JsonAddressWriter = @alignCast(@fieldParentPtr("writer", w));
        for (data[0 .. data.len - 1]) |bytes| try writeJsonStringChars(self.parent, bytes);
        const pattern = data[data.len - 1];
        for (0..splat) |_| try writeJsonStringChars(self.parent, pattern);
        return std.Io.Writer.countSplat(data, splat);
    }
};
/// Builds a unit for the tests.
fn testUnit(
    addr_text: []const u8,
    kind: UnitKind,
    label: []const u8,
    start: u64,
    end: u64,
    meta: unit.Meta,
) !Unit {
    return .{
        .addr = try address.parse(addr_text),
        .kind = kind,
        .label = label,
        .span = .{ .start = start, .end = end, .line_start = 1, .line_end = 1 },
        .meta = meta,
        .children = .none,
    };
}

/// Renders `envelope` as text and compares it with `expected`.
fn expectText(envelope: Envelope, expected: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try renderText(envelope, &writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

/// Renders `envelope` as JSON and compares it with `expected`.
fn expectJson(envelope: Envelope, expected: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try renderJson(envelope, &writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

/// The envelope shared by the golden tests: three units, a known total, and a
/// continuation.
fn goldenEnvelope(units: []const Unit) !Envelope {
    return .{
        .path = "sessionlog02.json",
        .format = "json",
        .file_bytes = 511596,
        .file_lines = 1,
        .units = units,
        .shown_bytes = 7900,
        .total_units = 214,
        .next = .{
            .addr = try address.parse("$.messages[0:12]"),
            .command = "scry slice sessionlog02.json '$.messages[0:12]'",
        },
        .truncated = true,
    };
}

test "renderText writes the golden envelope" {
    var units = [_]Unit{
        try testUnit("$.meta", .object, "meta", 0, 212, .{
            .type_name = "object",
            .element_count = 3,
            .level = 0,
        }),
        try testUnit("$.meta.model", .field, "model", 100, 140, .{
            .type_name = "string",
            .level = 1,
        }),
        try testUnit("$.items", .array, "items", 212, 400, .{
            .element_count = 2,
            .null_count = 1,
            .level = 0,
        }),
    };
    const expected =
        "# sessionlog02.json . json . 511,596 B . 1 line\n" ++
        "$.meta (object, 3 keys, 212 B)\n" ++
        "  $.meta.model (string, 40 B)\n" ++
        "$.items (array, 2 elements, 1 null, 188 B)\n" ++
        "# shown 3 of 214 units . 7.7 KB of 500 KB . next: " ++
        "scry slice sessionlog02.json '$.messages[0:12]'\n";
    try expectText(try goldenEnvelope(&units), expected);
}

test "renderJson writes the golden envelope" {
    var units = [_]Unit{
        try testUnit("$.meta", .object, "meta", 0, 212, .{
            .type_name = "object",
            .element_count = 3,
            .level = 0,
        }),
        try testUnit("$.meta.model", .field, "model", 100, 140, .{
            .type_name = "string",
            .level = 1,
        }),
        try testUnit("$.items", .array, "items", 212, 400, .{
            .element_count = 2,
            .null_count = 1,
            .level = 0,
        }),
    };
    // A golden byte string: splitting it would change what is under test.
    const expected =
        "{\"v\":1,\"path\":\"sessionlog02.json\",\"format\":\"json\"," ++
        "\"file\":{\"bytes\":511596,\"lines\":1}," ++
        "\"shown\":{\"units\":3,\"bytes\":7900}," ++
        "\"units\":[{\"addr\":\"$.meta\",\"kind\":\"object\"," ++
        "\"label\":\"meta\",\"lines\":[1,1],\"bytes\":212,\"children\":3}," ++
        "{\"addr\":\"$.meta.model\",\"kind\":\"string\"," ++
        "\"label\":\"model\",\"lines\":[1,1],\"bytes\":40,\"children\":null}," ++
        "{\"addr\":\"$.items\",\"kind\":\"array\",\"label\":\"items\"," ++
        "\"lines\":[1,1],\"bytes\":188,\"children\":2}]," ++
        "\"next\":{\"addr\":\"$.messages[0:12]\"," ++
        "\"command\":\"scry slice sessionlog02.json '$.messages[0:12]'\"}," ++
        "\"truncated\":true}\n";
    try expectJson(try goldenEnvelope(&units), expected);
}

test "renderJson writes slice content before next" {
    const units = [_]Unit{
        try testUnit("L1-2", .lines, "", 0, 11, .{ .element_count = 1 }),
    };
    const envelope: Envelope = .{
        .path = "notes.txt",
        .format = "text",
        .file_bytes = 11,
        .file_lines = 2,
        .units = &units,
        .shown_bytes = 11,
        .total_units = 1,
        .content = "hello\nworld",
        .next = .{
            .addr = try address.parse("L3-4"),
            .command = "scry slice notes.txt 'L3-4'",
        },
        .truncated = true,
    };
    const expected =
        "{\"v\":1,\"path\":\"notes.txt\",\"format\":\"text\"," ++
        "\"file\":{\"bytes\":11,\"lines\":2}," ++
        "\"shown\":{\"units\":1,\"bytes\":11}," ++
        "\"units\":[{\"addr\":\"L1-2\",\"kind\":\"lines\",\"label\":\"\"," ++
        "\"lines\":[1,1],\"bytes\":11,\"children\":1}]," ++
        "\"content\":\"hello\\nworld\"," ++
        "\"next\":{\"addr\":\"L3-4\",\"command\":\"scry slice notes.txt 'L3-4'\"}," ++
        "\"truncated\":true}\n";
    try expectJson(envelope, expected);
}

test "renderText indents by depths instead of meta.level" {
    const units = [_]Unit{
        try testUnit("md:1", .heading, "one", 0, 10, .{ .level = 1 }),
        try testUnit("md:4", .heading, "four", 10, 20, .{ .level = 4 }),
    };
    var depths = [_]u32{ 1, 2 };
    const envelope: Envelope = .{
        .path = "a.md",
        .format = "markdown",
        .file_bytes = 20,
        .file_lines = 4,
        .units = &units,
        .depths = &depths,
        .shown_bytes = 20,
        .total_units = 2,
        .next = null,
        .truncated = false,
    };
    try expectText(envelope,
        \\# a.md . markdown . 20 B . 4 lines
        \\  md:1 (heading, 10 B)
        \\    md:4 (heading, 10 B)
        \\# shown 2 of 2 units . 20 B of 20 B . no units omitted
        \\
    );
}

test "unit costs match the rendered bytes" {
    const item = try testUnit("$.meta.model", .field, "model", 100, 140, .{
        .type_name = "string",
        .level = 2,
    });

    var text: [256]u8 = undefined;
    var text_writer: std.Io.Writer = .fixed(&text);
    try renderTextUnit(item, null, &text_writer);
    try std.testing.expectEqual(text_writer.buffered().len, unitTextCost(item));

    var json: [512]u8 = undefined;
    var json_writer: std.Io.Writer = .fixed(&json);
    try renderJsonUnit(item, &json_writer);
    try std.testing.expectEqual(json_writer.buffered().len, unitJsonCost(item));
}

test "the note renders after the header and before next" {
    var units = [_]Unit{
        try testUnit("$.a", .field, "a", 0, 10, .{ .type_name = "string" }),
    };
    const envelope: Envelope = .{
        .path = "broken.zig",
        .format = "code",
        .file_bytes = 10,
        .file_lines = 1,
        .units = &units,
        .shown_bytes = 10,
        .total_units = 1,
        .note = "parse recovered; structure is approximate",
        .next = .{
            .addr = try address.parse("$.a"),
            .command = "scry slice broken.zig '$.a'",
        },
        .truncated = true,
    };
    try expectText(envelope,
        \\# broken.zig . code . 10 B . 1 line
        \\# note: parse recovered; structure is approximate
        \\$.a (string, 10 B)
        \\# shown 1 of 1 units . 10 B of 10 B . next: scry slice broken.zig '$.a'
        \\
    );
    try expectJson(
        envelope,
        "{\"v\":1,\"path\":\"broken.zig\",\"format\":\"code\"," ++
            "\"file\":{\"bytes\":10,\"lines\":1}," ++
            "\"shown\":{\"units\":1,\"bytes\":10}," ++
            "\"units\":[{\"addr\":\"$.a\",\"kind\":\"string\",\"label\":\"a\"," ++
            "\"lines\":[1,1],\"bytes\":10,\"children\":null}]," ++
            "\"note\":\"parse recovered; structure is approximate\"," ++
            "\"next\":{\"addr\":\"$.a\",\"command\":\"scry slice broken.zig '$.a'\"}," ++
            "\"truncated\":true}\n",
    );
}

test "renderText agrees the header noun with the line count" {
    const envelope: Envelope = .{
        .path = "file.json",
        .format = "json",
        .file_bytes = 1024,
        .file_lines = 2,
        .units = &.{},
        .shown_bytes = 0,
        .total_units = 0,
        .next = null,
        .truncated = false,
    };
    const expected =
        \\# file.json . json . 1,024 B . 2 lines
        \\# shown 0 of 0 units . 0 B of 1.0 KB . no units omitted
        \\
    ;
    try expectText(envelope, expected);
}

test "renderText footer without a total or a continuation" {
    var units = [_]Unit{
        try testUnit("$.a", .field, "a", 0, 1024, .{ .type_name = "string" }),
    };
    var envelope: Envelope = .{
        .path = "file.json",
        .format = "json",
        .file_bytes = 511596,
        .file_lines = 1,
        .units = &units,
        .shown_bytes = 1024,
        .total_units = null,
        .next = null,
        .truncated = false,
    };
    try expectText(envelope,
        \\# file.json . json . 511,596 B . 1 line
        \\$.a (string, 1024 B)
        \\# shown 1 unit . 1.0 KB of 500 KB . no units omitted
        \\
    );

    envelope.next = .{
        .addr = try address.parse("$.a"),
        .command = "scry slice file.json '$.a'",
    };
    try expectText(envelope,
        \\# file.json . json . 511,596 B . 1 line
        \\$.a (string, 1024 B)
        \\# shown 1 unit . 1.0 KB of 500 KB . next: scry slice file.json '$.a'
        \\
    );
}

test "writeJsonString escapes JSON metacharacters" {
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "plain", .expected = "\"plain\"" },
        .{ .input = "he said \"hi\"", .expected = "\"he said \\\"hi\\\"\"" },
        .{ .input = "a\nb", .expected = "\"a\\nb\"" },
        .{ .input = "a\\b", .expected = "\"a\\\\b\"" },
        .{ .input = "😀", .expected = "\"😀\"" },
        .{ .input = "\x01", .expected = "\"\\u0001\"" },
    };
    for (cases) |case| {
        var buffer: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try writeJsonString(&writer, case.input);
        try std.testing.expectEqualStrings(case.expected, writer.buffered());
    }
}

test "renderers are deterministic" {
    var units = [_]Unit{
        try testUnit("$.meta", .object, "meta", 0, 212, .{ .element_count = 3 }),
    };
    const envelope = try goldenEnvelope(&units);

    var first_text: [4096]u8 = undefined;
    var second_text: [4096]u8 = undefined;
    var first_text_writer: std.Io.Writer = .fixed(&first_text);
    var second_text_writer: std.Io.Writer = .fixed(&second_text);
    try renderText(envelope, &first_text_writer);
    try renderText(envelope, &second_text_writer);
    try std.testing.expectEqualStrings(first_text_writer.buffered(), second_text_writer.buffered());

    var first_json: [4096]u8 = undefined;
    var second_json: [4096]u8 = undefined;
    var first_json_writer: std.Io.Writer = .fixed(&first_json);
    var second_json_writer: std.Io.Writer = .fixed(&second_json);
    try renderJson(envelope, &first_json_writer);
    try renderJson(envelope, &second_json_writer);
    try std.testing.expectEqualStrings(first_json_writer.buffered(), second_json_writer.buffered());
}
