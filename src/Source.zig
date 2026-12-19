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
