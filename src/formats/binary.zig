//! The binary adapter: bytes with a magic guess, printable ratio and
//! chunked byte-range children, plus the canonical hexdump.
//!
//! Nothing here parses a file format. The adapter identifies the first few
//! bytes against a small signature table, reports how much of the content is
//! printable ASCII, and slices the file into `.lines` units addressed as
//! half-open byte ranges `B<a>-<b>`. The slice command renders those ranges
//! with `hexdump`.
//!
//! # Units
//!
//! The root is a `.file` addressed `B0-<len>` covering every byte, with
//! `meta.type_name` set to the magic guess and `meta.element_count` to the
//! chunk count. An empty file uses `B0-1`, the smallest valid range, with a
//! zero-width span, because the grammar has no empty range. Children are
//! chunks of `chunk_bytes` bytes, addressed `B<a>-<b>`; above
//! `lazy_chunk_threshold` chunks they are materialized lazily through
//! `Unit.LazyChildren`, so a huge file costs one resolver rather than one
//! unit per 4 KiB.

const std = @import("std");
const Allocator = std.mem.Allocator;

const address = @import("../Address.zig");
const Source = @import("../Source.zig");
const unit = @import("../Unit.zig");

const Unit = unit.Unit;

/// Failures from building a binary root: allocation only.
pub const BuildError = Allocator.Error;

/// Bytes in each chunk child.
pub const chunk_bytes: u64 = 4096;

/// Chunk count above which children are materialized lazily.
pub const lazy_chunk_threshold: u64 = 1024;

/// Facts about a binary source that need no unit tree.
pub const Summary = struct {
    /// Magic guess: a short lowercase format name, or "binary".
    magic: []const u8,
    /// Truncated percentage of printable ASCII bytes: 0x20 through 0x7e
    /// plus tab, newline and carriage return. Empty content is 100.
    printable_ratio: u32,
    /// Size of the source in bytes.
    byte_count: u64,
};

/// Summarizes a binary source: magic guess and printable ratio.
pub fn summarize(src: *const Source) Summary {
    const content = src.bytes();
    return .{
        .magic = magicOf(content),
        .printable_ratio = printableRatio(content),
        .byte_count = content.len,
    };
}

/// Builds the root unit for a binary source.
///
/// Everything lives in `arena`; `src` must outlive it because spans borrow
/// its bytes.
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
    return buildRootWithLimits(arena, src, index, chunk_bytes, lazy_chunk_threshold);
}

/// `buildRoot` with the index, chunk size and lazy threshold as parameters,
/// so tests can force small chunks and the lazy path on short inputs.
fn buildRootWithLimits(
    arena: Allocator,
    src: *const Source,
    index: Source.LineIndex,
    bytes_per_chunk: u64,
    lazy_threshold: u64,
) BuildError!Unit {
    std.debug.assert(bytes_per_chunk > 0);
    const text = src.bytes();
    const length: u64 = text.len;
    const chunk_count = (length + bytes_per_chunk - 1) / bytes_per_chunk;

    const children: unit.Children = if (chunk_count == 0)
        .none
    else if (chunk_count > lazy_threshold) lazy: {
        const resolver = try arena.create(ChunkResolver);
        resolver.* = .{
            .index = index,
            .chunk_size = bytes_per_chunk,
            .chunk_count = chunk_count,
            .next_chunk = 0,
        };
        break :lazy .{ .lazy = .{ .context = resolver, .next_fn = ChunkResolver.next } };
    } else eager: {
        const items = try arena.alloc(Unit, @intCast(chunk_count));
        for (items, 0..) |*item, chunk| {
            item.* = chunkUnit(index, @intCast(chunk), bytes_per_chunk, length);
        }
        break :eager .{ .eager = items };
    };

    return .{
        .addr = .{ .byte = byteRange(length) },
        .kind = .file,
        .label = src.path(),
        .span = .{
            .start = 0,
            .end = length,
            .line_start = index.lineOf(0),
            .line_end = if (length == 0) index.lineOf(0) else index.lineOf(length - 1) +| 1,
        },
        .meta = .{
            .type_name = magicOf(text),
            .element_count = chunk_count,
            .level = 0,
        },
        .children = children,
    };
}

/// Returns the root's byte range: `B0-<len>`, or `B0-1` when empty.
fn byteRange(length: u64) address.Range {
    if (length == 0) return .{ .start = 0, .end = 1 };
    return .{ .start = 0, .end = length };
}

/// Builds the unit for 0-based `chunk`.
fn chunkUnit(
    index: Source.LineIndex,
    chunk: u64,
    bytes_per_chunk: u64,
    length: u64,
) Unit {
    const start = chunk * bytes_per_chunk;
    const end = @min(start + bytes_per_chunk, length);
    return .{
        .addr = .{ .byte = .{ .start = start, .end = end } },
        .kind = .lines,
        .label = "",
        .span = .{
            .start = start,
            .end = end,
            .line_start = index.lineOf(start),
            .line_end = index.lineOf(end - 1) +| 1,
        },
        .meta = .{ .element_count = end - start, .level = 1 },
        .children = .none,
    };
}

/// Resolver state for lazy chunk children, allocated in the caller's arena.
const ChunkResolver = struct {
    index: Source.LineIndex,
    chunk_size: u64,
    chunk_count: u64,
    next_chunk: u64,

    /// Returns the next chunk unit, or null once every chunk was yielded.
    fn next(context: *anyopaque, _: Allocator) unit.ResolveError!?Unit {
        // The lazy contract stores this resolver behind a type-erased
        // pointer, so the cast restores the type it was created with.
        const self: *ChunkResolver = @ptrCast(@alignCast(context));
        if (self.next_chunk >= self.chunk_count) return null;
        defer self.next_chunk += 1;
        return chunkUnit(self.index, self.next_chunk, self.chunk_size, self.index.text.len);
    }
};

/// Writes the canonical 16-bytes-per-line hexdump of `span` to `writer`.
///
/// Each line is the lowercase hex offset, sixteen hex bytes with an extra
/// gap after the eighth, and an ASCII gutter where printable bytes appear
/// as themselves and everything else as `.`. The span is clamped to the
/// source, so an address past the end writes nothing rather than failing.
pub fn hexdump(
    writer: *std.Io.Writer,
    src: *const Source,
    span: Source.Span,
) std.Io.Writer.Error!void {
    const content = src.bytes();
    const start: usize = @intCast(@min(span.start, content.len));
    const end: usize = @intCast(@min(@max(span.end, span.start), content.len));
    var offset = start;
    while (offset < end) : (offset += 16) {
        const line_end = @min(offset + 16, end);
        try writer.print("{x:0>8}  ", .{offset});
        for (offset..offset + 16) |position| {
            if (position < line_end) {
                try writer.print("{x:0>2} ", .{content[position]});
            } else {
                try writer.writeAll("   ");
            }
            if (position == offset + 7) try writer.writeByte(' ');
        }
        try writer.writeAll(" |");
        for (content[offset..line_end]) |byte| {
            try writer.writeByte(if (byte >= 0x20 and byte < 0x7f) byte else '.');
        }
        try writer.writeAll("|\n");
    }
}

/// Returns the magic guess for `content`: a short format name from the
/// signature table, or "binary".
///
/// The table is ordered most specific first; only the first few bytes are
/// compared, and every signature is a documented file-format prefix.
fn magicOf(content: []const u8) []const u8 {
    const signatures = [_]struct { prefix: []const u8, name: []const u8 }{
        .{ .prefix = "\x7fELF", .name = "elf" },
        .{ .prefix = "\x89PNG\r\n\x1a\n", .name = "png" },
        .{ .prefix = "\xff\xd8\xff", .name = "jpeg" },
        .{ .prefix = "%PDF-", .name = "pdf" },
        .{ .prefix = "\x1f\x8b", .name = "gzip" },
        .{ .prefix = "PK\x03\x04", .name = "zip" },
        .{ .prefix = "PK\x05\x06", .name = "zip" },
        .{ .prefix = "PK\x07\x08", .name = "zip" },
        .{ .prefix = "BZh", .name = "bzip2" },
        .{ .prefix = "\xfd7zXZ\x00", .name = "xz" },
        .{ .prefix = "\x28\xb5\x2f\xfd", .name = "zstd" },
        .{ .prefix = "\x00asm", .name = "wasm" },
        .{ .prefix = "MZ", .name = "pe" },
        .{ .prefix = "GIF8", .name = "gif" },
        .{ .prefix = "RIFF", .name = "riff" },
        .{ .prefix = "OggS", .name = "ogg" },
        .{ .prefix = "fLaC", .name = "flac" },
        .{ .prefix = "ID3", .name = "mp3" },
        .{ .prefix = "\x00\x00\x01\x00", .name = "ico" },
        .{ .prefix = "SQLite format 3\x00", .name = "sqlite" },
        .{ .prefix = "7z\xbc\xaf\x27\x1c", .name = "7z" },
        .{ .prefix = "Rar!", .name = "rar" },
        .{ .prefix = "\xd0\xcf\x11\xe0", .name = "ole" },
        .{ .prefix = "%!PS", .name = "postscript" },
        .{ .prefix = "\x1aE\xdf\xa3", .name = "matroska" },
    };
    for (signatures) |signature| {
        if (std.mem.startsWith(u8, content, signature.prefix)) return signature.name;
    }
    return "binary";
}

/// Returns the truncated percentage of printable ASCII bytes in `content`.
fn printableRatio(content: []const u8) u32 {
    if (content.len == 0) return 100;
    var printable: usize = 0;
    for (content) |byte| {
        if (byte >= 0x20 and byte < 0x7f) printable += 1;
        if (byte == '\t' or byte == '\n' or byte == '\r') printable += 1;
    }
    // The quotient is at most 100, so the narrowing cast cannot fail.
    return @intCast(@as(u128, printable) * 100 / content.len);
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

test "PNG magic and printable ratio" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "image.png", "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR");
    const summary = summarize(&src);
    try expectEqualStrings("png", summary.magic);
    try expectEqual(@as(u64, 16), summary.byte_count);
    // 11 printable bytes (PNG, CR, LF, LF, CR, IHDR) out of 16.
    try expectEqual(@as(u32, 68), summary.printable_ratio);

    const root = try buildRoot(arena, &src);
    try expectEqualStrings("png", root.meta.type_name.?);
    try expectEqual(@as(u64, 0), root.addr.byte.start);
    try expectEqual(@as(u64, 16), root.addr.byte.end);
}

test "hexdump golden line" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "image.png", "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR");
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try hexdump(&writer, &src, .{ .start = 0, .end = 16 });
    try expectEqualStrings(
        "00000000  89 50 4e 47 0d 0a 1a 0a  00 00 00 0d 49 48 44 52  |.PNG........IHDR|\n",
        writer.buffered(),
    );
}

test "hexdump clamps past the end and pads the last line" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "two.bin", "AB");
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try hexdump(&writer, &src, .{ .start = 0, .end = 100 });
    const output = writer.buffered();
    try expect(std.mem.startsWith(u8, output, "00000000  41 42 "));
    try expect(std.mem.endsWith(u8, output, "|AB|\n"));

    writer = .fixed(&buffer);
    try hexdump(&writer, &src, .{ .start = 50, .end = 60 });
    try expectEqualStrings("", writer.buffered());
}

test "chunks are byte ranges, eager or lazy" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "ten.bin", "0123456789");
    const line_index = try Source.LineIndex.init(arena, src.bytes());
    const eager = try buildRootWithLimits(arena, &src, line_index, 4, 100);
    const chunks = try collectChildren(arena, eager);
    try expectEqual(@as(usize, 3), chunks.len);
    try expectEqual(@as(u64, 0), chunks[0].addr.byte.start);
    try expectEqual(@as(u64, 4), chunks[0].addr.byte.end);
    try expectEqual(@as(u64, 8), chunks[2].addr.byte.start);
    try expectEqual(@as(u64, 10), chunks[2].addr.byte.end);

    const lazy_root = try buildRootWithLimits(arena, &src, line_index, 4, 1);
    try expectEqual(.lazy, std.meta.activeTag(lazy_root.children));
    var holder = lazy_root;
    var iterator = holder.children.iterate();
    var index: u64 = 0;
    while (try iterator.next(arena)) |chunk| : (index += 1) {
        try expectEqual(index * 4, chunk.addr.byte.start);
    }
    try expectEqual(@as(u64, 3), index);
}

test "empty input keeps a valid root address" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "empty.bin", "");
    const root = try buildRoot(arena, &src);
    try expectEqual(@as(u64, 0), root.addr.byte.start);
    try expectEqual(@as(u64, 1), root.addr.byte.end);
    try expectEqual(@as(u64, 0), root.span.end);
    try expectEqual(.none, std.meta.activeTag(root.children));
}

test "property: every chunk address parses" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x5c7a_b001);
    const random = prng.random();
    var round: u32 = 0;
    while (round < 50) : (round += 1) {
        var content: [64]u8 = undefined;
        const length = random.intRangeAtMost(usize, 0, content.len);
        for (content[0..length]) |*byte| byte.* = random.int(u8);

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var src = try testSource(arena, "prop.bin", content[0..length]);
        const index = try Source.LineIndex.init(arena, src.bytes());
        const root = try buildRootWithLimits(arena, &src, index, 7, 2);

        var holder = root;
        var seen: usize = 0;
        var iterator = holder.children.iterate();
        while (try iterator.next(arena)) |chunk| {
            var buffer: [64]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&buffer);
            try chunk.addr.format(&writer);
            _ = try address.parse(writer.buffered());
            seen += 1;
        }
        var buffer: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try root.addr.format(&writer);
        _ = try address.parse(writer.buffered());
        try expect(seen > 0 or length == 0);
    }
}
