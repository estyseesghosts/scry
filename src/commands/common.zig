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
const Allocator = std.mem.Allocator;

const address = @import("../Address.zig");
const cli = @import("../cli.zig");
const diagnostics = @import("../diagnostics.zig");
const format = @import("../format.zig");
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
    const root = try format.buildRoot(arena, &source, actual);
    return .{ .source = source, .root = root, .actual_format = actual };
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
/// `verb` names the command in the suggested next command. Sibling and
/// candidate hints come from `tree_diagnostics`, and are only as complete as
/// the tree made them.
pub fn reportResolveFailure(
    arena: Allocator,
    io: std.Io,
    tree: *Tree,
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
        if (try siblingsHint(arena, tree, deepest)) |hint| {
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

/// Lists the children of `deepest` as a hint, or null when it has none.
///
/// Best effort: resolving again can fail on a spent lazy iterator, in which
/// case the hint is simply dropped.
fn siblingsHint(arena: Allocator, tree: *Tree, deepest: Address) RunError!?[]const u8 {
    const resolved = tree.resolve(deepest, null) catch return null;
    var holder = resolved.unit;
    var children = holder.children.iterate();
    var text: std.Io.Writer.Allocating = .init(arena);
    var count: usize = 0;
    while (children.next(arena) catch return null) |child| {
        if (count == 5) {
            try text.writer.writeAll(", ...");
            break;
        }
        if (count != 0) try text.writer.writeAll(", ");
        try child.addr.format(&text.writer);
        try text.writer.print(" ({s})", .{@tagName(child.kind)});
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
