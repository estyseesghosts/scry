//! `scry slice`: one unit of a file by address, printed as bytes.
//!
//! The default output escapes control bytes and invalid UTF-8 so the payload
//! stays printable; `--raw` is the exact-bytes escape hatch. The budget is
//! applied on whole lines: a line is never split, and the footer names the
//! exact command that fetches the remainder.

const std = @import("std");
const Allocator = std.mem.Allocator;

const address = @import("../Address.zig");
const cli = @import("../cli.zig");
const binary = @import("../formats/binary.zig");
const output = @import("../output.zig");
const Source = @import("../Source.zig");
const Tree = @import("../Tree.zig");
const unit = @import("../Unit.zig");
const common = @import("common.zig");

const Address = address.Address;
const Unit = unit.Unit;

/// Runs `scry slice` and returns its exit code.
///
/// One arena per command, as in `outline`.
pub fn run(arena: Allocator, io: std.Io, command: cli.Slice) common.RunError!u8 {
    var opened = common.open(arena, io, command.file, command.global) catch |err| {
        return common.reportOpenFailure(arena, io, command.file, err);
    };
    defer opened.source.deinit(arena, io);

    const index = opened.index;
    var tree = Tree.init(arena, opened.root);
    defer tree.deinit();

    const addr = address.parse(command.addr) catch {
        return common.reportMalformedAddress(arena, io, command.addr);
    };
    var tree_diagnostics: Tree.Diagnostics = .{};
    const resolved = common.resolve(
        &tree,
        index,
        opened.source.bytes(),
        addr,
        &tree_diagnostics,
    ) catch |err| {
        return common.reportResolveFailure(
            arena,
            io,
            &opened.source,
            opened.actual_format,
            command.file,
            command.addr,
            "slice",
            err,
            tree_diagnostics,
        );
    };

    const content = opened.source.bytes();
    const span = clampSpan(resolved.span, content.len);
    // Binary payloads are not text: a byte span prints as a hexdump. The
    // escaping path would turn every non-printable byte into four characters
    // and hide the column structure a hexdump keeps.
    const binary_view = opened.actual_format == .binary and isByteAddress(resolved.unit.addr);

    // Raw output is the exact span: no escaping, no truncation, no footer.
    // It exists to get the real bytes out, so a budget cut would silently
    // lie about what the address covers.
    if (command.raw and !command.global.json) return writeExact(io, content[span.start..span.end]);

    const budget_bytes = common.budgetBytes(command.global);
    const plan = plannedCut(index, content, span, budget_bytes, command.raw);
    const cut = plan.end;
    const printed = content[span.start..cut];
    const truncated = cut < span.end;
    const remainder: ?Address = if (!truncated)
        null
    else if (plan.mid_atom)
        // A byte range names the exact remainder of a cut atom, so the
        // continuation round-trips without reprinting what was shown.
        .{ .byte = .{ .start = cut, .end = span.end } }
    else
        remainderAddress(index, span, resolved.unit.addr, cut);

    if (command.global.json) {
        const next: ?output.Next = if (remainder) |next_addr| .{
            .addr = next_addr,
            .command = try common.nextCommand(arena, command.file, next_addr),
        } else null;
        var units = [_]Unit{resolved.unit};
        const envelope: output.Envelope = .{
            .path = command.file,
            .format = @tagName(opened.actual_format),
            .file_bytes = content.len,
            .file_lines = index.count(),
            .units = &units,
            .shown_bytes = printed.len,
            .total_units = 1,
            .content = if (command.raw)
                printed
            else if (binary_view)
                try hexdumpText(arena, &opened.source, span.start, cut)
            else
                try escaped(arena, printed),
            .next = next,
            .truncated = truncated,
        };
        var buffer: [8192]u8 = undefined;
        var writer = std.Io.File.stdout().writer(io, &buffer);
        const stdout = &writer.interface;
        try output.renderJson(envelope, stdout);
        try stdout.flush();
        return 0;
    }

    var buffer: [8192]u8 = undefined;
    var writer = std.Io.File.stdout().writer(io, &buffer);
    const stdout = &writer.interface;
    try writePayload(stdout, &opened.source, binary_view, span, cut);
    if (remainder) |next_addr| {
        // A hexdump already ends each line with a newline.
        if (printed.len > 0 and !binary_view) try stdout.writeByte('\n');
        const command_text = try common.nextCommand(arena, command.file, next_addr);
        try writeMarker(stdout, span, cut, plan.mid_atom, command_text);
    }
    try stdout.flush();
    return 0;
}

/// Returns whether `addr` is a byte range.
fn isByteAddress(addr: Address) bool {
    return switch (addr) {
        .byte => true,
        else => false,
    };
}

/// Writes the payload `[span.start, cut)` in its display form: a hexdump for
/// a binary byte span, escaped text otherwise.
fn writePayload(
    writer: *std.Io.Writer,
    source: *const Source,
    binary_view: bool,
    span: unit.Span,
    cut: u64,
) std.Io.Writer.Error!void {
    if (binary_view) {
        try binary.hexdump(writer, source, .{ .start = span.start, .end = cut });
    } else {
        try Source.writeEscaped(writer, source.bytes()[span.start..cut]);
    }
}

/// Returns the hexdump of `[start, end)` as arena-owned text, for the JSON
/// envelope's content field.
fn hexdumpText(
    arena: Allocator,
    source: *const Source,
    start: u64,
    end: u64,
) common.RunError![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    try binary.hexdump(&text.writer, source, .{ .start = start, .end = end });
    return text.toOwnedSlice();
}

/// Writes `bytes` unchanged and returns success.
fn writeExact(io: std.Io, bytes: []const u8) common.RunError!u8 {
    var buffer: [8192]u8 = undefined;
    var writer = std.Io.File.stdout().writer(io, &buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
    return 0;
}

/// Clamps `span` into `[0, length]`, keeping its line numbers.
///
/// Adapters already produce spans inside the file; this is the last line of
/// defense so a bad span can never make a slice panic.
fn clampSpan(span: unit.Span, length: u64) unit.Span {
    const start = @min(span.start, length);
    const end = @min(@max(span.end, start), length);
    return .{
        .start = start,
        .end = end,
        .line_start = span.line_start,
        .line_end = span.line_end,
    };
}

/// Where a slice's payload ends and whether the cut landed inside one atom.
const Cut = struct {
    /// Exclusive end of the printed bytes.
    end: u64,
    /// Whether `end` falls inside the first line rather than on a boundary.
    mid_atom: bool,
};

/// Returns the cut for `span` under `budget_bytes`.
///
/// `raw` keeps the whole span: the escape hatch exists to get exact bytes.
/// Otherwise whole lines are kept while they fit. When the first atom alone
/// exceeds the budget it is cut at exactly `budget_bytes`, the documented
/// exception that keeps one atom visible instead of printing nothing.
fn plannedCut(
    index: Source.LineIndex,
    content: []const u8,
    span: unit.Span,
    budget_bytes: u64,
    raw: bool,
) Cut {
    if (raw or span.end - span.start <= budget_bytes) {
        return .{ .end = span.end, .mid_atom = false };
    }
    const cut = fitToLines(index, content, span, budget_bytes);
    if (cut != span.start) return .{ .end = cut, .mid_atom = false };
    const atom_end = firstAtomEnd(index, content, span);
    if (atom_end - span.start <= budget_bytes) {
        return .{ .end = atom_end, .mid_atom = false };
    }
    return .{ .end = span.start + budget_bytes, .mid_atom = true };
}

/// Writes the truncation marker: what is left and the command that fetches
/// it. A cut inside one atom also names the atom's total size.
fn writeMarker(
    writer: *std.Io.Writer,
    span: unit.Span,
    cut: u64,
    mid_atom: bool,
    command_text: []const u8,
) std.Io.Writer.Error!void {
    if (mid_atom) {
        try writer.print("# truncated {d} bytes of {d} . next: {s}\n", .{
            span.end - cut,
            span.end - span.start,
            command_text,
        });
    } else {
        try writer.print("# truncated {d} bytes . next: {s}\n", .{
            span.end - cut,
            command_text,
        });
    }
}

/// Returns the end of the last whole line that fits in `budget_bytes` from
/// `span.start`, or `span.start` when not even one line fits.
///
/// A line owns its ending, so the cut lands on the next line's start. The
/// first line may start mid-line when the address does; it is still treated
/// as one atom and never split.
fn fitToLines(
    index: Source.LineIndex,
    content: []const u8,
    span: unit.Span,
    budget_bytes: u64,
) u64 {
    if (span.end - span.start <= budget_bytes) return span.end;
    const count = index.count();
    var cut = span.start;
    var line = index.lineOf(span.start);
    while (line <= count) : (line += 1) {
        const line_span = index.span(line);
        if (line_span.start >= span.end) break;
        const line_end = if (line < count) index.span(line + 1).start else content.len;
        const end = @min(line_end, span.end);
        if (end <= cut) continue;
        if (end - span.start > budget_bytes) break;
        cut = end;
        if (cut >= span.end) break;
    }
    return cut;
}

test "a single long atom is cut at the budget with a byte continuation" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const content = try arena.alloc(u8, 10 * 1024);
    @memset(content, 'x');
    const index = try Source.LineIndex.init(arena, content);
    const span: unit.Span = .{
        .start = 0,
        .end = @intCast(content.len),
        .line_start = 1,
        .line_end = 1,
    };

    const plan = plannedCut(index, content, span, 8 * 1024, false);
    try std.testing.expectEqual(@as(u64, 8 * 1024), plan.end);
    try std.testing.expect(plan.mid_atom);

    const next: Address = .{ .byte = .{ .start = plan.end, .end = span.end } };
    var text: std.Io.Writer.Allocating = .init(arena);
    try next.format(&text.writer);
    try std.testing.expectEqualStrings("B8192-10240", text.written());

    var marker: std.Io.Writer.Allocating = .init(arena);
    try writeMarker(
        &marker.writer,
        span,
        plan.end,
        plan.mid_atom,
        "scry slice f 'B8192-10240'",
    );
    try std.testing.expectEqualStrings(
        "# truncated 2048 bytes of 10240 . next: scry slice f 'B8192-10240'\n",
        marker.written(),
    );
}

test "a multi-line span still cuts at a line boundary" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const content = "aaaa\nbbbb\ncccc\n";
    const index = try Source.LineIndex.init(arena, content);
    const span: unit.Span = .{
        .start = 0,
        .end = content.len,
        .line_start = 1,
        .line_end = 4,
    };

    const plan = plannedCut(index, content, span, 6, false);
    try std.testing.expectEqual(@as(u64, 5), plan.end);
    try std.testing.expect(!plan.mid_atom);
}

test "raw keeps the whole span" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const content = try arena.alloc(u8, 10 * 1024);
    @memset(content, 'x');
    const index = try Source.LineIndex.init(arena, content);
    const span: unit.Span = .{
        .start = 0,
        .end = @intCast(content.len),
        .line_start = 1,
        .line_end = 1,
    };

    const plan = plannedCut(index, content, span, 8 * 1024, true);
    try std.testing.expectEqual(span.end, plan.end);
    try std.testing.expect(!plan.mid_atom);
}

test "a binary byte span prints as a hexdump" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src: Source = .{
        .path_name = "image.png",
        .bom_len = 0,
        .storage = .{ .owned = try arena.dupe(u8, "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR") },
    };
    const span: unit.Span = .{ .start = 0, .end = 16, .line_start = 1, .line_end = 2 };

    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writePayload(&writer, &src, true, span, span.end);
    try std.testing.expectEqualStrings(
        "00000000  89 50 4e 47 0d 0a 1a 0a  00 00 00 0d 49 48 44 52  |.PNG........IHDR|\n",
        writer.buffered(),
    );

    // The same bytes as text stay escaped, not dumped.
    writer = .fixed(&buffer);
    try writePayload(&writer, &src, false, span, 5);
    try std.testing.expectEqualStrings("\\x89PNG\\x0d", writer.buffered());
}

/// Returns the end of the first atom, one whole line, capped at `span.end`.
fn firstAtomEnd(index: Source.LineIndex, content: []const u8, span: unit.Span) u64 {
    const line = index.lineOf(span.start);
    const line_end = if (line < index.count()) index.span(line + 1).start else content.len;
    return @min(line_end, span.end);
}

/// Returns an address that resolves to the unprinted remainder `[cut, span.end)`.
///
/// A line address stays a line range, a byte address stays a byte range, and
/// every structural address becomes the line range covering the remainder,
/// which is valid on any file.
fn remainderAddress(
    index: Source.LineIndex,
    span: unit.Span,
    original: Address,
    cut: u64,
) Address {
    switch (original) {
        .byte => return .{ .byte = .{ .start = cut, .end = span.end } },
        else => {},
    }
    const start = index.lineOf(cut);
    // `span.end` is exclusive and `cut < span.end`, so the last byte is in
    // `span.end - 1` and the half-open end is one past its line.
    const end = index.lineOf(span.end - 1) +| 1;
    return .{ .line = .{ .start = start, .end = end } };
}

/// Returns `bytes` escaped for display, arena-owned.
fn escaped(arena: Allocator, bytes: []const u8) common.RunError![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    try Source.writeEscaped(&text.writer, bytes);
    return text.toOwnedSlice();
}
