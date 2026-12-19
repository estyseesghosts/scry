//! Arena-backed document tree and structural address resolver.
//!
//! A `Tree` owns one arena and the root `Unit` of a document. Children may be
//! eager (an arena-owned slice) or lazy (a resolver that materializes one child
//! at a time); every node the tree visits is allocated in the arena, and the
//! whole tree is freed at once by `deinit`.
//!
//! `resolve` maps a structural `Address` to the unit it names and the span it
//! covers. `iterator` walks the tree in pre-order without recursion on the
//! document's depth.

const std = @import("std");
const Allocator = std.mem.Allocator;

const address = @import("Address.zig");
const unit = @import("Unit.zig");

const Address = address.Address;
const Span = unit.Span;
const Unit = unit.Unit;

const Tree = @This();

/// Arena for every unit, label and child slice the tree materializes.
arena: std.heap.ArenaAllocator,
/// The whole document. Children may be lazy; the tree resolves them.
root_unit: Unit,

/// A resolved address: the unit it named and the span it covers.
///
/// For a single unit `span` equals `unit.span`. A JSON index range or
/// wildcard names no single unit, so `unit` is the parent container and
/// `span` is the range covered by the selected children.
pub const Resolved = struct {
    unit: Unit,
    span: Span,
};

/// Extra detail about a failed resolution.
///
/// Filled only when the caller passes a pointer to it. `candidates` is arena
/// owned and lists every address that matched an ambiguous prefix; `deepest`
/// is the last unit that resolved before the failure, when one did.
pub const Diagnostics = struct {
    candidates: []const Address = &.{},
    deepest: ?Address = null,
};

/// Reasons a structural address cannot be resolved.
///
/// `NotFound` means no unit matched. `Ambiguous` means several matched a
/// prefix and none matched exactly; `Diagnostics.candidates` lists them.
/// `NotStructural` means the address kind is not part of the tree: line and
/// byte addresses are resolved by the commands against the source's line
/// index. Format errors from a lazy resolver propagate through the merged
/// `unit.ResolveError`.
pub const ResolveError = error{ NotFound, Ambiguous, NotStructural } || unit.ResolveError;

/// Errors the tree iterator can return: allocation failure or a format error
/// from a lazy resolver.
pub const IterateError = error{OutOfMemory} || unit.ResolveError;

/// Creates a tree that owns the arena over `gpa` and starts from `root`.
///
/// The caller must call `deinit` when done. `root` and every slice it points
/// at must stay valid for as long as the tree is used.
pub fn init(gpa: Allocator, root_unit: Unit) Tree {
    return .{ .arena = .init(gpa), .root_unit = root_unit };
}

/// Releases the arena and everything allocated from it. The tree must not be
/// used afterwards.
pub fn deinit(self: *Tree) void {
    self.arena.deinit();
}

/// Returns the tree's arena allocator.
///
/// It only allocates: individual frees are ignored, and everything is released
/// by `deinit`. Units, labels and diagnostics returned by the tree borrow from
/// it and stay valid until then.
pub fn allocator(self: *Tree) Allocator {
    return self.arena.allocator();
}

/// Returns a copy of the root unit. Its children and slices still point into
/// the tree and are valid until `deinit`.
pub fn root(self: *Tree) Unit {
    return self.root_unit;
}

/// Resolves `addr` against the tree.
///
/// Line and byte addresses return `error.NotStructural`: the commands resolve
/// them against the source's line index, not the unit tree. JSON paths walk
/// from the root; record and turn ranges select root children by range;
/// markdown numbers and slugs select heading units; symbols match exactly,
/// then by unique prefix, with `@L` disambiguating duplicates.
///
/// On failure fills `diagnostics`, if it is not null, and returns
/// `error.NotFound`, `error.Ambiguous` or a lazy resolver's error. Lazy
/// children are single-pass: resolving consumes the children it scans, so a
/// tree with lazy children supports one traversal unless its resolver can
/// restart.
pub fn resolve(
    self: *Tree,
    addr: Address,
    diagnostics: ?*Diagnostics,
) ResolveError!Resolved {
    if (diagnostics) |target| target.* = .{};
    switch (addr) {
        .line, .byte => return error.NotStructural,
        .json_path => |path| return self.resolveJsonPath(path, diagnostics),
        .record => |range| return self.resolveRangeAddress(.record, range, diagnostics),
        .turn => |range| return self.resolveRangeAddress(.turn, range, diagnostics),
        .markdown => |reference| return self.resolveMarkdown(reference, diagnostics),
        .symbol => |reference| return self.resolveSymbol(reference, diagnostics),
    }
}

/// Returns a pre-order iterator over the root and every descendant.
///
/// The iterator yields the root first, then each unit in document order,
/// descending into a unit before its next sibling. Lazy children are
/// materialized through the arena one child at a time. It keeps an explicit
/// stack of frames, so memory grows with tree breadth, never with a recursive
/// call depth. It is single-pass over lazy children and borrows the tree: call
/// `deinit` before the tree's own `deinit`.
pub fn iterator(self: *Tree) Iterator {
    return .{ .tree = self };
}

/// Pre-order walk over a `Tree`, with an explicit stack of child iterators.
pub const Iterator = struct {
    tree: *Tree,
    stack: std.ArrayList(Frame) = .empty,
    started: bool = false,

    const Frame = struct {
        children: unit.ChildIterator,
    };

    /// Releases the frame stack. Everything lives in the tree's arena, so the
    /// tree's `deinit` would also reclaim it; calling this first is still
    /// correct and keeps the iterator's contract local.
    pub fn deinit(self: *Iterator) void {
        self.stack.deinit(self.tree.allocator());
    }

    /// Returns the next unit in pre-order, or null when the walk is done.
    ///
    /// Returns `error.OutOfMemory` when the arena is exhausted and otherwise
    /// propagates a lazy resolver's format errors.
    pub fn next(self: *Iterator) IterateError!?Unit {
        const arena = self.tree.allocator();
        if (!self.started) {
            self.started = true;
            const root_unit = self.tree.root();
            try self.push(root_unit);
            return root_unit;
        }
        while (self.stack.items.len > 0) {
            const top = &self.stack.items[self.stack.items.len - 1];
            if (try top.children.next(arena)) |child| {
                try self.push(child);
                return child;
            }
            _ = self.stack.pop();
        }
        return null;
    }

    /// Stores a stable copy of `item` in the arena and pushes a frame for its
    /// children. The copy matters: a frame holds a `ChildIterator` whose lazy
    /// variant points into the unit's own `children` field, so the unit must
    /// not move while the frame lives.
    fn push(self: *Iterator, item: Unit) IterateError!void {
        const arena = self.tree.allocator();
        const stored = try arena.create(Unit);
        stored.* = item;
        try self.stack.append(arena, .{ .children = stored.children.iterate() });
    }
};

/// One step of a JSON path: `$` is implicit, then keys, indexes and ranges.
const PathSegment = union(enum) {
    /// A `.key` step, matched against a child's label.
    key: []const u8,
    /// The raw text of a `["quoted key"]` step, escapes still encoded.
    quoted_key: []const u8,
    /// A `[N]` step, zero-based.
    index: u64,
    /// A `[N:M]` step, half-open.
    range: address.Range,
    /// A `[*]` step.
    wildcard,
};

/// Scans a validated JSON path one segment at a time.
///
/// `Address.parse` has already checked the grammar, but every method returns
/// null instead of panicking if it is handed malformed text anyway.
const PathScanner = struct {
    text: []const u8,
    index: usize = 1,

    fn next(self: *PathScanner) ?PathSegment {
        if (self.index >= self.text.len) return null;
        switch (self.text[self.index]) {
            '.' => {
                self.index += 1;
                const start = self.index;
                while (self.index < self.text.len and
                    self.text[self.index] != '.' and self.text[self.index] != '[')
                {
                    self.index += 1;
                }
                if (self.index == start) return null;
                return .{ .key = self.text[start..self.index] };
            },
            '[' => {
                self.index += 1;
                if (self.index >= self.text.len) return null;
                switch (self.text[self.index]) {
                    '"' => return self.scanQuotedKey(),
                    '*' => {
                        self.index += 1;
                        if (self.index >= self.text.len or
                            self.text[self.index] != ']') return null;
                        self.index += 1;
                        return .wildcard;
                    },
                    else => {
                        const first = self.scanIndex() orelse return null;
                        if (self.index < self.text.len and self.text[self.index] == ':') {
                            self.index += 1;
                            const last = self.scanIndex() orelse return null;
                            if (last <= first) return null;
                            if (self.index >= self.text.len or self.text[self.index] != ']') {
                                return null;
                            }
                            self.index += 1;
                            return .{ .range = .{ .start = first, .end = last } };
                        }
                        if (self.index >= self.text.len or
                            self.text[self.index] != ']') return null;
                        self.index += 1;
                        return .{ .index = first };
                    },
                }
            },
            else => return null,
        }
    }

    fn scanQuotedKey(self: *PathScanner) ?PathSegment {
        self.index += 1;
        const start = self.index;
        while (self.index < self.text.len and self.text[self.index] != '"') {
            if (self.text[self.index] == '\\') self.index += 1;
            self.index += 1;
        }
        if (self.index >= self.text.len) return null;
        const key = self.text[start..self.index];
        self.index += 1;
        if (self.index >= self.text.len or self.text[self.index] != ']') return null;
        self.index += 1;
        return .{ .quoted_key = key };
    }

    fn scanIndex(self: *PathScanner) ?u64 {
        const start = self.index;
        while (self.index < self.text.len and std.ascii.isDigit(self.text[self.index])) {
            self.index += 1;
        }
        if (self.index == start) return null;
        return std.fmt.parseInt(u64, self.text[start..self.index], 10) catch null;
    }
};

/// How a key is compared with a child label.
const LabelMatch = enum { plain, quoted };

/// Looks up a child by label, either literally or with JSON escapes decoded.
fn findChildByLabel(
    self: *Tree,
    parent: Unit,
    key: []const u8,
    mode: LabelMatch,
) ResolveError!?Unit {
    var holder = parent;
    var children = holder.children.iterate();
    while (try children.next(self.allocator())) |child| {
        const matches = switch (mode) {
            .plain => std.mem.eql(u8, child.label, key),
            .quoted => labelMatchesQuoted(child.label, key),
        };
        if (matches) return child;
    }
    return null;
}

/// Returns the child at zero-based position `position`.
fn nthChild(self: *Tree, parent: Unit, position: u64) ResolveError!?Unit {
    var holder = parent;
    var children = holder.children.iterate();
    var index: u64 = 0;
    while (try children.next(self.allocator())) |child| : (index += 1) {
        if (index == position) return child;
    }
    return null;
}

/// Resolves the half-open child range `[start, end)`, or every child when
/// `end` is null, to a span. The returned unit is the parent.
///
/// Returns `error.NotFound` when the range names a child that does not exist.
/// A wildcard over an empty container yields a zero-width span at the
/// parent's start.
fn spanOfChildren(
    self: *Tree,
    parent: Unit,
    start: u64,
    end: ?u64,
) ResolveError!Resolved {
    var holder = parent;
    var children = holder.children.iterate();
    var consumed: u64 = 0;
    var span: ?Span = null;
    while (true) {
        const maybe_child = try children.next(self.allocator());
        const child = maybe_child orelse break;
        if (consumed >= start and (end == null or consumed < end.?)) {
            span = unionSpan(span, child.span);
        }
        consumed += 1;
        if (end) |limit| {
            if (consumed >= limit) break;
        }
    }
    if (end) |limit| {
        if (consumed < limit) return error.NotFound;
    }
    const covered = span orelse Span{
        .start = parent.span.start,
        .end = parent.span.start,
        .line_start = parent.span.line_start,
        .line_end = parent.span.line_start,
    };
    return .{ .unit = parent, .span = covered };
}

/// Resolves a JSON path from the root.
fn resolveJsonPath(
    self: *Tree,
    path: []const u8,
    diagnostics: ?*Diagnostics,
) ResolveError!Resolved {
    var current = self.root_unit;
    setDeepest(diagnostics, current.addr);
    var scanner: PathScanner = .{ .text = path };
    while (scanner.next()) |segment| {
        switch (segment) {
            .key => |key| {
                current = (try self.findChildByLabel(current, key, .plain)) orelse
                    return error.NotFound;
            },
            .quoted_key => |key| {
                current = (try self.findChildByLabel(current, key, .quoted)) orelse
                    return error.NotFound;
            },
            .index => |position| {
                current = (try self.nthChild(current, position)) orelse return error.NotFound;
            },
            .range => |range| return self.spanOfChildren(current, range.start, range.end),
            .wildcard => return self.spanOfChildren(current, 0, null),
        }
        setDeepest(diagnostics, current.addr);
    }
    return .{ .unit = current, .span = current.span };
}

/// Which range-bearing address a root child is matched against.
const RangeKind = enum { record, turn };

/// Resolves a record or turn range against the root's children.
///
/// A child matches when its range overlaps the request. The request must be
/// fully covered: `error.NotFound` otherwise. One matching child resolves to
/// that child; several resolve to the root with the union span. Nested
/// record containers are not searched; records and turns are root children.
fn resolveRangeAddress(
    self: *Tree,
    kind: RangeKind,
    requested: address.Range,
    diagnostics: ?*Diagnostics,
) ResolveError!Resolved {
    const parent = self.root_unit;
    setDeepest(diagnostics, parent.addr);
    var holder = parent;
    var children = holder.children.iterate();
    var span: ?Span = null;
    var single: ?Unit = null;
    var count: usize = 0;
    var range_start: u64 = std.math.maxInt(u64);
    var range_end: u64 = 0;
    while (try children.next(self.allocator())) |child| {
        const range = childRange(child.addr, kind) orelse continue;
        if (range.end <= requested.start or range.start >= requested.end) continue;
        count += 1;
        single = child;
        span = unionSpan(span, child.span);
        range_start = @min(range_start, range.start);
        range_end = @max(range_end, range.end);
    }
    if (count == 0) return error.NotFound;
    // Coverage is checked on record numbers, not on the byte span.
    if (range_start > requested.start or range_end < requested.end) return error.NotFound;
    if (count == 1) return .{ .unit = single.?, .span = single.?.span };
    return .{ .unit = parent, .span = span.? };
}

/// Returns the range an address carries when it has `kind`'s tag.
fn childRange(addr: Address, kind: RangeKind) ?address.Range {
    return switch (kind) {
        .record => switch (addr) {
            .record => |range| range,
            else => null,
        },
        .turn => switch (addr) {
            .turn => |range| range,
            else => null,
        },
    };
}

/// Resolves a markdown reference by heading number or slug.
fn resolveMarkdown(
    self: *Tree,
    reference: address.MarkdownRef,
    diagnostics: ?*Diagnostics,
) ResolveError!Resolved {
    return switch (reference) {
        .heading => |number| self.resolveMarkdownNumber(number, diagnostics),
        .slug => |slug| self.resolveMarkdownSlug(slug, diagnostics),
    };
}

/// Resolves `md:2.1`: each dot-separated component is a 1-based position among
/// the current unit's heading children. `md:2.1` is the first heading nested
/// under the second top-level heading. Zero or an out-of-range component is
/// `error.NotFound`.
fn resolveMarkdownNumber(
    self: *Tree,
    number: []const u8,
    diagnostics: ?*Diagnostics,
) ResolveError!Resolved {
    var current = self.root_unit;
    setDeepest(diagnostics, current.addr);
    var rest = number;
    while (true) {
        const dot = std.mem.indexOfScalar(u8, rest, '.');
        const component = if (dot) |position| rest[0..position] else rest;
        const ordinal = std.fmt.parseInt(u64, component, 10) catch return error.NotFound;
        current = (try self.headingChild(current, ordinal)) orelse return error.NotFound;
        setDeepest(diagnostics, current.addr);
        if (dot) |position| {
            rest = rest[position + 1 ..];
        } else {
            break;
        }
    }
    return .{ .unit = current, .span = current.span };
}

/// Returns the `ordinal`th (1-based) heading child of `parent`.
fn headingChild(
    self: *Tree,
    parent: Unit,
    ordinal: u64,
) ResolveError!?Unit {
    if (ordinal == 0) return null;
    var holder = parent;
    var children = holder.children.iterate();
    var count: u64 = 0;
    while (try children.next(self.allocator())) |child| {
        if (child.kind != .heading) continue;
        count += 1;
        if (count == ordinal) return child;
    }
    return null;
}

/// A heading unit together with the slug used to match it.
const HeadingEntry = struct {
    slug: []const u8,
    unit: Unit,
};

/// Resolves `md:installation` by prefix over every heading's slug.
///
/// A heading whose address is a slug uses it directly; a heading addressed by
/// number gets a slug derived from its label. Exact matches win; otherwise a
/// unique prefix resolves. Several matches return `error.Ambiguous` and fill
/// `Diagnostics.candidates` with every matching heading address.
fn resolveMarkdownSlug(
    self: *Tree,
    needle: []const u8,
    diagnostics: ?*Diagnostics,
) ResolveError!Resolved {
    const arena = self.allocator();
    var entries: std.ArrayList(HeadingEntry) = .empty;
    var walk = self.iterator();
    defer walk.deinit();
    while (try walk.next()) |item| {
        if (item.kind != .heading) continue;
        try entries.append(arena, .{ .slug = try headingSlug(arena, item), .unit = item });
    }
    var exact_count: usize = 0;
    var exact_index: usize = 0;
    var prefix_count: usize = 0;
    var prefix_index: usize = 0;
    for (entries.items, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.slug, needle)) {
            exact_count += 1;
            exact_index = index;
        } else if (std.mem.startsWith(u8, entry.slug, needle)) {
            prefix_count += 1;
            prefix_index = index;
        }
    }
    if (exact_count == 1) return unitResult(entries.items[exact_index].unit);
    if (exact_count > 1) {
        try fillHeadingCandidates(self, diagnostics, entries.items, needle, true);
        return error.Ambiguous;
    }
    if (prefix_count == 1) return unitResult(entries.items[prefix_index].unit);
    if (prefix_count > 1) {
        try fillHeadingCandidates(self, diagnostics, entries.items, needle, false);
        return error.Ambiguous;
    }
    return error.NotFound;
}

/// Returns a heading's slug: its slug address, or a slug made from its label.
fn headingSlug(arena: Allocator, item: Unit) ![]const u8 {
    switch (item.addr) {
        .markdown => |reference| switch (reference) {
            .slug => |slug| return slug,
            .heading => {},
        },
        else => {},
    }
    return slugify(arena, item.label);
}

/// Lowercases alphanumerics and collapses every other run into one dash.
fn slugify(arena: Allocator, label: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pending_dash = false;
    for (label) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            if (pending_dash and out.items.len > 0) try out.append(arena, '-');
            pending_dash = false;
            try out.append(arena, std.ascii.toLower(c));
        } else {
            pending_dash = true;
        }
    }
    return out.toOwnedSlice(arena);
}

/// Fills `Diagnostics.candidates` with the heading addresses matching `needle`.
fn fillHeadingCandidates(
    self: *Tree,
    diagnostics: ?*Diagnostics,
    entries: []const HeadingEntry,
    needle: []const u8,
    exact: bool,
) !void {
    const target = diagnostics orelse return;
    const arena = self.allocator();
    var matches: std.ArrayList(Address) = .empty;
    for (entries) |entry| {
        const is_exact = std.mem.eql(u8, entry.slug, needle);
        const wanted = if (exact)
            is_exact
        else
            !is_exact and std.mem.startsWith(u8, entry.slug, needle);
        if (wanted) try matches.append(arena, entry.unit.addr);
    }
    target.candidates = try matches.toOwnedSlice(arena);
}

/// A symbol unit together with the name and line its address carries.
const SymbolEntry = struct {
    name: []const u8,
    line: ?u64,
    unit: Unit,
};

/// Resolves `sym:Parser.parse`, optionally pinned with `@L120`.
///
/// An exact name match wins, then a unique prefix. Duplicate exact names are
/// ambiguous unless `@L` selects one by line. `Diagnostics.candidates` gets
/// every matching symbol address on ambiguity.
fn resolveSymbol(
    self: *Tree,
    reference: address.SymbolRef,
    diagnostics: ?*Diagnostics,
) ResolveError!Resolved {
    const arena = self.allocator();
    var entries: std.ArrayList(SymbolEntry) = .empty;
    var walk = self.iterator();
    defer walk.deinit();
    while (try walk.next()) |item| {
        switch (item.addr) {
            .symbol => |symbol| {
                try entries.append(arena, .{
                    .name = symbol.name,
                    .line = symbol.line,
                    .unit = item,
                });
            },
            else => {},
        }
    }
    var exact_count: usize = 0;
    var exact_index: usize = 0;
    var prefix_count: usize = 0;
    var prefix_index: usize = 0;
    for (entries.items, 0..) |entry, index| {
        if (reference.line) |line| {
            if (entry.line != line) continue;
        }
        if (std.mem.eql(u8, entry.name, reference.name)) {
            exact_count += 1;
            exact_index = index;
        } else if (std.mem.startsWith(u8, entry.name, reference.name)) {
            prefix_count += 1;
            prefix_index = index;
        }
    }
    if (exact_count == 1) return unitResult(entries.items[exact_index].unit);
    if (exact_count > 1) {
        try fillSymbolCandidates(self, diagnostics, entries.items, reference, true);
        return error.Ambiguous;
    }
    if (prefix_count == 1) return unitResult(entries.items[prefix_index].unit);
    if (prefix_count > 1) {
        try fillSymbolCandidates(self, diagnostics, entries.items, reference, false);
        return error.Ambiguous;
    }
    return error.NotFound;
}

/// Fills `Diagnostics.candidates` with the symbol addresses matching `reference`.
fn fillSymbolCandidates(
    self: *Tree,
    diagnostics: ?*Diagnostics,
    entries: []const SymbolEntry,
    reference: address.SymbolRef,
    exact: bool,
) !void {
    const target = diagnostics orelse return;
    const arena = self.allocator();
    var matches: std.ArrayList(Address) = .empty;
    for (entries) |entry| {
        if (reference.line) |line| {
            if (entry.line != line) continue;
        }
        const is_exact = std.mem.eql(u8, entry.name, reference.name);
        const wanted = if (exact)
            is_exact
        else
            !is_exact and std.mem.startsWith(u8, entry.name, reference.name);
        if (wanted) try matches.append(arena, entry.unit.addr);
    }
    target.candidates = try matches.toOwnedSlice(arena);
}

/// Wraps a single unit as a resolution.
fn unitResult(item: Unit) Resolved {
    return .{ .unit = item, .span = item.span };
}

/// Records `addr` as the deepest resolved address, when diagnostics are wanted.
fn setDeepest(diagnostics: ?*Diagnostics, addr: Address) void {
    if (diagnostics) |target| target.deepest = addr;
}

/// Returns the smallest span covering both, or `next` when `current` is null.
fn unionSpan(current: ?Span, next: Span) Span {
    const base = current orelse return next;
    return .{
        .start = @min(base.start, next.start),
        .end = @max(base.end, next.end),
        .line_start = @min(base.line_start, next.line_start),
        .line_end = @max(base.line_end, next.line_end),
    };
}

/// Compares a label with the raw inner text of a `["quoted key"]` step,
/// decoding the common JSON escapes.
fn labelMatchesQuoted(label: []const u8, raw: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '\\') {
            if (i + 1 >= raw.len) return false;
            const escape = raw[i + 1];
            const decoded: ?u8 = switch (escape) {
                '"' => '"',
                '\\' => '\\',
                '/' => '/',
                'b' => 8,
                'f' => 12,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => null,
            };
            if (decoded) |byte| {
                if (j >= label.len or label[j] != byte) return false;
                j += 1;
            } else {
                // Unknown escape, including \uXXXX: compare the text verbatim.
                if (j + 2 > label.len) return false;
                if (label[j] != '\\' or label[j + 1] != escape) return false;
                j += 2;
            }
            i += 2;
        } else {
            if (j >= label.len or label[j] != raw[i]) return false;
            i += 1;
            j += 1;
        }
    }
    return j == label.len;
}

/// Builds a childless unit for the tests.
fn testUnit(addr: Address, kind: unit.UnitKind, label: []const u8, span: Span) Unit {
    return .{
        .addr = addr,
        .kind = kind,
        .label = label,
        .span = span,
        .meta = .{},
        .children = .none,
    };
}

/// Builds a file root for the tests.
fn testRoot(addr: Address, start: u64, end: u64) Unit {
    return testUnit(addr, .file, "root", .{
        .start = start,
        .end = end,
        .line_start = 1,
        .line_end = 1,
    });
}

/// Asserts that resolving `text` covers exactly `expected`.
fn expectSpan(tree: *Tree, text: []const u8, expected: Span) !void {
    const resolved = try tree.resolve(try address.parse(text), null);
    try std.testing.expectEqual(expected.start, resolved.span.start);
    try std.testing.expectEqual(expected.end, resolved.span.end);
    try std.testing.expectEqual(expected.line_start, resolved.span.line_start);
    try std.testing.expectEqual(expected.line_end, resolved.span.line_end);
}

test "resolve navigates JSON paths" {
    const gpa = std.testing.allocator;
    var tree = Tree.init(gpa, testRoot(.{ .json_path = "$" }, 0, 1000));
    defer tree.deinit();
    const arena = tree.allocator();

    const items = try arena.alloc(Unit, 3);
    for (items, 0..) |*item, index| {
        const path = try std.fmt.allocPrint(arena, "$.a[{d}]", .{index});
        const start: u64 = @as(u64, index) * 10;
        item.* = testUnit(.{ .json_path = path }, .field, "a", .{
            .start = start,
            .end = start + 10,
            .line_start = 1,
            .line_end = 1,
        });
    }
    var a = testUnit(.{ .json_path = "$.a" }, .object, "a", .{
        .start = 0,
        .end = 40,
        .line_start = 1,
        .line_end = 2,
    });
    a.children = .{ .eager = items };
    const b = testUnit(.{ .json_path = "$.b" }, .object, "b", .{
        .start = 200,
        .end = 300,
        .line_start = 3,
        .line_end = 4,
    });
    const tops = try arena.alloc(Unit, 2);
    tops[0] = a;
    tops[1] = b;
    tree.root_unit.children = .{ .eager = tops };

    try expectSpan(&tree, "$", tree.root_unit.span);
    try expectSpan(&tree, "$.a", a.span);
    try expectSpan(&tree, "$[\"a\"]", a.span);
    try expectSpan(&tree, "$.a[1]", items[1].span);
    try expectSpan(&tree, "$.a[0:2]", .{
        .start = 0,
        .end = 20,
        .line_start = 1,
        .line_end = 1,
    });
    try expectSpan(&tree, "$.a[*]", .{
        .start = 0,
        .end = 30,
        .line_start = 1,
        .line_end = 1,
    });

    var diagnostics: Diagnostics = .{};
    try std.testing.expectError(
        error.NotFound,
        tree.resolve(try address.parse("$.a[9]"), &diagnostics),
    );
    try std.testing.expect(diagnostics.deepest != null);
    try std.testing.expect(address.eql(diagnostics.deepest.?, try address.parse("$.a")));
}

test "resolve rejects line and byte addresses as non-structural" {
    const gpa = std.testing.allocator;
    var tree = Tree.init(gpa, testRoot(.{ .json_path = "$" }, 0, 10));
    defer tree.deinit();
    try std.testing.expectError(
        error.NotStructural,
        tree.resolve(try address.parse("L1-2"), null),
    );
    try std.testing.expectError(
        error.NotStructural,
        tree.resolve(try address.parse("B0-1"), null),
    );
}

test "resolve matches record and turn ranges" {
    const gpa = std.testing.allocator;
    var tree = Tree.init(gpa, testRoot(.{ .json_path = "$" }, 0, 100));
    defer tree.deinit();
    const arena = tree.allocator();
    const children = try arena.alloc(Unit, 3);
    children[0] = testUnit(.{ .record = .{ .start = 100, .end = 101 } }, .record, "r0", .{
        .start = 0,
        .end = 10,
        .line_start = 1,
        .line_end = 1,
    });
    children[1] = testUnit(.{ .record = .{ .start = 101, .end = 102 } }, .record, "r1", .{
        .start = 10,
        .end = 20,
        .line_start = 2,
        .line_end = 2,
    });
    children[2] = testUnit(.{ .turn = .{ .start = 1, .end = 2 } }, .turn, "t0", .{
        .start = 30,
        .end = 40,
        .line_start = 4,
        .line_end = 4,
    });
    tree.root_unit.children = .{ .eager = children };

    try expectSpan(&tree, "rec:100", children[0].span);
    try expectSpan(&tree, "rec:100-102", .{
        .start = 0,
        .end = 20,
        .line_start = 1,
        .line_end = 2,
    });
    try expectSpan(&tree, "turn:1", children[2].span);
    try std.testing.expectError(
        error.NotFound,
        tree.resolve(try address.parse("rec:200"), null),
    );
    // The request names a record past the last one.
    try std.testing.expectError(
        error.NotFound,
        tree.resolve(try address.parse("rec:100-103"), null),
    );
}

test "resolve matches markdown numbers and slugs" {
    const gpa = std.testing.allocator;
    var tree = Tree.init(gpa, testRoot(.{ .json_path = "$" }, 0, 1000));
    defer tree.deinit();
    const arena = tree.allocator();

    var installation = testUnit(.{ .markdown = .{ .heading = "1" } }, .heading, "Installation", .{
        .start = 0,
        .end = 100,
        .line_start = 1,
        .line_end = 5,
    });
    const subs = try arena.alloc(Unit, 1);
    subs[0] = testUnit(.{ .markdown = .{ .heading = "1.1" } }, .heading, "Install Guide", .{
        .start = 10,
        .end = 50,
        .line_start = 2,
        .line_end = 3,
    });
    installation.children = .{ .eager = subs };
    const usage = testUnit(.{ .markdown = .{ .heading = "2" } }, .heading, "Usage", .{
        .start = 100,
        .end = 200,
        .line_start = 6,
        .line_end = 9,
    });
    const tops = try arena.alloc(Unit, 2);
    tops[0] = installation;
    tops[1] = usage;
    tree.root_unit.children = .{ .eager = tops };

    try expectSpan(&tree, "md:1", installation.span);
    try expectSpan(&tree, "md:1.1", subs[0].span);
    try expectSpan(&tree, "md:installation", installation.span);
    try expectSpan(&tree, "md:usa", usage.span);

    var diagnostics: Diagnostics = .{};
    try std.testing.expectError(
        error.Ambiguous,
        tree.resolve(try address.parse("md:install"), &diagnostics),
    );
    try std.testing.expectEqual(@as(usize, 2), diagnostics.candidates.len);

    var missing: Diagnostics = .{};
    try std.testing.expectError(
        error.NotFound,
        tree.resolve(try address.parse("md:2.1"), &missing),
    );
    try std.testing.expect(missing.deepest != null);
    try std.testing.expect(address.eql(missing.deepest.?, try address.parse("md:2")));
}

test "resolve matches symbols exactly, by prefix, and by line" {
    const gpa = std.testing.allocator;
    var tree = Tree.init(gpa, testRoot(.{ .json_path = "$" }, 0, 100));
    defer tree.deinit();
    const arena = tree.allocator();
    const symbols = try arena.alloc(Unit, 3);
    symbols[0] = testUnit(
        .{ .symbol = .{ .name = "Parser.parse", .line = 10 } },
        .symbol,
        "parse",
        .{
            .start = 0,
            .end = 10,
            .line_start = 1,
            .line_end = 1,
        },
    );
    symbols[1] = testUnit(
        .{ .symbol = .{ .name = "Parser.parse", .line = 20 } },
        .symbol,
        "parse",
        .{
            .start = 20,
            .end = 30,
            .line_start = 2,
            .line_end = 2,
        },
    );
    symbols[2] = testUnit(.{ .symbol = .{ .name = "Parser.next", .line = 30 } }, .symbol, "next", .{
        .start = 30,
        .end = 40,
        .line_start = 3,
        .line_end = 3,
    });
    tree.root_unit.children = .{ .eager = symbols };

    var diagnostics: Diagnostics = .{};
    try std.testing.expectError(
        error.Ambiguous,
        tree.resolve(try address.parse("sym:Parser.parse"), &diagnostics),
    );
    try std.testing.expectEqual(@as(usize, 2), diagnostics.candidates.len);

    try expectSpan(&tree, "sym:Parser.parse@L20", symbols[1].span);
    try expectSpan(&tree, "sym:Parser.n", symbols[2].span);
    try std.testing.expectError(
        error.Ambiguous,
        tree.resolve(try address.parse("sym:Parser"), null),
    );
    try std.testing.expectError(
        error.NotFound,
        tree.resolve(try address.parse("sym:Missing.name"), null),
    );
}

/// A lazy resolver that yields JSON field children named by `labels`.
const JsonChildren = struct {
    labels: []const []const u8,
    index: usize = 0,

    fn next(context: *anyopaque, arena: Allocator) unit.ResolveError!?Unit {
        const self: *JsonChildren = @ptrCast(@alignCast(context));
        if (self.index >= self.labels.len) return null;
        const position = self.index;
        self.index += 1;
        const label = self.labels[position];
        const path = try std.fmt.allocPrint(arena, "$.{s}", .{label});
        const start: u64 = @as(u64, position) * 10;
        return testUnit(.{ .json_path = path }, .field, label, .{
            .start = start,
            .end = start + 10,
            .line_start = 1,
            .line_end = 1,
        });
    }
};

test "resolve materializes lazy children through the arena" {
    const gpa = std.testing.allocator;
    const labels = [_][]const u8{ "a", "b" };
    var resolver: JsonChildren = .{ .labels = &labels };
    var tree = Tree.init(gpa, testRoot(.{ .json_path = "$" }, 0, 100));
    defer tree.deinit();
    tree.root_unit.children = .{
        .lazy = .{ .context = &resolver, .next_fn = JsonChildren.next },
    };

    try expectSpan(&tree, "$.b", .{
        .start = 10,
        .end = 20,
        .line_start = 1,
        .line_end = 1,
    });
}

test "iterator yields units in pre-order" {
    const gpa = std.testing.allocator;
    var tree = Tree.init(gpa, testRoot(.{ .json_path = "$" }, 0, 100));
    defer tree.deinit();
    const arena = tree.allocator();

    const grandchildren = try arena.alloc(Unit, 2);
    grandchildren[0] = testUnit(.{ .json_path = "$.a[0]" }, .field, "a0", .{
        .start = 0,
        .end = 5,
        .line_start = 1,
        .line_end = 1,
    });
    grandchildren[1] = testUnit(.{ .json_path = "$.a[1]" }, .field, "a1", .{
        .start = 5,
        .end = 10,
        .line_start = 1,
        .line_end = 1,
    });
    var a = testUnit(.{ .json_path = "$.a" }, .array, "a", .{
        .start = 0,
        .end = 10,
        .line_start = 1,
        .line_end = 1,
    });
    a.children = .{ .eager = grandchildren };
    const b = testUnit(.{ .json_path = "$.b" }, .field, "b", .{
        .start = 10,
        .end = 20,
        .line_start = 2,
        .line_end = 2,
    });
    const tops = try arena.alloc(Unit, 2);
    tops[0] = a;
    tops[1] = b;
    tree.root_unit.children = .{ .eager = tops };

    var walk = tree.iterator();
    defer walk.deinit();
    const expected = [_][]const u8{ "root", "a", "a0", "a1", "b" };
    var index: usize = 0;
    while (try walk.next()) |item| {
        try std.testing.expectEqualStrings(expected[index], item.label);
        index += 1;
    }
    try std.testing.expectEqual(expected.len, index);
    // Exhaustion is stable.
    try std.testing.expect((try walk.next()) == null);
}

/// Builds random markdown heading trees for the round-trip property test.
const RandomHeadingTree = struct {
    arena: Allocator,
    random: std.Random,

    fn build(self: *RandomHeadingTree, number: []const u8, depth: u32) !Unit {
        const start = self.random.intRangeAtMost(u64, 0, 100_000);
        const length = self.random.intRangeAtMost(u64, 1, 1_000);
        var result = testUnit(
            .{ .markdown = .{ .heading = number } },
            .heading,
            number,
            .{ .start = start, .end = start + length, .line_start = 1, .line_end = 1 },
        );
        if (depth == 0) return result;
        const count = self.random.intRangeAtMost(usize, 0, 3);
        if (count == 0) return result;
        const children = try self.arena.alloc(Unit, count);
        for (children, 0..) |*child, index| {
            const child_number = try std.fmt.allocPrint(
                self.arena,
                "{s}.{d}",
                .{ number, index + 1 },
            );
            child.* = try self.build(child_number, depth - 1);
        }
        result.children = .{ .eager = children };
        return result;
    }
};

test "property: every iterator address resolves to its span" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x5c7a_7ee);
    const random = prng.random();
    for (0..20) |_| {
        var tree = Tree.init(gpa, testRoot(.{ .json_path = "$" }, 0, 100_000));
        defer tree.deinit();
        var builder: RandomHeadingTree = .{
            .arena = tree.allocator(),
            .random = random,
        };
        const top_count = random.intRangeAtMost(usize, 1, 3);
        const tops = try tree.allocator().alloc(Unit, top_count);
        for (tops, 0..) |*top, index| {
            const number = try std.fmt.allocPrint(tree.allocator(), "{d}", .{index + 1});
            top.* = try builder.build(number, 3);
        }
        tree.root_unit.children = .{ .eager = tops };

        var walk = tree.iterator();
        defer walk.deinit();
        while (try walk.next()) |item| {
            const resolved = try tree.resolve(item.addr, null);
            try std.testing.expectEqual(item.span.start, resolved.span.start);
            try std.testing.expectEqual(item.span.end, resolved.span.end);
        }
    }
}
