//! The markdown adapter: a heading tree with frontmatter and fenced code.
//!
//! Headings are ATX headings (`#` through `######`) found outside fenced code
//! blocks. Each heading is addressed by its dotted position, `md:2.1`, and
//! spans its line through the line before the next heading of the same or a
//! higher level, so a heading unit covers its whole section.
//!
//! Fence rules: a fence opens on a line with up to three leading spaces and
//! at least three backticks or tildes; the rest of that line is the info
//! string. It closes on a line with up to three leading spaces, at least as
//! many of the same character, and nothing but spaces or tabs after them. A
//! backtick fence is never closed by tildes, or the other way around, and an
//! unclosed fence runs to the end of the file. Fenced lines are never scanned
//! for headings. Fences indented four or more spaces, or inside block quotes
//! or lists, are not recognized: this is a line scanner, not a full CommonMark
//! parser.
//!
//! Frontmatter is recognized only at the very start of the file: line 1 is
//! exactly `---` and some later line is `---` or `...`. Each key line in
//! between becomes a field unit addressed by its line range, which runs
//! through the key's continuation lines to the next key or the closing
//! delimiter. Frontmatter lines are not scanned for headings.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Source = @import("../Source.zig");
const unit = @import("../Unit.zig");
const Unit = unit.Unit;

/// Highest ATX heading level, which is also the number of numbering counters.
const heading_levels_max = 6;

/// Longest dotted number: ten digits per `u32` counter, one dot between them.
const number_len_max = heading_levels_max * 10 + (heading_levels_max - 1);

/// One ATX heading found outside fenced code.
const Heading = struct {
    /// 1-based line of the heading.
    line: u32,
    /// Heading level, 1 through `heading_levels_max`.
    level: u32,
    /// Dotted position such as `2.1`, arena-owned.
    number: []const u8,
    /// Heading text, borrowed from the source.
    text: []const u8,
    /// Index of the enclosing heading, or null at the top level.
    parent: ?usize,
    /// Indices of the direct sub-headings.
    child_indices: std.ArrayList(usize),
    /// First line after the section, filled when the heading closes.
    end_line: u32,
    /// First byte after the section, filled when the heading closes.
    end_byte: u64,
};

/// Frontmatter at the start of the file.
const Frontmatter = struct {
    /// One field unit per key, in document order.
    fields: []Unit,
    /// 1-based line after the closing delimiter.
    body_start: u32,
};

/// An open frontmatter key whose range is not closed yet.
const FrontmatterKey = struct {
    line: u32,
    text: []const u8,
};

/// An open fenced code block.
const Fence = struct {
    /// The fence character, '`' or '~'.
    marker: u8,
    /// Marker count of the opening fence; closing needs at least as many.
    length: usize,

    /// Returns the fence opened by `text`, or null when `text` is not an
    /// opening fence line.
    fn open(text: []const u8) ?Fence {
        const trimmed = trimIndent(text);
        if (trimmed.len < 3) return null;
        const marker = trimmed[0];
        if (marker != '`' and marker != '~') return null;
        var length: usize = 0;
        while (length < trimmed.len and trimmed[length] == marker) length += 1;
        if (length < 3) return null;
        return .{ .marker = marker, .length = length };
    }

    /// Returns whether `text` closes this fence.
    fn closes(self: Fence, text: []const u8) bool {
        const trimmed = trimIndent(text);
        var length: usize = 0;
        while (length < trimmed.len and trimmed[length] == self.marker) length += 1;
        if (length < self.length) return false;
        for (trimmed[length..]) |c| {
            if (c != ' ' and c != '\t') return false;
        }
        return true;
    }
};

/// Builds the root unit for a markdown source.
///
/// For a file of N lines the root address is `L1-(N+1)`, half-open like every
/// `Address` range; an empty file uses the smallest valid range, `L1`, with a
/// zero-width span. The root span carries the byte and line extents and
/// `meta.element_count` is the heading count. Children are the frontmatter
/// fields, in order, then the top-level headings.
///
/// Every unit is allocated in `arena` and valid until it is freed. `src` must
/// outlive them, because labels and spans borrow its bytes.
pub fn buildRoot(arena: Allocator, src: *const Source) Allocator.Error!Unit {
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
) Allocator.Error!Unit {
    const content = src.bytes();
    const line_count = index.count();
    if (line_count == 0) return emptyRoot(src);

    const frontmatter = try scanFrontmatter(arena, index, content, line_count);
    const headings = try scanHeadings(arena, index, content, line_count, frontmatter);
    const heading_units = try buildHeadingUnits(arena, index, headings.items);

    var root_children: std.ArrayList(Unit) = .empty;
    if (frontmatter) |fm| try root_children.appendSlice(arena, fm.fields);
    for (heading_units, headings.items) |heading_unit, heading| {
        if (heading.parent == null) try root_children.append(arena, heading_unit);
    }
    const items = try root_children.toOwnedSlice(arena);

    return .{
        .addr = .{ .line = .{ .start = 1, .end = @as(u64, line_count) + 1 } },
        .kind = .file,
        .label = src.path(),
        .span = .{
            .start = 0,
            .end = content.len,
            .line_start = 1,
            // Line numbers are u32, so the half-open end saturates for the
            // largest indexable file; the address above still has the exact end.
            .line_end = line_count +| 1,
        },
        .meta = .{ .element_count = headings.items.len },
        .children = if (items.len == 0) .none else .{ .eager = items },
    };
}

/// The root of an empty file: no lines, so no children and a zero-width span,
/// with the smallest address range the grammar accepts.
fn emptyRoot(src: *const Source) Unit {
    return .{
        .addr = .{ .line = .{ .start = 1, .end = 2 } },
        .kind = .file,
        .label = src.path(),
        .span = .{ .start = 0, .end = 0, .line_start = 1, .line_end = 1 },
        .meta = .{ .element_count = 0 },
        .children = .none,
    };
}

/// Reads a leading frontmatter block, if the file has one.
///
/// An unclosed block is not frontmatter: the opening `---` is then ordinary
/// body text, which keeps a thematic break at the top of a file from hiding
/// the rest of it.
fn scanFrontmatter(
    arena: Allocator,
    index: Source.LineIndex,
    content: []const u8,
    line_count: u32,
) Allocator.Error!?Frontmatter {
    if (!isDelimiter(lineText(index, content, 1), "---")) return null;
    var closing: ?u32 = null;
    var line: u32 = 2;
    while (line <= line_count) : (line += 1) {
        const text = lineText(index, content, line);
        if (isDelimiter(text, "---") or isDelimiter(text, "...")) {
            closing = line;
            break;
        }
    }
    const close = closing orelse return null;

    var fields: std.ArrayList(Unit) = .empty;
    var open_key: ?FrontmatterKey = null;
    line = 2;
    while (line < close) : (line += 1) {
        const text = lineText(index, content, line);
        const key_len = frontmatterKeyLen(text) orelse continue;
        if (open_key) |key| {
            try fields.append(arena, frontmatterField(index, key.line, line, key.text));
        }
        open_key = .{ .line = line, .text = text[0..key_len] };
    }
    if (open_key) |key| {
        try fields.append(arena, frontmatterField(index, key.line, close, key.text));
    }
    return .{
        .fields = try fields.toOwnedSlice(arena),
        .body_start = close + 1,
    };
}

/// Returns the key length when `text` is a frontmatter key line, `key: ...`.
///
/// Indented lines, comments and sequence items are continuations, not keys.
fn frontmatterKeyLen(text: []const u8) ?usize {
    if (text.len == 0) return null;
    if (std.ascii.isWhitespace(text[0])) return null;
    if (text[0] == '#' or text[0] == '-') return null;
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return null;
    const key_len = std.mem.trimEnd(u8, text[0..colon], " \t").len;
    return if (key_len == 0) null else key_len;
}

/// Builds one frontmatter field covering lines `first` through `end - 1`.
fn frontmatterField(index: Source.LineIndex, first: u32, end: u32, key: []const u8) Unit {
    return .{
        .addr = .{ .line = .{ .start = first, .end = end } },
        .kind = .field,
        .label = key,
        .span = .{
            .start = index.span(first).start,
            .end = index.span(end - 1).end,
            .line_start = first,
            .line_end = end,
        },
        .meta = .{},
        .children = .none,
    };
}

/// Scans the body for ATX headings outside fences and closes each heading's
/// section at the next heading of the same or a higher level.
fn scanHeadings(
    arena: Allocator,
    index: Source.LineIndex,
    content: []const u8,
    line_count: u32,
    frontmatter: ?Frontmatter,
) Allocator.Error!std.ArrayList(Heading) {
    var headings: std.ArrayList(Heading) = .empty;
    var stack: std.ArrayList(usize) = .empty;
    var fence: ?Fence = null;
    var counters: [heading_levels_max]u32 = @splat(0);

    var line: u32 = if (frontmatter) |fm| fm.body_start else 1;
    while (line <= line_count) : (line += 1) {
        const text = lineText(index, content, line);
        if (fence) |open| {
            if (open.closes(text)) fence = null;
            continue;
        }
        if (Fence.open(text)) |open| {
            fence = open;
            continue;
        }
        const atx = parseAtx(text) orelse continue;

        const level: usize = atx.level;
        while (stack.items.len > 0) {
            const top = stack.items[stack.items.len - 1];
            if (headings.items[top].level < atx.level) break;
            _ = stack.pop();
            headings.items[top].end_line = line;
            headings.items[top].end_byte = index.span(line).start;
        }

        counters[level - 1] += 1;
        for (level..counters.len) |i| counters[i] = 0;
        const number = try headingNumber(arena, counters[0..level]);
        const parent: ?usize =
            if (stack.items.len > 0) stack.items[stack.items.len - 1] else null;
        const id = headings.items.len;
        try headings.append(arena, .{
            .line = line,
            .level = atx.level,
            .number = number,
            .text = atx.text,
            .parent = parent,
            .child_indices = .empty,
            .end_line = 0,
            .end_byte = 0,
        });
        if (parent) |p| try headings.items[p].child_indices.append(arena, id);
        try stack.append(arena, id);
    }
    while (stack.pop()) |id| {
        headings.items[id].end_line = line_count +| 1;
        headings.items[id].end_byte = content.len;
    }
    return headings;
}

/// An ATX heading line: its level and text.
const Atx = struct {
    level: u32,
    text: []const u8,
};

/// Parses `text` as an ATX heading, or returns null.
///
/// A heading needs one to six `#` followed by a space, a tab or the end of the
/// line. Up to three leading spaces are allowed.
fn parseAtx(text: []const u8) ?Atx {
    const trimmed = trimIndent(text);
    var level: u32 = 0;
    while (level < trimmed.len and trimmed[level] == '#') level += 1;
    if (level == 0 or level > heading_levels_max) return null;
    const rest = trimmed[level..];
    if (rest.len > 0 and rest[0] != ' ' and rest[0] != '\t') return null;
    return .{ .level = level, .text = headingText(rest) };
}

/// Returns the heading text: `rest` trimmed, with an optional closing run of
/// `#` removed when whitespace precedes it, as CommonMark specifies.
fn headingText(rest: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, rest, " \t");
    if (trimmed.len == 0) return trimmed;
    var end = trimmed.len;
    while (end > 0 and trimmed[end - 1] == '#') end -= 1;
    if (end == trimmed.len) return trimmed;
    if (end == 0) return trimmed[0..0];
    if (trimmed[end - 1] != ' ' and trimmed[end - 1] != '\t') return trimmed;
    return std.mem.trimEnd(u8, trimmed[0..end], " \t");
}

/// Formats the dotted number for `counters`, one component per level.
///
/// Missing ancestors contribute `0`, so a document that starts at level 2
/// numbers its first heading `0.1`; that keeps numbers positional and unique.
fn headingNumber(arena: Allocator, counters: []const u32) Allocator.Error![]const u8 {
    var buffer: [number_len_max]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    for (counters, 0..) |count, i| {
        // The buffer fits six ten-digit counters and five dots, so a fixed
        // writer cannot fail here.
        if (i > 0) writer.writeByte('.') catch unreachable;
        writer.print("{d}", .{count}) catch unreachable;
    }
    return arena.dupe(u8, writer.buffered());
}

/// Builds every heading unit bottom-up, so a child is ready when its parent
/// copies it. Returns one unit per heading, indexed like `headings`.
fn buildHeadingUnits(
    arena: Allocator,
    index: Source.LineIndex,
    headings: []const Heading,
) Allocator.Error![]Unit {
    const units = try arena.alloc(Unit, headings.len);
    var id: usize = headings.len;
    while (id > 0) {
        id -= 1;
        const heading = headings[id];
        const children = try arena.alloc(Unit, heading.child_indices.items.len);
        for (children, heading.child_indices.items) |*child, child_id| {
            child.* = units[child_id];
        }
        units[id] = .{
            .addr = .{ .markdown = .{ .heading = heading.number } },
            .kind = .heading,
            .label = heading.text,
            .span = .{
                .start = index.span(heading.line).start,
                .end = heading.end_byte,
                .line_start = heading.line,
                .line_end = heading.end_line,
            },
            .meta = .{ .level = heading.level },
            .children = if (children.len == 0) .none else .{ .eager = children },
        };
    }
    return units;
}

/// Returns line `line` without its line ending.
fn lineText(index: Source.LineIndex, content: []const u8, line: u32) []const u8 {
    const span = index.span(line);
    // The index only returns offsets inside `content`, so narrowing to usize
    // is lossless on every target.
    return content[@intCast(span.start)..@intCast(span.end)];
}

/// Skips up to three leading spaces, the indentation CommonMark allows before
/// a fence or an ATX heading.
fn trimIndent(text: []const u8) []const u8 {
    var i: usize = 0;
    while (i < 3 and i < text.len and text[i] == ' ') i += 1;
    return text[i..];
}

/// Returns whether `text` is `marker` apart from trailing spaces and tabs.
fn isDelimiter(text: []const u8, marker: []const u8) bool {
    return std.mem.eql(u8, std.mem.trimEnd(u8, text, " \t"), marker);
}

/// Returns a source over an arena-owned copy of `content` for a test.
fn testSource(arena: Allocator, path: []const u8, content: []const u8) !Source {
    return .{
        .path_name = path,
        .bom_len = 0,
        .storage = .{ .owned = try arena.dupe(u8, content) },
    };
}

/// Checks a heading unit's kind, number, level and label.
fn expectHeading(heading: Unit, number: []const u8, level: u32, label: []const u8) !void {
    try std.testing.expectEqual(unit.UnitKind.heading, heading.kind);
    try std.testing.expectEqualStrings(number, heading.addr.markdown.heading);
    try std.testing.expectEqual(@as(?u32, level), heading.meta.level);
    try std.testing.expectEqualStrings(label, heading.label);
}

test "nested headings form a tree with dotted numbers" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const content =
        \\# Intro
        \\text
        \\## Setup
        \\### Deep
        \\## Usage
        \\# Second
        \\last
    ;
    var src = try testSource(arena, "nested.md", content);
    const root = try buildRoot(arena, &src);

    try std.testing.expectEqual(unit.UnitKind.file, root.kind);
    try std.testing.expectEqual(@as(?u64, 5), root.meta.element_count);
    try std.testing.expectEqual(@as(usize, 2), root.children.eager.len);

    const intro = root.children.eager[0];
    try expectHeading(intro, "1", 1, "Intro");
    try std.testing.expectEqual(@as(usize, 2), intro.children.eager.len);
    const setup = intro.children.eager[0];
    try expectHeading(setup, "1.1", 2, "Setup");
    try std.testing.expectEqual(@as(usize, 1), setup.children.eager.len);
    try expectHeading(setup.children.eager[0], "1.1.1", 3, "Deep");
    const usage = intro.children.eager[1];
    try expectHeading(usage, "1.2", 2, "Usage");
    try std.testing.expectEqual(.none, std.meta.activeTag(usage.children));

    const second = root.children.eager[1];
    try expectHeading(second, "2", 1, "Second");

    // Sections end where the next same-or-higher heading begins.
    try std.testing.expectEqual(@as(u32, 1), intro.span.line_start);
    try std.testing.expectEqual(@as(u32, 6), intro.span.line_end);
    try std.testing.expectEqual(std.mem.indexOf(u8, content, "# Second").?, intro.span.end);
    try std.testing.expectEqual(@as(u32, 3), setup.span.line_start);
    try std.testing.expectEqual(@as(u32, 5), setup.span.line_end);
    try std.testing.expectEqual(std.mem.indexOf(u8, content, "## Usage").?, setup.span.end);
    try std.testing.expectEqual(@as(u32, 5), usage.span.line_start);
    try std.testing.expectEqual(std.mem.indexOf(u8, content, "# Second").?, usage.span.end);
    // The last section runs to the end of the file.
    try std.testing.expectEqual(@as(u32, 8), second.span.line_end);
    try std.testing.expectEqual(@as(u64, content.len), second.span.end);
}

test "fenced code hides heading-like lines" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const content =
        \\# Real
        \\```
        \\# hidden
        \\```
        \\# After
    ;
    var src = try testSource(arena, "fenced.md", content);
    const root = try buildRoot(arena, &src);

    try std.testing.expectEqual(@as(usize, 2), root.children.eager.len);
    try expectHeading(root.children.eager[0], "1", 1, "Real");
    try expectHeading(root.children.eager[1], "2", 1, "After");
    // The first section still owns the fenced lines.
    try std.testing.expectEqual(@as(u32, 5), root.children.eager[0].span.line_end);
}

test "a tilde fence is not closed by backticks" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const content =
        \\~~~
        \\# hidden
        \\```
        \\# still hidden
        \\~~~
        \\# Visible
    ;
    var src = try testSource(arena, "tilde.md", content);
    const root = try buildRoot(arena, &src);

    try std.testing.expectEqual(@as(usize, 1), root.children.eager.len);
    try expectHeading(root.children.eager[0], "1", 1, "Visible");
}

test "frontmatter keys become field units before the headings" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const content =
        \\---
        \\title: Hello
        \\tags:
        \\  - a
        \\weight: 3
        \\---
        \\# Body
    ;
    var src = try testSource(arena, "front.md", content);
    const root = try buildRoot(arena, &src);

    try std.testing.expectEqual(@as(usize, 4), root.children.eager.len);
    const expected = [_]struct { label: []const u8, start: u64, end: u64 }{
        .{ .label = "title", .start = 2, .end = 3 },
        .{ .label = "tags", .start = 3, .end = 5 },
        .{ .label = "weight", .start = 5, .end = 6 },
    };
    for (expected, root.children.eager[0..3]) |want, field| {
        try std.testing.expectEqual(unit.UnitKind.field, field.kind);
        try std.testing.expectEqualStrings(want.label, field.label);
        try std.testing.expectEqual(want.start, field.addr.line.start);
        try std.testing.expectEqual(want.end, field.addr.line.end);
    }
    try expectHeading(root.children.eager[3], "1", 1, "Body");
}

test "duplicate heading text still gets distinct numbers" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const content =
        \\## Same
        \\## Same
        \\# Top
        \\## Same
    ;
    var src = try testSource(arena, "dupes.md", content);
    const root = try buildRoot(arena, &src);

    // Without a level-1 ancestor the first component is 0, so numbers stay
    // positional and never collide.
    try std.testing.expectEqual(@as(usize, 3), root.children.eager.len);
    try expectHeading(root.children.eager[0], "0.1", 2, "Same");
    try expectHeading(root.children.eager[1], "0.2", 2, "Same");
    const top = root.children.eager[2];
    try expectHeading(top, "1", 1, "Top");
    try expectHeading(top.children.eager[0], "1.1", 2, "Same");
}

test "a heading with a closing hash sequence gets the clean text" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "closing.md", "## Title ##\n### Hash#\n");
    const root = try buildRoot(arena, &src);

    try expectHeading(root.children.eager[0], "0.1", 2, "Title");
    try expectHeading(root.children.eager[0].children.eager[0], "0.1.1", 3, "Hash#");
}

test "empty markdown file is one zero-width root" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "empty.md", "");
    const root = try buildRoot(arena, &src);

    try std.testing.expectEqual(unit.UnitKind.file, root.kind);
    try std.testing.expectEqual(@as(u64, 1), root.addr.line.start);
    try std.testing.expectEqual(@as(u64, 2), root.addr.line.end);
    try std.testing.expectEqual(@as(u64, 0), root.span.start);
    try std.testing.expectEqual(@as(u64, 0), root.span.end);
    try std.testing.expectEqual(@as(?u64, 0), root.meta.element_count);
    try std.testing.expectEqual(.none, std.meta.activeTag(root.children));
}

test "an unclosed frontmatter block is body text" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "open.md", "---\n# Heading\n");
    const root = try buildRoot(arena, &src);

    try std.testing.expectEqual(@as(usize, 1), root.children.eager.len);
    try expectHeading(root.children.eager[0], "1", 1, "Heading");
}
