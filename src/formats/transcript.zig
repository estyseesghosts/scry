//! The transcript adapter: chat or tool transcripts as turns.
//!
//! A turn starts at a line whose first byte is a role prefix. The prefix
//! rules are exact and case-insensitive:
//!
//! - The role word is one of `user`, `assistant`, `human`, `ai`, `tool` or
//!   `system`, at column 0 (no leading whitespace).
//! - An optional `**` may precede the role word, and another optional `**`
//!   may sit between the word and the colon, so `**user:**`, `**user**:`
//!   and plain `user:` all match.
//! - A `:` must follow, immediately. `user :` does not match, and neither
//!   does `username:`.
//!
//! The role is kept as written, lowercased; `human` and `ai` are not folded
//! into `user` and `assistant`.
//!
//! # Units
//!
//! The root is a `.file` spanning every line, addressed `L1-(N+1)` (`L1-2` for
//! an empty file), with `meta.element_count` equal to the turn count. Each
//! turn is a `.turn` child addressed `turn:N`, 0-based and half-open, with
//! `meta.role` set to the role and `meta.element_count` to its line count.
//! A turn spans from its role line through the line before the next turn.
//! Lines before the first role prefix form one `.lines` preamble child at
//! their line address; a file with no role prefix is all preamble. The
//! preamble never consumes a turn number.
//!
//! `looksLikeTranscript` is the content sniff the format dispatcher uses
//! before falling back to plain text: valid UTF-8 with at least two role
//! lines, or one role line that is the first non-blank line.

const std = @import("std");
const Allocator = std.mem.Allocator;

const address = @import("../Address.zig");
const Source = @import("../Source.zig");
const Tree = @import("../Tree.zig");
const unit = @import("../Unit.zig");

const Unit = unit.Unit;

/// Failures from building a transcript root: allocation only.
pub const BuildError = Allocator.Error;

/// Role words, lowercase. Order is the matching order; none is a prefix of
/// another.
const roles = [_][]const u8{ "user", "assistant", "human", "ai", "tool", "system" };

/// Returns whether `content` looks like a transcript.
///
/// The content must be valid UTF-8. It looks like a transcript when at least
/// two lines start with a role prefix, or when exactly one does and it is the
/// first non-blank line. Blank lines are ignored. This is deliberately weak:
/// the extension still wins, and the adapter never rejects a file the
/// dispatcher chose.
pub fn looksLikeTranscript(content: []const u8) bool {
    const text = if (std.mem.startsWith(u8, content, Source.bom))
        content[Source.bom.len..]
    else
        content;
    if (!Source.isUtf8(text)) return false;

    var role_lines: u64 = 0;
    var first_non_blank_is_role = false;
    var seen_non_blank = false;
    var rest = text;
    while (rest.len > 0) {
        const newline = std.mem.indexOfScalar(u8, rest, '\n');
        const raw = if (newline) |position| rest[0..position] else rest;
        const line = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
        if (std.mem.trim(u8, line, " \t").len > 0) {
            const is_role = rolePrefix(line) != null;
            if (!seen_non_blank) {
                seen_non_blank = true;
                first_non_blank_is_role = is_role;
            }
            if (is_role) role_lines += 1;
        }
        rest = if (newline) |position| rest[position + 1 ..] else rest[rest.len..];
    }
    if (role_lines >= 2) return true;
    return role_lines == 1 and first_non_blank_is_role;
}

/// Returns the lowercase role when `line` starts with a role prefix, or null.
fn rolePrefix(line: []const u8) ?[]const u8 {
    var start: usize = 0;
    if (std.mem.startsWith(u8, line, "**")) start = 2;
    for (roles) |role| {
        if (start + role.len > line.len) continue;
        if (!std.ascii.eqlIgnoreCase(role, line[start .. start + role.len])) continue;
        var after = start + role.len;
        if (after + 2 <= line.len and line[after] == '*' and line[after + 1] == '*') after += 2;
        if (after < line.len and line[after] == ':') return role;
    }
    return null;
}

/// Builds the root unit for a transcript source.
///
/// The root is a `.file` with eager children: the preamble, when there is
/// one, then one `.turn` unit per turn. Everything lives in `arena`, and
/// `src` must outlive it because labels and spans borrow its bytes.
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
    const text = src.bytes();
    const line_count = index.count();

    var items: std.ArrayList(Unit) = .empty;
    var turn_start: ?u32 = null;
    var turn_role: []const u8 = "";
    var turn_count: u64 = 0;
    var line: u32 = 1;
    while (line <= line_count) : (line += 1) {
        const role = rolePrefix(lineText(text, index.span(line))) orelse continue;
        if (turn_start) |start| {
            try items.append(arena, turnUnit(index, start, line - 1, turn_count, turn_role));
            turn_count += 1;
        } else if (line > 1) {
            try items.append(arena, preambleUnit(index, 1, line - 1));
        }
        turn_start = line;
        turn_role = role;
    }
    if (turn_start) |start| {
        try items.append(arena, turnUnit(index, start, line_count, turn_count, turn_role));
        turn_count += 1;
    } else if (line_count > 0 and items.items.len == 0) {
        try items.append(arena, preambleUnit(index, 1, line_count));
    }

    return .{
        .addr = .{ .line = .{ .start = 1, .end = lineAddressEnd(line_count) } },
        .kind = .file,
        .label = src.path(),
        .span = .{
            .start = src.bom_len,
            .end = text.len,
            .line_start = 1,
            .line_end = if (line_count == 0) 1 else line_count +| 1,
        },
        .meta = .{ .type_name = "transcript", .element_count = turn_count, .level = 0 },
        .children = if (items.items.len == 0)
            .none
        else
            .{ .eager = try items.toOwnedSlice(arena) },
    };
}

/// Builds one turn unit covering lines `start` through `end`, inclusive.
fn turnUnit(
    index: Source.LineIndex,
    start: u32,
    end: u32,
    ordinal: u64,
    role: []const u8,
) Unit {
    return .{
        .addr = .{ .turn = .{ .start = ordinal, .end = ordinal + 1 } },
        .kind = .turn,
        .label = role,
        .span = spanFromLines(index, start, end),
        .meta = .{ .role = role, .element_count = @as(u64, end - start) + 1, .level = 1 },
        .children = .none,
    };
}

/// Builds the preamble unit covering lines `start` through `end`, inclusive.
fn preambleUnit(index: Source.LineIndex, start: u32, end: u32) Unit {
    return .{
        .addr = .{ .line = .{ .start = start, .end = @as(u64, end) + 1 } },
        .kind = .lines,
        .label = "preamble",
        .span = spanFromLines(index, start, end),
        .meta = .{ .element_count = @as(u64, end - start) + 1, .level = 1 },
        .children = .none,
    };
}

/// Returns the span of lines `start` through `end`, inclusive.
fn spanFromLines(index: Source.LineIndex, start: u32, end: u32) unit.Span {
    const first = index.span(start);
    const last = index.span(end);
    return .{
        .start = first.start,
        .end = last.end,
        .line_start = start,
        .line_end = end +| 1,
    };
}

/// Returns the text of one line span.
fn lineText(text: []const u8, span: Source.Span) []const u8 {
    return text[@intCast(span.start)..@intCast(span.end)];
}

/// The end of the root's line range: `N+1`, or 2 for an empty file so the
/// address stays valid.
fn lineAddressEnd(line_count: u32) u64 {
    if (line_count == 0) return 2;
    return @as(u64, line_count) + 1;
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

test "role prefixes are case-insensitive and may be bold" {
    try expectEqualStrings("user", rolePrefix("user: hi").?);
    try expectEqualStrings("assistant", rolePrefix("Assistant: hi").?);
    try expectEqualStrings("tool", rolePrefix("**tool:** output").?);
    try expectEqualStrings("system", rolePrefix("**system**: rules").?);
    try expect(rolePrefix(" username: hi") == null);
    try expect(rolePrefix("user : hi") == null);
    try expect(rolePrefix("username: hi") == null);
}

test "turns, preamble and spans" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "preamble line\nuser: hello\nmore user\nassistant: hi\n";
    var src = try testSource(arena, "chat.txt", text);
    const root = try buildRoot(arena, &src);

    try expectEqual(unit.UnitKind.file, root.kind);
    try expectEqual(@as(?u64, 2), root.meta.element_count);
    try expectEqual(@as(u64, 1), root.addr.line.start);
    try expectEqual(@as(u64, 5), root.addr.line.end);

    const children = try collectChildren(arena, root);
    try expectEqual(@as(usize, 3), children.len);

    try expectEqual(unit.UnitKind.lines, children[0].kind);
    try expectEqualStrings("preamble", children[0].label);
    try expectEqual(@as(u64, 1), children[0].addr.line.start);
    try expectEqual(@as(u64, 2), children[0].addr.line.end);

    try expectEqual(unit.UnitKind.turn, children[1].kind);
    try expectEqual(@as(u64, 0), children[1].addr.turn.start);
    try expectEqual(@as(u64, 1), children[1].addr.turn.end);
    try expectEqualStrings("user", children[1].meta.role.?);
    try expectEqual(@as(u32, 2), children[1].span.line_start);
    try expectEqual(@as(u32, 4), children[1].span.line_end);
    try expectEqual(@as(?u64, 2), children[1].meta.element_count);

    try expectEqual(unit.UnitKind.turn, children[2].kind);
    try expectEqual(@as(u64, 1), children[2].addr.turn.start);
    try expectEqualStrings("assistant", children[2].meta.role.?);
}

test "a file with no role lines is all preamble" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "plain.txt", "one\ntwo\n");
    const root = try buildRoot(arena, &src);
    try expectEqual(@as(?u64, 0), root.meta.element_count);

    const children = try collectChildren(arena, root);
    try expectEqual(@as(usize, 1), children.len);
    try expectEqualStrings("preamble", children[0].label);
    try expectEqual(@as(u64, 1), children[0].addr.line.start);
    try expectEqual(@as(u64, 3), children[0].addr.line.end);
}

test "transcript sniffing needs role lines" {
    try expect(looksLikeTranscript("user: hi\nassistant: hello\n"));
    try expect(looksLikeTranscript("**user:** hi\n"));
    try expect(!looksLikeTranscript("just some text\nwith lines\n"));
    // One role line is enough only when it opens the file.
    try expect(looksLikeTranscript("user: hi\n"));
    try expect(!looksLikeTranscript("preamble\nuser: hi\n"));
    try expect(!looksLikeTranscript("\xFF user: hi\n"));
}

test "empty input keeps a valid root address" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src = try testSource(arena, "empty.txt", "");
    const root = try buildRoot(arena, &src);
    try expectEqual(@as(u64, 1), root.addr.line.start);
    try expectEqual(@as(u64, 2), root.addr.line.end);
    try expectEqual(.none, std.meta.activeTag(root.children));
}

/// Checks that every unit address under `root` parses with `Address.parse`.
fn expectAddressesParse(gpa: Allocator, root: Unit) !void {
    var tree = Tree.init(gpa, root);
    defer tree.deinit();
    var walk = tree.iterator();
    defer walk.deinit();
    var count: usize = 0;
    while (try walk.next()) |item| {
        var buffer: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try item.addr.format(&writer);
        _ = try address.parse(writer.buffered());
        count += 1;
    }
    try expect(count > 0);
}

test "property: every turn address parses" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x5c7a_7a11);
    const random = prng.random();
    const role_samples = [_][]const u8{ "user: ", "assistant: ", "Tool: ", "**system:** " };
    const body_samples = [_][]const u8{ "hello", "  indented", "", "a longer reply" };
    var round: u32 = 0;
    while (round < 50) : (round += 1) {
        var document: std.ArrayList(u8) = .empty;
        defer document.deinit(gpa);
        const line_count = random.intRangeAtMost(u32, 1, 8);
        for (0..line_count) |_| {
            if (random.uintLessThan(u8, 3) == 0) {
                try document.appendSlice(
                    gpa,
                    body_samples[random.uintLessThan(usize, body_samples.len)],
                );
            } else {
                try document.appendSlice(
                    gpa,
                    role_samples[random.uintLessThan(usize, role_samples.len)],
                );
                try document.appendSlice(
                    gpa,
                    body_samples[random.uintLessThan(usize, body_samples.len)],
                );
            }
            try document.append(gpa, '\n');
        }
        const text = document.items;

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        var src = try testSource(arena_state.allocator(), "prop.txt", text);
        const root = try buildRoot(arena_state.allocator(), &src);
        try expectAddressesParse(gpa, root);
    }
}
