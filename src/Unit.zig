//! Core document model for scry: a unit is one addressable piece of a file,
//! carrying its address, span, metadata and children.
//!
//! Everything is a borrowed view. Labels and metadata strings point into the
//! source text or the command's arena, eager children are arena-owned slices,
//! and nothing in this file allocates or frees on its own: a lazy resolver
//! allocates only through the arena its caller passes in.

const std = @import("std");
const Allocator = std.mem.Allocator;

const address = @import("Address.zig");

/// A byte span inside the source, with the line range it covers.
///
/// Half-open like `Address.Range`: `start` is included and `end` excluded,
/// for both bytes and lines.
pub const Span = struct {
    start: u64,
    end: u64,
    line_start: u32,
    line_end: u32,
};

/// What a unit represents, independent of the format that produced it.
pub const UnitKind = enum {
    /// The whole file.
    file,
    /// A JSON object or another keyed container.
    object,
    /// A JSON array or another positional container.
    array,
    /// One key of an object, or one column of a record.
    field,
    /// One JSONL line or CSV row.
    record,
    /// A markdown heading and the content under it.
    heading,
    /// A code symbol.
    symbol,
    /// One transcript turn.
    turn,
    /// A group of siblings summarized together to fit a budget.
    bucket,
    /// A plain run of lines in a text file.
    lines,
};

/// Optional facts about a unit; null means the format does not provide it.
pub const Meta = struct {
    /// Type name as the format spells it: "string", "object", "function".
    type_name: ?[]const u8 = null,
    /// Number of elements in a container, or of records in a bucket.
    element_count: ?u64 = null,
    /// Number of null values among the elements.
    null_count: ?u64 = null,
    /// Nesting depth, or markdown heading level.
    level: ?u32 = null,
    /// Role of the unit where the format has one: "user", "assistant", "tool".
    role: ?[]const u8 = null,
};

/// Errors a lazy resolver may return.
///
/// The set is type-erased because every format supplies its own resolver and
/// the caller cannot know their error sets. Callers handle `error.OutOfMemory`
/// and abort the walk on anything else; resolvers return their format's
/// `ParseError` members plus `error.OutOfMemory`.
pub const ResolveError = anyerror;

/// A format-specific resolver that materializes children one at a time.
///
/// The contract for `next_fn`:
///
/// - It returns children in document order and advances `context`; the
///   iterator is single-pass and not thread-safe.
/// - Every returned `Unit`, and every slice it owns, is allocated in the
///   `arena` passed to the call and stays valid until that arena is freed.
/// - It returns `null` once exhausted, and keeps returning `null` after.
/// - It returns `error.OutOfMemory` when the arena fails, and a format error
///   when the span it is resolving is malformed.
pub const LazyChildren = struct {
    /// Resolver state, such as a cursor into the document. Owned by whoever
    /// constructed the resolver, not by this struct.
    context: *anyopaque,
    /// Materializes the next child in the arena, or returns null at the end.
    next_fn: *const fn (context: *anyopaque, arena: Allocator) ResolveError!?Unit,

    /// Returns the next child, materializing it through `arena`.
    /// The caller frees everything through the arena, never per unit.
    pub fn next(self: *LazyChildren, arena: Allocator) ResolveError!?Unit {
        return self.next_fn(self.context, arena);
    }
};

/// Iterates the immediate children of a unit, materializing lazy ones
/// through the arena passed to `next`.
pub const ChildIterator = union(enum) {
    none,
    eager: struct {
        items: []const Unit,
        index: usize,
    },
    lazy: *LazyChildren,

    /// Returns the next child, or null when there are none left.
    /// The iterator borrows the unit it came from and must not outlive it.
    pub fn next(self: *ChildIterator, arena: Allocator) ResolveError!?Unit {
        switch (self.*) {
            .none => return null,
            .eager => |*cursor| {
                if (cursor.index >= cursor.items.len) return null;
                defer cursor.index += 1;
                return cursor.items[cursor.index];
            },
            .lazy => |lazy| return lazy.next(arena),
        }
    }
};

/// The children of a unit, materialized eagerly or on demand.
pub const Children = union(enum) {
    /// A leaf: no children.
    none,
    /// Every child, arena-owned and in document order.
    eager: []const Unit,
    /// A format-specific resolver that yields one child at a time.
    lazy: LazyChildren,

    /// Returns an iterator over the immediate children.
    /// The iterator borrows `self` and must not outlive it.
    pub fn iterate(self: *Children) ChildIterator {
        return switch (self.*) {
            .none => .none,
            .eager => |items| .{ .eager = .{ .items = items, .index = 0 } },
            .lazy => |*lazy| .{ .lazy = lazy },
        };
    }
};

/// One addressable piece of a file.
pub const Unit = struct {
    /// The address that names this unit; the output layer prints it.
    addr: address.Address,
    /// What the unit represents.
    kind: UnitKind,
    /// Short human label: a key, heading text, symbol name or role.
    label: []const u8,
    /// Where the unit lives in the source.
    span: Span,
    /// Optional format-specific facts.
    meta: Meta,
    /// Children, or none for a leaf.
    children: Children,
};

/// Builds a childless field unit for the tests.
fn leaf(addr: address.Address, label: []const u8) Unit {
    return .{
        .addr = addr,
        .kind = .field,
        .label = label,
        .span = .{ .start = 0, .end = 0, .line_start = 1, .line_end = 1 },
        .meta = .{},
        .children = .none,
    };
}

test "iterate yields eager children in order" {
    var fields = [_]Unit{
        leaf(try address.parse("$.a"), "a"),
        leaf(try address.parse("$.b"), "b"),
    };
    var root = Unit{
        .addr = try address.parse("$"),
        .kind = .object,
        .label = "root",
        .span = .{ .start = 0, .end = 16, .line_start = 1, .line_end = 1 },
        .meta = .{ .element_count = fields.len },
        .children = .{ .eager = &fields },
    };

    var iterator = root.children.iterate();
    const gpa = std.testing.allocator;
    const first = (try iterator.next(gpa)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("a", first.label);
    try std.testing.expectEqual(UnitKind.field, first.kind);
    const second = (try iterator.next(gpa)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("b", second.label);
    try std.testing.expect((try iterator.next(gpa)) == null);
}

/// A resolver that yields `remaining` synthetic record units.
const CountingResolver = struct {
    remaining: u32,

    fn next(context: *anyopaque, arena: Allocator) ResolveError!?Unit {
        // The contract stores the concrete resolver behind the type-erased
        // pointer, so the cast restores the type it was created with.
        const self: *CountingResolver = @ptrCast(@alignCast(context));
        if (self.remaining == 0) return null;
        self.remaining -= 1;
        const label = try std.fmt.allocPrint(arena, "item{d}", .{self.remaining});
        return .{
            .addr = .{ .line = .{ .start = self.remaining, .end = self.remaining + 1 } },
            .kind = .record,
            .label = label,
            .span = .{ .start = 0, .end = 0, .line_start = 1, .line_end = 1 },
            .meta = .{},
            .children = .none,
        };
    }
};

test "iterate materializes lazy children through the arena" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var resolver: CountingResolver = .{ .remaining = 3 };
    var children: Children = .{
        .lazy = .{ .context = &resolver, .next_fn = CountingResolver.next },
    };
    var iterator = children.iterate();

    const expected_labels = [_][]const u8{ "item2", "item1", "item0" };
    var index: usize = 0;
    while (try iterator.next(arena)) |child| {
        try std.testing.expectEqualStrings(expected_labels[index], child.label);
        index += 1;
    }
    try std.testing.expectEqual(expected_labels.len, index);
    // Exhaustion is stable.
    try std.testing.expect((try iterator.next(arena)) == null);
}
