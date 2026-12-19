//! The JSON adapter: a JSON document as a lazy unit tree over the span
//! tokenizer.
//!
//! `buildRoot` validates the document once with the streaming tokenizer and
//! returns a root unit addressed `$`. Every container exposes its members
//! through `Unit.LazyChildren`: a resolver keeps the document bytes, the
//! container span, the parent path text and a cursor, and materializes one
//! child per call with `json_spans.nextChild`. Only units a walk visits are
//! ever built, so a 500 MB minified document costs O(depth) scan state plus
//! one resolver per visited container, not a node per value.
//!
//! Paths are canonical JSON paths as `Address` spells them. An object member
//! extends its parent with `.key` when the decoded key is non-empty and
//! contains none of `.`, `[`, `]`, `"`, `\` or a control byte; otherwise it
//! uses `["quoted key"]`. Inside the quoted form `"` and `\` are escaped, the
//! named controls use `\b`, `\f`, `\n`, `\r`, `\t`, and any other control byte
//! becomes `\u00XX`. Array elements append `[N]`, with `N` in decimal.
//!
//! Known limit: `Tree` matches a quoted key against a label by decoding the
//! short escapes and comparing any other escape verbatim, so a key holding a
//! control byte with no short escape is printed as `\u00XX` but does not
//! resolve back through `Tree.resolve`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const address = @import("../Address.zig");
const Source = @import("../Source.zig");
const Tree = @import("../Tree.zig");
const unit = @import("../Unit.zig");
const json_spans = @import("json_spans.zig");

const Unit = unit.Unit;

/// Failures from building a JSON root or materializing a child: allocation,
/// or any scan error from `json_spans` (`UnexpectedEnd`, `UnexpectedByte`,
/// `DepthExceeded`, `InvalidString`, `InvalidNumber`, `InvalidLiteral`).
///
/// Errors carry no offset. To locate a failure, rescan the same bytes with
/// `json_spans.Tokenizer` and a `json_spans.Diagnostics`, which records the
/// failing byte offset.
pub const BuildError = Allocator.Error || json_spans.ScanError;

/// Builds the root unit for a JSON source.
///
/// The document is validated once, from `src.bom_len` to the end, so malformed
/// JSON and nesting beyond `json_spans.depth_max` fail here rather than during
/// a later walk. The root address is `$`, its span is the root value trimmed
/// of surrounding whitespace and of the BOM, and its kind is `.object`,
/// `.array`, or `.field` for a scalar document. `meta.type_name`, `level` 0
/// and, for containers, `element_count` (and `null_count` for arrays) are
/// filled in.
///
/// Container children are lazy and allocated from `arena` as they are
/// visited; `src` must outlive them because spans and labels borrow its bytes.
/// An empty or whitespace-only document is `error.UnexpectedEnd`.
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
    const scan = try scanDocument(text, src.bom_len);
    const root_span = spanOf(index, scan.first.start, scan.end);
    const kind: unit.UnitKind = switch (scan.first_kind) {
        .object_start => .object,
        .array_start => .array,
        else => .field,
    };
    const type_name = json_spans.typeOf(text, .{
        .start = scan.first.start,
        .end = scan.end,
    }) orelse return error.UnexpectedByte;

    var root = Unit{
        .addr = .{ .json_path = "$" },
        .kind = kind,
        .label = src.path(),
        .span = root_span,
        .meta = .{
            .type_name = type_name,
            .element_count = if (isContainer(kind)) @as(?u64, scan.elements) else null,
            .null_count = if (kind == .array) @as(?u64, scan.nulls) else null,
            .level = 0,
        },
        .children = .none,
    };
    if (isContainer(kind)) {
        root.children = .{ .lazy = .{
            .context = try newResolver(arena, .{
                .text = text,
                .index = index,
                .container = .{ .start = scan.first.start, .end = scan.end },
                .cursor = scan.first.start + 1,
                .path = "$",
                .level = 1,
                .is_object = kind == .object,
            }),
            .next_fn = Resolver.next,
        } };
    }
    return root;
}

/// What the validating pass learned about the document.
const DocumentScan = struct {
    /// Span of the first structural token, which starts the root value.
    first: json_spans.Span,
    /// Kind of that token: a bracket, or the first token of a scalar root.
    first_kind: json_spans.Kind,
    /// End of the last token, which is the end of the root value.
    end: u64,
    /// Direct children of the root container.
    elements: u64 = 0,
    /// Null elements among them, counted for arrays only.
    nulls: u64 = 0,
};

/// Validates the whole document and measures the root in one streaming pass.
///
/// The tokenizer keeps O(depth) state. Child counting rides on the same pass:
/// a key token seen at depth 1 belongs to the root object, and a value token
/// seen at depth 1 is a root array element. Returns `error.UnexpectedEnd` for
/// an empty document, and the tokenizer's error for anything malformed.
fn scanDocument(text: []const u8, start: u64) BuildError!DocumentScan {
    var tokenizer = json_spans.Tokenizer.init(text);
    tokenizer.index = start;
    var diagnostics: json_spans.Diagnostics = .{};
    var first: ?json_spans.Token = null;
    var end = start;
    var elements: u64 = 0;
    var nulls: u64 = 0;
    while (true) {
        // Depth before the token: a container opener has already pushed by the
        // time it is returned, but it is still a direct child at depth 1.
        const depth_before = tokenizer.depth;
        const token = (try tokenizer.next(&diagnostics)) orelse break;
        if (first == null) {
            first = token;
        } else if (first.?.kind == .object_start) {
            if (token.kind == .key and depth_before == 1) elements += 1;
        } else if (first.?.kind == .array_start) {
            if (depth_before == 1 and isValueToken(token.kind)) {
                elements += 1;
                if (token.kind == .null) nulls += 1;
            }
        }
        end = token.span.end;
    }
    const root = first orelse return error.UnexpectedEnd;
    return .{
        .first = root.span,
        .first_kind = root.kind,
        .end = end,
        .elements = elements,
        .nulls = nulls,
    };
}

/// Returns whether a token starts or is a value, as opposed to a key, comma or
/// colon.
fn isValueToken(kind: json_spans.Kind) bool {
    return switch (kind) {
        .string, .number, .boolean, .null, .object_start, .array_start => true,
        .object_end, .array_end, .key, .comma, .colon => false,
    };
}

/// Returns whether a unit of this kind has children.
fn isContainer(kind: unit.UnitKind) bool {
    return kind == .object or kind == .array;
}

/// Builds a unit span from byte offsets, mapping them through `index`.
///
/// The line range is half-open: `line_end` is one past the line holding the
/// last byte, saturating at the `u32` limit.
fn spanOf(index: Source.LineIndex, start: u64, end: u64) unit.Span {
    const last = if (end > start) end - 1 else start;
    return .{
        .start = start,
        .end = end,
        .line_start = index.lineOf(start),
        .line_end = index.lineOf(last) +| 1,
    };
}

/// Resolver state for one container's lazy children, allocated in the arena
/// of the walk that materializes them.
const Resolver = struct {
    /// The whole document, borrowed from the source.
    text: []const u8,
    /// Line index over `text`, owned by the same arena.
    index: Source.LineIndex,
    /// The container this resolver enumerates.
    container: json_spans.Span,
    /// Scan position: just inside the opener, then past each yielded child.
    cursor: u64,
    /// The container's own path text, which child paths extend.
    path: []const u8,
    /// `meta.level` for the children this resolver yields.
    level: u32,
    /// Whether the container is an object, which decides key versus index.
    is_object: bool,
    /// Position of the next array element.
    element_index: u64 = 0,
    /// Number of calls to `next`, which the laziness test inspects.
    scanned: u64 = 0,

    /// Materializes the next child, or returns null at the container's closer.
    fn next(context: *anyopaque, arena: Allocator) unit.ResolveError!?Unit {
        // The lazy contract stores this resolver behind a type-erased pointer,
        // so the cast restores the type it was created with.
        const self: *Resolver = @ptrCast(@alignCast(context));
        self.scanned += 1;
        const child = (try json_spans.nextChild(self.text, &self.cursor, null)) orelse
            return null;
        return try self.childUnit(arena, child);
    }

    /// Builds one child unit from a span pair, with its own lazy children when
    /// the value is a container.
    fn childUnit(
        self: *Resolver,
        arena: Allocator,
        child: json_spans.ChildSpan,
    ) BuildError!Unit {
        const type_name = json_spans.typeOf(self.text, child.value) orelse
            return error.UnexpectedByte;
        const kind: unit.UnitKind = if (std.mem.eql(u8, type_name, "object"))
            .object
        else if (std.mem.eql(u8, type_name, "array"))
            .array
        else
            .field;

        var label: []const u8 = undefined;
        var path: []const u8 = undefined;
        if (self.is_object) {
            const key_span = child.key orelse return error.UnexpectedByte;
            const raw_key = self.text[@intCast(key_span.start)..@intCast(key_span.end)];
            const key = try decodeKey(arena, raw_key);
            label = key;
            path = try objectPath(arena, self.path, key);
        } else {
            const position = self.element_index;
            self.element_index += 1;
            label = try std.fmt.allocPrint(arena, "{d}", .{position});
            path = try std.fmt.allocPrint(arena, "{s}[{d}]", .{ self.path, position });
        }

        var element_count: ?u64 = null;
        var null_count: ?u64 = null;
        if (isContainer(kind)) {
            const counts = try countChildren(self.text, child.value);
            element_count = counts.elements;
            if (kind == .array) null_count = counts.nulls;
        }

        var result = Unit{
            .addr = .{ .json_path = path },
            .kind = kind,
            .label = label,
            .span = spanOf(self.index, child.value.start, child.value.end),
            .meta = .{
                .type_name = type_name,
                .element_count = element_count,
                .null_count = null_count,
                .level = self.level,
            },
            .children = .none,
        };
        if (isContainer(kind)) {
            result.children = .{ .lazy = .{
                .context = try newResolver(arena, .{
                    .text = self.text,
                    .index = self.index,
                    .container = child.value,
                    .cursor = child.value.start + 1,
                    .path = path,
                    .level = self.level + 1,
                    .is_object = kind == .object,
                }),
                .next_fn = Resolver.next,
            } };
        }
        return result;
    }
};

/// Allocates and fills a resolver in `arena`.
fn newResolver(arena: Allocator, state: Resolver) Allocator.Error!*Resolver {
    const resolver = try arena.create(Resolver);
    resolver.* = state;
    return resolver;
}

/// Direct-child counts of one container.
const ChildCounts = struct {
    elements: u64 = 0,
    nulls: u64 = 0,
};

/// Counts the direct children of `container`, and its null values.
///
/// This costs O(span) time and O(depth) memory per container, because each
/// child is located by resuming the scan and skipping its value. It runs only
/// when a container unit is materialized, and once for the root in
/// `buildRoot`, so a walk that visits few containers pays for few counts.
fn countChildren(text: []const u8, container: json_spans.Span) json_spans.ScanError!ChildCounts {
    // A container span starts at its opener; the scan resumes just inside it.
    var cursor = container.start + 1;
    var counts: ChildCounts = .{};
    while ((try json_spans.nextChild(text, &cursor, null))) |child| {
        counts.elements += 1;
        const type_name = json_spans.typeOf(text, child.value);
        if (type_name) |name| {
            if (std.mem.eql(u8, name, "null")) counts.nulls += 1;
        }
    }
    return counts;
}

/// Decodes a raw JSON key string, quotes included, into UTF-8 text.
///
/// Escapes and surrogate pairs are decoded; the tokenizer has already
/// validated them, but malformed input still returns `error.InvalidString`
/// rather than panicking. The result is allocated in `arena`.
fn decodeKey(arena: Allocator, raw: []const u8) BuildError![]const u8 {
    if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return error.InvalidString;
    const end = raw.len - 1;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i < end) {
        const byte = raw[i];
        if (byte != '\\') {
            try out.append(arena, byte);
            i += 1;
            continue;
        }
        if (i + 1 >= end) return error.InvalidString;
        const escape = raw[i + 1];
        const decoded: ?u8 = switch (escape) {
            '"' => '"',
            '\\' => '\\',
            '/' => '/',
            'b' => 0x08,
            'f' => 0x0c,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'u' => {
                const code = try hex4(raw, i + 2, end);
                var codepoint: u21 = code;
                var consumed: usize = 6;
                if (code >= 0xd800 and code <= 0xdbff) {
                    // A high surrogate must pair with a following low one.
                    if (i + 12 > end or raw[i + 6] != '\\' or raw[i + 7] != 'u') {
                        return error.InvalidString;
                    }
                    const low = try hex4(raw, i + 8, end);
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
                try out.appendSlice(arena, buf[0..len]);
                i += consumed;
                continue;
            },
            else => return error.InvalidString,
        };
        try out.append(arena, decoded.?);
        i += 2;
    }
    return out.toOwnedSlice(arena);
}

/// Reads four hex digits at `start`, which must end by `end`.
fn hex4(raw: []const u8, start: usize, end: usize) BuildError!u16 {
    if (start + 4 > end) return error.InvalidString;
    var value: u16 = 0;
    for (raw[start .. start + 4]) |c| {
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

test "minified object exposes lazy field children" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "{\"a\":1,\"b\":[true,null],\"c\":{}}";
    var src = try testSource(arena, "min.json", text);
    const root = try buildRoot(arena, &src);

    try expectPath(root, "$");
    try expectEqual(unit.UnitKind.object, root.kind);
    try expectEqual(@as(u64, 0), root.span.start);
    try expectEqual(@as(u64, text.len), root.span.end);
    try expectEqualStrings("object", root.meta.type_name.?);
    try expectEqual(@as(?u64, 3), root.meta.element_count);
    try expectEqual(@as(?u64, null), root.meta.null_count);
    try expectEqual(@as(?u32, 0), root.meta.level);

    const children = try collectChildren(arena, root);
    try expectEqual(@as(usize, 3), children.len);

    try expectEqualStrings("a", children[0].label);
    try expectPath(children[0], "$.a");
    try expectEqual(unit.UnitKind.field, children[0].kind);
    try expectEqualStrings("number", children[0].meta.type_name.?);
    try expectEqual(@as(?u64, null), children[0].meta.element_count);
    try expectEqual(@as(?u32, 1), children[0].meta.level);

    try expectEqualStrings("b", children[1].label);
    try expectPath(children[1], "$.b");
    try expectEqual(unit.UnitKind.array, children[1].kind);
    try expectEqual(@as(?u64, 2), children[1].meta.element_count);
    try expectEqual(@as(?u64, 1), children[1].meta.null_count);

    const b_children = try collectChildren(arena, children[1]);
    try expectEqual(@as(usize, 2), b_children.len);
    try expectPath(b_children[0], "$.b[0]");
    try expectEqualStrings("0", b_children[0].label);
    try expectEqualStrings("boolean", b_children[0].meta.type_name.?);
    try expectPath(b_children[1], "$.b[1]");
    try expectEqualStrings("null", b_children[1].meta.type_name.?);

    try expectPath(children[2], "$.c");
    try expectEqual(unit.UnitKind.object, children[2].kind);
    try expectEqual(@as(?u64, 0), children[2].meta.element_count);
    try expectEqual(@as(usize, 0), (try collectChildren(arena, children[2])).len);
}

test "pretty document keeps spans and line numbers" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = " \n{\n  \"name\": \"scry\",\n  \"items\": [\n    1,\n    2\n  ]\n}\n\t";
    var src = try testSource(arena, "pretty.json", text);
    const root = try buildRoot(arena, &src);

    try expectEqual(@as(u64, 2), root.span.start);
    try expectEqual(@as(u64, text.len - 2), root.span.end);
    try expectEqual(@as(u32, 2), root.span.line_start);
    try expectEqual(@as(?u64, 2), root.meta.element_count);

    const children = try collectChildren(arena, root);
    try expectEqual(@as(usize, 2), children.len);

    const name_value = std.mem.indexOf(u8, text, "\"scry\"").?;
    try expectEqual(@as(u64, name_value), children[0].span.start);
    try expectEqual(@as(u64, name_value + "\"scry\"".len), children[0].span.end);
    try expectEqual(@as(u32, 3), children[0].span.line_start);
    try expectEqual(@as(u32, 4), children[0].span.line_end);

    const items_children = try collectChildren(arena, children[1]);
    try expectEqual(@as(usize, 2), items_children.len);
    try expectPath(items_children[0], "$.items[0]");
    try expectPath(items_children[1], "$.items[1]");
}

test "nested arrays and objects stay lazy at every level" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "{\"outer\":{\"inner\":[1,{\"x\":2}]}}";
    var src = try testSource(arena, "nested.json", text);
    const root = try buildRoot(arena, &src);

    const outer = (try collectChildren(arena, root))[0];
    try expectPath(outer, "$.outer");
    try expectEqual(unit.UnitKind.object, outer.kind);

    const inner = (try collectChildren(arena, outer))[0];
    try expectPath(inner, "$.outer.inner");
    try expectEqual(unit.UnitKind.array, inner.kind);
    try expectEqual(@as(?u64, 2), inner.meta.element_count);

    const elements = try collectChildren(arena, inner);
    try expectPath(elements[0], "$.outer.inner[0]");
    try expectPath(elements[1], "$.outer.inner[1]");
    try expectEqual(unit.UnitKind.object, elements[1].kind);

    const x = (try collectChildren(arena, elements[1]))[0];
    try expectPath(x, "$.outer.inner[1].x");
    try expectEqualStrings("x", x.label);
    try expectEqualStrings("number", x.meta.type_name.?);
}

test "empty containers have no children" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var object_src = try testSource(arena, "empty.json", "{}");
    const object_root = try buildRoot(arena, &object_src);
    try expectEqual(unit.UnitKind.object, object_root.kind);
    try expectEqual(@as(?u64, 0), object_root.meta.element_count);
    try expectEqual(@as(usize, 0), (try collectChildren(arena, object_root)).len);

    var array_src = try testSource(arena, "empty.json", "[]");
    const array_root = try buildRoot(arena, &array_src);
    try expectEqual(unit.UnitKind.array, array_root.kind);
    try expectEqual(@as(?u64, 0), array_root.meta.element_count);
    try expectEqual(@as(?u64, 0), array_root.meta.null_count);
    try expectEqual(@as(usize, 0), (try collectChildren(arena, array_root)).len);
}

test "keys with dots, brackets, quotes and backslashes use quoted paths" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "{\"odd.key\":1,\"a[0]\":2,\"quote\\\"key\":3,\"back\\\\key\":4,\"\":5}";
    var src = try testSource(arena, "keys.json", text);
    const root = try buildRoot(arena, &src);
    const children = try collectChildren(arena, root);

    const expected = [_][]const u8{
        "$[\"odd.key\"]",
        "$[\"a[0]\"]",
        "$[\"quote\\\"key\"]",
        "$[\"back\\\\key\"]",
        "$[\"\"]",
    };
    const labels = [_][]const u8{ "odd.key", "a[0]", "quote\"key", "back\\key", "" };
    try expectEqual(expected.len, children.len);
    for (children, expected, labels) |child, path, label| {
        try expectPath(child, path);
        try expectEqualStrings(label, child.label);
        // The printed path is a valid address.
        _ = try address.parse(path);
    }
}

test "top-level array elements are addressed by index" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "[1,{\"a\":2},[3]]";
    var src = try testSource(arena, "top.json", text);
    const root = try buildRoot(arena, &src);

    try expectPath(root, "$");
    try expectEqual(unit.UnitKind.array, root.kind);
    try expectEqual(@as(?u64, 3), root.meta.element_count);
    try expectEqual(@as(?u64, 0), root.meta.null_count);

    const elements = try collectChildren(arena, root);
    try expectPath(elements[0], "$[0]");
    try expectEqualStrings("0", elements[0].label);
    try expectPath(elements[1], "$[1]");
    try expectEqualStrings("1", elements[1].label);
    try expectPath(elements[2], "$[2]");

    const a = (try collectChildren(arena, elements[1]))[0];
    try expectPath(a, "$[1].a");
    const inner = (try collectChildren(arena, elements[2]))[0];
    try expectPath(inner, "$[2][0]");
}

test "malformed JSON returns the scanner error" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { text: []const u8, expected: json_spans.ScanError }{
        .{ .text = "{\"a\": }", .expected = error.UnexpectedByte },
        .{ .text = "[1 2]", .expected = error.UnexpectedByte },
        .{ .text = "{} x", .expected = error.UnexpectedByte },
        .{ .text = "{\"a\":", .expected = error.UnexpectedEnd },
        .{ .text = "", .expected = error.UnexpectedEnd },
        .{ .text = "tru", .expected = error.UnexpectedEnd },
        .{ .text = "01", .expected = error.InvalidNumber },
    };
    for (cases) |case| {
        var src = try testSource(arena, "bad.json", case.text);
        try std.testing.expectError(case.expected, buildRoot(arena, &src));
    }
}

test "a document deeper than depth_max is rejected" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var text: std.ArrayList(u8) = .empty;
    try text.appendNTimes(arena, '[', json_spans.depth_max + 1);
    try text.appendNTimes(arena, ']', json_spans.depth_max + 1);
    var src = try testSource(arena, "deep.json", text.items);
    try std.testing.expectError(error.DepthExceeded, buildRoot(arena, &src));
}

test "a BOM is skipped and surrounding whitespace trimmed" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const content = Source.bom ++ "  {}  ";
    var src = Source{
        .path_name = "bom.json",
        .bom_len = Source.bom.len,
        .storage = .{ .owned = try arena.dupe(u8, content) },
    };
    const root = try buildRoot(arena, &src);
    try expectEqual(@as(u64, Source.bom.len + 2), root.span.start);
    try expectEqual(@as(u64, content.len - 2), root.span.end);
    try expectEqual(unit.UnitKind.object, root.kind);
}

test "only requested children are materialized" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "lazy.json", "[1,2,3,4]");
    const root = try buildRoot(arena, &src);

    var children = root.children;
    const lazy = switch (children) {
        .lazy => |lazy| lazy,
        else => return error.TestUnexpectedResult,
    };
    // The resolver is arena-owned and the lazy handle points straight at it.
    const resolver: *Resolver = @ptrCast(@alignCast(lazy.context));
    try expectEqual(@as(u64, 0), resolver.scanned);

    var iterator = children.iterate();
    const first = (try iterator.next(arena)) orelse return error.TestUnexpectedResult;
    try expectEqualStrings("0", first.label);
    try expectEqual(@as(u64, 1), resolver.scanned);

    const second = (try iterator.next(arena)) orelse return error.TestUnexpectedResult;
    try expectEqualStrings("1", second.label);
    try expectEqual(@as(u64, 2), resolver.scanned);
}

/// Writes `text` as a JSON string literal.
fn appendJsonString(gpa: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    try out.append(gpa, '"');
    for (text) |c| switch (c) {
        '"' => try out.appendSlice(gpa, "\\\""),
        '\\' => try out.appendSlice(gpa, "\\\\"),
        '\n' => try out.appendSlice(gpa, "\\n"),
        '\r' => try out.appendSlice(gpa, "\\r"),
        '\t' => try out.appendSlice(gpa, "\\t"),
        else => try out.append(gpa, c),
    };
    try out.append(gpa, '"');
}

/// Builds random valid JSON for the round-trip property test.
const Generator = struct {
    random: std.Random,
    gpa: Allocator,
    out: std.ArrayList(u8) = .empty,
    key_counter: u64 = 0,

    fn value(self: *Generator, depth: u32) Allocator.Error!void {
        // Containers stop at depth 3 so generation always terminates.
        if (depth >= 3) {
            switch (self.random.uintLessThan(u8, 4)) {
                0 => try self.string(),
                1 => try self.number(),
                2 => try self.out.appendSlice(self.gpa, "true"),
                else => try self.out.appendSlice(self.gpa, "null"),
            }
            return;
        }
        switch (self.random.uintLessThan(u8, 8)) {
            0 => try self.object(depth),
            1, 7 => try self.array(depth),
            2 => try self.string(),
            3 => try self.number(),
            4 => try self.out.appendSlice(self.gpa, "true"),
            5 => try self.out.appendSlice(self.gpa, "false"),
            else => try self.out.appendSlice(self.gpa, "null"),
        }
    }

    fn object(self: *Generator, depth: u32) Allocator.Error!void {
        try self.out.append(self.gpa, '{');
        const count = self.random.uintLessThan(u8, 4);
        for (0..count) |i| {
            if (i > 0) try self.out.append(self.gpa, ',');
            try self.whitespace();
            try self.key();
            try self.whitespace();
            try self.out.append(self.gpa, ':');
            try self.whitespace();
            try self.value(depth + 1);
            try self.whitespace();
        }
        try self.out.append(self.gpa, '}');
    }

    fn array(self: *Generator, depth: u32) Allocator.Error!void {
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

    fn key(self: *Generator) Allocator.Error!void {
        const samples = [_][]const u8{
            "plain",
            "odd.key",
            "a[0]",
            "close]",
            "quote\"",
            "back\\slash",
            "tab\there",
            "new\nline",
            "space key",
            "snow\u{2603}",
            "caf\u{e9}",
            "",
        };
        const sample = samples[self.random.uintLessThan(usize, samples.len)];
        // A unique suffix keeps sibling keys distinct, so each path names one
        // child and the round trip is unambiguous.
        const text = try std.fmt.allocPrint(self.gpa, "{s}#{d}", .{ sample, self.key_counter });
        defer self.gpa.free(text);
        self.key_counter += 1;
        try appendJsonString(self.gpa, &self.out, text);
    }

    fn string(self: *Generator) Allocator.Error!void {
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

    fn number(self: *Generator) Allocator.Error!void {
        const samples = [_][]const u8{
            "0",    "-0.5",    "42",   "-17", "3.14159",
            "1e10", "-2.5E-3", "1E+2",
        };
        try self.out.appendSlice(self.gpa, samples[self.random.uintLessThan(usize, samples.len)]);
    }

    fn whitespace(self: *Generator) Allocator.Error!void {
        const samples = " \t\n\r";
        var count = self.random.uintLessThan(u8, 3);
        while (count > 0) : (count -= 1) {
            try self.out.append(self.gpa, samples[self.random.uintLessThan(usize, samples.len)]);
        }
    }
};

test "property: every yielded address parses and resolves to its span" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x5c7a_9001);
    const random = prng.random();
    var round: u32 = 0;
    while (round < 20) : (round += 1) {
        var generator: Generator = .{ .random = random, .gpa = gpa };
        defer generator.out.deinit(gpa);
        try generator.value(0);
        const text = generator.out.items;

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var src = try testSource(arena, "prop.json", text);
        const root = try buildRoot(arena, &src);

        var tree = Tree.init(gpa, root);
        defer tree.deinit();

        const Seen = struct {
            text: []const u8,
            parsed: address.Address,
            span: unit.Span,
        };
        var seen: std.ArrayList(Seen) = .empty;
        defer {
            for (seen.items) |entry| gpa.free(entry.text);
            seen.deinit(gpa);
        }

        var walk = tree.iterator();
        defer walk.deinit();
        while (try walk.next()) |item| {
            const path = switch (item.addr) {
                .json_path => |path| path,
                else => return error.TestUnexpectedResult,
            };
            const owned = try gpa.dupe(u8, path);
            errdefer gpa.free(owned);
            const parsed = address.parse(owned) catch return error.TestUnexpectedResult;
            try seen.append(gpa, .{ .text = owned, .parsed = parsed, .span = item.span });
        }
        try expect(seen.items.len > 0);

        // Lazy children are single-pass, so each address resolves against a
        // freshly built tree over the same document.
        for (seen.items) |entry| {
            var fresh_state: std.heap.ArenaAllocator = .init(gpa);
            defer fresh_state.deinit();
            const fresh = fresh_state.allocator();
            var fresh_src = try testSource(fresh, "prop.json", text);
            const fresh_root = try buildRoot(fresh, &fresh_src);
            var fresh_tree = Tree.init(gpa, fresh_root);
            defer fresh_tree.deinit();

            const resolved = try fresh_tree.resolve(entry.parsed, null);
            try expectEqual(entry.span.start, resolved.span.start);
            try expectEqual(entry.span.end, resolved.span.end);
        }
    }
}
