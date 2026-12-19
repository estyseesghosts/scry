//! Budgeted selection over a tree of units, plus the stats the omissions
//! footer needs.
//!
//! `select` walks the descendants of a root unit in breadth-first or document
//! order and keeps the units that fit in a byte budget. The root is the frame
//! of the walk, never a candidate: outline passes the file unit and renders
//! its header separately, and a caller that wants one unit shown can wrap it
//! in a synthetic root.
//!
//! The cost of a unit is a caller-supplied function of it. The default,
//! `spanCost`, charges a unit's span length, which is what `slice` wants
//! because it prints payload bytes. `outline` passes the exact printed size of
//! a unit's summary line instead, so its budget bounds what it actually
//! writes and a large container does not eat the budget for its subtree.

const std = @import("std");
const Allocator = std.mem.Allocator;

const address = @import("Address.zig");
const unit = @import("Unit.zig");

const Address = address.Address;
const Unit = unit.Unit;

/// How the walk visits the tree.
pub const Order = enum {
    /// Level by level, so shallow coverage arrives first. Used by outline.
    breadth_first,
    /// Pre-order, in file order from the start. Used by slice.
    document_order,
};

/// Everything `select` can return.
///
/// - `error.OutOfMemory`: the arena could not hold the queue, stack or result.
/// - `error.InvalidSpan`: a unit's span ends before it starts, so its cost is
///   not a non-negative byte count.
/// - Any error a lazy child resolver returns, such as a format's parse error.
///   `unit.ResolveError` is `anyerror` because each format brings its own
///   error set, so those errors propagate unchanged and this alias is
///   `anyerror` in practice; it is written out to name what `select` adds.
pub const SelectError = Allocator.Error || error{InvalidSpan} || unit.ResolveError;

/// The units a budget kept, and the facts the footer prints.
pub const Selection = struct {
    /// The kept units in walk order. Arena-owned; the caller frees it with
    /// the arena.
    units: []const Unit,
    /// The walk depth of each kept unit, parallel to `units`: 1 for a direct
    /// child of the root, 2 for a grandchild, and so on. Arena-owned. The
    /// renderer uses it for indentation, because breadth-first order
    /// interleaves branches and a unit's own `meta.level` need not match the
    /// branch it was printed under.
    depths: []const u32,
    /// The sum of the kept units' costs, in the caller's cost model. It
    /// exceeds the budget only when `over_budget` is true.
    shown_bytes: u64,
    /// The exact number of units the walk covers, or null when units were
    /// omitted: an omitted unit's subtree is never visited, so its size
    /// cannot be known without a full pass.
    total_units: ?u64,
    /// Whether any unit was omitted.
    truncated: bool,
    /// The address of the first omitted unit, or null when nothing was
    /// omitted.
    next: ?Address,
    /// Whether the exception fired: the first unit was larger than the whole
    /// budget and was shown anyway, to be rendered truncated with an explicit
    /// marker.
    over_budget: bool,
};

/// Settings for `selectWithOptions`: the byte budget, the walk order and an
/// optional depth limit.
pub const Options = struct {
    /// Payload byte budget. The first unit is shown even when it exceeds it.
    budget_bytes: u64,
    /// How the walk visits the tree.
    order: Order,
    /// When set, the deepest level below the root that may be shown: 1 shows
    /// only the root's direct children, 0 shows none. Omitted levels are
    /// reported through `Selection.truncated` and `Selection.next`.
    max_depth: ?u32 = null,
    /// Returns the budget cost of a unit. The default, `spanCost`, is the
    /// span length, right for `slice`, which prints payload bytes. A caller
    /// that prints something else, such as `outline`'s summary lines, passes
    /// its own function so the budget bounds its actual output.
    cost_fn: *const fn (Unit) u64 = spanCost,
};

/// Selects the units of `root`'s tree that fit in `options.budget_bytes`,
/// walking in `options.order` and stopping below `options.max_depth`.
///
/// Every returned unit and the `units` slice itself are allocated in `arena`;
/// the caller frees them all at once by freeing the arena. The walk never
/// splits a unit: one that does not fit is omitted whole and its subtree is
/// skipped. When the very first unit does not fit, it is shown anyway,
/// `over_budget` is set, and the walk stops after naming the next omitted
/// unit. A level past `max_depth` is omitted the same way, without visiting
/// its subtree.
///
/// Returns `error.InvalidSpan` for a unit whose span is reversed, and
/// propagates `error.OutOfMemory` and any lazy resolver error.
pub fn selectWithOptions(
    arena: Allocator,
    root: Unit,
    options: Options,
) SelectError!Selection {
    var builder: Builder = .{};
    switch (options.order) {
        .breadth_first => try selectBreadthFirst(arena, root, options, &builder),
        .document_order => try selectDocumentOrder(arena, root, options, &builder),
    }
    return builder.finish(arena);
}

/// Returns the byte length of `item`'s span.
///
/// Saturates at zero for a reversed span; the walk rejects those with
/// `error.InvalidSpan` before charging them, so this never hides one.
pub fn spanCost(item: Unit) u64 {
    return item.span.end -| item.span.start;
}

/// `selectWithOptions` without a depth limit, using the span cost.
pub fn select(
    arena: Allocator,
    root: Unit,
    budget_bytes: u64,
    order: Order,
) SelectError!Selection {
    return selectWithOptions(arena, root, .{ .budget_bytes = budget_bytes, .order = order });
}

/// Collects the kept units and the footer counters during one walk.
const Builder = struct {
    units: std.ArrayList(Unit) = .empty,
    depths: std.ArrayList(u32) = .empty,
    shown_bytes: u64 = 0,
    next: ?Address = null,
    truncated: bool = false,
    over_budget: bool = false,

    /// Keeps `item` at `depth` and charges `cost`. The caller has checked
    /// that the cost fits, or that this is the over-budget exception on an
    /// empty list, so the sum cannot overflow.
    fn show(
        self: *Builder,
        arena: Allocator,
        item: Unit,
        depth: u32,
        cost: u64,
    ) SelectError!void {
        try self.units.append(arena, item);
        try self.depths.append(arena, depth);
        self.shown_bytes += cost;
    }

    /// Records that `item` and its subtree were left out.
    fn omit(self: *Builder, item: Unit) void {
        if (self.next == null) self.next = item.addr;
        self.truncated = true;
    }

    /// Turns the accumulated state into the public result.
    fn finish(self: *Builder, arena: Allocator) SelectError!Selection {
        const units = try self.units.toOwnedSlice(arena);
        const depths = try self.depths.toOwnedSlice(arena);
        return .{
            .units = units,
            .depths = depths,
            .shown_bytes = self.shown_bytes,
            .total_units = if (self.truncated) null else @intCast(units.len),
            .truncated = self.truncated,
            .next = self.next,
            .over_budget = self.over_budget,
        };
    }
};

/// Breadth-first selection: expand a level, keeping fitting children for the
/// next one.
fn selectBreadthFirst(
    arena: Allocator,
    root: Unit,
    options: Options,
    builder: *Builder,
) SelectError!void {
    var current: std.ArrayList(Unit) = .empty;
    var next_level: std.ArrayList(Unit) = .empty;
    try current.append(arena, root);

    var remaining = options.budget_bytes;
    var stopping = false;
    var level: u32 = 0;
    walk: while (current.items.len > 0) {
        next_level.clearRetainingCapacity();
        const child_level = level + 1;
        for (current.items) |item| {
            var children = item.children;
            var iterator = children.iterate();
            while (try iterator.next(arena)) |child| {
                if (stopping) {
                    builder.omit(child);
                    break :walk;
                }
                if (options.max_depth) |limit| {
                    if (child_level > limit) {
                        builder.omit(child);
                        continue;
                    }
                }
                const cost = try unitCost(child, options.cost_fn);
                if (builder.units.items.len == 0 and cost > remaining) {
                    try builder.show(arena, child, child_level, cost);
                    builder.over_budget = true;
                    stopping = true;
                    if (hasChildren(child)) try next_level.append(arena, child);
                    continue;
                }
                if (cost <= remaining) {
                    try builder.show(arena, child, child_level, cost);
                    remaining -= cost;
                    if (hasChildren(child)) try next_level.append(arena, child);
                } else {
                    builder.omit(child);
                }
            }
        }
        level = child_level;
        std.mem.swap(std.ArrayList(Unit), &current, &next_level);
    }
}

/// One unit's children, the cursor into them and the unit's level below the
/// root. Kept in the arena so the iterator's pointer into `children` stays
/// valid while the frame is on the stack.
const Frame = struct {
    children: unit.Children,
    iterator: unit.ChildIterator,
    depth: u32,
};

/// Makes a frame for `item`'s children at `depth`.
fn createFrame(arena: Allocator, item: Unit, depth: u32) SelectError!*Frame {
    const frame = try arena.create(Frame);
    frame.children = item.children;
    frame.iterator = frame.children.iterate();
    frame.depth = depth;
    return frame;
}

/// Document-order selection: pre-order depth-first with an explicit stack of
/// child iterators, so lazy children are resolved one at a time.
fn selectDocumentOrder(
    arena: Allocator,
    root: Unit,
    options: Options,
    builder: *Builder,
) SelectError!void {
    var stack: std.ArrayList(*Frame) = .empty;
    try stack.append(arena, try createFrame(arena, root, 0));

    var remaining = options.budget_bytes;
    var stopping = false;
    while (stack.items.len > 0) {
        const frame = stack.items[stack.items.len - 1];
        const maybe_child = try frame.iterator.next(arena);
        const child = maybe_child orelse {
            _ = stack.pop();
            continue;
        };
        if (stopping) {
            builder.omit(child);
            break;
        }
        const child_depth = frame.depth + 1;
        if (options.max_depth) |limit| {
            if (child_depth > limit) {
                builder.omit(child);
                continue;
            }
        }
        const cost = try unitCost(child, options.cost_fn);
        if (builder.units.items.len == 0 and cost > remaining) {
            try builder.show(arena, child, child_depth, cost);
            builder.over_budget = true;
            stopping = true;
            if (hasChildren(child)) {
                try stack.append(arena, try createFrame(arena, child, child_depth));
            }
            continue;
        }
        if (cost <= remaining) {
            try builder.show(arena, child, child_depth, cost);
            remaining -= cost;
            if (hasChildren(child)) {
                try stack.append(arena, try createFrame(arena, child, child_depth));
            }
        } else {
            builder.omit(child);
        }
    }
}

/// Returns `cost_fn` applied to `item`, or `error.InvalidSpan` when the span
/// is reversed.
///
/// The span check stays here whatever the cost model: a reversed span is a
/// broken unit, not a zero-cost one.
fn unitCost(item: Unit, cost_fn: *const fn (Unit) u64) SelectError!u64 {
    if (item.span.end < item.span.start) return error.InvalidSpan;
    return cost_fn(item);
}

/// Returns whether `item` can have children. A lazy source is assumed to,
/// since finding out would resolve it.
fn hasChildren(item: Unit) bool {
    return switch (item.children) {
        .none => false,
        .eager => |children| children.len > 0,
        .lazy => true,
    };
}

test "breadth-first fills shallow coverage first" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const a1 = try makeUnit(arena, 4, 10, &.{});
    const a = try makeUnit(arena, 2, 10, &.{a1});
    const b1 = try makeUnit(arena, 5, 10, &.{});
    const b2 = try makeUnit(arena, 6, 10, &.{});
    const b = try makeUnit(arena, 3, 10, &.{ b1, b2 });
    // The root's own span is huge; it is the frame, not a candidate.
    const root = try makeUnit(arena, 1, 1_000_000, &.{ a, b });

    const breadth = try select(arena, root, 100, .breadth_first);
    try expectUnitIds(&.{ 2, 3, 4, 5, 6 }, breadth);
    try std.testing.expectEqual(50, breadth.shown_bytes);
    try std.testing.expectEqual(@as(?u64, 5), breadth.total_units);
    try std.testing.expect(!breadth.truncated);
    try std.testing.expect(breadth.next == null);
    try std.testing.expect(!breadth.over_budget);

    const document = try select(arena, root, 100, .document_order);
    try expectUnitIds(&.{ 2, 4, 3, 5, 6 }, document);
    try std.testing.expectEqual(50, document.shown_bytes);
    try std.testing.expectEqual(@as(?u64, 5), document.total_units);
}

test "an oversized unit is omitted whole with its subtree" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const inner = try makeUnit(arena, 4, 10, &.{});
    const big = try makeUnit(arena, 3, 60, &.{inner});
    const first = try makeUnit(arena, 2, 20, &.{});
    const last = try makeUnit(arena, 5, 20, &.{});
    const root = try makeUnit(arena, 1, 1_000, &.{ first, big, last });

    const selection = try select(arena, root, 50, .breadth_first);
    // `big` does not fit, so `inner` is never visited; `last` still is.
    try expectUnitIds(&.{ 2, 5 }, selection);
    try std.testing.expectEqual(40, selection.shown_bytes);
    try std.testing.expect(selection.truncated);
    try std.testing.expect(selection.total_units == null);
    try expectSameAddress(.{ .line = .{ .start = 3, .end = 4 } }, selection.next.?);

    const document = try select(arena, root, 50, .document_order);
    try expectUnitIds(&.{ 2, 5 }, document);
    try std.testing.expect(document.truncated);
}

test "an over-budget first unit is shown alone and the walk stops" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const inner = try makeUnit(arena, 4, 10, &.{});
    const first = try makeUnit(arena, 2, 100, &.{inner});
    const second = try makeUnit(arena, 3, 5, &.{});
    const root = try makeUnit(arena, 1, 1_000, &.{ first, second });

    const selection = try select(arena, root, 10, .breadth_first);
    try expectUnitIds(&.{2}, selection);
    try std.testing.expectEqual(100, selection.shown_bytes);
    try std.testing.expect(selection.over_budget);
    try std.testing.expect(selection.truncated);
    try std.testing.expect(selection.total_units == null);
    // In breadth-first order the sibling comes before the shown unit's child.
    try expectSameAddress(.{ .line = .{ .start = 3, .end = 4 } }, selection.next.?);

    const document = try select(arena, root, 10, .document_order);
    try expectUnitIds(&.{2}, document);
    try std.testing.expect(document.over_budget);
    // In document order the shown unit's first child comes next.
    try expectSameAddress(.{ .line = .{ .start = 4, .end = 5 } }, document.next.?);
}

test "an over-budget unit with nothing after it omits nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const only = try makeUnit(arena, 2, 100, &.{});
    const root = try makeUnit(arena, 1, 1_000, &.{only});

    const selection = try select(arena, root, 10, .breadth_first);
    try expectUnitIds(&.{2}, selection);
    try std.testing.expect(selection.over_budget);
    try std.testing.expect(!selection.truncated);
    try std.testing.expect(selection.next == null);
    try std.testing.expectEqual(@as(?u64, 1), selection.total_units);
}

test "a childless root selects nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try makeUnit(arena, 1, 1_000, &.{});
    const selection = try select(arena, root, 0, .breadth_first);
    try std.testing.expectEqual(0, selection.units.len);
    try std.testing.expectEqual(0, selection.shown_bytes);
    try std.testing.expectEqual(@as(?u64, 0), selection.total_units);
    try std.testing.expect(!selection.truncated);
    try std.testing.expect(selection.next == null);
}

test "zero-cost units fit a zero budget" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const inner = try makeUnit(arena, 3, 0, &.{});
    const outer = try makeUnit(arena, 2, 0, &.{inner});
    const root = try makeUnit(arena, 1, 0, &.{outer});

    const selection = try select(arena, root, 0, .document_order);
    try expectUnitIds(&.{ 2, 3 }, selection);
    try std.testing.expectEqual(0, selection.shown_bytes);
    try std.testing.expect(!selection.over_budget);
    try std.testing.expectEqual(@as(?u64, 2), selection.total_units);
}

test "max depth omits deeper levels and names the first one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const grandchild = try makeUnit(arena, 4, 10, &.{});
    const child = try makeUnit(arena, 3, 10, &.{grandchild});
    const sibling = try makeUnit(arena, 2, 10, &.{});
    const root = try makeUnit(arena, 1, 1_000, &.{ child, sibling });

    const shallow = try selectWithOptions(arena, root, .{
        .budget_bytes = 100,
        .order = .breadth_first,
        .max_depth = 1,
    });
    try expectUnitIds(&.{ 3, 2 }, shallow);
    try std.testing.expect(shallow.truncated);
    try expectSameAddress(.{ .line = .{ .start = 4, .end = 5 } }, shallow.next.?);

    const none = try selectWithOptions(arena, root, .{
        .budget_bytes = 100,
        .order = .breadth_first,
        .max_depth = 0,
    });
    try std.testing.expectEqual(0, none.units.len);
    try std.testing.expect(none.truncated);
    try expectSameAddress(.{ .line = .{ .start = 3, .end = 4 } }, none.next.?);

    const deep = try selectWithOptions(arena, root, .{
        .budget_bytes = 100,
        .order = .document_order,
        .max_depth = 1,
    });
    try expectUnitIds(&.{ 3, 2 }, deep);
    try std.testing.expect(deep.truncated);
}

test "a custom cost model bounds the walk" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first = try makeUnit(arena, 2, 100, &.{});
    const second = try makeUnit(arena, 3, 100, &.{});
    const root = try makeUnit(arena, 1, 1_000, &.{ first, second });

    // Each unit costs one byte here, so a budget of two keeps both even
    // though their spans total 200 bytes.
    const selection = try selectWithOptions(arena, root, .{
        .budget_bytes = 2,
        .order = .breadth_first,
        .cost_fn = oneEach,
    });
    try expectUnitIds(&.{ 2, 3 }, selection);
    try std.testing.expectEqual(2, selection.shown_bytes);
    try std.testing.expect(!selection.truncated);
    try std.testing.expectEqualSlices(u32, &.{ 1, 1 }, selection.depths);
}

/// A cost model that charges one byte per unit.
fn oneEach(_: Unit) u64 {
    return 1;
}

test "a reversed span is an error, not a panic" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var bad = try makeUnit(arena, 2, 10, &.{});
    bad.span = .{ .start = 10, .end = 5, .line_start = 1, .line_end = 1 };
    const root = try makeUnit(arena, 1, 1_000, &.{bad});

    try std.testing.expectError(error.InvalidSpan, select(arena, root, 100, .breadth_first));
}

test "lazy children are resolved through the arena" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var resolver: LazyList = .{ .remaining = 3 };
    const root: Unit = .{
        .addr = .{ .byte = .{ .start = 0, .end = 1 } },
        .kind = .object,
        .label = "root",
        .span = .{ .start = 0, .end = 1_000, .line_start = 1, .line_end = 1 },
        .meta = .{},
        .children = .{ .lazy = .{ .context = &resolver, .next_fn = LazyList.next } },
    };

    const selection = try select(arena, root, 25, .breadth_first);
    try std.testing.expectEqual(2, selection.units.len);
    try std.testing.expectEqual(20, selection.shown_bytes);
    try std.testing.expectEqualStrings("item2", selection.units[0].label);
    try std.testing.expectEqualStrings("item1", selection.units[1].label);
    try std.testing.expect(selection.truncated);
    try std.testing.expect(selection.total_units == null);
    try std.testing.expectEqual(@as(u64, 0), try byteStart(selection.next.?));
}

/// A lazy resolver that yields `remaining` ten-byte records.
const LazyList = struct {
    remaining: u32,

    fn next(context: *anyopaque, arena: Allocator) unit.ResolveError!?unit.Unit {
        // The contract stores the concrete resolver behind the type-erased
        // pointer, so the cast restores the type it was created with.
        const self: *LazyList = @ptrCast(@alignCast(context));
        if (self.remaining == 0) return null;
        self.remaining -= 1;
        const index = self.remaining;
        return .{
            .addr = .{ .byte = .{ .start = index, .end = index + 1 } },
            .kind = .record,
            .label = try std.fmt.allocPrint(arena, "item{d}", .{index}),
            .span = .{ .start = 0, .end = 10, .line_start = 1, .line_end = 1 },
            .meta = .{},
            .children = .none,
        };
    }
};

test "property: selection invariants hold over random trees" {
    var prng: std.Random.DefaultPrng = .init(0x5c7a_2026);
    const random = prng.random();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var next_id: u64 = 1;
    for (0..200) |_| {
        const root = try randomUnit(arena, random, 4, &next_id);
        const budget = random.intRangeAtMost(u64, 0, 400);

        const orders = [_]Order{ .breadth_first, .document_order };
        for (orders) |order| {
            const selection = try select(arena, root, budget, order);
            const again = try select(arena, root, budget, order);
            try expectSameSelection(selection, again);

            const all = try collectOrder(arena, root, order);
            try std.testing.expect(all.len > 0);
            try std.testing.expect(selection.units.len > 0);
            try std.testing.expect(selection.units.len <= all.len);

            if (selection.over_budget) {
                try std.testing.expectEqual(@as(usize, 1), selection.units.len);
                try std.testing.expect(selection.shown_bytes > budget);
            } else {
                try std.testing.expect(selection.shown_bytes <= budget);
            }

            // The selection is the full order with some units skipped, so
            // the first unit not selected is the first omitted one.
            const expected_next = firstOmitted(all, selection.units);
            try std.testing.expectEqual(expected_next != null, selection.truncated);
            if (expected_next) |expected| {
                try expectSameAddress(expected, selection.next.?);
                try std.testing.expect(selection.total_units == null);
            } else {
                try std.testing.expect(selection.next == null);
                const expected_total: ?u64 = @intCast(all.len);
                try std.testing.expectEqual(expected_total, selection.total_units);
            }

            // No selected unit exceeds the budget left at its position.
            var remaining = budget;
            for (selection.units, 0..) |item, index| {
                const cost = spanCost(item);
                if (selection.over_budget and index == 0) {
                    try std.testing.expect(cost > budget);
                    continue;
                }
                try std.testing.expect(cost <= remaining);
                remaining -= cost;
            }

            // An unbounded budget keeps every unit in walk order.
            const everything = try select(arena, root, std.math.maxInt(u64), order);
            try std.testing.expectEqual(all.len, everything.units.len);
            for (everything.units, all) |item, expected| {
                try std.testing.expect(address.eql(expected, item.addr));
            }
        }

        // The two orders differ exactly when the shape has a child that is
        // followed by a sibling.
        const breadth = try collectOrder(arena, root, .breadth_first);
        const document = try collectOrder(arena, root, .document_order);
        try std.testing.expectEqual(
            shapeDistinguishesOrders(root),
            !sameAddresses(breadth, document),
        );
    }
}

/// Builds a random eager unit; every non-leaf has at least one child.
fn randomUnit(arena: Allocator, random: std.Random, depth: u32, next_id: *u64) !Unit {
    const id = next_id.*;
    next_id.* += 1;

    const child_count: usize = if (depth == 0) 0 else 1 + random.uintLessThan(usize, 3);
    const children = try arena.alloc(Unit, child_count);
    for (children) |*child| {
        child.* = try randomUnit(arena, random, depth - 1, next_id);
    }

    const length = random.intRangeAtMost(u64, 0, 120);
    const children_value: unit.Children =
        if (children.len == 0) .none else .{ .eager = children };
    return .{
        .addr = .{ .line = .{ .start = id, .end = id + 1 } },
        .kind = if (children.len == 0) .lines else .object,
        .label = "",
        .span = .{ .start = 0, .end = length, .line_start = 1, .line_end = 1 },
        .meta = .{},
        .children = children_value,
    };
}

/// Returns every descendant address of `root` in `order`, by a straightforward
/// walk independent of `select`.
fn collectOrder(arena: Allocator, root: Unit, order: Order) ![]const Address {
    var result: std.ArrayList(Address) = .empty;
    switch (order) {
        .breadth_first => {
            var queue: std.ArrayList(Unit) = .empty;
            try queue.append(arena, root);
            var head: usize = 0;
            while (head < queue.items.len) : (head += 1) {
                var children = queue.items[head].children;
                var iterator = children.iterate();
                while (try iterator.next(arena)) |child| {
                    try result.append(arena, child.addr);
                    try queue.append(arena, child);
                }
            }
        },
        .document_order => {
            var stack: std.ArrayList(Unit) = .empty;
            try pushChildrenReversed(arena, &stack, root);
            while (stack.pop()) |item| {
                try result.append(arena, item.addr);
                try pushChildrenReversed(arena, &stack, item);
            }
        },
    }
    return result.toOwnedSlice(arena);
}

/// Pushes `item`'s eager children so that a pop yields them in order.
fn pushChildrenReversed(arena: Allocator, stack: *std.ArrayList(Unit), item: Unit) !void {
    switch (item.children) {
        .none => {},
        .eager => |children| {
            var index = children.len;
            while (index > 0) {
                index -= 1;
                try stack.append(arena, children[index]);
            }
        },
        // The property test only generates eager trees.
        .lazy => return error.UnexpectedLazyChildren,
    }
}

/// Returns whether the tree's shape makes breadth-first and document order
/// differ: some non-last child has children, so one order goes wide and the
/// other goes deep.
fn shapeDistinguishesOrders(item: Unit) bool {
    return switch (item.children) {
        .none => false,
        .lazy => false,
        .eager => |children| findSplit(children),
    };
}

/// Checks `children` and then their subtrees for a non-last child with kids.
fn findSplit(children: []const Unit) bool {
    for (children, 0..) |child, index| {
        const child_has_children = switch (child.children) {
            .none => false,
            .eager => |grandchildren| grandchildren.len > 0,
            .lazy => true,
        };
        if (child_has_children and index + 1 < children.len) return true;
        if (shapeDistinguishesOrders(child)) return true;
    }
    return false;
}

/// Returns the first address of `all` that greedy matching skips in
/// `selected`, or null when every address is selected.
fn firstOmitted(all: []const Address, selected: []const Unit) ?Address {
    var index: usize = 0;
    for (all) |candidate| {
        if (index < selected.len and address.eql(candidate, selected[index].addr)) {
            index += 1;
        } else {
            return candidate;
        }
    }
    return null;
}

/// Returns whether two address lists are the same, element by element.
fn sameAddresses(a: []const Address, b: []const Address) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!address.eql(x, y)) return false;
    }
    return true;
}

/// Asserts that two selections agree on every field and unit.
fn expectSameSelection(a: Selection, b: Selection) !void {
    try std.testing.expectEqual(a.shown_bytes, b.shown_bytes);
    try std.testing.expectEqual(a.total_units, b.total_units);
    try std.testing.expectEqual(a.truncated, b.truncated);
    try std.testing.expectEqual(a.over_budget, b.over_budget);
    try std.testing.expectEqual(a.next == null, b.next == null);
    if (a.next) |expected| try expectSameAddress(expected, b.next.?);
    try std.testing.expectEqual(a.units.len, b.units.len);
    try std.testing.expectEqualSlices(u32, a.depths, b.depths);
    for (a.units, b.units) |x, y| {
        try expectSameAddress(x.addr, y.addr);
        try std.testing.expectEqual(x.span.start, y.span.start);
        try std.testing.expectEqual(x.span.end, y.span.end);
    }
}

/// Asserts that two addresses name the same unit, showing both on failure.
fn expectSameAddress(expected: Address, actual: Address) !void {
    if (address.eql(expected, actual)) return;
    var expected_buffer: [512]u8 = undefined;
    var actual_buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        try formatAddress(&expected_buffer, expected),
        try formatAddress(&actual_buffer, actual),
    );
}

/// Formats `addr` into `buffer` for a readable assertion failure.
fn formatAddress(buffer: []u8, addr: Address) ![]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    try addr.format(&writer);
    return writer.buffered();
}

/// Asserts that the selection's units have the expected line ids, in order.
fn expectUnitIds(expected: []const u64, selection: Selection) !void {
    try std.testing.expectEqual(expected.len, selection.units.len);
    for (expected, selection.units) |id, item| {
        try std.testing.expectEqual(id, try lineStart(item.addr));
    }
}

/// Returns the start of a line address, or an error for another kind.
fn lineStart(addr: Address) !u64 {
    return switch (addr) {
        .line => |range| range.start,
        else => error.ExpectedLineAddress,
    };
}

/// Returns the start of a byte address, or an error for another kind.
fn byteStart(addr: Address) !u64 {
    return switch (addr) {
        .byte => |range| range.start,
        else => error.ExpectedByteAddress,
    };
}

/// Builds an eager unit with `length` span bytes and the given children.
fn makeUnit(arena: Allocator, id: u64, length: u64, items: []const Unit) !Unit {
    const children = try arena.dupe(Unit, items);
    const children_value: unit.Children =
        if (children.len == 0) .none else .{ .eager = children };
    return .{
        .addr = .{ .line = .{ .start = id, .end = id + 1 } },
        .kind = if (children.len == 0) .lines else .object,
        .label = "",
        .span = .{ .start = 0, .end = length, .line_start = 1, .line_end = 1 },
        .meta = .{},
        .children = children_value,
    };
}
