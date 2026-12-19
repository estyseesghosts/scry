//! PCRE2 wrapper: the regex engine behind scry's `find` verb.
//!
//! PCRE2 is a C library, so this file is the one place its names appear. The
//! `extern` declarations keep the C symbols (`pcre2_compile_8` and friends) and
//! the opaque handle types; everything above them speaks Zig - slices in, byte
//! offsets out, error unions instead of return codes.
//!
//! Matching is byte-oriented: the subject is never UTF-8 validated, and `Match`
//! offsets are byte offsets. A multi-byte character counts as its bytes, so a
//! match after one is shifted by the extra bytes.
//!
//! Zero-length matches are allowed. `Regex.find` returns a zero-length match at
//! offset `p` as `p..p`; a caller that loops must pass `p + 1` as the next
//! start, which always makes progress. Once `start` passes the subject length,
//! `find` returns `error.InvalidOffset`.
//!
//! The tests need the C library: `zig test src/search/regex.zig -lc -lpcre2-8`.

const std = @import("std");
const Allocator = std.mem.Allocator;

// Opaque mirrors of the C typedefs in pcre2.h. They are pointer-only handles;
// the C names stay at this boundary and never reach the public API.
const pcre2_code = opaque {};
const pcre2_compile_context = opaque {};
const pcre2_general_context = opaque {};
const pcre2_match_context = opaque {};
const pcre2_match_data = opaque {};

// The 8-bit PCRE2 entry points, named exactly as pcre2.h declares them after
// macro expansion. Types are u8-based and ABI-compatible with the header's.
extern fn pcre2_compile_8(
    pattern: [*]const u8,
    length: usize,
    options: u32,
    error_code: *c_int,
    error_offset: *usize,
    compile_context: ?*pcre2_compile_context,
) ?*pcre2_code;

extern fn pcre2_jit_compile_8(code: *pcre2_code, options: u32) c_int;

extern fn pcre2_code_free_8(code: *pcre2_code) void;

extern fn pcre2_match_data_create_from_pattern_8(
    code: *const pcre2_code,
    general_context: ?*pcre2_general_context,
) ?*pcre2_match_data;

extern fn pcre2_match_data_free_8(match_data: *pcre2_match_data) void;

extern fn pcre2_match_8(
    code: *const pcre2_code,
    subject: [*]const u8,
    length: usize,
    start_offset: usize,
    options: u32,
    match_data: *pcre2_match_data,
    match_context: ?*pcre2_match_context,
) c_int;

extern fn pcre2_get_ovector_pointer_8(match_data: *pcre2_match_data) [*]usize;

extern fn pcre2_get_error_message_8(
    error_code: c_int,
    buffer: [*]u8,
    buffer_len: usize,
) c_int;

/// `PCRE2_CASELESS`: fold case while matching.
const option_caseless: u32 = 0x0000_0008;

/// `PCRE2_MULTILINE`: `^` and `$` also match around internal newlines.
const option_multiline: u32 = 0x0000_0400;

/// `PCRE2_JIT_COMPLETE`: JIT-compile the whole pattern, not just the start.
const option_jit_complete: u32 = 0x0000_0001;

/// `PCRE2_ERROR_NOMATCH`: the match call found nothing.
const error_nomatch: c_int = -1;

/// `PCRE2_ERROR_MATCHLIMIT`: the backtracking limit was hit.
const error_match_limit: c_int = -47;

/// `PCRE2_ERROR_NOMEMORY`: PCRE2 could not allocate.
const error_no_memory: c_int = -48;

/// `PCRE2_ERROR_DEPTHLIMIT`: the nesting depth limit was hit.
const error_depth_limit: c_int = -53;

/// `PCRE2_UNSET`: an offset the match did not fill in.
const offset_unset: usize = std.math.maxInt(usize);

/// The longest PCRE2 error message kept, in bytes. Every message PCRE2 ships
/// is far shorter; a longer one would be dropped rather than truncated.
pub const message_max = 256;

/// Knobs for compiling a pattern.
pub const Options = struct {
    /// Folds case, so `A` matches `a` (`PCRE2_CASELESS`).
    ignore_case: bool = false,
    /// Makes `^` and `$` match at internal line breaks too
    /// (`PCRE2_MULTILINE`).
    multiline: bool = false,
};

/// Why compiling a pattern failed.
pub const CompileError = error{
    /// The pattern did not compile; `Diagnostics`, when requested, holds the
    /// PCRE2 offset and message.
    InvalidPattern,
    /// PCRE2 could not allocate the compiled pattern or its match data.
    OutOfMemory,
};

/// Why matching failed, other than a plain no-match, which is `null`.
pub const MatchError = error{
    /// `start` was past the end of the subject.
    InvalidOffset,
    /// PCRE2 hit its backtracking limit; the pattern is too expensive here.
    MatchLimit,
    /// PCRE2 hit its nesting depth limit.
    DepthLimit,
    /// PCRE2 could not allocate while matching.
    OutOfMemory,
    /// Any other PCRE2 match failure, including an internal error.
    Internal,
};

/// Extra detail about a failed compile.
pub const Diagnostics = struct {
    /// Byte offset in the pattern where PCRE2 stopped, at most the pattern's
    /// length.
    offset: usize = 0,
    /// The PCRE2 error text, or empty when none was recorded. It is allocated
    /// with the allocator passed to `Regex.init` and owned by the caller:
    /// free it with the same allocator when done.
    message: []const u8 = "",
};

/// One match, as a half-open byte range of the subject.
pub const Match = struct {
    /// Byte offset of the first matched byte.
    start: u64,
    /// Byte offset one past the last matched byte.
    end: u64,
};

/// A compiled pattern with its reusable match data.
///
/// Owns both C handles: call `deinit` once when done. A `Regex` may be copied
/// (as `find` does), but only one copy may be deinitialized.
pub const Regex = struct {
    /// Compiled pattern, freed by `deinit`.
    code: *pcre2_code,
    /// Match data sized for `code`'s capture count, freed by `deinit`.
    match_data: *pcre2_match_data,

    /// Compiles `pattern`.
    ///
    /// On failure, fills `diagnostics` when it is not null: `offset` is the
    /// PCRE2 error offset clamped to the pattern's length, and `message` is
    /// the PCRE2 error text allocated with `gpa` (empty if PCRE2 has no text
    /// for the code). The caller owns and frees `message`.
    pub fn init(
        gpa: Allocator,
        pattern: []const u8,
        options: Options,
        diagnostics: ?*Diagnostics,
    ) CompileError!Regex {
        var error_code: c_int = 0;
        var error_offset: usize = 0;
        const code = pcre2_compile_8(
            pattern.ptr,
            pattern.len,
            compileOptions(options),
            &error_code,
            &error_offset,
            null,
        ) orelse return compileFailure(
            gpa,
            diagnostics,
            error_code,
            error_offset,
            pattern.len,
        );
        errdefer pcre2_code_free_8(code);

        // JIT is an optimization, never a requirement: when compilation fails
        // the interpreter still matches, and `pcre2_match_8` dispatches to the
        // JIT automatically once the code was JIT-compiled.
        _ = pcre2_jit_compile_8(code, option_jit_complete);

        const match_data = pcre2_match_data_create_from_pattern_8(code, null) orelse
            return error.OutOfMemory;
        return .{ .code = code, .match_data = match_data };
    }

    /// Frees the compiled pattern and its match data. The value must not be
    /// used afterwards.
    pub fn deinit(self: *Regex) void {
        pcre2_match_data_free_8(self.match_data);
        pcre2_code_free_8(self.code);
        self.* = undefined;
    }

    /// Returns the first match at or after byte offset `start`, or null.
    ///
    /// Returns the whole match only, ignoring capture groups. A zero-length
    /// match at `p` comes back as `p..p`; pass `p + 1` next to make progress.
    /// Returns `error.InvalidOffset` when `start` is past the subject length,
    /// and the PCRE2 failure as a `MatchError` otherwise.
    pub fn find(self: Regex, subject: []const u8, start: usize) MatchError!?Match {
        if (start > subject.len) return error.InvalidOffset;

        const result = pcre2_match_8(
            self.code,
            subject.ptr,
            subject.len,
            start,
            0,
            self.match_data,
            null,
        );
        if (result == error_nomatch) return null;
        if (result < 0) return matchFailure(result);

        // A result of zero means the ovector was too small for every capture,
        // but the whole-match pair is always stored.
        const ovector = pcre2_get_ovector_pointer_8(self.match_data);
        if (ovector[0] == offset_unset or ovector[1] == offset_unset) return error.Internal;
        // PCRE2_SIZE is size_t, which never exceeds u64 on a supported target.
        return .{ .start = @intCast(ovector[0]), .end = @intCast(ovector[1]) };
    }
};

/// Translates `Options` into PCRE2 compile flags.
fn compileOptions(options: Options) u32 {
    var flags: u32 = 0;
    if (options.ignore_case) flags |= option_caseless;
    if (options.multiline) flags |= option_multiline;
    return flags;
}

/// Records a failed compile in `diagnostics`, when given, and returns the
/// matching error.
fn compileFailure(
    gpa: Allocator,
    diagnostics: ?*Diagnostics,
    error_code: c_int,
    error_offset: usize,
    pattern_len: usize,
) CompileError {
    const failure: CompileError = if (error_code == error_no_memory)
        error.OutOfMemory
    else
        error.InvalidPattern;

    const sink = diagnostics orelse return failure;
    sink.offset = @min(error_offset, pattern_len);
    // A missing message must not turn into a second, different failure.
    sink.message = errorMessage(gpa, error_code) catch "";
    return failure;
}

/// Returns the PCRE2 error text for `error_code`, allocated with `gpa`.
///
/// The caller owns the returned slice. Returns an empty slice when PCRE2 has
/// no text for the code or the text does not fit in `message_max`.
fn errorMessage(gpa: Allocator, error_code: c_int) error{OutOfMemory}![]const u8 {
    var buffer: [message_max]u8 = undefined;
    const length = pcre2_get_error_message_8(error_code, &buffer, buffer.len);
    if (length <= 0) return "";
    return gpa.dupe(u8, buffer[0..@intCast(length)]);
}

/// Maps a negative `pcre2_match_8` result other than `PCRE2_ERROR_NOMATCH` to
/// a Zig error.
fn matchFailure(result: c_int) MatchError {
    return switch (result) {
        error_match_limit => error.MatchLimit,
        error_depth_limit => error.DepthLimit,
        error_no_memory => error.OutOfMemory,
        else => error.Internal,
    };
}

/// Matches `regex` through the interpreter even though its code is
/// JIT-compiled, so tests can compare both engines on the same code object.
fn interpretFind(regex: Regex, subject: []const u8, start: usize) !?Match {
    // `PCRE2_NO_JIT`: force the interpreter for this match.
    const option_no_jit: u32 = 0x0000_2000;
    const result = pcre2_match_8(
        regex.code,
        subject.ptr,
        subject.len,
        start,
        option_no_jit,
        regex.match_data,
        null,
    );
    if (result == error_nomatch) return null;
    if (result < 0) return error.MatchFailed;

    const ovector = pcre2_get_ovector_pointer_8(regex.match_data);
    return .{ .start = @intCast(ovector[0]), .end = @intCast(ovector[1]) };
}

test "a plain pattern matches once, then reports nothing" {
    const gpa = std.testing.allocator;
    var regex = try Regex.init(gpa, "world", .{}, null);
    defer regex.deinit();

    const subject = "hello world";
    try std.testing.expectEqual(
        Match{ .start = 6, .end = 11 },
        (try regex.find(subject, 0)).?,
    );
    try std.testing.expectEqual(@as(?Match, null), try regex.find(subject, 11));
}

test "advancing start walks every match" {
    const gpa = std.testing.allocator;
    var regex = try Regex.init(gpa, "ab", .{}, null);
    defer regex.deinit();

    const subject = "abab";
    try std.testing.expectEqual(Match{ .start = 0, .end = 2 }, (try regex.find(subject, 0)).?);
    try std.testing.expectEqual(Match{ .start = 2, .end = 4 }, (try regex.find(subject, 2)).?);
    try std.testing.expectEqual(@as(?Match, null), try regex.find(subject, 4));
}

test "no match returns null" {
    const gpa = std.testing.allocator;
    var regex = try Regex.init(gpa, "xyz", .{}, null);
    defer regex.deinit();

    try std.testing.expectEqual(@as(?Match, null), try regex.find("hello", 0));
    try std.testing.expectEqual(@as(?Match, null), try regex.find("", 0));
}

test "ignore_case folds case" {
    const gpa = std.testing.allocator;
    var exact = try Regex.init(gpa, "hello", .{}, null);
    defer exact.deinit();
    try std.testing.expectEqual(@as(?Match, null), try exact.find("HeLLo", 0));

    var folded = try Regex.init(gpa, "hello", .{ .ignore_case = true }, null);
    defer folded.deinit();
    try std.testing.expectEqual(Match{ .start = 0, .end = 5 }, (try folded.find("HeLLo", 0)).?);
}

test "multiline anchors at every line start" {
    const gpa = std.testing.allocator;
    const subject = "alpha\nbeta\ngamma";

    var plain = try Regex.init(gpa, "^beta", .{}, null);
    defer plain.deinit();
    try std.testing.expectEqual(@as(?Match, null), try plain.find(subject, 0));

    var multiline = try Regex.init(gpa, "^beta", .{ .multiline = true }, null);
    defer multiline.deinit();
    try std.testing.expectEqual(Match{ .start = 6, .end = 10 }, (try multiline.find(subject, 0)).?);
}

test "alternation and groups report the whole match span" {
    const gpa = std.testing.allocator;
    var regex = try Regex.init(gpa, "(foo|bar)+", .{}, null);
    defer regex.deinit();

    try std.testing.expectEqual(Match{ .start = 1, .end = 7 }, (try regex.find("xbarfoo", 0)).?);
}

test "zero-length matches make progress as start advances" {
    const gpa = std.testing.allocator;
    var regex = try Regex.init(gpa, "x*", .{}, null);
    defer regex.deinit();

    const subject = "axxb";
    try std.testing.expectEqual(Match{ .start = 0, .end = 0 }, (try regex.find(subject, 0)).?);
    try std.testing.expectEqual(Match{ .start = 1, .end = 3 }, (try regex.find(subject, 1)).?);
    try std.testing.expectEqual(Match{ .start = 3, .end = 3 }, (try regex.find(subject, 3)).?);
    try std.testing.expectEqual(Match{ .start = 4, .end = 4 }, (try regex.find(subject, 4)).?);
    try std.testing.expectError(error.InvalidOffset, regex.find(subject, 5));

    // The documented loop always terminates: an empty match moves start on.
    var start: usize = 0;
    var steps: usize = 0;
    while (start <= subject.len) : (steps += 1) {
        const found = (try regex.find(subject, start)) orelse break;
        start = if (found.end > start) @intCast(found.end) else start + 1;
    }
    try std.testing.expectEqual(@as(usize, 4), steps);
}

test "UTF-8 subject offsets are bytes" {
    const gpa = std.testing.allocator;
    // "aébc": 'é' is two bytes, so 'b' starts at byte 3.
    const subject = "aébc";

    var pair = try Regex.init(gpa, "bc", .{}, null);
    defer pair.deinit();
    try std.testing.expectEqual(Match{ .start = 3, .end = 5 }, (try pair.find(subject, 0)).?);

    var accented = try Regex.init(gpa, "é", .{}, null);
    defer accented.deinit();
    try std.testing.expectEqual(Match{ .start = 1, .end = 3 }, (try accented.find(subject, 0)).?);
}

test "an invalid pattern fills diagnostics" {
    const gpa = std.testing.allocator;
    const pattern = "a(b[c";
    var diagnostics: Diagnostics = .{};
    defer gpa.free(diagnostics.message);

    try std.testing.expectError(
        error.InvalidPattern,
        Regex.init(gpa, pattern, .{}, &diagnostics),
    );
    try std.testing.expect(diagnostics.offset > 0);
    try std.testing.expect(diagnostics.offset <= pattern.len);
    try std.testing.expect(diagnostics.message.len > 0);
}

test "an invalid pattern fails without diagnostics" {
    try std.testing.expectError(
        error.InvalidPattern,
        Regex.init(std.testing.allocator, "(", .{}, null),
    );
}

test "JIT and interpreter agree on matches, including a long subject" {
    const gpa = std.testing.allocator;
    const phrase = "lorem ipsum the quick brown fox ";
    var long_buffer: [500 * phrase.len]u8 = undefined;
    for (0..500) |i| {
        @memcpy(long_buffer[i * phrase.len ..][0..phrase.len], phrase);
    }
    const long_subject: []const u8 = &long_buffer;
    const cases = [_]struct { pattern: []const u8, subject: []const u8 }{
        .{ .pattern = "(foo|bar)+", .subject = "xbarfoo" },
        .{ .pattern = "(?=ab)a(b|c)", .subject = "zabczab" },
        .{ .pattern = "a(b+)c\\1", .subject = "xabbcbby" },
        .{ .pattern = "(?C1)x+", .subject = "axxbxx" },
        .{ .pattern = "the\\s+\\w+", .subject = long_subject },
    };

    for (cases) |case| {
        var regex = try Regex.init(gpa, case.pattern, .{}, null);
        defer regex.deinit();

        var start: usize = 0;
        var matches: usize = 0;
        while (start <= case.subject.len) {
            const jit = try regex.find(case.subject, start);
            const interpreted = try interpretFind(regex, case.subject, start);
            try std.testing.expectEqual(interpreted, jit);

            const found = jit orelse break;
            matches += 1;
            start = if (found.end > start) @intCast(found.end) else start + 1;
        }
        // Every case matches at least once; a no-match walk would prove nothing.
        try std.testing.expect(matches > 0);
    }
}
