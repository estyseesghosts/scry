//! The code adapter: symbols with signatures and ranges, via tree-sitter.
//!
//! The source is parsed once, the syntax tree is walked in pre-order with an
//! explicit stack, and every node whose type is in the language's symbol table
//! becomes a `symbol` unit. A nested symbol is a child of the nearest
//! enclosing one, and its qualified name is the parent's plus a dot plus its
//! own short name: `sym:Parser.parse`.
//!
//! The syntax tree is freed when `buildRoot` returns. Every symbol is
//! materialized eagerly into the arena first, so nothing downstream holds a
//! tree-sitter node: the arena owns the units, labels and child slices, and
//! they outlive the tree.
//!
//! A qualified name that occurs more than once in the file gets `@L<line>`
//! appended at every occurrence, so a printed address always names exactly one
//! unit.

const std = @import("std");
const Allocator = std.mem.Allocator;

const address = @import("../Address.zig");
const grammars = @import("../grammars.zig");
const Source = @import("../Source.zig");
const Tree = @import("../Tree.zig");
const tree_sitter = @import("../TreeSitter.zig");
const unit = @import("../Unit.zig");

const Unit = unit.Unit;

/// Failures from building the root: allocation, a tree-sitter parse failure,
/// or a source whose extension names no vendored grammar.
pub const BuildError = Allocator.Error || tree_sitter.ParseError || error{
    /// The extension maps to no grammar in `grammars.languageForExtension`.
    UnsupportedLanguage,
};

/// One symbol node found in the syntax tree, before units are built.
const Entry = struct {
    /// The grammar node, valid only while the tree lives.
    node: tree_sitter.Node,
    /// Index of the nearest enclosing symbol, or null at the top level.
    parent: ?usize,
    /// Nesting depth: a top-level symbol is 1.
    depth: u32,
    /// The name field text, or the node type when the grammar has no name.
    short_name: []const u8,
    /// Symbol kind from `grammars.symbolRules`.
    kind: []const u8,
    /// Qualified name built from the parents' short names.
    qualified: []const u8 = "",
    /// Source span, with half-open line numbers.
    span: unit.Span = .{ .start = 0, .end = 0, .line_start = 1, .line_end = 1 },
    /// Whether the qualified name repeats in the file.
    duplicated: bool = false,
    /// Number of nested symbol children.
    child_count: usize = 0,
    /// First index of its children in the flat child buffer.
    child_start: usize = 0,
};

/// Builds the root unit for a code source.
///
/// The root is the whole file, `L1-(N+1)` for N lines, labelled with the
/// language tag; its children are the top-level symbols. `meta.role` is
/// "recovered" when the parse tree contains an error, so the caller can say
/// that the structure is only approximate. An empty file has no lines, so its
/// address is `L1-2`, the smallest range the grammar accepts.
///
/// Every unit is allocated in `arena` and valid until it is freed. `src` must
/// outlive them, because labels and spans borrow its bytes.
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
    const content = src.bytes();
    const language = grammars.languageForExtension(std.fs.path.extension(src.path())) orelse
        return error.UnsupportedLanguage;

    var tree = try tree_sitter.parseString(arena, grammars.handleFor(language), content);
    defer tree.deinit();
    const root_node = tree.rootNode();

    var entries: std.ArrayList(Entry) = .empty;
    try collectSymbols(arena, content, language, root_node, &entries);
    try nameSymbols(arena, index, entries.items);

    const line_count = index.count();
    const root: Unit = .{
        .addr = .{ .line = .{
            .start = 1,
            .end = if (line_count == 0) 2 else @as(u64, line_count) + 1,
        } },
        .kind = .file,
        .label = @tagName(language),
        .span = .{
            .start = 0,
            .end = content.len,
            .line_start = 1,
            .line_end = line_count +| 1,
        },
        .meta = .{
            .type_name = @tagName(language),
            .element_count = countTopLevel(entries.items),
            .level = 0,
            .role = if (root_node.hasError()) "recovered" else null,
        },
        .children = .none,
    };
    return assemble(arena, entries.items, root);
}

/// Walks `root` in pre-order and appends one entry per symbol node.
///
/// The stack holds frames instead of recursing, so a deeply nested input costs
/// heap, not call depth. Children are pushed in reverse so they pop in
/// document order; a symbol's frame becomes the parent of everything it
/// contains until its children are exhausted.
fn collectSymbols(
    arena: Allocator,
    content: []const u8,
    language: grammars.Language,
    root: tree_sitter.Node,
    entries: *std.ArrayList(Entry),
) Allocator.Error!void {
    const Frame = struct {
        node: tree_sitter.Node,
        parent: ?usize,
        depth: u32,
    };
    var stack: std.ArrayList(Frame) = .empty;
    try stack.append(arena, .{ .node = root, .parent = null, .depth = 0 });
    while (stack.pop()) |frame| {
        var parent = frame.parent;
        var depth = frame.depth;
        if (grammars.symbolKind(language, frame.node.type())) |kind| {
            try entries.append(arena, .{
                .node = frame.node,
                .parent = frame.parent,
                .depth = frame.depth + 1,
                .short_name = try shortName(arena, content, frame.node),
                .kind = kind,
            });
            parent = entries.items.len - 1;
            depth += 1;
        }
        var remaining = frame.node.namedChildCount();
        while (remaining > 0) {
            remaining -= 1;
            try stack.append(arena, .{
                .node = frame.node.namedChild(remaining),
                .parent = parent,
                .depth = depth,
            });
        }
    }
}

/// Returns the symbol's short name: its `name` field text, or the node type
/// when the grammar has no `name` field or it is empty.
///
/// The text is normalized to one identifier segment, because it becomes part
/// of a `sym:` address: see `addressSegment`.
fn shortName(
    arena: Allocator,
    content: []const u8,
    node: tree_sitter.Node,
) Allocator.Error![]const u8 {
    const fallback = node.type();
    const name_node = node.childByFieldName("name") orelse return fallback;
    const start = name_node.startByte();
    const end = name_node.endByte();
    if (end <= start or end > content.len) return fallback;
    return addressSegment(arena, content[@intCast(start)..@intCast(end)]);
}

/// Copies `text` into one address-safe identifier segment.
///
/// The symbol address grammar accepts letters, digits and underscores, with a
/// letter or underscore first. Anything else becomes `_`, and a leading digit
/// becomes `_` too, so every name a grammar reports still prints as a
/// parseable address; collisions that creates are handled by the `@L` suffix.
fn addressSegment(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const out = try arena.alloc(u8, text.len);
    for (text, 0..) |byte, position| {
        const valid = if (position == 0)
            std.ascii.isAlphabetic(byte) or byte == '_'
        else
            std.ascii.isAlphanumeric(byte) or byte == '_';
        out[position] = if (valid) byte else '_';
    }
    return out;
}

/// Fills every entry's qualified name, span and duplicate flag.
///
/// Entries are in pre-order, so a parent precedes its children and its
/// qualified name is complete before a child reads it. Counting the names
/// first and flagging afterwards is the two-pass rule that gives every
/// occurrence of a duplicate the `@L` suffix, not just the later ones.
fn nameSymbols(arena: Allocator, index: Source.LineIndex, entries: []Entry) Allocator.Error!void {
    var counts: std.StringHashMap(u32) = .init(arena);
    for (entries) |*entry| {
        entry.qualified = if (entry.parent) |parent|
            try std.fmt.allocPrint(
                arena,
                "{s}.{s}",
                .{ entries[parent].qualified, entry.short_name },
            )
        else
            entry.short_name;
        const start = entry.node.startByte();
        const end = entry.node.endByte();
        entry.span = .{
            .start = start,
            .end = end,
            .line_start = index.lineOf(start),
            .line_end = if (end <= start)
                index.lineOf(start) +| 1
            else
                index.lineOf(end - 1) +| 1,
        };
        const result = try counts.getOrPut(entry.qualified);
        if (!result.found_existing) result.value_ptr.* = 0;
        result.value_ptr.* += 1;
    }
    for (entries) |*entry| {
        entry.duplicated = counts.get(entry.qualified).? > 1;
    }
}

/// Returns how many entries are top-level symbols.
fn countTopLevel(entries: []const Entry) u64 {
    var count: u64 = 0;
    for (entries) |entry| {
        if (entry.parent == null) count += 1;
    }
    return count;
}

/// Builds one unit per entry and hangs the top-level ones under `root`.
///
/// Children are materialized before their parents: entries are in pre-order,
/// so walking backwards from the last entry visits every child first. The
/// child slices of all parents share one flat buffer, filled after the units
/// exist, since a parent's slice is a view into it and not a copy.
fn assemble(arena: Allocator, entries: []Entry, root: Unit) Allocator.Error!Unit {
    if (entries.len == 0) return root;

    for (entries) |entry| {
        if (entry.parent) |parent| entries[parent].child_count += 1;
    }
    var running: usize = 0;
    for (entries) |*entry| {
        entry.child_start = running;
        running += entry.child_count;
    }
    const child_buffer = try arena.alloc(Unit, running);
    const units = try arena.alloc(Unit, entries.len);

    var position = entries.len;
    while (position > 0) {
        position -= 1;
        const entry = entries[position];
        units[position] = .{
            .addr = .{ .symbol = .{
                .name = entry.qualified,
                .line = if (entry.duplicated) entry.span.line_start else null,
            } },
            .kind = .symbol,
            .label = entry.qualified,
            .span = entry.span,
            .meta = .{ .type_name = entry.kind, .level = entry.depth },
            .children = if (entry.child_count == 0)
                .none
            else
                .{ .eager = child_buffer[entry.child_start..][0..entry.child_count] },
        };
    }

    const cursors = try arena.alloc(usize, entries.len);
    @memset(cursors, 0);
    for (entries, 0..) |entry, child| {
        const parent = entry.parent orelse continue;
        child_buffer[entries[parent].child_start + cursors[parent]] = units[child];
        cursors[parent] += 1;
    }

    const top_level = try arena.alloc(Unit, @intCast(root.meta.element_count.?));
    var top_index: usize = 0;
    for (entries, 0..) |entry, index| {
        if (entry.parent != null) continue;
        top_level[top_index] = units[index];
        top_index += 1;
    }

    var result = root;
    result.children = if (top_level.len == 0) .none else .{ .eager = top_level };
    return result;
}

/// Returns a source over an arena-owned copy of `content` for a test.
fn testSource(arena: Allocator, path: []const u8, content: []const u8) !Source {
    return .{
        .path_name = path,
        .bom_len = 0,
        .storage = .{ .owned = try arena.dupe(u8, content) },
    };
}

/// Builds the root for `content` and returns every unit in pre-order.
fn outlineAll(
    arena: Allocator,
    path: []const u8,
    content: []const u8,
) ![]const Unit {
    var src = try testSource(arena, path, content);
    const root = try buildRoot(arena, &src);
    const tree = try arena.create(Tree);
    tree.* = Tree.init(std.testing.allocator, root);
    defer tree.deinit();
    var units: std.ArrayList(Unit) = .empty;
    var walk = tree.iterator();
    defer walk.deinit();
    while (try walk.next()) |item| try units.append(arena, item);
    return units.items;
}

/// Returns the first unit labelled `label`.
fn findLabel(units: []const Unit, label: []const u8) ?Unit {
    for (units) |item| {
        if (std.mem.eql(u8, item.label, label)) return item;
    }
    return null;
}

/// Formats `addr` as text in `buffer`.
fn addressText(buffer: []u8, addr: address.Address) ![]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    try addr.format(&writer);
    return writer.buffered();
}

test "each language yields its expected symbol" {
    const Case = struct {
        path: []const u8,
        source: []const u8,
        label: []const u8,
        kind: []const u8,
    };
    const cases = [_]Case{
        .{
            .path = "a.zig",
            .source = "pub fn f() void {}\n",
            .label = "f",
            .kind = "function",
        },
        .{
            .path = "a.c",
            .source = "struct Point { int x; };\n",
            .label = "Point",
            .kind = "struct",
        },
        .{
            .path = "a.rust",
            .source = "fn main() {}\n",
            .label = "main",
            .kind = "function",
        },
        .{
            .path = "a.py",
            .source = "def f():\n    pass\n",
            .label = "f",
            .kind = "function",
        },
        .{
            .path = "a.ts",
            .source = "function f() {}\n",
            .label = "f",
            .kind = "function",
        },
        .{
            .path = "a.tsx",
            .source = "function f() {}\n",
            .label = "f",
            .kind = "function",
        },
        .{
            .path = "a.js",
            .source = "function f() {}\n",
            .label = "f",
            .kind = "function",
        },
        .{
            .path = "a.go",
            .source = "func f() {}\n",
            .label = "f",
            .kind = "function",
        },
    };
    for (cases) |case| {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const units = try outlineAll(arena, case.path, case.source);
        const found = findLabel(units, case.label) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(unit.UnitKind.symbol, found.kind);
        try std.testing.expectEqualStrings(case.kind, found.meta.type_name.?);
        try std.testing.expectEqual(@as(?u32, 1), found.meta.level);
    }
}

test "a grammar node without a name field is named by its node type" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The C grammar's function_definition has a declarator, not a name.
    const units = try outlineAll(arena, "a.c", "int f(void) { return 0; }\n");
    try std.testing.expect(findLabel(units, "function_definition") != null);
}

test "nested symbols are children with qualified names" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const units = try outlineAll(
        arena,
        "a.rust",
        "struct S;\nimpl S {\n    fn method(&self) {}\n}\n",
    );
    const method = findLabel(units, "impl_item.method") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?u32, 2), method.meta.level);
    const parent = findLabel(units, "impl_item") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), parent.children.eager.len);
    try std.testing.expectEqualStrings("impl_item.method", parent.children.eager[0].label);
}

test "duplicate qualified names print with their line" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const units = try outlineAll(arena, "a.zig", "pub fn f() void {}\npub fn f() void {}\n");
    var buffer: [256]u8 = undefined;
    const first = findLabel(units, "f").?;
    try std.testing.expectEqualStrings("sym:f@L1", try addressText(&buffer, first.addr));
    var seen_second = false;
    for (units) |item| {
        if (std.mem.eql(u8, item.label, "f") and item.span.line_start == 2) {
            try std.testing.expectEqualStrings("sym:f@L2", try addressText(&buffer, item.addr));
            seen_second = true;
        }
    }
    try std.testing.expect(seen_second);
}

test "the root reports a recovered parse" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var broken = try testSource(arena, "broken.zig", "pub fn broken( {\n");
    const broken_root = try buildRoot(arena, &broken);
    try std.testing.expectEqualStrings("recovered", broken_root.meta.role.?);
    try std.testing.expectEqualStrings("zig", broken_root.meta.type_name.?);

    var clean = try testSource(arena, "clean.zig", "pub fn fine() void {}\n");
    const clean_root = try buildRoot(arena, &clean);
    try std.testing.expect(clean_root.meta.role == null);
    try std.testing.expectEqual(@as(?u64, 1), clean_root.meta.element_count);
}

test "an unknown extension is an unsupported language" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "notes.txt", "plain words\n");
    try std.testing.expectError(error.UnsupportedLanguage, buildRoot(arena, &src));
}

test "outlining Tree.zig finds a nested symbol" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const units = try outlineAll(arena, "Tree.zig", @embedFile("../Tree.zig"));
    // Zig's struct_declaration has no name field, so its symbol is named by
    // the node type; the function inside it still qualifies under it.
    var found = false;
    for (units) |item| {
        if (std.mem.eql(u8, item.label, "struct_declaration.next")) found = true;
    }
    try std.testing.expect(found);
}

/// Checks one real source: every unit address parses, and every symbol
/// resolves back to the span it printed.
fn expectEveryUnitRoundTrips(arena: Allocator, path: []const u8, content: []const u8) !void {
    var src = try testSource(arena, path, content);
    const root = try buildRoot(arena, &src);
    var tree = Tree.init(std.testing.allocator, root);
    defer tree.deinit();
    var walk = tree.iterator();
    defer walk.deinit();
    var buffer: [4096]u8 = undefined;
    var symbols: usize = 0;
    while (try walk.next()) |item| {
        const parsed = try address.parse(try addressText(&buffer, item.addr));
        switch (parsed) {
            // The file root is a line address; the commands resolve it
            // against the line index, not the unit tree.
            .line => |range| {
                try std.testing.expectEqual(@as(u64, 1), range.start);
                try std.testing.expect(range.end > range.start);
            },
            .symbol => {
                const resolved = try tree.resolve(parsed, null);
                try std.testing.expectEqual(item.span.start, resolved.span.start);
                try std.testing.expectEqual(item.span.end, resolved.span.end);
                symbols += 1;
            },
            else => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expect(symbols > 0);
}

test "property: every unit address parses and every symbol resolves" {
    const files = [_]struct { path: []const u8, content: []const u8 }{
        .{ .path = "Tree.zig", .content = @embedFile("../Tree.zig") },
        .{ .path = "grammars.zig", .content = @embedFile("../grammars.zig") },
        .{ .path = "output.zig", .content = @embedFile("../output.zig") },
    };
    // A seeded order keeps the run deterministic while covering every file.
    var prng: std.Random.DefaultPrng = .init(0x5c7a_7ee);
    const random = prng.random();
    const first = random.intRangeAtMost(usize, 0, files.len - 1);

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (0..files.len) |offset| {
        const chosen = files[(first + offset) % files.len];
        try expectEveryUnitRoundTrips(arena, chosen.path, chosen.content);
    }
}
