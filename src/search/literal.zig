//! Literal byte search: the first search engine behind scry's `find` verb.
//!
//! Searching is byte-oriented. A needle is a byte sequence and a match is a
//! byte range, so a multi-byte UTF-8 character is matched as its bytes and
//! nothing is decoded. With `Options.ignore_case` set, only ASCII letters
//! (`A`-`Z` and `a`-`z`) are folded; every other byte compares exactly. That
//! includes the continuation bytes of non-ASCII characters, so "É" does not
//! match "é". Unicode case folding belongs to the PCRE2 engine in
//! `search/regex.zig`, which works on characters rather than bytes.
//!
//! Matches are non-overlapping and ordered left to right: each `next` resumes
//! one byte past the previous match. An empty needle produces no matches at
//! all, because it would match at every position and any grouping or
//! truncation built on top of it would be meaningless.
//!
//! Nothing here allocates, and no input can make it panic.

const std = @import("std");
const assert = std.debug.assert;

/// Knobs for one search.
pub const Options = struct {
    /// Folds ASCII letters when comparing, so `A` matches `a`. Non-ASCII
    /// bytes still compare exactly.
    ignore_case: bool = false,
};

/// One match, as a half-open byte range of the haystack.
pub const Match = struct {
    /// Byte offset of the first matched byte.
    start: u64,
    /// Byte offset one past the last matched byte.
    end: u64,
};

/// Walks the non-overlapping matches of a needle in a haystack.
///
/// Borrows `haystack` and `needle`; both must outlive the iterator.
pub const Iterator = struct {
    haystack: []const u8,
    needle: []const u8,
    options: Options,
    /// Byte offset where the next search begins; always at most
    /// `haystack.len`.
    position: u64 = 0,

    /// Returns the next non-overlapping match, or null when none remains.
    ///
    /// Advances past each returned match. Returns null immediately for an
    /// empty needle, which is documented at the top of the file.
    pub fn next(self: *Iterator) ?Match {
        assert(self.position <= self.haystack.len);
        if (self.needle.len == 0) return null;
        if (self.needle.len > self.haystack.len) return null;

        const start: usize = @intCast(self.position);
        if (self.haystack.len - start < self.needle.len) return null;

        const index = searchFrom(self.haystack, self.needle, start, self.options) orelse {
            // Park at the end so later calls fail fast instead of rescanning.
            self.position = @intCast(self.haystack.len);
            return null;
        };
        const end = index + self.needle.len;
        self.position = @intCast(end);
        return .{ .start = @intCast(index), .end = @intCast(end) };
    }
};

/// Returns an iterator over the non-overlapping matches of `needle` in
/// `haystack`.
///
/// Borrows both slices; neither is copied.
pub fn find(haystack: []const u8, needle: []const u8, options: Options) Iterator {
    return .{ .haystack = haystack, .needle = needle, .options = options };
}

/// Returns how many non-overlapping matches `find` would yield.
pub fn count(haystack: []const u8, needle: []const u8, options: Options) u64 {
    var iterator = find(haystack, needle, options);
    var total: u64 = 0;
    while (iterator.next() != null) total += 1;
    return total;
}

/// Returns the offset of the first match of `needle` at or after `start`,
/// or null.
///
/// Asserts that `needle` is non-empty and `start` is within `haystack`.
fn searchFrom(haystack: []const u8, needle: []const u8, start: usize, options: Options) ?usize {
    assert(needle.len > 0);
    assert(start <= haystack.len);
    if (!options.ignore_case) {
        return std.mem.findPos(u8, haystack, start, needle);
    }
    var index = start;
    // `index` never passes `haystack.len`, so the subtraction cannot underflow.
    while (haystack.len - index >= needle.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index..][0..needle.len], needle)) return index;
    }
    return null;
}

test "finds a needle in the middle of a haystack" {
    var iterator = find("hello world", "world", .{});
    try std.testing.expectEqual(Match{ .start = 6, .end = 11 }, iterator.next().?);
    try std.testing.expectEqual(@as(?Match, null), iterator.next());
}

test "matches at the start and at the end are both reported" {
    var iterator = find("abcabc", "abc", .{});
    try std.testing.expectEqual(Match{ .start = 0, .end = 3 }, iterator.next().?);
    try std.testing.expectEqual(Match{ .start = 3, .end = 6 }, iterator.next().?);
    try std.testing.expectEqual(@as(?Match, null), iterator.next());
}

test "reports nothing when the needle is absent" {
    try std.testing.expectEqual(@as(u64, 0), count("hello", "xyz", .{}));
}

test "a needle longer than the haystack yields nothing" {
    try std.testing.expectEqual(@as(u64, 0), count("hi", "hello", .{}));
}

test "an empty haystack yields nothing" {
    try std.testing.expectEqual(@as(u64, 0), count("", "a", .{}));
}

test "an empty needle yields nothing" {
    var iterator = find("abc", "", .{});
    try std.testing.expectEqual(@as(?Match, null), iterator.next());
    try std.testing.expectEqual(@as(u64, 0), count("abc", "", .{}));
}

test "ignore-case folds ASCII letters" {
    var iterator = find("HeLLo", "hello", .{ .ignore_case = true });
    try std.testing.expectEqual(Match{ .start = 0, .end = 5 }, iterator.next().?);
    try std.testing.expectEqual(@as(?Match, null), iterator.next());
    try std.testing.expectEqual(@as(u64, 0), count("HeLLo", "hello", .{}));
}

test "ignore-case does not fold non-ASCII bytes" {
    // "É" and "é" differ only by case in Unicode, but their second bytes are
    // 0x89 and 0xA9, and only ASCII letters are folded.
    try std.testing.expectEqual(
        @as(u64, 0),
        count("\xc3\x89", "\xc3\xa9", .{ .ignore_case = true }),
    );
    try std.testing.expectEqual(
        @as(u64, 1),
        count("\xc3\xa9", "\xc3\xa9", .{ .ignore_case = true }),
    );
}

test "consecutive matches do not overlap" {
    var iterator = find("aaaa", "aa", .{});
    try std.testing.expectEqual(Match{ .start = 0, .end = 2 }, iterator.next().?);
    try std.testing.expectEqual(Match{ .start = 2, .end = 4 }, iterator.next().?);
    try std.testing.expectEqual(@as(?Match, null), iterator.next());

    // "aba" matches at 0, then search resumes at 3 and "ba" has no match.
    try std.testing.expectEqual(@as(u64, 1), count("ababa", "aba", .{}));
}

test "a needle equal to the haystack matches the whole thing" {
    var iterator = find("xyz", "xyz", .{});
    try std.testing.expectEqual(Match{ .start = 0, .end = 3 }, iterator.next().?);
    try std.testing.expectEqual(@as(?Match, null), iterator.next());
}

test "every match is exact, ordered, non-overlapping and counted" {
    var prng: std.Random.DefaultPrng = .init(0x5c2f_1a3d_9e77_b410);
    const random = prng.random();
    // A small alphabet with both cases and two non-ASCII bytes, so random
    // inputs produce real matches and exercise the folding rules.
    const alphabet = "abAB\xc3\xa9";

    for (0..500) |_| {
        var haystack_buf: [64]u8 = undefined;
        const haystack_len = random.uintLessThan(usize, haystack_buf.len + 1);
        const haystack = haystack_buf[0..haystack_len];
        for (haystack) |*byte| {
            byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        }

        var needle_buf: [8]u8 = undefined;
        const needle_len = random.uintLessThan(usize, needle_buf.len + 1);
        const needle = needle_buf[0..needle_len];
        for (needle) |*byte| {
            byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        }

        for ([_]Options{ .{}, .{ .ignore_case = true } }) |options| {
            var iterator = find(haystack, needle, options);
            var previous_end: u64 = 0;
            var found: u64 = 0;
            while (iterator.next()) |match| {
                try std.testing.expect(match.start >= previous_end);
                try std.testing.expect(match.end <= haystack.len);
                try std.testing.expectEqual(
                    @as(u64, @intCast(needle.len)),
                    match.end - match.start,
                );
                const sliced = haystack[@intCast(match.start)..@intCast(match.end)];
                if (options.ignore_case) {
                    try std.testing.expect(std.ascii.eqlIgnoreCase(sliced, needle));
                } else {
                    try std.testing.expectEqualStrings(needle, sliced);
                }
                previous_end = match.end;
                found += 1;
            }
            try std.testing.expectEqual(found, count(haystack, needle, options));
        }
    }
}
