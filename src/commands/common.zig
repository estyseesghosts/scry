//! Shared plumbing for the scry verbs: open a source, build its root unit,
//! walk the tree, pick the budget and render diagnostics.
//!
//! Ownership: the composition root creates one arena per command and passes
//! its allocator here and to the verb modules; everything allocated here
//! lives in that arena and is freed once, at exit. A `Source` is the one
//! exception with an explicit lifetime: the command that opened it releases
//! the mapping or stdin buffer with `source.deinit` before the arena goes
//! away.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const address = @import("../Address.zig");
const cli = @import("../cli.zig");
const diagnostics = @import("../diagnostics.zig");
const format = @import("../format.zig");
const sidecar = @import("../index/sidecar.zig");
const Source = @import("../Source.zig");
const Tree = @import("../Tree.zig");
const unit = @import("../Unit.zig");

const Address = address.Address;
const Diagnostic = diagnostics.Diagnostic;
const Unit = unit.Unit;

/// The only failures a verb returns rather than reporting: allocation and
/// writing. Every user-facing failure becomes a diagnostic and exit code 2.
pub const RunError = Allocator.Error || std.Io.Writer.Error;

/// The payload budget when neither `--max-bytes` nor `--max-tokens` is given.
pub const default_budget_bytes: u64 = 8192;

/// Bytes per token for the `--max-tokens` estimate.
pub const bytes_per_token: u64 = 4;

/// Returns the payload budget: `--max-bytes` wins, then `--max-tokens` at
/// four bytes per token, then the default.
pub fn budgetBytes(global: cli.Global) u64 {
    if (global.max_bytes) |bytes| return bytes;
    // The estimate saturates: a huge token count must not overflow.
    if (global.max_tokens) |tokens| return tokens *| bytes_per_token;
    return default_budget_bytes;
}

/// Maps a `--format` tag to the format engine's enum, or null if unknown.
///
/// The parser already rejects unknown tags, so a command only sees null if it
/// was called with unvalidated text.
pub fn formatFromTag(tag: []const u8) ?format.Format {
    return std.meta.stringToEnum(format.Format, tag);
}

/// A source together with its root unit and the format it was read as.
pub const Opened = struct {
    /// The input bytes. The caller must release it with `source.deinit`.
    source: Source,
    /// The whole document, allocated in the command arena.
    root: Unit,
    /// The format used: detected, or forced by `--format`.
    actual_format: format.Format,
    /// The line index over `source.bytes()`, shared with the adapter that
    /// built the root. Arena-owned, so it needs no separate deinit.
    index: Source.LineIndex,
    /// Whether `index` came from the sidecar instead of a scan. Commands do
    /// not branch on it; it keeps the cache observable to tests.
    index_from_cache: bool,
};

/// Failures from opening a source and building its root unit.
pub const OpenError = Allocator.Error || Source.OpenError || format.BuildError;

/// Opens `file` (`"-"` reads stdin) and builds its root unit in `arena`.
///
/// The caller owns the returned source and must call `source.deinit` with the
/// same `arena` and `io`. The root unit, its labels and its children live in
/// `arena`. `global.format` overrides detection.
pub fn open(
    arena: Allocator,
    io: std.Io,
    file: []const u8,
    global: cli.Global,
) OpenError!Opened {
    var source = try Source.open(arena, io, file);
    errdefer source.deinit(arena, io);
    const override = if (global.format) |tag| formatFromTag(tag) else null;
    const actual = override orelse format.detect(source.path(), source.bytes());
    const index = try lineIndex(arena, io, &source, global);
    const root = try format.buildRootWithIndex(arena, &source, actual, index.index);
    return .{
        .source = source,
        .root = root,
        .actual_format = actual,
        .index = index.index,
        .index_from_cache = index.cached,
    };
}

/// A line index and where it came from.
const IndexResult = struct {
    index: Source.LineIndex,
    cached: bool,
};

/// Returns the line index for `source`, reusing the on-disk sidecar when it
/// can.
///
/// The payload is the `Source.LineIndex` encoding only, for now: container
/// child tables, unit spans and the string table join it later behind the
/// same payload version. Best effort by contract: a missing or unwritable
/// cache directory, a stale key, a version mismatch and a corrupt payload all
/// fall back to scanning, silently, and a failed store is ignored too. The
/// returned index borrows `source.bytes()` and its entries live in `arena`.
fn lineIndex(
    arena: Allocator,
    io: std.Io,
    source: *const Source,
    global: cli.Global,
) Allocator.Error!IndexResult {
    if (global.no_cache) return scannedIndex(arena, source);
    const file = source.fileHandle() orelse return scannedIndex(arena, source);
    const stat = file.stat(io) catch return scannedIndex(arena, source);
    const device = deviceId(file) orelse return scannedIndex(arena, source);

    const cache_options: sidecar.Options = .{
        .cache_dir = global.cache_dir,
        .environ = global.environ,
    };
    // Below the minimum the sidecar would never store an entry, so there is
    // nothing to look up either.
    if (stat.size < cache_options.min_size) return scannedIndex(arena, source);

    const cache = sidecar.Sidecar.init(arena, io, cache_options);
    const key = sidecar.makeKey(
        arena,
        io,
        source.path(),
        sidecar.StatInfo.fromFileStat(stat, device),
        sidecar.format_version,
    ) catch return scannedIndex(arena, source);

    if (cache.lookup(key)) |entry| {
        defer entry.deinit(arena);
        if (Source.LineIndex.decode(arena, source.bytes(), entry.payload)) |index| {
            return .{ .index = index, .cached = true };
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A corrupt payload is a miss; the scan below replaces it.
            error.CorruptPayload => {},
        }
    }

    const result = try scannedIndex(arena, source);
    var payload: std.Io.Writer.Allocating = .init(arena);
    result.index.encode(arena, &payload.writer) catch return result;
    cache.store(key, payload.written());
    return result;
}

/// Scans the source and returns the index with `cached` false.
fn scannedIndex(arena: Allocator, source: *const Source) Allocator.Error!IndexResult {
    return .{
        .index = try Source.LineIndex.init(arena, source.bytes()),
        .cached = false,
    };
}

/// Returns the device number of `file`, or null when the platform has no
/// portable way to ask.
///
/// `std.Io.File.Stat` carries no device, so on Linux this calls statx
/// directly. The key only needs a value that is stable for one file, and the
/// major/minor pair packed into a `u64` is.
fn deviceId(file: std.Io.File) ?u64 {
    if (builtin.os.tag != .linux) return null;
    var statx_buffer: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(
        file.handle,
        "",
        std.os.linux.AT.EMPTY_PATH,
        std.os.linux.STATX.BASIC_STATS,
        &statx_buffer,
    );
    if (std.os.linux.errno(rc) != .SUCCESS) return null;
    return (@as(u64, statx_buffer.dev_major) << 32) | statx_buffer.dev_minor;
}

/// Renders the diagnostic for an `open` failure and returns exit code 2.
///
/// `error.OutOfMemory` is propagated: it has no user-facing cause to report.
pub fn reportOpenFailure(
    arena: Allocator,
    io: std.Io,
    file: []const u8,
    err: OpenError,
) RunError!u8 {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnsupportedFormat => return fail(
            io,
            .format,
            try std.fmt.allocPrint(arena, "{s}: format not supported yet", .{file}),
            &.{"outline and slice support text and markdown today"},
        ),
        else => return fail(
            io,
            .file,
            try std.fmt.allocPrint(arena, "{s}: cannot open: {s}", .{ file, @errorName(err) }),
            &.{},
        ),
    }
}

/// Renders `diagnostic` on stderr and returns exit code 2.
///
/// This is the end of the error path: a writer failure propagates and the
/// process exits nonzero anyway.
pub fn renderDiagnostic(io: std.Io, diagnostic: Diagnostic) RunError!u8 {
    var buffer: [2048]u8 = undefined;
    var writer = std.Io.File.stderr().writer(io, &buffer);
    const stderr = &writer.interface;
    try diagnostic.render(stderr);
    try stderr.flush();
    return @backingInt(diagnostics.ExitCode.err);
}

/// Builds a diagnostic of `kind` with `message` and `hints`, renders it and
/// returns exit code 2.
pub fn fail(
    io: std.Io,
    kind: diagnostics.Kind,
    message: []const u8,
    hints: []const []const u8,
) RunError!u8 {
    var diagnostic = Diagnostic.init(kind, message);
    for (hints) |hint| diagnostic = diagnostic.withHint(hint);
    return renderDiagnostic(io, diagnostic);
}

/// Renders the malformed-address diagnostic for `text` and returns exit 2.
pub fn reportMalformedAddress(arena: Allocator, io: std.Io, text: []const u8) RunError!u8 {
    return fail(
        io,
        .address,
        try std.fmt.allocPrint(arena, "{s}: malformed address", .{text}),
        &.{"addresses: L1-20, B0-64, $.key, md:1.2, rec:1, turn:1, sym:name"},
    );
}

/// A resolved address: the unit it named and the span it covers.
///
/// For line and byte addresses `unit` is synthetic: kind `.lines`, the
/// requested address, and no children.
pub const Resolved = struct {
    unit: Unit,
    span: unit.Span,
};

/// Errors from resolving an address: the tree's own failures plus the ones
/// this layer adds for line and byte ranges that fall outside the file.
pub const ResolveError = error{ NotFound, Ambiguous } || unit.ResolveError;

/// Resolves `addr` against `tree`, or against the line index for line and
/// byte addresses.
///
/// `index` must have been built over `content`. On failure, fills
/// `tree_diagnostics` when it is not null, with the deepest address that did
/// resolve and any ambiguous candidates.
pub fn resolve(
    tree: *Tree,
    index: Source.LineIndex,
    content: []const u8,
    addr: Address,
    tree_diagnostics: ?*Tree.Diagnostics,
) ResolveError!Resolved {
    switch (addr) {
        .line => |range| return resolveLines(index, content, range),
        .byte => |range| return resolveBytes(index, content, range),
        else => {
            const resolved = tree.resolve(addr, tree_diagnostics) catch |err| switch (err) {
                // Only line and byte addresses are non-structural, and they
                // never reach the tree, so this is defensive.
                error.NotStructural => return error.NotFound,
                else => |other| return other,
            };
            return .{ .unit = resolved.unit, .span = resolved.span };
        },
    }
}

/// Resolves a 1-based half-open line range to the bytes it covers.
///
/// The range owns the line endings between its lines: it runs from the first
/// line's start to the start of the line after the last, or to EOF. A range
/// outside `1..=count` is `error.NotFound`.
fn resolveLines(
    index: Source.LineIndex,
    content: []const u8,
    range: address.Range,
) ResolveError!Resolved {
    const count = index.count();
    if (count == 0) return error.NotFound;
    if (range.start < 1 or range.start > count) return error.NotFound;
    // The grammar guarantees a non-empty range, so `end - 1` is the last line.
    const last = range.end - 1;
    if (last > count) return error.NotFound;
    const first_span = index.span(@intCast(range.start));
    const end: u64 = if (last < count) index.span(@intCast(last + 1)).start else content.len;
    const span: unit.Span = .{
        .start = first_span.start,
        .end = end,
        .line_start = @intCast(range.start),
        .line_end = @intCast(range.end),
    };
    return .{ .unit = linesUnit(.{ .line = range }, span), .span = span };
}

/// Resolves a half-open byte range, clamped to the file.
///
/// A range that starts past EOF is `error.NotFound`; one that ends past it is
/// clamped, which keeps a printed `B` address resolvable after a file shrinks.
fn resolveBytes(
    index: Source.LineIndex,
    content: []const u8,
    range: address.Range,
) ResolveError!Resolved {
    if (range.start > content.len) return error.NotFound;
    const start: u64 = range.start;
    const end: u64 = @min(range.end, content.len);
    const span: unit.Span = .{
        .start = start,
        .end = end,
        .line_start = index.lineOf(start),
        .line_end = lineExtentEnd(index, start, end),
    };
    return .{ .unit = linesUnit(.{ .byte = .{ .start = start, .end = end } }, span), .span = span };
}

/// Returns the half-open end line of the byte range `[start, end)`.
fn lineExtentEnd(index: Source.LineIndex, start: u64, end: u64) u32 {
    if (end <= start) return index.lineOf(start);
    // The line of the last byte, plus one, is the half-open end.
    return index.lineOf(end - 1) +| 1;
}

/// Builds a childless `.lines` unit for a resolved line or byte range.
fn linesUnit(addr: Address, span: unit.Span) Unit {
    return .{
        .addr = addr,
        .kind = .lines,
        .label = "",
        .span = span,
        .meta = .{},
        .children = .none,
    };
}

/// Renders the diagnostic for a failed `resolve` and returns exit code 2.
///
/// `source` and `actual_format` are the already-open input, used to rebuild
/// the document when the failed resolve consumed a lazy iterator. `verb`
/// names the command in the suggested next command. Sibling, candidate and
/// continuation hints come from `tree_diagnostics`, and the three-hint cap
/// applies with siblings first and the suggested command last.
pub fn reportResolveFailure(
    arena: Allocator,
    io: std.Io,
    source: *const Source,
    actual_format: format.Format,
    file: []const u8,
    text: []const u8,
    verb: []const u8,
    err: ResolveError,
    tree_diagnostics: Tree.Diagnostics,
) RunError!u8 {
    const message = switch (err) {
        error.NotFound => if (tree_diagnostics.deepest) |deepest|
            try std.fmt.allocPrint(
                arena,
                "{s}: no such address at {s}",
                .{ text, try addressText(arena, deepest) },
            )
        else
            try std.fmt.allocPrint(arena, "{s}: no such address", .{text}),
        error.Ambiguous => try std.fmt.allocPrint(arena, "{s}: ambiguous address", .{text}),
        else => try std.fmt.allocPrint(
            arena,
            "{s}: cannot resolve: {s}",
            .{ text, @errorName(err) },
        ),
    };

    var diagnostic = Diagnostic.init(.address, message);
    if (tree_diagnostics.candidates.len > 0) {
        if (try candidatesHint(arena, tree_diagnostics.candidates)) |hint| {
            diagnostic = diagnostic.withHint(hint);
        }
    } else if (tree_diagnostics.deepest) |deepest| {
        if (try siblingsHint(arena, source, actual_format, deepest)) |hint| {
            diagnostic = diagnostic.withHint(hint);
        }
    }
    if (tree_diagnostics.deepest) |deepest| {
        diagnostic = diagnostic.withHint(try std.fmt.allocPrint(
            arena,
            "try: scry {s} {s} '{s}'",
            .{ verb, file, try addressText(arena, deepest) },
        ));
    }
    return renderDiagnostic(io, diagnostic);
}

/// The most children a hint lists before eliding the rest.
const siblings_max = 5;

/// Lists the children of `deepest` as a hint, or null when it has none.
///
/// A failed resolve may have consumed a single-pass lazy child iterator, so
/// the document is rebuilt from `source` in the same arena and `deepest` is
/// resolved again there. If that fails too, the root's children stand in:
/// `deepest` is often the root's non-structural line address. Any failure
/// after this point is silent on purpose, because the address error itself
/// must still render.
fn siblingsHint(
    arena: Allocator,
    source: *const Source,
    actual_format: format.Format,
    deepest: Address,
) RunError!?[]const u8 {
    const root_unit = format.buildRoot(arena, source, actual_format) catch return null;
    var tree = Tree.init(arena, root_unit);
    defer tree.deinit();

    var target = tree.root();
    if (tree.resolve(deepest, null)) |resolved| {
        target = resolved.unit;
    } else |_| {
        // The longest valid prefix is the root itself.
    }

    var holder = target;
    var children = holder.children.iterate();
    var text: std.Io.Writer.Allocating = .init(arena);
    var count: usize = 0;
    while (children.next(arena) catch return null) |child| {
        if (count == siblings_max) {
            try text.writer.writeAll(", ...");
            break;
        }
        if (count != 0) try text.writer.writeAll(", ");
        try child.addr.format(&text.writer);
        const kind = child.meta.type_name orelse @tagName(child.kind);
        if (child.meta.element_count) |elements| {
            try text.writer.print(" ({s}, {d})", .{ kind, elements });
        } else {
            try text.writer.print(" ({s})", .{kind});
        }
        count += 1;
    }
    if (count == 0) return null;
    return @as(?[]const u8, try std.fmt.allocPrint(
        arena,
        "children here: {s}",
        .{text.written()},
    ));
}

/// Lists the ambiguous candidates as a hint, or null when there are none.
fn candidatesHint(
    arena: Allocator,
    candidates: []const Address,
) RunError!?[]const u8 {
    if (candidates.len == 0) return null;
    var text: std.Io.Writer.Allocating = .init(arena);
    for (candidates, 0..) |candidate, index| {
        if (index == 5) {
            try text.writer.writeAll(", ...");
            break;
        }
        if (index != 0) try text.writer.writeAll(", ");
        try candidate.format(&text.writer);
    }
    return @as(?[]const u8, try std.fmt.allocPrint(
        arena,
        "candidates: {s}",
        .{text.written()},
    ));
}

/// Formats `addr` into arena-owned text.
pub fn addressText(arena: Allocator, addr: Address) RunError![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    try addr.format(&text.writer);
    return text.toOwnedSlice();
}

/// Formats the exact command that fetches `addr` from `file`.
pub fn nextCommand(
    arena: Allocator,
    file: []const u8,
    addr: Address,
) RunError![]const u8 {
    const text = try addressText(arena, addr);
    return std.fmt.allocPrint(arena, "scry slice {s} '{s}'", .{ file, text });
}

test "budget prefers max bytes, then tokens, then the default" {
    try std.testing.expectEqual(default_budget_bytes, budgetBytes(.{}));
    try std.testing.expectEqual(
        @as(u64, 400),
        budgetBytes(.{ .max_tokens = 100 }),
    );
    try std.testing.expectEqual(
        @as(u64, 300),
        budgetBytes(.{ .max_bytes = 300, .max_tokens = 100 }),
    );
    try std.testing.expectEqual(
        std.math.maxInt(u64),
        budgetBytes(.{ .max_tokens = std.math.maxInt(u64) }),
    );
}

test "nextCommand quotes the canonical address" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const addr = try address.parse("L12+8");
    try std.testing.expectEqualStrings(
        "scry slice notes.txt 'L12-20'",
        try nextCommand(arena, "notes.txt", addr),
    );
}

/// Returns a source over an arena-owned copy of `content` for a test.
fn testSource(arena: Allocator, path: []const u8, content: []const u8) !Source {
    return .{
        .path_name = path,
        .bom_len = 0,
        .storage = .{ .owned = try arena.dupe(u8, content) },
    };
}

test "a failed JSONL resolve still lists the deepest unit's children" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const content =
        \\{"a": 1}
        \\{"b": 2}
        \\{"c": [1, 2, 3]}
        \\
    ;
    const source = try testSource(arena, "lines.jsonl", content);
    const root = try format.buildRoot(arena, &source, .jsonl);
    var tree = Tree.init(arena, root);
    defer tree.deinit();

    var tree_diagnostics: Tree.Diagnostics = .{};
    try std.testing.expectError(
        error.NotFound,
        tree.resolve(try address.parse("$[2].nope"), &tree_diagnostics),
    );
    // The failed resolve consumed the lazy root iterator, which is exactly
    // why the hint must rebuild the document.
    const deepest = tree_diagnostics.deepest.?;
    const hint = (try siblingsHint(arena, &source, .jsonl, deepest)).?;
    try std.testing.expect(std.mem.startsWith(u8, hint, "children here: "));
    try std.testing.expect(std.mem.indexOf(u8, hint, "$[2].c (array)") != null);
}

test "a second open reuses the sidecar and a corrupt payload falls back" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // deviceId needs statx

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // At the sidecar's minimum size, with a newline every 5 bytes.
    const content = try gpa.alloc(u8, 4 * 1024 * 1024);
    defer gpa.free(content);
    for (content, 0..) |*byte, i| byte.* = if (i % 5 == 4) 0x0a else 'x';
    try tmp.dir.writeFile(io, .{ .sub_path = "big.txt", .data = content });
    const expected_lines: u32 = @intCast(std.mem.count(u8, content, &[_]u8{0x0a}) + 1);

    const base = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(base);
    const file_path = try std.fs.path.join(gpa, &.{ base, "big.txt" });
    defer gpa.free(file_path);
    const cache_dir = try std.fs.path.join(gpa, &.{ base, "cache" });
    defer gpa.free(cache_dir);
    const global: cli.Global = .{ .cache_dir = cache_dir };

    // First open: a miss, so the index is scanned and the payload stored.
    {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var opened = try open(arena, io, file_path, global);
        defer opened.source.deinit(arena, io);
        try std.testing.expectEqual(expected_lines, opened.index.count());
        try std.testing.expect(!opened.index_from_cache);
    }

    var entry_name: [64]u8 = undefined;
    var entry_name_len: usize = 0;
    {
        var cache = try tmp.dir.openDir(io, "cache", .{ .iterate = true });
        defer cache.close(io);
        var iterator = cache.iterate();
        var count: usize = 0;
        while (try iterator.next(io)) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".scry")) continue;
            count += 1;
            entry_name_len = entry.name.len;
            @memcpy(entry_name[0..entry_name_len], entry.name);
        }
        try std.testing.expectEqual(@as(usize, 1), count);
    }
    const name = entry_name[0..entry_name_len];

    // Second open: the entry is there, so the index comes from the cache.
    {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var opened = try open(arena, io, file_path, global);
        defer opened.source.deinit(arena, io);
        try std.testing.expectEqual(expected_lines, opened.index.count());
        try std.testing.expect(opened.index_from_cache);
    }

    // Corrupt the payload body: the next open falls back to scanning
    // instead of failing, and repairs the entry on its way out.
    {
        var cache = try tmp.dir.openDir(io, "cache", .{});
        defer cache.close(io);
        const data = try cache.readFileAlloc(io, name, gpa, .unlimited);
        defer gpa.free(data);
        data[data.len - 1] ^= 0xff;
        try cache.writeFile(io, .{ .sub_path = name, .data = data });
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var opened = try open(arena, io, file_path, global);
        defer opened.source.deinit(arena, io);
        try std.testing.expectEqual(expected_lines, opened.index.count());
        try std.testing.expect(!opened.index_from_cache);
    }

    // --no-cache never consults the sidecar.
    {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var opened = try open(arena, io, file_path, .{
            .cache_dir = cache_dir,
            .no_cache = true,
        });
        defer opened.source.deinit(arena, io);
        try std.testing.expectEqual(expected_lines, opened.index.count());
        try std.testing.expect(!opened.index_from_cache);
    }
}

test "a failed markdown heading resolve lists the top-level headings" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source = try testSource(arena, "nested.md", "# One\n## Sub\n# Two\n");
    const root = try format.buildRoot(arena, &source, .markdown);
    var tree = Tree.init(arena, root);
    defer tree.deinit();

    var tree_diagnostics: Tree.Diagnostics = .{};
    try std.testing.expectError(
        error.NotFound,
        tree.resolve(try address.parse("md:9"), &tree_diagnostics),
    );
    // The deepest address is the root's line address, not a heading, so the
    // hint falls back to the root's children.
    const hint = (try siblingsHint(arena, &source, .markdown, tree_diagnostics.deepest.?)).?;
    try std.testing.expect(std.mem.indexOf(u8, hint, "md:1") != null);
    try std.testing.expect(std.mem.indexOf(u8, hint, "md:2") != null);
}
