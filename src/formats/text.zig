//! The text adapter: a plain file as a root plus blocks of consecutive lines.
//!
//! The root covers the whole file. Its children are blocks of
//! `lines_per_block` lines, addressed as half-open line ranges. Blocks never
//! split a line, so every block is a whole number of lines and the last block
//! may be shorter. Above `lazy_block_threshold` blocks the children are
//! yielded one at a time through `Unit.LazyChildren`, so a 500 MB file costs
//! one resolver and no per-block units until the walk reaches them.
//!
//! Line numbers are 1-based and ranges are half-open, matching `Address`:
//! lines 1 through 64 are addressed `L1-65`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const Source = @import("../Source.zig");
const unit = @import("../Unit.zig");
const Unit = unit.Unit;

/// Lines in each block child: large enough that the block list is a small
/// fraction of the file, small enough that one block is a comfortable slice.
pub const lines_per_block: u32 = 64;

/// Block count above which children are materialized lazily. At 64 lines per
/// block this is a bit over 256k lines; below it, eager units are cheap.
const lazy_block_threshold: u32 = 4096;

/// Builds the root unit for a text source.
///
/// For a file of N lines the root address is `L1-(N+1)`, covering every line,
/// because line ranges are half-open. An empty file has no lines, so its
/// address is the smallest valid range, `L1` (that is, `L1-2`), with a
/// zero-width span: the grammar has no empty range. The root span carries the
/// byte and line extents of the file; `meta.level` is 0 and
/// `meta.element_count` is the number of blocks.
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
    return buildRootWithLimits(arena, src, index, lines_per_block, lazy_block_threshold);
}

/// `buildRoot` with the index, block size and lazy threshold as parameters,
/// so tests can force small blocks and the lazy path on short inputs.
fn buildRootWithLimits(
    arena: Allocator,
    src: *const Source,
    index: Source.LineIndex,
    block_lines: u32,
    lazy_threshold: u32,
) Allocator.Error!Unit {
    assert(block_lines > 0);
    const content = src.bytes();
    const line_count = index.count();
    if (line_count == 0) return emptyRoot(src);

    // Line numbers are u32, so "one past the last line" saturates for the
    // largest indexable file. Addresses are u64 and still get the exact end.
    const span_line_end: u32 = line_count +| 1;
    const block_count: u32 =
        @intCast((@as(u64, line_count) + block_lines - 1) / block_lines);

    const children: unit.Children = if (block_count > lazy_threshold) lazy: {
        const resolver = try arena.create(BlockResolver);
        resolver.* = .{
            .index = index,
            .block_lines = block_lines,
            .block_count = block_count,
            .next_block = 0,
        };
        break :lazy .{ .lazy = .{ .context = resolver, .next_fn = BlockResolver.next } };
    } else eager: {
        const items = try arena.alloc(Unit, block_count);
        for (items, 0..) |*item, block| {
            item.* = blockUnit(index, @intCast(block), block_lines, line_count);
        }
        break :eager .{ .eager = items };
    };

    return .{
        .addr = .{ .line = .{ .start = 1, .end = @as(u64, line_count) + 1 } },
        .kind = .file,
        .label = src.path(),
        .span = .{
            .start = 0,
            .end = content.len,
            .line_start = 1,
            .line_end = span_line_end,
        },
        .meta = .{ .element_count = block_count, .level = 0 },
        .children = children,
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
        .meta = .{ .element_count = 0, .level = 0 },
        .children = .none,
    };
}

/// Builds the unit for 0-based `block`: at most `block_lines` whole lines,
/// with the byte span of its first through last line from `index`.
fn blockUnit(
    index: Source.LineIndex,
    block: u32,
    block_lines: u32,
    line_count: u32,
) Unit {
    // `block < ceil(line_count / block_lines)`, so the first line is at most
    // `line_count` and fits a u32.
    const first: u32 = @intCast(@as(u64, block) * block_lines + 1);
    const last: u32 = @intCast(@min(@as(u64, first) + block_lines - 1, line_count));
    const first_span = index.span(first);
    const last_span = index.span(last);
    return .{
        .addr = .{ .line = .{ .start = first, .end = @as(u64, last) + 1 } },
        .kind = .lines,
        // The address already names the block; a label would only repeat it.
        .label = "",
        .span = .{
            .start = first_span.start,
            .end = last_span.end,
            .line_start = first,
            // Same saturation as the root for the largest indexable file.
            .line_end = last +| 1,
        },
        .meta = .{ .element_count = @as(u64, last - first) + 1 },
        .children = .none,
    };
}

/// Resolver state for lazy block children, allocated in the caller's arena.
const BlockResolver = struct {
    index: Source.LineIndex,
    block_lines: u32,
    block_count: u32,
    next_block: u32,

    /// Returns the next block unit, or null once every block was yielded.
    fn next(context: *anyopaque, _: Allocator) unit.ResolveError!?Unit {
        // The lazy contract stores this resolver behind a type-erased
        // pointer, so the cast restores the type it was created with.
        const self: *BlockResolver = @ptrCast(@alignCast(context));
        if (self.next_block >= self.block_count) return null;
        defer self.next_block += 1;
        return blockUnit(self.index, self.next_block, self.block_lines, self.index.count());
    }
};

/// Returns a source over an arena-owned copy of `content` for a test.
fn testSource(arena: Allocator, path: []const u8, content: []const u8) !Source {
    return .{
        .path_name = path,
        .bom_len = 0,
        .storage = .{ .owned = try arena.dupe(u8, content) },
    };
}

test "empty file is one zero-width root with no blocks" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "empty.txt", "");
    const root = try buildRoot(arena, &src);

    try std.testing.expectEqual(unit.UnitKind.file, root.kind);
    try std.testing.expectEqual(@as(u64, 1), root.addr.line.start);
    try std.testing.expectEqual(@as(u64, 2), root.addr.line.end);
    try std.testing.expectEqual(@as(u64, 0), root.span.start);
    try std.testing.expectEqual(@as(u64, 0), root.span.end);
    try std.testing.expectEqual(@as(u32, 1), root.span.line_start);
    try std.testing.expectEqual(@as(u32, 1), root.span.line_end);
    try std.testing.expectEqual(@as(u32, 0), root.meta.level.?);
    try std.testing.expectEqual(.none, std.meta.activeTag(root.children));
}

test "a single line without a newline is one block" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "one.txt", "hello");
    const root = try buildRoot(arena, &src);

    try std.testing.expectEqual(@as(u64, 1), root.addr.line.start);
    try std.testing.expectEqual(@as(u64, 2), root.addr.line.end);
    try std.testing.expectEqual(@as(u64, 5), root.span.end);
    try std.testing.expectEqual(@as(usize, 1), root.children.eager.len);

    const block = root.children.eager[0];
    try std.testing.expectEqual(unit.UnitKind.lines, block.kind);
    try std.testing.expectEqual(@as(u64, 1), block.addr.line.start);
    try std.testing.expectEqual(@as(u64, 2), block.addr.line.end);
    try std.testing.expectEqual(@as(u64, 0), block.span.start);
    try std.testing.expectEqual(@as(u64, 5), block.span.end);
    try std.testing.expectEqual(@as(?u64, 1), block.meta.element_count);
}

test "CRLF endings are excluded from block spans" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "crlf.txt", "a\r\nb\r\n");
    const index = try Source.LineIndex.init(arena, src.bytes());
    const root = try buildRootWithLimits(arena, &src, index, 1, lazy_block_threshold);

    try std.testing.expectEqual(@as(u32, 3), root.span.line_end);
    try std.testing.expectEqual(@as(usize, 2), root.children.eager.len);

    const first = root.children.eager[0];
    try std.testing.expectEqual(@as(u64, 0), first.span.start);
    try std.testing.expectEqual(@as(u64, 1), first.span.end);
    const second = root.children.eager[1];
    try std.testing.expectEqual(@as(u64, 3), second.span.start);
    try std.testing.expectEqual(@as(u64, 4), second.span.end);
}

test "a multi-block file with a forced small block size" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const content = "aa\nbb\ncc\ndd\nee";
    var src = try testSource(arena, "five.txt", content);
    const index = try Source.LineIndex.init(arena, src.bytes());
    const root = try buildRootWithLimits(arena, &src, index, 2, lazy_block_threshold);

    try std.testing.expectEqual(@as(u32, 6), root.span.line_end);
    try std.testing.expectEqual(@as(?u64, 3), root.meta.element_count);
    try std.testing.expectEqual(@as(usize, 3), root.children.eager.len);

    const Expected = struct {
        start: u64,
        end: u64,
        bytes_start: u64,
        bytes_end: u64,
        lines: u64,
    };
    const expected = [_]Expected{
        .{ .start = 1, .end = 3, .bytes_start = 0, .bytes_end = 5, .lines = 2 },
        .{ .start = 3, .end = 5, .bytes_start = 6, .bytes_end = 11, .lines = 2 },
        .{ .start = 5, .end = 6, .bytes_start = 12, .bytes_end = 14, .lines = 1 },
    };
    for (root.children.eager, expected) |block, want| {
        try std.testing.expectEqual(want.start, block.addr.line.start);
        try std.testing.expectEqual(want.end, block.addr.line.end);
        try std.testing.expectEqual(want.bytes_start, block.span.start);
        try std.testing.expectEqual(want.bytes_end, block.span.end);
        try std.testing.expectEqual(@as(?u64, want.lines), block.meta.element_count);
    }
}

test "large block counts resolve lazily through the arena" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "five.txt", "aa\nbb\ncc\ndd\nee");
    const index = try Source.LineIndex.init(arena, src.bytes());
    const root = try buildRootWithLimits(arena, &src, index, 1, 2);

    try std.testing.expectEqual(.lazy, std.meta.activeTag(root.children));

    var children = root.children;
    var iterator = children.iterate();
    var expected_line: u32 = 1;
    while (try iterator.next(arena)) |block| {
        try std.testing.expectEqual(@as(u64, expected_line), block.addr.line.start);
        try std.testing.expectEqual(@as(u64, expected_line + 1), block.addr.line.end);
        expected_line += 1;
    }
    try std.testing.expectEqual(@as(u32, 6), expected_line);
    // Exhaustion is stable.
    try std.testing.expect((try iterator.next(arena)) == null);
}
