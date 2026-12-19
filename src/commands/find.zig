//! `scry find`: search a file and group matches by the unit containing them.
//!
//! Two engines share one loop: `search/literal.zig` for `--literal`, a
//! byte-oriented non-overlapping scan, and `search/regex.zig` for PCRE2
//! otherwise. `--ignore-case` is passed to whichever engine runs. PCRE2 runs
//! without `PCRE2_MULTILINE`, so `^` and `$` anchor at the subject's ends
//! rather than at every line break; a pattern that wants per-line anchors
//! writes `(?m)` itself.
//!
//! With `--addr` only the resolved span is searched. The literal engine gets
//! exactly that window. The regex engine keeps the file as its subject so that
//! every reported offset is a file offset: matching starts at the span's first
//! byte and the subject ends at the span's last byte.
//!
//! Attribution is one merged pass. Matches arrive in ascending byte order and
//! the tree's pre-order iterator yields units with nondecreasing starts, so a
//! single walk kept in step with the match list finds the deepest unit
//! containing each match; lazy children are resolved once.
//!
//! `--rollup` defaults to `auto`: one line per match until the ungrouped text
//! would pass `--max-matches` or `--max-bytes`, then one block per attributed
//! unit. `--max-matches` defaults to `default_max_matches`. The text footer
//! appears only when something was omitted, because a clean `find` is meant to
//! stay greppable as-is. JSON output is always grouped: one envelope unit per
//! attributed unit, with the match count in `element_count`, because the
//! envelope has no place for per-match snippet text.

const std = @import("std");
const Allocator = std.mem.Allocator;

const address = @import("../Address.zig");
const cli = @import("../cli.zig");
const diagnostics = @import("../diagnostics.zig");
const literal = @import("../search/literal.zig");
const output = @import("../output.zig");
const regex = @import("../search/regex.zig");
const Source = @import("../Source.zig");
const Tree = @import("../Tree.zig");
const unit = @import("../Unit.zig");
const common = @import("common.zig");

const Address = address.Address;
const Unit = unit.Unit;

/// Matches kept when `--max-matches` is not given.
const default_max_matches: u64 = 1000;

/// Runs `scry find` and returns its exit code.
///
/// Zero with at least one match, one when the search ran cleanly and matched
/// nothing, two on every error (rendered as a diagnostic by the caller path).
/// One arena per command, as in `outline`.
pub fn run(arena: Allocator, io: std.Io, command: cli.Find) common.RunError!u8 {
    var opened = common.open(arena, io, command.file, command.global) catch |err| {
        return common.reportOpenFailure(arena, io, command.file, err);
    };
    defer opened.source.deinit(arena, io);

    const content = opened.source.bytes();
    const index = try Source.LineIndex.init(arena, content);
    var tree = Tree.init(arena, opened.root);
    defer tree.deinit();

    var search_start: u64 = 0;
    var search_end: u64 = content.len;
    if (command.addr) |text| {
        const addr = address.parse(text) catch {
            return common.reportMalformedAddress(arena, io, text);
        };
        var tree_diagnostics: Tree.Diagnostics = .{};
        const resolved = common.resolve(
            &tree,
            index,
            content,
            addr,
            &tree_diagnostics,
        ) catch |err| {
            return common.reportResolveFailure(
                arena,
                io,
                &tree,
                command.file,
                text,
                "find",
                err,
                tree_diagnostics,
            );
        };
        // `resolve` already keeps the span inside the file; clamp once more so
        // a broken adapter can never make the slice below panic.
        search_start = @min(resolved.span.start, content.len);
        search_end = @min(@max(resolved.span.end, search_start), content.len);
    }

    var stream: MatchStream = undefined;
    if (command.literal) {
        // The window is exact for a byte scan: a match cannot straddle it.
        stream = .{ .engine = .{ .literal = .{
            .iterator = literal.find(
                content[@intCast(search_start)..@intCast(search_end)],
                command.pattern,
                .{ .ignore_case = command.ignore_case },
            ),
            .base = search_start,
        } } };
    } else {
        var regex_diagnostics: regex.Diagnostics = .{};
        const compiled = regex.Regex.init(
            arena,
            command.pattern,
            .{ .ignore_case = command.ignore_case },
            &regex_diagnostics,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidPattern => return reportRegexFailure(
                io,
                command.pattern,
                regex_diagnostics,
            ),
        };
        stream = .{ .engine = .{ .regex = .{
            .compiled = compiled,
            .subject = content[0..@intCast(search_end)],
            .start = @intCast(search_start),
            .done = false,
        } } };
    }
    defer stream.deinit();

    var attributor: Attributor = .{
        .arena = arena,
        .root = opened.root,
        .walk = tree.iterator(),
    };
    defer attributor.deinit();

    const budget_bytes = common.budgetBytes(command.global);
    const collected = if (search_start < search_end) blk: {
        break :blk collect(
            arena,
            .{
                .index = index,
                .content = content,
                .budget_bytes = budget_bytes,
                .max_matches = command.max_matches orelse default_max_matches,
                .context = command.context orelse 0,
            },
            &stream,
            &attributor,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return common.fail(
                io,
                .format,
                try std.fmt.allocPrint(
                    arena,
                    "{s}: cannot walk the structure: {s}",
                    .{ command.file, @errorName(err) },
                ),
                &.{},
            ),
        };
    } else Collected.empty;

    if (stream.failure) |err| {
        return common.fail(
            io,
            .regex,
            try std.fmt.allocPrint(arena, "regex match failed: {s}", .{@errorName(err)}),
            &.{},
        );
    }

    const doc: Document = .{
        .file = command.file,
        .format = @tagName(opened.actual_format),
        .bytes = content,
        .index = index,
    };
    // `auto` rolls up exactly when ungrouped output would have exceeded a
    // limit, which is the same fact as `collected.truncated`.
    const rollup = switch (command.rollup) {
        .never => false,
        .always => true,
        .auto => collected.truncated,
    };
    const groups = try groupMatches(arena, collected.matches);

    var buffer: [8192]u8 = undefined;
    var writer = std.Io.File.stdout().writer(io, &buffer);
    const stdout = &writer.interface;
    if (command.global.json) {
        _ = try writeJson(
            stdout,
            arena,
            doc,
            groups,
            budget_bytes,
            collected.truncated,
            collected.next,
        );
    } else if (rollup) {
        _ = try writeRollup(
            stdout,
            arena,
            doc,
            groups,
            budget_bytes,
            collected.truncated,
            collected.next,
        );
    } else {
        try writeMatches(
            stdout,
            arena,
            doc,
            collected.matches,
            collected.truncated,
            collected.next,
        );
    }
    try stdout.flush();

    return if (collected.matched_any)
        @backingInt(diagnostics.ExitCode.success)
    else
        @backingInt(diagnostics.ExitCode.no_matches);
}

/// The parts of an opened document the renderers share.
const Document = struct {
    file: []const u8,
    format: []const u8,
    bytes: []const u8,
    index: Source.LineIndex,
};

/// One match, with the unit it was attributed to and its rendered text.
const Found = struct {
    /// 1-based line of the match start.
    line: u32,
    /// Deepest unit whose span contains the match start.
    attributed: Unit,
    /// Canonical address of `attributed`, arena-owned.
    addr_text: []const u8,
    /// The match line plus any new context lines, already escaped.
    rendered: []const u8,
};

/// What one merged search pass produced.
const Collected = struct {
    matches: []const Found,
    truncated: bool,
    next: ?Address,
    matched_any: bool,

    const empty: Collected = .{
        .matches = &.{},
        .truncated = false,
        .next = null,
        .matched_any = false,
    };
};

/// Immutable settings for one search pass.
const Search = struct {
    index: Source.LineIndex,
    content: []const u8,
    budget_bytes: u64,
    max_matches: u64,
    context: u32,
};

/// Walks matches and the tree together, keeping matches that fit the budget.
///
/// The first match is always kept, as the budget contract requires at least
/// one atom, and its context is still cut at the budget. Every later match is
/// kept only when its whole rendered block fits what is left.
fn collect(
    arena: Allocator,
    search: Search,
    stream: *MatchStream,
    attributor: *Attributor,
) !Collected {
    var matches: std.ArrayList(Found) = .empty;
    var shown_bytes: u64 = 0;
    var last_printed: u32 = 0;
    var truncated = false;
    var next: ?Address = null;
    var matched_any = false;

    while (true) {
        const maybe = try stream.next();
        const found = maybe orelse break;
        matched_any = true;
        const line = search.index.lineOf(found.start);
        if (matches.items.len >= search.max_matches) {
            truncated = true;
            next = lineAddress(line);
            break;
        }

        const attributed = try attributor.unitAt(found.start);
        const addr_text = try common.addressText(arena, attributed.addr);
        const remaining = search.budget_bytes -| shown_bytes;
        const rendered = try renderOne(
            arena,
            search.index,
            search.content,
            line,
            addr_text,
            search.context,
            last_printed,
            remaining,
        );
        if (matches.items.len != 0 and rendered.text.len > remaining) {
            truncated = true;
            next = lineAddress(line);
            break;
        }
        try matches.append(arena, .{
            .line = line,
            .attributed = attributed,
            .addr_text = addr_text,
            .rendered = rendered.text,
        });
        shown_bytes += rendered.text.len;
        last_printed = rendered.lines_through;
    }

    return .{
        .matches = try matches.toOwnedSlice(arena),
        .truncated = truncated,
        .next = next,
        .matched_any = matched_any,
    };
}

/// A rendered match block and the last line it printed.
const Rendered = struct {
    text: []const u8,
    lines_through: u32,
};

/// Renders one match line with its surrounding context.
///
/// Lines already printed by an earlier match are skipped, except the match
/// line itself, which is always printed so every match is visible. Context is
/// added only while the block is under `limit` bytes; the match line is never
/// cut. The returned text is allocated in `arena`.
fn renderOne(
    arena: Allocator,
    index: Source.LineIndex,
    content: []const u8,
    match_line: u32,
    addr_text: []const u8,
    context: u32,
    last_printed: u32,
    limit: u64,
) common.RunError!Rendered {
    const count = index.count();
    const first_line: u64 = if (match_line > context)
        @as(u64, match_line) - context
    else
        1;
    const last_line: u64 = @min(@as(u64, match_line) + context, @as(u64, count));

    var out: std.Io.Writer.Allocating = .init(arena);
    var printed: u32 = last_printed;

    var before: u64 = @max(first_line, @as(u64, last_printed) + 1);
    while (before < match_line) : (before += 1) {
        if (out.written().len >= limit) break;
        try writeContextLine(
            &out.writer,
            @intCast(before),
            lineText(index, content, @intCast(before)),
        );
        printed = @intCast(before);
    }

    try writeMatchLine(&out.writer, addr_text, match_line, lineText(index, content, match_line));
    printed = @max(printed, match_line);

    var after: u64 = @as(u64, match_line) + 1;
    while (after <= last_line) : (after += 1) {
        if (after <= last_printed) continue;
        if (out.written().len >= limit) break;
        try writeContextLine(
            &out.writer,
            @intCast(after),
            lineText(index, content, @intCast(after)),
        );
        printed = @intCast(after);
    }

    return .{ .text = out.written(), .lines_through = printed };
}

/// Writes `ADDR L<line>: <text>` for a match.
fn writeMatchLine(
    writer: *std.Io.Writer,
    addr_text: []const u8,
    line: u32,
    text: []const u8,
) std.Io.Writer.Error!void {
    try writer.print("{s} L{d}: ", .{ addr_text, line });
    try Source.writeEscaped(writer, text);
    try writer.writeByte('\n');
}

/// Writes an indented context line, `  L<line>: <text>`.
fn writeContextLine(
    writer: *std.Io.Writer,
    line: u32,
    text: []const u8,
) std.Io.Writer.Error!void {
    try writer.print("  L{d}: ", .{line});
    try Source.writeEscaped(writer, text);
    try writer.writeByte('\n');
}

/// Returns the bytes of 1-based `line` without its line ending.
fn lineText(index: Source.LineIndex, content: []const u8, line: u32) []const u8 {
    const span = index.span(line);
    return content[span.start..span.end];
}

/// Returns a one-line address covering `line`.
fn lineAddress(line: u32) Address {
    return .{ .line = .{ .start = line, .end = @as(u64, line) + 1 } };
}

/// One attributed unit and the matches that landed in it.
const Group = struct {
    addr_text: []const u8,
    unit: Unit,
    count: u64,
    first_line: u32,
};

/// Groups matches by their attributed unit, in first-match order.
///
/// The scan is linear in the group count per match, which the match cap keeps
/// small (1000 groups by default); a hash map would not pay for itself here.
fn groupMatches(arena: Allocator, matches: []const Found) Allocator.Error![]const Group {
    var groups: std.ArrayList(Group) = .empty;
    for (matches) |item| {
        var merged = false;
        for (groups.items) |*group| {
            if (std.mem.eql(u8, group.addr_text, item.addr_text)) {
                group.count += 1;
                merged = true;
                break;
            }
        }
        if (merged) continue;
        try groups.append(arena, .{
            .addr_text = item.addr_text,
            .unit = item.attributed,
            .count = 1,
            .first_line = item.line,
        });
    }
    return groups.toOwnedSlice(arena);
}

/// Turns a group into an envelope unit: the unit itself, with the match count
/// in `element_count` and no children to resolve again.
fn groupUnit(group: Group) Unit {
    var item = group.unit;
    item.meta.element_count = group.count;
    item.children = .none;
    return item;
}

/// Returns the noun for a match count.
fn matchNoun(count: u64) []const u8 {
    return if (count == 1) "match" else "matches";
}

/// Writes one line per match, then the truncation footer.
fn writeMatches(
    stdout: *std.Io.Writer,
    arena: Allocator,
    doc: Document,
    matches: []const Found,
    truncated: bool,
    next: ?Address,
) common.RunError!void {
    for (matches) |item| try stdout.writeAll(item.rendered);
    try writeFooter(stdout, arena, doc.file, truncated, next);
}

/// Writes the grouped text form: `ADDR (n matches)` and one snippet line per
/// group, stopping when the next group would pass the budget.
fn writeRollup(
    stdout: *std.Io.Writer,
    arena: Allocator,
    doc: Document,
    groups: []const Group,
    budget_bytes: u64,
    truncated_in: bool,
    next_in: ?Address,
) common.RunError!Summary {
    var shown: u64 = 0;
    var truncated = truncated_in;
    var next = next_in;

    for (groups, 0..) |group, position| {
        var block: std.Io.Writer.Allocating = .init(arena);
        try block.writer.print("{s} ({d} {s})\n", .{
            group.addr_text,
            group.count,
            matchNoun(group.count),
        });
        try writeContextLine(
            &block.writer,
            group.first_line,
            lineText(doc.index, doc.bytes, group.first_line),
        );
        const text = block.written();
        if (position != 0 and shown + text.len > budget_bytes) {
            truncated = true;
            if (next == null) next = lineAddress(group.first_line);
            break;
        }
        try stdout.writeAll(text);
        shown += text.len;
    }
    try writeFooter(stdout, arena, doc.file, truncated, next);
    return .{ .shown_bytes = shown, .truncated = truncated, .next = next };
}

/// Writes the JSON envelope: one unit per attributed unit, with the match
/// count in `element_count`, and `next` when groups were omitted.
fn writeJson(
    stdout: *std.Io.Writer,
    arena: Allocator,
    doc: Document,
    groups: []const Group,
    budget_bytes: u64,
    truncated_in: bool,
    next_in: ?Address,
) common.RunError!Summary {
    var units: std.ArrayList(Unit) = .empty;
    var shown: u64 = 0;
    var truncated = truncated_in;
    var next = next_in;

    for (groups, 0..) |group, position| {
        const item = groupUnit(group);
        const cost = output.unitJsonCost(item);
        if (position != 0 and shown + cost > budget_bytes) {
            truncated = true;
            if (next == null) next = lineAddress(group.first_line);
            break;
        }
        try units.append(arena, item);
        shown += cost;
    }

    const next_output: ?output.Next = if (truncated and next != null) .{
        .addr = next.?,
        .command = try common.nextCommand(arena, doc.file, next.?),
    } else null;
    const envelope: output.Envelope = .{
        .path = doc.file,
        .format = doc.format,
        .file_bytes = doc.bytes.len,
        .file_lines = doc.index.count(),
        .units = units.items,
        .shown_bytes = shown,
        .total_units = if (truncated) null else units.items.len,
        .next = next_output,
        .truncated = truncated,
    };
    try output.renderJson(envelope, stdout);
    return .{ .shown_bytes = shown, .truncated = truncated, .next = next };
}

/// What a grouped renderer emitted.
const Summary = struct {
    shown_bytes: u64,
    truncated: bool,
    next: ?Address,
};

/// Writes the one-line truncation footer, and nothing when all was shown.
fn writeFooter(
    stdout: *std.Io.Writer,
    arena: Allocator,
    file: []const u8,
    truncated: bool,
    next: ?Address,
) common.RunError!void {
    if (!truncated) return;
    const addr = next orelse return;
    try stdout.print("# truncated . next: {s}\n", .{
        try common.nextCommand(arena, file, addr),
    });
}

/// Reports a PCRE2 compile failure with its offset and caret snippet and
/// returns exit code 2.
fn reportRegexFailure(
    io: std.Io,
    pattern: []const u8,
    failure: regex.Diagnostics,
) common.RunError!u8 {
    var buffer: [2048]u8 = undefined;
    var writer = std.Io.File.stderr().writer(io, &buffer);
    const stderr = &writer.interface;
    if (failure.message.len > 0) {
        try stderr.print("scry: invalid regex at offset {d}: {s}\n", .{
            failure.offset,
            failure.message,
        });
    } else {
        try stderr.print("scry: invalid regex at offset {d}\n", .{failure.offset});
    }
    try diagnostics.regexHint(stderr, pattern, failure.offset);
    try stderr.flush();
    return @backingInt(diagnostics.ExitCode.err);
}

/// One match as a half-open byte range, engine-independent.
const SpanMatch = struct {
    start: u64,
    end: u64,
};

/// The chosen engine behind one uniform `next`.
///
/// A regex match can fail mid-scan; `failure` records it so the caller reports
/// it after the loop instead of losing it in an error union that also carries
/// tree errors.
const MatchStream = struct {
    engine: union(enum) {
        literal: struct {
            iterator: literal.Iterator,
            /// File offset of the searched window's first byte.
            base: u64,
        },
        regex: struct {
            compiled: regex.Regex,
            subject: []const u8,
            start: usize,
            done: bool,
        },
    },
    failure: ?regex.MatchError = null,

    /// Returns the next match in ascending order, or null.
    ///
    /// A zero-length regex match at `p` is returned as `p..p` and the cursor
    /// moves to `p + 1`, so the loop always makes progress; at the subject's
    /// end it is returned once and the stream finishes.
    fn next(self: *MatchStream) error{OutOfMemory}!?SpanMatch {
        switch (self.engine) {
            .literal => |*state| {
                const found = state.iterator.next() orelse return null;
                return .{
                    .start = state.base + found.start,
                    .end = state.base + found.end,
                };
            },
            .regex => |*state| {
                if (state.done) return null;
                const maybe = state.compiled.find(
                    state.subject,
                    state.start,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // `start` is kept at most one past a zero-length match at
                    // the subject's end, where the stream then finishes.
                    error.InvalidOffset => {
                        state.done = true;
                        return null;
                    },
                    else => {
                        self.failure = err;
                        state.done = true;
                        return null;
                    },
                };
                const found = maybe orelse {
                    state.done = true;
                    return null;
                };
                if (found.end > state.start) {
                    state.start = @intCast(found.end);
                } else if (found.end >= state.subject.len) {
                    state.done = true;
                } else {
                    state.start = @intCast(found.end + 1);
                }
                return .{ .start = found.start, .end = found.end };
            },
        }
    }

    /// Releases a compiled regex. Must run once before the program drops the
    /// stream.
    fn deinit(self: *MatchStream) void {
        switch (self.engine) {
            .literal => {},
            .regex => |*state| state.compiled.deinit(),
        }
    }
};

/// Finds the deepest tree unit containing a match, in one merged pass.
///
/// Invariant: the walk is pre-order, so a unit's descendants follow it and lie
/// inside its span, and matches ascend. Each call therefore only moves the
/// stream forward: it pops units that ended before `offset`, then absorbs
/// units that start at or before it, stopping at the first one that starts
/// after it (`pending`, kept for the next call). The stack always holds the
/// chain of containing ancestors, so its top is the deepest match, and the
/// file root is the fallback when nothing contains the offset.
const Attributor = struct {
    arena: Allocator,
    walk: Tree.Iterator,
    stack: std.ArrayList(Unit) = .empty,
    pending: ?Unit = null,
    root: Unit,
    exhausted: bool = false,

    /// Releases the stack and the walk. Call before the tree's own deinit.
    fn deinit(self: *Attributor) void {
        self.stack.deinit(self.arena);
        self.walk.deinit();
    }

    /// Returns the deepest unit whose span contains `offset`, or the root.
    ///
    /// Propagates the walk's errors: allocation failure or a lazy resolver's
    /// format error.
    fn unitAt(self: *Attributor, offset: u64) !Unit {
        while (self.stack.items.len > 0) {
            const top = self.stack.items[self.stack.items.len - 1];
            // Half-open spans: a unit ending at the offset no longer holds it.
            if (top.span.end > offset) break;
            _ = self.stack.pop();
        }

        while (true) {
            if (self.pending) |item| {
                if (item.span.start > offset) break;
                self.pending = null;
                try self.absorb(item, offset);
                continue;
            }
            if (self.exhausted) break;
            const next = try self.walk.next();
            const item = next orelse {
                self.exhausted = true;
                break;
            };
            if (item.span.start > offset) {
                self.pending = item;
                break;
            }
            try self.absorb(item, offset);
        }

        return if (self.stack.items.len > 0)
            self.stack.items[self.stack.items.len - 1]
        else
            self.root;
    }

    /// Pushes `item` when its span contains `offset`.
    fn absorb(self: *Attributor, item: Unit, offset: u64) Allocator.Error!void {
        if (item.span.start <= offset and offset < item.span.end) {
            try self.stack.append(self.arena, item);
        }
    }
};

test "attribution keeps the deepest containing unit" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const inner = Unit{
        .addr = try address.parse("L10-20"),
        .kind = .lines,
        .label = "inner",
        .span = .{ .start = 10, .end = 20, .line_start = 1, .line_end = 1 },
        .meta = .{},
        .children = .none,
    };
    var first_children = [_]Unit{inner};
    const first = Unit{
        .addr = try address.parse("L1-50"),
        .kind = .lines,
        .label = "first",
        .span = .{ .start = 0, .end = 50, .line_start = 1, .line_end = 1 },
        .meta = .{},
        .children = .{ .eager = &first_children },
    };
    const second = Unit{
        .addr = try address.parse("L60-90"),
        .kind = .lines,
        .label = "second",
        .span = .{ .start = 60, .end = 90, .line_start = 1, .line_end = 1 },
        .meta = .{},
        .children = .none,
    };
    var root_children = [_]Unit{ first, second };
    const root = Unit{
        .addr = try address.parse("L1-100"),
        .kind = .file,
        .label = "root",
        .span = .{ .start = 0, .end = 100, .line_start = 1, .line_end = 1 },
        .meta = .{},
        .children = .{ .eager = &root_children },
    };

    var tree = Tree.init(arena, root);
    defer tree.deinit();
    var attributor: Attributor = .{ .arena = arena, .root = root, .walk = tree.iterator() };
    defer attributor.deinit();

    // Ascending offsets, as the search produces them.
    try std.testing.expectEqualStrings("first", (try attributor.unitAt(5)).label);
    try std.testing.expectEqualStrings("inner", (try attributor.unitAt(15)).label);
    try std.testing.expectEqualStrings("root", (try attributor.unitAt(55)).label);
    try std.testing.expectEqualStrings("second", (try attributor.unitAt(70)).label);
    // Past every span, the file root is still the fallback.
    try std.testing.expectEqualStrings("root", (try attributor.unitAt(200)).label);
}
