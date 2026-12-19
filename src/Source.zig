//! Owns one input source and indexes its lines.
//!
//! A `Source` is either a read-only memory mapping of a file or an owned
//! buffer holding all of stdin. `LineIndex` turns those bytes into 1-based
//! line spans, and the file-level helpers `writeEscaped` and `isUtf8` keep
//! the encoding quirks in one place: BOM, CRLF, NUL bytes and invalid UTF-8
//! go in as bytes and come out as escaped bytes, never as a silent
//! replacement character.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const Allocator = std.mem.Allocator;

const Source = @This();

/// The path as given to `open`, borrowed from the caller. It is `"-"` for
/// stdin.
path_name: []const u8,
/// Number of byte-order-mark bytes at offset 0, either 0 or 3. The BOM is
/// recorded here and never counts as content of line 1.
bom_len: usize,
/// The mapping or buffer that backs `bytes`.
storage: Storage,

/// The UTF-8 byte-order mark.
pub const bom = "\xEF\xBB\xBF";

/// A half-open byte range, `[start, end)`.
pub const Span = struct {
    start: u64,
    end: u64,
};

/// Failures from opening, stating, mapping or reading the source.
pub const OpenError = OpenFileError || ContentError;

const OpenFileError = std.Io.File.OpenError || std.Io.File.StatError;
const ContentError = std.Io.File.MemoryMap.CreateError || std.Io.Reader.LimitedAllocError;

/// Opens `given_path` and owns the result: a read-only memory mapping for a
/// regular file, or an owned buffer with all of stdin when `given_path` is
/// `"-"`.
///
/// The caller releases the source with `deinit`. `given_path` is borrowed and
/// must outlive the source; `path` returns it unchanged. Reading stdin
/// consumes it to the end; the seekable spool that `slice` needs arrives with
/// that command. Returns an error from opening, stating or mapping the file,
/// or from reading and allocating stdin.
pub fn open(gpa: Allocator, io: std.Io, given_path: []const u8) OpenError!Source {
    if (mem.eql(u8, given_path, "-")) return openStdin(gpa, io, given_path);
    return openFile(io, given_path);
}

/// Releases the mapping or the stdin buffer and closes the file. `gpa` and
/// `io` must be the ones passed to `open`.
///
/// Not safe to call twice, and neither the source nor any slice it returned
/// is valid afterwards.
pub fn deinit(self: *Source, gpa: Allocator, io: std.Io) void {
    switch (self.storage) {
        .mapped => |mapped| {
            var map = mapped.map;
            if (map) |*m| m.destroy(io);
            mapped.file.close(io);
        },
        .owned => |content| gpa.free(content),
    }
    self.* = undefined;
}

/// Returns the whole input. The slice is valid until `deinit`.
pub fn bytes(self: Source) []const u8 {
    return switch (self.storage) {
        .mapped => |mapped| mapped.content(),
        .owned => |content| content,
    };
}

/// Returns the path exactly as it was given to `open`, `"-"` for stdin.
pub fn path(self: Source) []const u8 {
    return self.path_name;
}

/// Returns the open file behind a mapped source, or null for stdin.
///
/// The handle stays owned by the source and is valid until `deinit`; callers
/// borrow it for stating only.
pub fn fileHandle(self: Source) ?std.Io.File {
    return switch (self.storage) {
        .mapped => |mapped| mapped.file,
        .owned => null,
    };
}

/// Maps byte offsets to 1-based line numbers and back.
///
/// The index borrows the bytes it was built over, which must outlive it.
/// Dense layout stores one 8-byte entry per line on 64-bit targets; at or
/// above `Options.sparse_threshold_bytes` it stores one entry every 256 lines
/// and scans from the nearest entry, keeping a huge file's index small at the
/// cost of a bounded scan.
pub const LineIndex = struct {
    text: []const u8,
    bom_len: usize,
    line_count: u32,
    entries: []usize,
    layout: Layout,

    /// How many lines fit between two sparse entries.
    const lines_per_entry = 256;

    /// Version of the payload encoding written by `encode` and read by
    /// `decode`.
    ///
    /// This is the payload's own version, separate from the sidecar header's
    /// `format_version`: the header versions the entry, this one versions the
    /// bytes it carries. Bump it whenever the layout below changes
    /// incompatibly, so an old payload decodes as a miss instead of as
    /// garbage.
    ///
    /// On-disk payload, all integers little-endian:
    ///
    /// | offset | size | field |
    /// | --- | --- | --- |
    /// | 0 | 4 | magic, the ASCII bytes "LIDX" |
    /// | 4 | 2 | payload format version, u16 |
    /// | 6 | 1 | layout tag, u8: 0 dense, 1 sparse |
    /// | 7 | 1 | byte-order-mark length, u8 |
    /// | 8 | 4 | line count, u32 |
    /// | 12 | 4 | entry count, u32 |
    /// | 16 | 8 | source text length, u64 |
    /// | 24 | 8*N | entries, u64 each |
    /// | 24+8N | 4 | CRC-32 of every preceding byte |
    ///
    /// The payload holds only offsets: the text itself stays in the source,
    /// and `decode` takes it back as an argument. Container child tables,
    /// unit spans and a string table will join this payload behind the same
    /// version, as extra sections before the checksum.
    pub const payload_format_version: u16 = 1;

    /// The four magic bytes at the start of a payload.
    const payload_magic = "LIDX";

    /// Fixed part of the payload, before the entries and the checksum.
    const payload_header_len = 24;

    /// Layout tags on the wire. The values are frozen by the version.
    const layout_tag_dense: u8 = 0;
    const layout_tag_sparse: u8 = 1;

    /// Failures from `decode`: allocation failure, or bytes that are not a
    /// complete, checksummed payload for the given text.
    pub const DecodeError = Allocator.Error || error{CorruptPayload};

    /// Layout choice for `initWithOptions`.
    pub const Options = struct {
        /// At or above this many source bytes the index goes sparse.
        sparse_threshold_bytes: usize = 256 * 1024 * 1024,
    };

    const Layout = enum { dense, sparse };

    /// Builds an index over `content` with the default threshold.
    ///
    /// The index borrows `content`; caller owns the index and frees it with
    /// `deinit`.
    pub fn init(gpa: Allocator, content: []const u8) Allocator.Error!LineIndex {
        return initWithOptions(gpa, content, .{});
    }

    /// Like `init`, but `options` selects the layout, which tests use to
    /// exercise the sparse path on small input.
    ///
    /// Line numbers are `u32`, so input beyond `maxInt(u32)` lines is indexed
    /// up to that line; the last representable line then extends to the end of
    /// the input.
    pub fn initWithOptions(
        gpa: Allocator,
        content: []const u8,
        options: Options,
    ) Allocator.Error!LineIndex {
        const bom_len = bomLen(content);
        const line_count = countLines(content[bom_len..]);
        const layout: Layout = if (content.len >= options.sparse_threshold_bytes)
            .sparse
        else
            .dense;
        const entry_count = switch (layout) {
            .dense => @as(usize, line_count),
            .sparse => (@as(usize, line_count) + lines_per_entry - 1) / lines_per_entry,
        };
        const entries = try gpa.alloc(usize, entry_count);
        errdefer gpa.free(entries);
        var index: LineIndex = .{
            .text = content,
            .bom_len = bom_len,
            .line_count = line_count,
            .entries = entries,
            .layout = layout,
        };
        index.fillEntries();
        return index;
    }

    /// Frees the index. Not safe to call twice.
    pub fn deinit(self: *LineIndex, gpa: Allocator) void {
        gpa.free(self.entries);
        self.* = undefined;
    }

    /// Returns the number of indexed lines. Empty input has none.
    pub fn count(self: LineIndex) u32 {
        return self.line_count;
    }

    /// Returns the byte range of 1-based `line`, excluding its line ending
    /// (`"\n"` or `"\r\n"`).
    ///
    /// Asserts that `line` is between 1 and `count`.
    pub fn span(self: LineIndex, line: u32) Span {
        assert(line >= 1);
        assert(line <= self.line_count);
        const start = self.lineStart(line);
        var end = self.nextLineStart(line);
        if (end > start and self.text[end - 1] == '\n') {
            end -= 1;
            if (end > start and self.text[end - 1] == '\r') end -= 1;
        }
        return .{ .start = start, .end = end };
    }

    /// Returns the 1-based line containing `offset`.
    ///
    /// An offset at a newline belongs to the line that newline ends, an offset
    /// at EOF belongs to the last line, and offsets inside the BOM belong to
    /// line 1. Empty input reports line 1.
    pub fn lineOf(self: LineIndex, offset: u64) u32 {
        if (self.line_count == 0) return 1;
        const target: usize = @intCast(@min(offset, self.text.len));
        const base = self.entryBase(target);
        switch (self.layout) {
            .dense => return @intCast(base + 1),
            .sparse => {
                var line: u64 = @as(u64, base) * lines_per_entry;
                var i = self.entries[base];
                while (i < target) {
                    const newline = mem.indexOfScalar(u8, self.text[i..target], '\n') orelse break;
                    i += newline + 1;
                    line += 1;
                    if (line + 1 >= @as(u64, self.line_count)) break;
                }
                return @intCast(@min(line + 1, @as(u64, self.line_count)));
            },
        }
    }

    /// Writes the payload encoding of this index to `writer`.
    ///
    /// The encoding is documented on `payload_format_version`. It stores
    /// offsets only, never the text, so a decoded index is bound back to the
    /// same source bytes by `decode`. `gpa` is unused today: the fixed-width
    /// fields are written straight through, and it stays in the signature for
    /// the sections (child tables, unit spans, string table) that will follow.
    pub fn encode(
        self: LineIndex,
        gpa: Allocator,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        _ = gpa; // Nothing is allocated: every field is fixed-width.
        var header: [payload_header_len]u8 = undefined;
        @memcpy(header[0..4], payload_magic);
        mem.writeInt(u16, header[4..6], payload_format_version, .little);
        header[6] = switch (self.layout) {
            .dense => layout_tag_dense,
            .sparse => layout_tag_sparse,
        };
        header[7] = @intCast(self.bom_len);
        mem.writeInt(u32, header[8..12], self.line_count, .little);
        mem.writeInt(u32, header[12..16], @intCast(self.entries.len), .little);
        mem.writeInt(u64, header[16..24], self.text.len, .little);

        var crc = std.hash.Crc32.init();
        crc.update(&header);
        try writer.writeAll(&header);
        var entry_buffer: [8]u8 = undefined;
        for (self.entries) |entry| {
            mem.writeInt(u64, &entry_buffer, entry, .little);
            crc.update(&entry_buffer);
            try writer.writeAll(&entry_buffer);
        }
        var checksum: [4]u8 = undefined;
        mem.writeInt(u32, &checksum, crc.final(), .little);
        try writer.writeAll(&checksum);
    }

    /// Reads a payload written by `encode` for `text`.
    ///
    /// The index borrows `text`, which must be the same bytes the payload was
    /// built over: the payload stores the text length and the BOM length and
    /// both are checked. Caller owns the result and frees it with `deinit`.
    ///
    /// Every structural problem is `error.CorruptPayload`: a short buffer, a
    /// bad magic, an unknown version or layout tag, a text or BOM mismatch, a
    /// wrong entry count, trailing bytes, a checksum mismatch, or entries that
    /// are out of order or past the end of `text`. The checksum and those
    /// bounds keep access safe, but the payload is trusted to describe real
    /// line starts: the cache key already binds it to one file version, and
    /// re-deriving the starts would cost the scan the cache exists to avoid.
    pub fn decode(
        gpa: Allocator,
        text: []const u8,
        payload: []const u8,
    ) DecodeError!LineIndex {
        if (payload.len < payload_header_len + @sizeOf(u32)) return error.CorruptPayload;
        if (!mem.eql(u8, payload[0..4], payload_magic)) return error.CorruptPayload;
        if (mem.readInt(u16, payload[4..6], .little) != payload_format_version) {
            return error.CorruptPayload;
        }
        const layout: Layout = switch (payload[6]) {
            layout_tag_dense => .dense,
            layout_tag_sparse => .sparse,
            else => return error.CorruptPayload,
        };
        const bom_len: usize = payload[7];
        if (bom_len != bomLen(text)) return error.CorruptPayload;
        const line_count = mem.readInt(u32, payload[8..12], .little);
        const entry_count = mem.readInt(u32, payload[12..16], .little);
        if (mem.readInt(u64, payload[16..24], .little) != text.len) {
            return error.CorruptPayload;
        }

        const expected_entries = switch (layout) {
            .dense => @as(u64, line_count),
            .sparse => (@as(u64, line_count) + lines_per_entry - 1) / lines_per_entry,
        };
        if (entry_count != expected_entries) return error.CorruptPayload;

        const entries_len = std.math.mul(usize, entry_count, 8) catch
            return error.CorruptPayload;
        const expected_len = std.math.add(usize, payload_header_len + 4, entries_len) catch
            return error.CorruptPayload;
        if (payload.len != expected_len) return error.CorruptPayload;

        const payload_end = payload.len - 4;
        const stored_crc = mem.readInt(u32, payload[payload_end..][0..4], .little);
        if (std.hash.Crc32.hash(payload[0..payload_end]) != stored_crc) {
            return error.CorruptPayload;
        }

        const entries = try gpa.alloc(usize, entry_count);
        errdefer gpa.free(entries);
        var previous: u64 = 0;
        for (entries, 0..) |*entry, i| {
            const value = mem.readInt(u64, payload[payload_header_len + 8 * i ..][0..8], .little);
            if (value > text.len) return error.CorruptPayload;
            if (i == 0) {
                if (value != bom_len) return error.CorruptPayload;
            } else if (value <= previous) {
                return error.CorruptPayload;
            }
            previous = value;
            entry.* = @intCast(value);
        }
        return .{
            .text = text,
            .bom_len = bom_len,
            .line_count = line_count,
            .entries = entries,
            .layout = layout,
        };
    }

    fn fillEntries(self: *LineIndex) void {
        if (self.line_count == 0) return;
        self.record(0, self.bom_len);
        var line: u32 = 0;
        var i = self.bom_len;
        while (i < self.text.len and line + 1 < self.line_count) : (i += 1) {
            if (self.text[i] != '\n') continue;
            if (i + 1 >= self.text.len) break;
            line += 1;
            self.record(line, i + 1);
        }
    }

    fn record(self: LineIndex, line: u32, start: usize) void {
        switch (self.layout) {
            .dense => self.entries[line] = start,
            .sparse => {
                if (line % lines_per_entry != 0) return;
                self.entries[line / lines_per_entry] = start;
            },
        }
    }

    fn lineStart(self: LineIndex, line: u32) usize {
        const index = line - 1;
        switch (self.layout) {
            .dense => return self.entries[index],
            .sparse => {
                const base: usize = index / lines_per_entry;
                var current: u32 = @intCast(base * lines_per_entry);
                var start = self.entries[base];
                while (current < index) : (current += 1) {
                    // The line exists, so a newline precedes its start.
                    const newline = mem.indexOfScalar(u8, self.text[start..], '\n') orelse
                        unreachable;
                    start += newline + 1;
                }
                return start;
            },
        }
    }

    fn nextLineStart(self: LineIndex, line: u32) usize {
        switch (self.layout) {
            .dense => return if (line < self.line_count) self.entries[line] else self.text.len,
            .sparse => {
                const start = self.lineStart(line);
                const newline = mem.indexOfScalar(u8, self.text[start..], '\n') orelse
                    return self.text.len;
                return start + newline + 1;
            },
        }
    }

    /// Returns the largest entry index whose start is at or below `target`,
    /// or 0 when `target` precedes the first entry.
    fn entryBase(self: LineIndex, target: usize) usize {
        var lo: usize = 0;
        var hi: usize = self.entries.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.entries[mid] <= target) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) 0 else lo - 1;
    }
};

/// Writes `input` to `writer`, passing valid UTF-8 through unchanged and
/// escaping every ASCII control byte (including NUL, CR and LF) and every byte
/// of an invalid UTF-8 sequence as `\xNN`.
///
/// A valid multi-byte sequence is written whole; an invalid one is escaped one
/// byte at a time, so no replacement character is ever substituted.
pub fn writeEscaped(writer: *std.Io.Writer, input: []const u8) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < input.len) {
        const byte = input[i];
        if (byte < 0x80) {
            if (isControl(byte)) {
                try writeEscape(writer, byte);
            } else {
                try writer.writeByte(byte);
            }
            i += 1;
            continue;
        }
        const sequence_len = std.unicode.utf8ByteSequenceLength(byte) catch {
            try writeEscape(writer, byte);
            i += 1;
            continue;
        };
        const valid = i + sequence_len <= input.len and
            std.unicode.utf8ValidateSlice(input[i .. i + sequence_len]);
        if (!valid) {
            try writeEscape(writer, byte);
            i += 1;
            continue;
        }
        try writer.writeAll(input[i .. i + sequence_len]);
        i += sequence_len;
    }
}

/// Returns whether `input` is well-formed UTF-8. NUL bytes are valid UTF-8;
/// use `writeEscaped` when the output must stay printable.
pub fn isUtf8(input: []const u8) bool {
    return std.unicode.utf8ValidateSlice(input);
}

fn isControl(byte: u8) bool {
    return byte < 0x20 or byte == 0x7f;
}

fn writeEscape(writer: *std.Io.Writer, byte: u8) std.Io.Writer.Error!void {
    const hex = "0123456789abcdef";
    try writer.writeAll("\\x");
    try writer.writeByte(hex[byte >> 4]);
    try writer.writeByte(hex[byte & 0xf]);
}

fn bomLen(input: []const u8) usize {
    return if (mem.startsWith(u8, input, bom)) bom.len else 0;
}

fn countLines(content: []const u8) u32 {
    if (content.len == 0) return 0;
    var newlines: u64 = 0;
    for (content) |byte| {
        if (byte == '\n') newlines += 1;
    }
    const lines = if (content[content.len - 1] == '\n') newlines else newlines + 1;
    return @intCast(@min(lines, std.math.maxInt(u32)));
}

fn openFile(io: std.Io, file_path: []const u8) OpenError!Source {
    const file = try std.Io.Dir.cwd().openFile(io, file_path, .{ .allow_directory = false });
    errdefer file.close(io);
    const stat = try file.stat(io);
    var map: ?std.Io.File.MemoryMap = null;
    if (stat.size != 0) {
        const len = std.math.cast(usize, stat.size) orelse return error.FileTooBig;
        map = try std.Io.File.MemoryMap.create(io, file, .{
            .len = len,
            .protection = .{ .read = true },
            // The plan budgets only virtual memory for the source.
            .populate = false,
        });
    }
    var source: Source = .{
        .path_name = file_path,
        .bom_len = 0,
        .storage = .{ .mapped = .{ .file = file, .map = map } },
    };
    source.bom_len = bomLen(source.bytes());
    return source;
}

fn openStdin(gpa: Allocator, io: std.Io, given_path: []const u8) OpenError!Source {
    var buffer: [4096]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(io, &buffer);
    const content = try reader.interface.allocRemaining(gpa, .unlimited);
    return .{
        .path_name = given_path,
        .bom_len = bomLen(content),
        .storage = .{ .owned = content },
    };
}

const Storage = union(enum) {
    mapped: Mapped,
    owned: []u8,
};

const Mapped = struct {
    file: std.Io.File,
    map: ?std.Io.File.MemoryMap,

    fn content(self: Mapped) []const u8 {
        const map = self.map orelse return "";
        return map.memory;
    }
};

test "line index skips a BOM and trims CRLF but keeps NUL and invalid bytes" {
    const gpa = std.testing.allocator;
    const mixed = "\xEF\xBB\xBFone\r\ntw\x00o\r\nthr\xFFee";
    var index = try LineIndex.init(gpa, mixed);
    defer index.deinit(gpa);

    try std.testing.expectEqual(@as(u32, 3), index.count());
    try std.testing.expectEqual(@as(u32, 1), index.lineOf(0));
    try std.testing.expectEqual(@as(u32, 1), index.lineOf(2));
    try std.testing.expectEqual(@as(u32, 1), index.lineOf(7));
    try std.testing.expectEqual(@as(u32, 2), index.lineOf(8));
    try std.testing.expectEqual(@as(u32, 2), index.lineOf(13));
    try std.testing.expectEqual(@as(u32, 3), index.lineOf(14));
    try std.testing.expectEqual(@as(u32, 3), index.lineOf(mixed.len));

    const first = index.span(1);
    try std.testing.expectEqual(@as(u64, 3), first.start);
    try std.testing.expectEqual(@as(u64, 6), first.end);
    const second = index.span(2);
    try std.testing.expectEqual(@as(u64, 8), second.start);
    try std.testing.expectEqual(@as(u64, 12), second.end);
    const third = index.span(3);
    try std.testing.expectEqual(@as(u64, 14), third.start);
    try std.testing.expectEqual(@as(u64, 20), third.end);
}

test "empty input has no lines" {
    const gpa = std.testing.allocator;
    var index = try LineIndex.init(gpa, "");
    defer index.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 0), index.count());
    try std.testing.expectEqual(@as(u32, 1), index.lineOf(0));
    try std.testing.expectEqual(@as(u32, 1), index.lineOf(100));
}

test "a single line without a trailing newline" {
    const gpa = std.testing.allocator;
    var index = try LineIndex.init(gpa, "hello");
    defer index.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 1), index.count());
    const only = index.span(1);
    try std.testing.expectEqual(@as(u64, 0), only.start);
    try std.testing.expectEqual(@as(u64, 5), only.end);
    try std.testing.expectEqual(@as(u32, 1), index.lineOf(0));
    try std.testing.expectEqual(@as(u32, 1), index.lineOf(4));
    try std.testing.expectEqual(@as(u32, 1), index.lineOf(5));
}

test "line boundaries at a newline and at EOF" {
    const gpa = std.testing.allocator;
    const text = "ab\ncd\n";
    var index = try LineIndex.init(gpa, text);
    defer index.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 2), index.count());

    const first = index.span(1);
    try std.testing.expectEqual(@as(u64, 0), first.start);
    try std.testing.expectEqual(@as(u64, 2), first.end);
    const second = index.span(2);
    try std.testing.expectEqual(@as(u64, 3), second.start);
    try std.testing.expectEqual(@as(u64, 5), second.end);

    try std.testing.expectEqual(@as(u32, 1), index.lineOf(0));
    try std.testing.expectEqual(@as(u32, 1), index.lineOf(1));
    try std.testing.expectEqual(@as(u32, 1), index.lineOf(2));
    try std.testing.expectEqual(@as(u32, 2), index.lineOf(3));
    try std.testing.expectEqual(@as(u32, 2), index.lineOf(5));
    try std.testing.expectEqual(@as(u32, 2), index.lineOf(6));
}

test "CRLF is excluded from a span but still counted by lineOf" {
    const gpa = std.testing.allocator;
    var index = try LineIndex.init(gpa, "a\r\nb");
    defer index.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 2), index.count());
    const first = index.span(1);
    try std.testing.expectEqual(@as(u64, 0), first.start);
    try std.testing.expectEqual(@as(u64, 1), first.end);
    try std.testing.expectEqual(@as(u32, 1), index.lineOf(1));
    try std.testing.expectEqual(@as(u32, 1), index.lineOf(2));
    try std.testing.expectEqual(@as(u32, 2), index.lineOf(3));
}

test "sparse index agrees with dense" {
    const gpa = std.testing.allocator;
    var text_buffer: [8192]u8 = undefined;
    var text_writer = std.Io.Writer.fixed(&text_buffer);
    for (0..600) |i| try text_writer.print("line {d}\r\n", .{i});
    const text = text_writer.buffered();

    var dense = try LineIndex.initWithOptions(gpa, text, .{
        .sparse_threshold_bytes = std.math.maxInt(usize),
    });
    defer dense.deinit(gpa);
    var sparse = try LineIndex.initWithOptions(gpa, text, .{ .sparse_threshold_bytes = 0 });
    defer sparse.deinit(gpa);

    try std.testing.expectEqual(dense.count(), sparse.count());
    var line: u32 = 1;
    while (line <= dense.count()) : (line += 1) {
        const dense_span = dense.span(line);
        const sparse_span = sparse.span(line);
        try std.testing.expectEqual(dense_span.start, sparse_span.start);
        try std.testing.expectEqual(dense_span.end, sparse_span.end);
    }
    var offset: u64 = 0;
    while (offset <= text.len) : (offset += 1) {
        try std.testing.expectEqual(dense.lineOf(offset), sparse.lineOf(offset));
    }
}

test "open maps a real file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const contents = "\xEF\xBB\xBFone\r\ntwo\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "sample.txt", .data = contents });
    const file_path = try std.fs.path.join(gpa, &.{
        ".zig-cache",
        "tmp",
        &tmp.sub_path,
        "sample.txt",
    });
    defer gpa.free(file_path);

    var source = try Source.open(gpa, io, file_path);
    defer source.deinit(gpa, io);

    try std.testing.expectEqualStrings(contents, source.bytes());
    try std.testing.expectEqualStrings(file_path, source.path());
    try std.testing.expectEqual(@as(usize, 3), source.bom_len);

    var index = try LineIndex.init(gpa, source.bytes());
    defer index.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 2), index.count());
    const first = index.span(1);
    try std.testing.expectEqual(@as(u64, 3), first.start);
    try std.testing.expectEqual(@as(u64, 6), first.end);
}

test "writeEscaped keeps UTF-8 and escapes control and invalid bytes" {
    const input = "a\x00b\r\nc\xFFd\xEF\xBB\xBF\xC3\xA9\xE2\x82";
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeEscaped(&writer, input);
    try std.testing.expectEqualStrings(
        "a\\x00b\\x0d\\x0ac\\xffd\xEF\xBB\xBF\xC3\xA9\\xe2\\x82",
        writer.buffered(),
    );
}

test "isUtf8" {
    try std.testing.expect(isUtf8("plain \xEF\xBB\xBF \xC3\xA9"));
    try std.testing.expect(isUtf8("nul \x00"));
    try std.testing.expect(!isUtf8("\xFF"));
    try std.testing.expect(!isUtf8("\xC0\xAF"));
    try std.testing.expect(!isUtf8("\xE2\x82"));
}

/// Encodes `index` into an owned buffer for a test.
fn encodeForTest(gpa: Allocator, index: LineIndex) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try index.encode(gpa, &out.writer);
    return out.toOwnedSlice();
}

test "line index payload round-trips dense and sparse" {
    const gpa = std.testing.allocator;
    const text = "\xEF\xBB\xBFone\r\ntwo\nthree\nfour";
    const thresholds = [_]usize{ std.math.maxInt(usize), 0 };
    for (thresholds) |threshold| {
        var original = try LineIndex.initWithOptions(gpa, text, .{
            .sparse_threshold_bytes = threshold,
        });
        defer original.deinit(gpa);
        const payload = try encodeForTest(gpa, original);
        defer gpa.free(payload);

        var decoded = try LineIndex.decode(gpa, text, payload);
        defer decoded.deinit(gpa);
        try std.testing.expectEqual(original.count(), decoded.count());

        var line: u32 = 1;
        while (line <= original.count()) : (line += 1) {
            const expected = original.span(line);
            const actual = decoded.span(line);
            try std.testing.expectEqual(expected.start, actual.start);
            try std.testing.expectEqual(expected.end, actual.end);
        }
        var offset: u64 = 0;
        while (offset <= text.len) : (offset += 1) {
            try std.testing.expectEqual(original.lineOf(offset), decoded.lineOf(offset));
        }
    }
}

test "line index payload rejects corruption, truncation and version drift" {
    const gpa = std.testing.allocator;
    const text = "alpha\nbeta\ngamma\n";
    var index = try LineIndex.init(gpa, text);
    defer index.deinit(gpa);
    const payload = try encodeForTest(gpa, index);
    defer gpa.free(payload);

    try std.testing.expectError(
        error.CorruptPayload,
        LineIndex.decode(gpa, text, payload[0 .. payload.len - 1]),
    );

    const flipped = try gpa.dupe(u8, payload);
    defer gpa.free(flipped);
    flipped[LineIndex.payload_header_len] ^= 0xff;
    try std.testing.expectError(error.CorruptPayload, LineIndex.decode(gpa, text, flipped));

    const versioned = try gpa.dupe(u8, payload);
    defer gpa.free(versioned);
    std.mem.writeInt(u16, versioned[4..6], LineIndex.payload_format_version + 1, .little);
    try std.testing.expectError(error.CorruptPayload, LineIndex.decode(gpa, text, versioned));

    const magicked = try gpa.dupe(u8, payload);
    defer gpa.free(magicked);
    magicked[0] = 'X';
    try std.testing.expectError(error.CorruptPayload, LineIndex.decode(gpa, text, magicked));

    // A payload over different text is rejected: the length and BOM are
    // checked before any entry is trusted.
    try std.testing.expectError(error.CorruptPayload, LineIndex.decode(gpa, "short", payload));
    try std.testing.expectError(
        error.CorruptPayload,
        LineIndex.decode(gpa, "\xEF\xBB\xBFalpha\nbeta\ngamma\n", payload),
    );
}
