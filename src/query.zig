//! One-pass aggregation over JSONL records.
//!
//! `run` walks newline-delimited JSON values once, applying an optional
//! `--where` filter and collecting every requested aggregation (count,
//! unique, range, nulls, by) in the same pass. Invalid lines are counted in
//! `Result.bad_records`, never fatal, and values are read with the span
//! tokenizer in `formats/json_spans.zig`, so no record is materialized as a
//! tree.
//!
//! Distinct-value maps are capped at `distinct_cap` entries. Once a map is
//! full, further values are dropped and the overflow is reported through
//! `Result.overflowed` and `UniqueResult.overflowed`, keeping memory bounded
//! on huge inputs.

const std = @import("std");
const mem = std.mem;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const json_spans = @import("formats/json_spans.zig");

/// Production default for the per-map distinct-value cap.
const default_distinct_cap: usize = 100_000;

/// Slots in `State.wanted`, one per consumer that can request a path.
const path_slots = 5;
const slot_where = 0;
const slot_by = 1;
const slot_unique = 2;
const slot_range = 3;
const slot_nulls = 4;

/// One filter condition: `path op value`, as in `--where message.role=user`.
pub const Where = struct {
    /// Dotted field path with optional array indices, as in `a.b[0].c`.
    path: []const u8,
    /// One of `=`, `!=`, `>`, `<`, `>=`, `<=`. An unknown operator never matches.
    op: []const u8,
    /// The right-hand side, compared according to the field's JSON type.
    value: []const u8,
};

/// What to aggregate in one pass. Every flag may be combined.
pub const Options = struct {
    /// Fill `Result.count` with the number of matching records.
    count: bool = false,
    /// Field path whose distinct values are counted.
    unique: ?[]const u8 = null,
    /// Field path whose numeric values are summarized as min and max.
    range: ?[]const u8 = null,
    /// Field path whose null and present values are counted.
    nulls: ?[]const u8 = null,
    /// Field path that groups matching records; the groups are `Result.groups`.
    by: ?[]const u8 = null,
    /// Keep only records whose field matches this condition.
    where: ?Where = null,
    /// Keep only the first `top` groups, after sorting.
    top: ?u64 = null,
    /// Maximum distinct values kept per map. The exported `distinct_cap` is
    /// the production default; tests lower it to exercise overflow cheaply.
    distinct_cap: usize = default_distinct_cap,
};

/// One distinct value and how many records carried it.
///
/// `value` is the exact JSON text of the value: a string keeps its quotes
/// and escapes, a number its spelling, and a container its inner whitespace.
pub const ValueCount = struct {
    value: []const u8,
    count: u64,
};

/// One `--by` group: the value and how many matching records carried it.
///
/// `value` is the exact JSON text of the value, as in `ValueCount.value`.
pub const Group = struct {
    value: []const u8,
    count: u64,
};

/// Outcome of `--unique`: the recorded values, their number, and whether
/// the distinct cap dropped some.
pub const UniqueResult = struct {
    /// Sorted by count descending, then value ascending.
    values: []const ValueCount,
    /// Number of distinct values recorded, at most the cap.
    distinct: u64,
    /// Whether a further distinct value was dropped at the cap.
    overflowed: bool,
};

/// Outcome of `--range`.
pub const RangeResult = struct {
    /// Smallest numeric value, or null when none was numeric.
    min: ?f64,
    /// Largest numeric value, or null when none was numeric.
    max: ?f64,
    /// How many values parsed as numbers.
    numeric: u64,
    /// How many present values were not numbers.
    non_numeric: u64,
};

/// Outcome of `--nulls`.
pub const NullResult = struct {
    /// How many values were JSON null.
    nulls: u64,
    /// How many values were present and not null.
    present: u64,
};

/// Everything one `run` observed.
///
/// Slices are owned by the arena passed to `run`, except value slices,
/// which borrow from `records` and stay valid as long as it does.
pub const Result = struct {
    /// Valid JSON records seen, non-object records included.
    records: u64,
    /// Non-blank lines that were not valid JSON.
    bad_records: u64,
    /// Records that passed the `where` filter.
    matched: u64,
    /// Matching records, when `Options.count` was set.
    count: ?u64,
    /// Distinct values, when `Options.unique` was set.
    unique: ?UniqueResult,
    /// Numeric summary, when `Options.range` was set.
    range: ?RangeResult,
    /// Null summary, when `Options.nulls` was set.
    nulls: ?NullResult,
    /// Groups sorted by count descending then value ascending, cut to `top`.
    groups: []const Group,
    /// Whether any distinct-value map hit its cap.
    overflowed: bool,
};

/// Production cap on distinct values per map (unique and by).
pub const distinct_cap: usize = default_distinct_cap;

/// Extra detail for errors that would otherwise be bare.
pub const Diagnostics = struct {
    /// The first valid record's text, filled on `error.MissingField` so the
    /// caller can render a schema hint.
    first_record: []const u8 = "",
};

/// Why `run` can fail: allocation, a record too broken for the span
/// scanner, or a requested path that never resolved.
pub const RunError = Allocator.Error || json_spans.ScanError || error{MissingField};

/// Aggregates `records`, newline-delimited JSON values, according to
/// `options`.
///
/// Blank lines are skipped. Invalid lines are counted in `Result.bad_records` and
/// never stop the pass. A line that is valid JSON but not an object is a record that
/// yields no fields. The `where` filter runs first; every aggregation then runs
/// on matching records in the same pass.
///
/// Field paths are dotted with optional array indices (`a.b[0].c`). Keys are
/// matched by decoded member name, so `café` in a record matches a path
/// containing the UTF-8 bytes of `café`. A key containing a literal dot cannot be
/// addressed.
///
/// Returns `error.MissingField` when a path requested for unique, range, nulls
/// or by never resolves in any matching record, after filling
/// `Diagnostics.first_record` when `diagnostics` is not null.
///
/// Caller owns the arena: everything allocated here is freed by deinitializing it.
pub fn run(
    arena: Allocator,
    records: []const u8,
    options: Options,
    diagnostics: ?*Diagnostics,
) RunError!Result {
    var state: State = .{
        .arena = arena,
        .options = options,
        .where = if (options.where) |where| prepareWhere(where) else null,
        .wanted = wantedPaths(options),
    };
    var first_record: []const u8 = "";
    var lines = mem.splitScalar(u8, records, '\n');
    while (lines.next()) |raw_line| {
        const line = mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (!isValidRecord(line)) {
            state.bad_records += 1;
            continue;
        }
        if (state.records == 0) first_record = line;
        state.records += 1;
        try state.process(line);
    }
    if (!state.pathsSeen()) {
        if (diagnostics) |diag| diag.first_record = first_record;
        return error.MissingField;
    }
    return state.finish();
}

/// A string-keyed count table; keys borrow from `records`.
const Map = std.StringHashMapUnmanaged(u64);

/// Which requested paths have resolved at least once.
const Seen = struct {
    unique: bool = false,
    range: bool = false,
    nulls: bool = false,
    by: bool = false,
};

/// Mutable state threaded through one pass.
const State = struct {
    arena: Allocator,
    options: Options,
    where: ?PreparedWhere = null,
    wanted: [path_slots]?[]const u8 = undefined,
    records: u64 = 0,
    bad_records: u64 = 0,
    matched: u64 = 0,
    unique: Map = .empty,
    groups: Map = .empty,
    unique_overflowed: bool = false,
    groups_overflowed: bool = false,
    range: RangeResult = .{ .min = null, .max = null, .numeric = 0, .non_numeric = 0 },
    nulls: NullResult = .{ .nulls = 0, .present = 0 },
    seen: Seen = .{},

    /// Filters one validated record, then feeds every requested aggregation.
    ///
    /// All wanted paths are resolved in one walk per container before the
    /// filter is applied, so even a record that fails `where` pays one walk
    /// rather than one walk per aggregation.
    fn process(self: *State, line: []const u8) RunError!void {
        var resolver: Resolver = .{ .text = line, .paths = self.wanted };
        try resolver.resolve();
        if (self.where) |where| {
            const span = resolver.spans[slot_where] orelse return;
            if (!matchesWhere(line, span, where)) return;
        }
        self.matched += 1;

        if (resolver.spans[slot_by]) |span| {
            self.seen.by = true;
            try addValue(
                self.arena,
                &self.groups,
                line,
                span,
                self.options.distinct_cap,
                &self.groups_overflowed,
            );
        }
        if (resolver.spans[slot_unique]) |span| {
            self.seen.unique = true;
            try addValue(
                self.arena,
                &self.unique,
                line,
                span,
                self.options.distinct_cap,
                &self.unique_overflowed,
            );
        }
        if (resolver.spans[slot_range]) |span| {
            self.seen.range = true;
            self.addRange(line, span);
        }
        if (resolver.spans[slot_nulls]) |span| {
            self.seen.nulls = true;
            if (isNull(line, span)) {
                self.nulls.nulls += 1;
            } else {
                self.nulls.present += 1;
            }
        }
    }

    /// Folds one present value into the numeric summary.
    fn addRange(self: *State, line: []const u8, span: json_spans.Span) void {
        const kind = json_spans.typeOf(line, span);
        if (kind == null or !mem.eql(u8, kind.?, "number")) {
            self.range.non_numeric += 1;
            return;
        }
        const number = std.fmt.parseFloat(f64, spanText(line, span)) catch {
            self.range.non_numeric += 1;
            return;
        };
        self.range.numeric += 1;
        self.range.min = if (self.range.min) |current| @min(current, number) else number;
        self.range.max = if (self.range.max) |current| @max(current, number) else number;
    }

    /// Returns whether every path requested for an aggregation resolved.
    fn pathsSeen(self: *const State) bool {
        const options = self.options;
        if (options.unique != null and !self.seen.unique) return false;
        if (options.range != null and !self.seen.range) return false;
        if (options.nulls != null and !self.seen.nulls) return false;
        if (options.by != null and !self.seen.by) return false;
        return true;
    }

    /// Builds the public result, sorting and truncating the maps.
    fn finish(self: *State) RunError!Result {
        var result: Result = .{
            .records = self.records,
            .bad_records = self.bad_records,
            .matched = self.matched,
            .count = if (self.options.count) self.matched else null,
            .unique = null,
            .range = null,
            .nulls = null,
            .groups = &.{},
            .overflowed = self.unique_overflowed or self.groups_overflowed,
        };
        if (self.options.unique != null) {
            result.unique = .{
                .values = try self.collectUnique(),
                .distinct = @intCast(self.unique.count()),
                .overflowed = self.unique_overflowed,
            };
        }
        if (self.options.range != null) result.range = self.range;
        if (self.options.nulls != null) result.nulls = self.nulls;
        if (self.options.by != null) result.groups = try self.collectGroups();
        return result;
    }

    /// Copies the unique table into a sorted slice owned by the arena.
    fn collectUnique(self: *State) Allocator.Error![]const ValueCount {
        const values = try self.arena.alloc(ValueCount, self.unique.count());
        var iterator = self.unique.iterator();
        var index: usize = 0;
        while (iterator.next()) |entry| : (index += 1) {
            values[index] = .{ .value = entry.key_ptr.*, .count = entry.value_ptr.* };
        }
        mem.sort(ValueCount, values, {}, valueCountLessThan);
        return values;
    }

    /// Copies the group table into a sorted slice, cut to `top` when given.
    fn collectGroups(self: *State) Allocator.Error![]const Group {
        const groups = try self.arena.alloc(Group, self.groups.count());
        var iterator = self.groups.iterator();
        var index: usize = 0;
        while (iterator.next()) |entry| : (index += 1) {
            groups[index] = .{ .value = entry.key_ptr.*, .count = entry.value_ptr.* };
        }
        mem.sort(Group, groups, {}, groupLessThan);
        const top = self.options.top orelse return groups;
        const keep: usize = @intCast(@min(top, groups.len));
        return groups[0..keep];
    }
};

/// Counts one value in `map`, dropping new values once the map holds
/// `cap` entries and setting `overflowed`.
fn addValue(
    arena: Allocator,
    map: *Map,
    line: []const u8,
    span: json_spans.Span,
    cap: usize,
    overflowed: *bool,
) Allocator.Error!void {
    const value = spanText(line, span);
    if (map.getPtr(value)) |count| {
        count.* += 1;
        return;
    }
    if (map.count() >= cap) {
        overflowed.* = true;
        return;
    }
    try map.put(arena, value, 1);
}

/// Sorts unique values by count descending, then value ascending.
fn valueCountLessThan(_: void, left: ValueCount, right: ValueCount) bool {
    if (left.count != right.count) return left.count > right.count;
    return mem.lessThan(u8, left.value, right.value);
}

/// Sorts groups by count descending, then value ascending.
fn groupLessThan(_: void, left: Group, right: Group) bool {
    if (left.count != right.count) return left.count > right.count;
    return mem.lessThan(u8, left.value, right.value);
}

/// Validates one non-blank line as exactly one JSON value.
fn isValidRecord(line: []const u8) bool {
    var tokenizer = json_spans.Tokenizer.init(line);
    while (true) {
        const token = tokenizer.next(null) catch return false;
        if (token == null) return true;
    }
}

/// Collects the paths one record may need into their slots.
fn wantedPaths(options: Options) [path_slots]?[]const u8 {
    return .{
        if (options.where) |where| where.path else null,
        options.by,
        options.unique,
        options.range,
        options.nulls,
    };
}

/// One container still to walk, with the slots whose next step lives in it.
const Frame = struct {
    span: json_spans.Span,
    wanted: u8,
};

/// Resolves every wanted path in one walk of each container.
///
/// This replaces one root-to-leaf walk per path: the members of a container
/// are tokenized once and matched against every path that reaches it, so the
/// where path and each aggregation share their scans of common prefixes.
/// A slot whose path is absent is ignored; its span stays null.
///
/// The walk is iterative with a fixed stack. Each live frame holds a
/// nonempty, disjoint set of slots, so at most `path_slots` frames exist at
/// once and no allocation is needed.
const Resolver = struct {
    text: []const u8,
    paths: [path_slots]?[]const u8,
    steps: [path_slots]PathIterator = undefined,
    spans: [path_slots]?json_spans.Span = undefined,

    /// Fills `spans` for every path present in `paths`.
    fn resolve(self: *Resolver) json_spans.ScanError!void {
        for (&self.spans) |*span| span.* = null;
        var root: u8 = 0;
        for (self.paths, 0..) |path, slot| {
            const text = path orelse continue;
            self.steps[slot] = .{ .text = text };
            root |= bit(slot);
        }
        var stack: [path_slots]Frame = undefined;
        var depth: usize = 0;
        stack[depth] = .{
            .span = .{ .start = 0, .end = self.text.len },
            .wanted = root,
        };
        depth += 1;
        while (depth > 0) {
            depth -= 1;
            var frame = stack[depth];
            // Consume one step per wanted slot; an exhausted path resolves here.
            var pending: [path_slots]?Step = @splat(null);
            var slot: usize = 0;
            while (slot < path_slots) : (slot += 1) {
                const mask = bit(slot);
                if (frame.wanted & mask == 0) continue;
                if (self.steps[slot].next()) |step| {
                    pending[slot] = step;
                } else {
                    self.spans[slot] = frame.span;
                    frame.wanted &= ~mask;
                }
            }
            if (frame.wanted == 0) continue;
            const kind = json_spans.typeOf(self.text, frame.span) orelse continue;
            if (mem.eql(u8, kind, "object")) {
                var cursor: u64 = frame.span.start + 1;
                while (try json_spans.nextChild(self.text, &cursor, null)) |child| {
                    const key = child.key orelse continue;
                    const matched = self.matchFields(frame.wanted, pending, key);
                    frame.wanted &= ~matched;
                    if (matched != 0) {
                        assert(depth < path_slots);
                        stack[depth] = .{ .span = child.value, .wanted = matched };
                        depth += 1;
                    }
                    if (frame.wanted == 0) break;
                }
            } else if (mem.eql(u8, kind, "array")) {
                var cursor: u64 = frame.span.start + 1;
                var position: u64 = 0;
                while (try json_spans.nextChild(self.text, &cursor, null)) |child| {
                    const matched = matchIndexes(frame.wanted, pending, position);
                    frame.wanted &= ~matched;
                    if (matched != 0) {
                        assert(depth < path_slots);
                        stack[depth] = .{ .span = child.value, .wanted = matched };
                        depth += 1;
                    }
                    position += 1;
                    if (frame.wanted == 0) break;
                }
            }
        }
    }

    /// Returns the wanted slots whose next step is the field named by `key`.
    fn matchFields(
        self: *Resolver,
        wanted: u8,
        pending: [path_slots]?Step,
        key: json_spans.Span,
    ) u8 {
        var matched: u8 = 0;
        var slot: usize = 0;
        while (slot < path_slots) : (slot += 1) {
            const mask = bit(slot);
            if (wanted & mask == 0) continue;
            const step = pending[slot] orelse continue;
            switch (step) {
                .field => |name| {
                    if (stringOrder(spanText(self.text, key), name) != .eq) continue;
                    matched |= mask;
                },
                .index => {},
            }
        }
        return matched;
    }

    /// Returns the wanted slots whose next step is the array index `position`.
    fn matchIndexes(
        wanted: u8,
        pending: [path_slots]?Step,
        position: u64,
    ) u8 {
        var matched: u8 = 0;
        var slot: usize = 0;
        while (slot < path_slots) : (slot += 1) {
            const mask = bit(slot);
            if (wanted & mask == 0) continue;
            const step = pending[slot] orelse continue;
            switch (step) {
                .index => |index| {
                    if (index != position) continue;
                    matched |= mask;
                },
                .field => {},
            }
        }
        return matched;
    }

    /// Returns the mask for one slot.
    fn bit(slot: usize) u8 {
        return @as(u8, 1) << @intCast(slot);
    }
};

/// One step of a dotted field path.
const Step = union(enum) {
    field: []const u8,
    index: u64,
};

/// Walks `a.b[0].c` one step at a time.
///
/// A malformed path simply yields no more steps, so it resolves as a missing
/// field instead of an error.
const PathIterator = struct {
    text: []const u8,
    index: usize = 0,

    fn next(self: *PathIterator) ?Step {
        if (self.index >= self.text.len) return null;
        if (self.text[self.index] == '.') {
            self.index += 1;
            if (self.index >= self.text.len) return null;
        }
        if (self.text[self.index] == '[') {
            const close = mem.indexOfScalarPos(u8, self.text, self.index, ']') orelse {
                self.index = self.text.len;
                return null;
            };
            const digits = self.text[self.index + 1 .. close];
            self.index = close + 1;
            const position = std.fmt.parseInt(u64, digits, 10) catch return null;
            return .{ .index = position };
        }
        const start = self.index;
        while (self.index < self.text.len) : (self.index += 1) {
            const byte = self.text[self.index];
            if (byte == '.' or byte == '[') break;
        }
        if (self.index == start) return null;
        return .{ .field = self.text[start..self.index] };
    }
};

/// The comparison operators `--where` understands.
const Operator = enum { eq, ne, gt, lt, ge, le };

/// Maps an operator spelling to its tag, or null when it is unknown.
fn parseOperator(text: []const u8) ?Operator {
    if (mem.eql(u8, text, "=")) return .eq;
    if (mem.eql(u8, text, "!=")) return .ne;
    if (mem.eql(u8, text, ">")) return .gt;
    if (mem.eql(u8, text, "<")) return .lt;
    if (mem.eql(u8, text, ">=")) return .ge;
    if (mem.eql(u8, text, "<=")) return .le;
    return null;
}

/// A `Where` resolved once per command.
///
/// The operator and the right-hand side's numeric, boolean and null forms no
/// longer depend on the record, so they are parsed before the loop instead of
/// on every record.
const PreparedWhere = struct {
    operator: ?Operator,
    number: ?f64,
    boolean: ?bool,
    null_literal: bool,
    value: []const u8,
};

/// Resolves `where`'s operator and comparison value once.
fn prepareWhere(where: Where) PreparedWhere {
    return .{
        .operator = parseOperator(where.op),
        .number = std.fmt.parseFloat(f64, where.value) catch null,
        .boolean = parseBool(where.value),
        .null_literal = mem.eql(u8, where.value, "null"),
        .value = where.value,
    };
}

/// Applies the where filter to one present field value.
///
/// Numbers compare as f64, so a non-numeric right-hand side never matches a
/// numeric field. Strings compare bytewise by decoded content, booleans as
/// true and false, and null only with `=` and `!=`. Objects and arrays
/// compare by raw bytes for equality only; ordering against them never
/// matches.
fn matchesWhere(line: []const u8, span: json_spans.Span, where: PreparedWhere) bool {
    const operator = where.operator orelse return false;
    const kind = json_spans.typeOf(line, span) orelse return false;
    const raw = spanText(line, span);
    if (mem.eql(u8, kind, "number")) {
        const field_value = std.fmt.parseFloat(f64, raw) catch return false;
        const where_value = where.number orelse return false;
        return compareScalar(f64, field_value, where_value, operator);
    }
    if (mem.eql(u8, kind, "string")) {
        return compareOrder(stringOrder(raw, where.value), operator);
    }
    if (mem.eql(u8, kind, "boolean")) {
        const field_value = parseBool(raw) orelse return false;
        const where_value = where.boolean orelse return false;
        return switch (operator) {
            .eq => field_value == where_value,
            .ne => field_value != where_value,
            else => false,
        };
    }
    if (mem.eql(u8, kind, "null")) {
        return switch (operator) {
            .eq => where.null_literal,
            .ne => !where.null_literal,
            else => false,
        };
    }
    return switch (operator) {
        .eq => mem.eql(u8, raw, where.value),
        .ne => !mem.eql(u8, raw, where.value),
        else => false,
    };
}

/// Compares two scalars with the requested operator.
fn compareScalar(
    comptime T: type,
    field_value: T,
    where_value: T,
    operator: Operator,
) bool {
    return switch (operator) {
        .eq => field_value == where_value,
        .ne => field_value != where_value,
        .gt => field_value > where_value,
        .lt => field_value < where_value,
        .ge => field_value >= where_value,
        .le => field_value <= where_value,
    };
}

/// Turns a three-way order into a predicate for the requested operator.
fn compareOrder(order: std.math.Order, operator: Operator) bool {
    return switch (operator) {
        .eq => order == .eq,
        .ne => order != .eq,
        .gt => order == .gt,
        .lt => order == .lt,
        .ge => order != .lt,
        .le => order != .gt,
    };
}

/// Parses the two JSON boolean literals.
fn parseBool(text: []const u8) ?bool {
    if (mem.eql(u8, text, "true")) return true;
    if (mem.eql(u8, text, "false")) return false;
    return null;
}

/// Lexicographically orders the decoded content of a raw JSON string span
/// against plain bytes.
fn stringOrder(raw: []const u8, expected: []const u8) std.math.Order {
    var decoder = StringDecoder.init(raw);
    var index: usize = 0;
    while (decoder.next()) |byte| {
        if (index >= expected.len) return .gt;
        const want = expected[index];
        if (byte != want) return if (byte < want) .lt else .gt;
        index += 1;
    }
    if (index < expected.len) return .lt;
    return .eq;
}

/// Returns the bytes of `span` inside `text`.
fn spanText(text: []const u8, span: json_spans.Span) []const u8 {
    assert(span.end <= text.len);
    return text[@intCast(span.start)..@intCast(span.end)];
}

/// Returns whether the value in `span` is the JSON null literal.
fn isNull(line: []const u8, span: json_spans.Span) bool {
    const kind = json_spans.typeOf(line, span) orelse return false;
    return mem.eql(u8, kind, "null");
}

/// Decodes a raw JSON string span, quotes included, one byte at a time.
///
/// The span comes from the span tokenizer, which already validated it, so a
/// malformed span simply ends the stream early rather than failing.
const StringDecoder = struct {
    raw: []const u8,
    index: usize,
    pending: [4]u8 = undefined,
    pending_len: u8 = 0,
    pending_index: u8 = 0,

    /// Starts just inside the opening quote; the closing quote ends the stream.
    fn init(raw: []const u8) StringDecoder {
        return .{ .raw = raw, .index = 1 };
    }

    /// Returns the next decoded byte, or null at the end of the string.
    fn next(self: *StringDecoder) ?u8 {
        if (self.pending_index < self.pending_len) {
            const byte = self.pending[self.pending_index];
            self.pending_index += 1;
            return byte;
        }
        // The closing quote is the last byte, so index + 1 >= len means we are
        // on it (or past a malformed span).
        if (self.index + 1 >= self.raw.len) return null;
        const byte = self.raw[self.index];
        if (byte != '\\') {
            self.index += 1;
            return byte;
        }
        const escape = self.raw[self.index + 1];
        self.index += 2;
        switch (escape) {
            '"' => return '"',
            '\\' => return '\\',
            '/' => return '/',
            'b' => return 0x08,
            'f' => return 0x0c,
            'n' => return '\n',
            'r' => return '\r',
            't' => return '\t',
            'u' => {
                var code: u21 = self.readHex4();
                if (code >= 0xd800 and code <= 0xdbff) {
                    // A validated span guarantees a paired low surrogate.
                    self.index += 2;
                    const low: u21 = self.readHex4();
                    code = 0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00);
                }
                const length = std.unicode.utf8Encode(code, &self.pending) catch return null;
                self.pending_len = @intCast(length);
                self.pending_index = 1;
                return self.pending[0];
            },
            else => return null,
        }
    }

    /// Reads four hex digits as a UTF-16 code unit and advances past them.
    /// Malformed digits yield 0, which a validated span never has.
    fn readHex4(self: *StringDecoder) u21 {
        var value: u21 = 0;
        var offset: usize = 0;
        while (offset < 4) : (offset += 1) {
            const position = self.index + offset;
            if (position >= self.raw.len) return 0;
            const byte = self.raw[position];
            const digit: u21 = switch (byte) {
                '0'...'9' => @as(u21, byte - '0'),
                'a'...'f' => @as(u21, byte - 'a' + 10),
                'A'...'F' => @as(u21, byte - 'A' + 10),
                else => 0,
            };
            value = value * 16 + digit;
        }
        self.index += 4;
        return value;
    }
};

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

/// Records exercising every flag: nested objects, a null, a missing field, an
/// invalid line, and non-object records.
const mixed =
    \\{"id":1,"message":{"role":"user","content":"hello"},"score":10,"tag":"a"}
    \\{"id":2,"message":{"role":"assistant","content":"hi there"},"score":20.5,"tag":"b"}
    \\{"id":3,"message":{"role":"user"},"score":30,"tag":"a","extra":null}
    \\{"id":4,"message":{"role":"tool","content":"error"},"score":null,"tag":"c"}
    \\{"id":5,"tag":"a"}
    \\not json
    \\[1,2,3]
    \\"scalar"
    \\{"id":6,"message":{"role":"user"},"score":5,"tag":"a"}
;

test "count reports records, bad lines and matches" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const result = try run(arena_state.allocator(), mixed, .{ .count = true }, null);
    try expectEqual(@as(u64, 8), result.records);
    try expectEqual(@as(u64, 1), result.bad_records);
    try expectEqual(@as(u64, 8), result.matched);
    try expectEqual(@as(u64, 8), result.count.?);
    try expectEqual(@as(usize, 0), result.groups.len);
}

test "where filters by nested fields and operators" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const user = try run(arena, mixed, .{
        .count = true,
        .where = .{ .path = "message.role", .op = "=", .value = "user" },
    }, null);
    try expectEqual(@as(u64, 3), user.matched);

    const high = try run(arena, mixed, .{
        .where = .{ .path = "score", .op = ">", .value = "15" },
    }, null);
    try expectEqual(@as(u64, 2), high.matched);

    const at_least = try run(arena, mixed, .{
        .where = .{ .path = "score", .op = ">=", .value = "10" },
    }, null);
    try expectEqual(@as(u64, 3), at_least.matched);

    const not_a = try run(arena, mixed, .{
        .where = .{ .path = "tag", .op = "!=", .value = "a" },
    }, null);
    try expectEqual(@as(u64, 2), not_a.matched);

    const above_a = try run(arena, mixed, .{
        .where = .{ .path = "tag", .op = ">", .value = "a" },
    }, null);
    try expectEqual(@as(u64, 2), above_a.matched);
}

test "where treats missing fields and unparsable values as non-matches" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const missing = try run(arena, mixed, .{
        .where = .{ .path = "nope", .op = "=", .value = "1" },
    }, null);
    try expectEqual(@as(u64, 0), missing.matched);

    const mismatch = try run(arena, mixed, .{
        .where = .{ .path = "score", .op = "=", .value = "abc" },
    }, null);
    try expectEqual(@as(u64, 0), mismatch.matched);

    const unknown = try run(arena, mixed, .{
        .where = .{ .path = "score", .op = "~", .value = "1" },
    }, null);
    try expectEqual(@as(u64, 0), unknown.matched);
}

test "where compares booleans and nulls" {
    const scalars =
        \\{"flag":true,"note":null}
        \\{"flag":false,"note":"x"}
    ;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const flagged = try run(arena, scalars, .{
        .where = .{ .path = "flag", .op = "=", .value = "true" },
    }, null);
    try expectEqual(@as(u64, 1), flagged.matched);

    const nulls = try run(arena, scalars, .{
        .where = .{ .path = "note", .op = "=", .value = "null" },
    }, null);
    try expectEqual(@as(u64, 1), nulls.matched);

    const not_nulls = try run(arena, scalars, .{
        .where = .{ .path = "note", .op = "!=", .value = "null" },
    }, null);
    try expectEqual(@as(u64, 1), not_nulls.matched);
}

test "unique counts distinct values sorted by count then value" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const result = try run(arena_state.allocator(), mixed, .{ .unique = "tag" }, null);
    const unique = result.unique.?;
    try expectEqual(@as(u64, 3), unique.distinct);
    try expect(!unique.overflowed);
    try expectEqual(@as(usize, 3), unique.values.len);
    try expectEqualStrings("\"a\"", unique.values[0].value);
    try expectEqual(@as(u64, 4), unique.values[0].count);
    try expectEqualStrings("\"b\"", unique.values[1].value);
    try expectEqual(@as(u64, 1), unique.values[1].count);
    try expectEqualStrings("\"c\"", unique.values[2].value);
}

test "by groups and top cuts after sorting" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const all = try run(arena, mixed, .{ .by = "tag" }, null);
    try expectEqual(@as(usize, 3), all.groups.len);
    try expectEqualStrings("\"a\"", all.groups[0].value);
    try expectEqual(@as(u64, 4), all.groups[0].count);
    try expectEqualStrings("\"b\"", all.groups[1].value);
    try expectEqual(@as(u64, 1), all.groups[1].count);
    try expectEqualStrings("\"c\"", all.groups[2].value);

    const filtered = try run(arena, mixed, .{
        .by = "tag",
        .top = 1,
        .where = .{ .path = "score", .op = ">", .value = "5" },
    }, null);
    try expectEqual(@as(usize, 1), filtered.groups.len);
    try expectEqualStrings("\"a\"", filtered.groups[0].value);
    try expectEqual(@as(u64, 2), filtered.groups[0].count);
}

test "range tracks numeric bounds and non-numeric values" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const result = try run(arena_state.allocator(), mixed, .{ .range = "score" }, null);
    const range = result.range.?;
    try expectEqual(@as(?f64, 5.0), range.min);
    try expectEqual(@as(?f64, 30.0), range.max);
    try expectEqual(@as(u64, 4), range.numeric);
    try expectEqual(@as(u64, 1), range.non_numeric);
}

test "nulls counts null and present values" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const result = try run(arena_state.allocator(), mixed, .{ .nulls = "score" }, null);
    try expectEqual(@as(u64, 1), result.nulls.?.nulls);
    try expectEqual(@as(u64, 4), result.nulls.?.present);
}

test "flags combine in one pass" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const options: Options = .{
        .count = true,
        .unique = "id",
        .range = "score",
        .nulls = "extra",
        .by = "tag",
        .where = .{ .path = "message.role", .op = "=", .value = "user" },
    };
    const result = try run(arena_state.allocator(), mixed, options, null);

    try expectEqual(@as(u64, 3), result.matched);
    try expectEqual(@as(u64, 3), result.count.?);
    try expectEqual(@as(u64, 3), result.unique.?.distinct);
    try expectEqualStrings("1", result.unique.?.values[0].value);
    try expectEqualStrings("3", result.unique.?.values[1].value);
    try expectEqualStrings("6", result.unique.?.values[2].value);
    try expectEqual(@as(?f64, 5.0), result.range.?.min);
    try expectEqual(@as(?f64, 30.0), result.range.?.max);
    try expectEqual(@as(u64, 3), result.range.?.numeric);
    try expectEqual(@as(u64, 0), result.range.?.non_numeric);
    try expectEqual(@as(u64, 1), result.nulls.?.nulls);
    try expectEqual(@as(u64, 0), result.nulls.?.present);
    try expectEqual(@as(usize, 1), result.groups.len);
    try expectEqualStrings("\"a\"", result.groups[0].value);
    try expectEqual(@as(u64, 3), result.groups[0].count);
}

test "paths index arrays" {
    const nested =
        \\{"a":{"b":[{"c":1},{"c":2}]}}
        \\{"a":{"b":[{"c":3}]}}
        \\[10,20]
    ;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const second = try run(arena, nested, .{ .range = "a.b[1].c" }, null);
    try expectEqual(@as(?f64, 2.0), second.range.?.min);
    try expectEqual(@as(?f64, 2.0), second.range.?.max);
    try expectEqual(@as(u64, 1), second.range.?.numeric);

    const root = try run(arena, nested, .{ .unique = "[1]" }, null);
    try expectEqual(@as(u64, 1), root.unique.?.distinct);
    try expectEqualStrings("20", root.unique.?.values[0].value);
}

test "keys match by decoded name" {
    const escaped =
        \\{"caf\u00e9":1,"a\"b":2,"plain":3}
    ;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const unicode = try run(arena, escaped, .{ .unique = "café" }, null);
    try expectEqual(@as(u64, 1), unicode.unique.?.distinct);
    try expectEqualStrings("1", unicode.unique.?.values[0].value);

    const quote = try run(arena, escaped, .{ .unique = "a\"b" }, null);
    try expectEqual(@as(u64, 1), quote.unique.?.distinct);
    try expectEqualStrings("2", quote.unique.?.values[0].value);
}

test "a path that never appears is a missing field with the first record" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostics: Diagnostics = .{};
    const first_line = mixed[0..mem.indexOfScalar(u8, mixed, '\n').?];
    try expectError(error.MissingField, run(
        arena_state.allocator(),
        mixed,
        .{ .unique = "nope" },
        &diagnostics,
    ));
    try expectEqualStrings(first_line, diagnostics.first_record);
}

test "non-object records are records without fields" {
    const non_objects =
        \\[1,2]
        \\"text"
        \\42
        \\null
        \\true
    ;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const result = try run(arena_state.allocator(), non_objects, .{ .count = true }, null);
    try expectEqual(@as(u64, 5), result.records);
    try expectEqual(@as(u64, 5), result.matched);
    try expectEqual(@as(u64, 5), result.count.?);
}

test "distinct cap drops new values and flags overflow" {
    const gpa = std.testing.allocator;
    var corpus: std.ArrayList(u8) = .empty;
    defer corpus.deinit(gpa);
    const cap: usize = 8;
    var line_buffer: [64]u8 = undefined;
    for (0..cap + 1) |index| {
        const line = try std.fmt.bufPrint(&line_buffer, "{{\"v\":{d}}}\n", .{index});
        try corpus.appendSlice(gpa, line);
    }

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const result = try run(arena_state.allocator(), corpus.items, .{
        .unique = "v",
        .by = "v",
        .distinct_cap = cap,
    }, null);
    try expect(result.overflowed);
    try expect(result.unique.?.overflowed);
    try expectEqual(@as(u64, @intCast(cap)), result.unique.?.distinct);
    try expectEqual(cap, result.unique.?.values.len);
    try expectEqual(cap, result.groups.len);
}

test "where with two aggregates shares one walk and skips a missing unique field" {
    const records =
        \\{"type":"user","sessionId":"a","message":{"role":"user"},"score":1}
        \\{"type":"user","sessionId":"b","message":{"role":"user"},"score":2}
        \\{"type":"user","message":{"role":"user"},"score":3}
        \\{"type":"assistant","sessionId":"c","message":{"role":"user"},"score":4}
        \\{"type":"user","sessionId":"a","message":{"role":"assistant"},"score":5}
    ;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const result = try run(arena_state.allocator(), records, .{
        .count = true,
        .unique = "sessionId",
        .by = "message.role",
        .where = .{ .path = "type", .op = "=", .value = "user" },
    }, null);

    try expectEqual(@as(u64, 5), result.records);
    try expectEqual(@as(u64, 0), result.bad_records);
    try expectEqual(@as(u64, 4), result.matched);
    try expectEqual(@as(u64, 4), result.count.?);
    // The third record matches but has no sessionId: it counts as matched and
    // as a group member, not as a unique value.
    try expectEqual(@as(u64, 2), result.unique.?.distinct);
    try expectEqual(@as(usize, 2), result.unique.?.values.len);
    try expectEqualStrings("\"a\"", result.unique.?.values[0].value);
    try expectEqual(@as(u64, 2), result.unique.?.values[0].count);
    try expectEqualStrings("\"b\"", result.unique.?.values[1].value);
    try expectEqual(@as(u64, 1), result.unique.?.values[1].count);
    try expectEqual(@as(usize, 2), result.groups.len);
    try expectEqualStrings("\"user\"", result.groups[0].value);
    try expectEqual(@as(u64, 3), result.groups[0].count);
    try expectEqualStrings("\"assistant\"", result.groups[1].value);
    try expectEqual(@as(u64, 1), result.groups[1].count);
}

test "where on a nested path shares the walk with an aggregate" {
    const records =
        \\{"type":"user","sessionId":"a","message":{"role":"user"}}
        \\{"type":"user","sessionId":"b","message":{"role":"user"}}
        \\{"type":"user","sessionId":"c","message":{"role":"assistant"}}
        \\{"type":"user","message":{"role":"user"}}
    ;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const result = try run(arena_state.allocator(), records, .{
        .count = true,
        .unique = "sessionId",
        .where = .{ .path = "message.role", .op = "=", .value = "user" },
    }, null);

    try expectEqual(@as(u64, 3), result.matched);
    try expectEqual(@as(u64, 3), result.count.?);
    // The fourth record matches but has no sessionId, so only a and b appear.
    try expectEqual(@as(u64, 2), result.unique.?.distinct);
    try expectEqualStrings("\"a\"", result.unique.?.values[0].value);
    try expectEqualStrings("\"b\"", result.unique.?.values[1].value);
}

test "property: count, group and unique totals agree" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5c17_0001);
    const random = prng.random();
    var corpus: std.ArrayList(u8) = .empty;
    defer corpus.deinit(gpa);
    var line_buffer: [128]u8 = undefined;
    var object_count: u64 = 0;
    const record_count: usize = 200;
    for (0..record_count) |index| {
        // Every thirteenth line is invalid, so records and bad lines both appear.
        if (index % 13 == 12) {
            try corpus.appendSlice(gpa, "not json\n");
            continue;
        }
        const key = random.uintLessThan(u32, 7);
        const text = random.uintLessThan(u32, 5);
        const line = try std.fmt.bufPrint(
            &line_buffer,
            "{{\"k\":{d},\"s\":\"v{d}\"}}\n",
            .{ key, text },
        );
        try corpus.appendSlice(gpa, line);
        object_count += 1;
    }

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const counted = try run(arena, corpus.items, .{ .count = true }, null);
    try expectEqual(object_count, counted.count.?);
    try expectEqual(object_count, counted.matched);
    try expectEqual(object_count, counted.records);

    const grouped = try run(arena, corpus.items, .{ .by = "k" }, null);
    var group_total: u64 = 0;
    for (grouped.groups) |group| group_total += group.count;
    try expectEqual(grouped.matched, group_total);

    const unique = try run(arena, corpus.items, .{ .unique = "k" }, null);
    try expect(!unique.unique.?.overflowed);
    var unique_total: u64 = 0;
    for (unique.unique.?.values) |value| unique_total += value.count;
    try expectEqual(unique.matched, unique_total);
}
