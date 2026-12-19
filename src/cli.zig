//! Command-line parsing for scry: turns `argv` into a `Command`.
//!
//! `parse` owns nothing: every slice in the returned `Command` borrows from
//! `args`, so `args` must outlive the command. Parsing allocates nothing; the
//! `gpa` parameter is there for signature stability and is used by `diagnose`.
//!
//! Flags are accepted anywhere on the command line, before or after the verb
//! and its positional arguments. `--` ends flag parsing, and a lone `-` is the
//! stdin FILE. When both `--max-bytes` and `--max-tokens` are given,
//! `--max-bytes` wins: `--max-tokens` is sugar at 4 bytes per token, an estimate.
//!
//! A usage failure also carries an explanation: `diagnose`, given the same
//! arguments and the error `parse` returned, builds a `Diagnostic` with a
//! message and up to three hints, including the nearest valid spelling of an
//! unknown verb or flag.

const std = @import("std");
const Allocator = std.mem.Allocator;

const diagnostics = @import("diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const nearestSpelling = diagnostics.nearestSpelling;

/// Flags every verb accepts, wherever they appear on the command line.
///
/// `max_bytes` and `max_tokens` are both kept when both are given, but
/// `max_bytes` wins: `max_tokens` is only sugar at 4 bytes per token, an
/// estimate, so the budget layer must consult `max_bytes` first.
pub const Global = struct {
    json: bool = false,
    max_bytes: ?u64 = null,
    max_tokens: ?u64 = null,
    /// The `--format` override as written. The command layer maps it to a
    /// `format.Format`; this module does not depend on the format engine.
    format: ?[]const u8 = null,
    no_cache: bool = false,
    cache_dir: ?[]const u8 = null,
    color: Color = .auto,
    /// The process environment, filled in by the composition root after
    /// parsing; not a flag. The index sidecar reads `$XDG_CACHE_HOME` from it
    /// when `cache_dir` is null.
    environ: ?*const std.process.Environ.Map = null,
};

/// `--color` values: let the terminal decide, never color, always color.
pub const Color = enum { auto, never, always };

/// One parsed command line.
pub const Command = union(enum) {
    outline: Outline,
    slice: Slice,
    find: Find,
    query: Query,
    help,
    version,
};

/// `scry outline FILE [--addr ADDR] [--depth N]`.
pub const Outline = struct {
    file: []const u8,
    addr: ?[]const u8,
    depth: ?u32,
    global: Global,
};

/// `scry slice FILE ADDR [--raw]`.
pub const Slice = struct {
    file: []const u8,
    addr: []const u8,
    raw: bool,
    global: Global,
};

/// `scry find FILE PATTERN` with its flags.
pub const Find = struct {
    file: []const u8,
    pattern: []const u8,
    literal: bool,
    ignore_case: bool,
    addr: ?[]const u8,
    max_matches: ?u64,
    rollup: Rollup = .auto,
    context: ?u32,
    global: Global,
};

/// How `find` groups matches by the unit containing them.
pub const Rollup = enum { auto, always, never };

/// `scry query FILE` with its flags.
pub const Query = struct {
    file: []const u8,
    count: bool,
    unique: ?[]const u8,
    range: ?[]const u8,
    nulls: ?[]const u8,
    by: ?[]const u8,
    where: ?Where,
    top: ?u64,
    global: Global,
};

/// A `--where PATH=OPVALUE` filter, split at the first comparison operator.
pub const Where = struct {
    path: []const u8,
    op: []const u8,
    value: []const u8,
};

/// The errors `parse` returns. Every one is a usage error, and `diagnose`
/// turns each into a hint-bearing `Diagnostic`.
///
/// - `MissingVerb`: there was no verb and no positional argument at all.
/// - `UnknownVerb`: the first positional argument is not a known verb.
/// - `UnknownFlag`: a `-`-prefixed argument names no flag at all.
/// - `UnsupportedFlag`: the flag exists but not for this verb.
/// - `MissingValue`: a flag that takes a value was the last argument.
/// - `MissingArgument`: a verb is short of a positional argument.
/// - `UnexpectedArgument`: a verb has more positionals than it takes.
/// - `InvalidNumber`: a numeric flag value is not a non-negative integer.
/// - `InvalidColor`: `--color` is not `auto`, `never` or `always`.
/// - `InvalidRollup`: `--rollup` is not `auto`, `always` or `never`.
/// - `InvalidFormat`: `--format` is not one of the format tags.
/// - `InvalidWhere`: `--where` is not `PATH` followed by a comparison.
pub const ParseError = error{
    MissingVerb,
    UnknownVerb,
    UnknownFlag,
    UnsupportedFlag,
    MissingValue,
    MissingArgument,
    UnexpectedArgument,
    InvalidNumber,
    InvalidColor,
    InvalidRollup,
    InvalidFormat,
    InvalidWhere,
};

/// The one-page help block, printed by `main` for `--help` and `scry help`.
pub const usage_text =
    \\scry: inspect a large file without loading it into context
    \\
    \\usage:
    \\  scry outline FILE [--addr ADDR] [--depth N]
    \\  scry slice   FILE ADDR [--raw]
    \\  scry find    FILE PATTERN [--literal] [--ignore-case] [--addr A]
    \\                            [--max-matches N] [--rollup auto|always|never]
    \\                            [--context N]
    \\  scry query   FILE [--count] [--unique PATH] [--range PATH] [--nulls PATH]
    \\                    [--by PATH] [--where PATH=OPVALUE] [--top N]
    \\  scry help
    \\  scry version
    \\
    \\FILE is a path, or - for stdin.
    \\
    \\global flags, accepted anywhere on the command line:
    \\  --json                print one JSON envelope on stdout
    \\  --max-bytes N         payload budget in bytes (default 8192)
    \\  --max-tokens N        payload budget in tokens, estimated at 4 bytes per
    \\                        token; --max-bytes wins when both are given
    \\  --format F            force a format: text markdown json jsonl csv log
    \\                        transcript code binary
    \\  --no-cache            ignore the index sidecar
    \\  --cache-dir P         directory for the index sidecar
    \\  --color WHEN          auto, never or always
    \\  --help                print this page
    \\  --version             print the version
    \\
    \\verb flags:
    \\  outline   --addr ADDR --depth N
    \\  slice     --raw
    \\  find      --literal --ignore-case --addr A --max-matches N
    \\            --rollup auto|always|never --context N
    \\  query     --count --unique PATH --range PATH --nulls PATH --by PATH
    \\            --where PATH=OPVALUE --top N
    \\
    \\-- ends flag parsing; everything after it is a positional argument.
;

/// Parses `args`, which excludes `argv[0]`, into a `Command`.
///
/// The returned command borrows every slice from `args`, so `args` must
/// outlive it. A repeated flag keeps its last value. `--help` and
/// `--version` short-circuit the rest of the line, `--help` first. Allocates
/// nothing: `gpa` is unused today and kept for the signature the composition
/// root expects.
pub fn parse(gpa: Allocator, args: []const []const u8) ParseError!Command {
    return parseArgs(gpa, args, null);
}

/// Explains the usage error `err` for `args` as a `Diagnostic`.
///
/// `err` must be the error `parse` returned for `args`; the arguments are
/// scanned again to find the offending token. The returned diagnostic and its
/// hints borrow memory allocated from `gpa`, so pass an arena and release it
/// after rendering.
pub fn diagnose(
    gpa: Allocator,
    args: []const []const u8,
    err: ParseError,
) Allocator.Error!Diagnostic {
    var problem: Problem = .{ .reason = reasonOf(err) };
    _ = parseArgs(gpa, args, &problem) catch null;
    return buildDiagnostic(gpa, problem);
}

/// A verb as written on the command line.
const Verb = enum { outline, slice, find, query, help, version };

/// Every flag this parser knows, global or verb-specific.
const Flag = enum {
    addr,
    by,
    cache_dir,
    color,
    context,
    count,
    depth,
    format,
    help,
    ignore_case,
    json,
    literal,
    max_bytes,
    max_matches,
    max_tokens,
    no_cache,
    nulls,
    range,
    raw,
    rollup,
    top,
    unique,
    version,
    where,
};

const FlagEntry = struct { name: []const u8, flag: Flag };

/// Every flag name, sorted, with its tag.
const flag_table = [_]FlagEntry{
    .{ .name = "addr", .flag = .addr },
    .{ .name = "by", .flag = .by },
    .{ .name = "cache-dir", .flag = .cache_dir },
    .{ .name = "color", .flag = .color },
    .{ .name = "context", .flag = .context },
    .{ .name = "count", .flag = .count },
    .{ .name = "depth", .flag = .depth },
    .{ .name = "format", .flag = .format },
    .{ .name = "help", .flag = .help },
    .{ .name = "ignore-case", .flag = .ignore_case },
    .{ .name = "json", .flag = .json },
    .{ .name = "literal", .flag = .literal },
    .{ .name = "max-bytes", .flag = .max_bytes },
    .{ .name = "max-matches", .flag = .max_matches },
    .{ .name = "max-tokens", .flag = .max_tokens },
    .{ .name = "no-cache", .flag = .no_cache },
    .{ .name = "nulls", .flag = .nulls },
    .{ .name = "range", .flag = .range },
    .{ .name = "raw", .flag = .raw },
    .{ .name = "rollup", .flag = .rollup },
    .{ .name = "top", .flag = .top },
    .{ .name = "unique", .flag = .unique },
    .{ .name = "version", .flag = .version },
    .{ .name = "where", .flag = .where },
};

/// The bare flag names, for nearest-spelling suggestions.
const flag_spellings: [flag_table.len][]const u8 = blk: {
    var names: [flag_table.len][]const u8 = undefined;
    for (flag_table, 0..) |entry, index| names[index] = entry.name;
    break :blk names;
};

/// The format tags `--format` accepts. The command layer maps them to
/// `format.Format`.
const format_tags = [_][]const u8{
    "text",
    "markdown",
    "json",
    "jsonl",
    "csv",
    "log",
    "transcript",
    "code",
    "binary",
};

const verb_spellings = [_][]const u8{ "outline", "slice", "find", "query", "help", "version" };
const color_spellings = [_][]const u8{ "auto", "never", "always" };
const rollup_spellings = [_][]const u8{ "auto", "always", "never" };

/// Verb-specific flags collected while scanning, validated against the verb
/// once it is known.
const Options = struct {
    addr: ?[]const u8 = null,
    depth: ?u32 = null,
    raw: bool = false,
    literal: bool = false,
    ignore_case: bool = false,
    max_matches: ?u64 = null,
    rollup: ?Rollup = null,
    context: ?u32 = null,
    count: bool = false,
    unique: ?[]const u8 = null,
    range: ?[]const u8 = null,
    nulls: ?[]const u8 = null,
    by: ?[]const u8 = null,
    where: ?Where = null,
    top: ?u64 = null,
};

/// Why parsing failed. `diagnose` needs the token and flag around the error,
/// which a bare error value cannot carry.
const Reason = enum {
    missing_verb,
    unknown_verb,
    unknown_flag,
    unsupported_flag,
    missing_value,
    missing_argument,
    unexpected_argument,
    invalid_number,
    invalid_color,
    invalid_rollup,
    invalid_format,
    invalid_where,
};

/// A failure re-scanned for `diagnose`: the reason plus the token, flag and
/// verb that explain it.
const Problem = struct {
    reason: Reason,
    token: []const u8 = "",
    flag: []const u8 = "",
    verb: Verb = .outline,
};

/// The scanning core. `problem`, when non-null, is filled in on failure so
/// `diagnose` can build the message without parsing the arguments twice.
fn parseArgs(
    gpa: Allocator,
    args: []const []const u8,
    problem: ?*Problem,
) ParseError!Command {
    _ = gpa; // Parsing borrows args and allocates nothing.

    var global: Global = .{};
    var options: Options = .{};
    var verb: ?Verb = null;
    var positionals: [2][]const u8 = undefined;
    var positional_count: usize = 0;
    var want_help = false;
    var want_version = false;
    var flags_done = false;

    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (!flags_done) {
            if (std.mem.eql(u8, arg, "--")) {
                flags_done = true;
                continue;
            }
            if (arg.len > 1 and arg[0] == '-') {
                try parseFlag(
                    args,
                    &index,
                    arg,
                    &global,
                    &options,
                    &want_help,
                    &want_version,
                    problem,
                );
                continue;
            }
        }
        if (verb == null) {
            verb = parseVerb(arg) orelse {
                return fail(problem, .{ .reason = .unknown_verb, .token = arg });
            };
            continue;
        }
        if (positional_count == positionals.len) {
            return fail(problem, .{
                .reason = .unexpected_argument,
                .token = arg,
                .verb = verb.?,
            });
        }
        positionals[positional_count] = arg;
        positional_count += 1;
    }

    if (want_help) return .help;
    if (want_version) return .version;

    const selected = verb orelse {
        return fail(problem, .{ .reason = .missing_verb });
    };
    try validateVerbOptions(selected, options, problem);
    return buildCommand(selected, positionals[0..positional_count], global, options, problem);
}

/// Consumes one flag token and, when it takes a value, the argument after it.
fn parseFlag(
    args: []const []const u8,
    index: *usize,
    arg: []const u8,
    global: *Global,
    options: *Options,
    want_help: *bool,
    want_version: *bool,
    problem: ?*Problem,
) ParseError!void {
    const name = flagNameOf(arg);
    const flag = flagFromName(name) orelse {
        return fail(problem, .{ .reason = .unknown_flag, .token = arg });
    };
    switch (flag) {
        .json => global.json = true,
        .no_cache => global.no_cache = true,
        .help => want_help.* = true,
        .version => want_version.* = true,
        .max_bytes => global.max_bytes = try parseNumber(u64, args, index, name, problem),
        .max_tokens => global.max_tokens = try parseNumber(u64, args, index, name, problem),
        .cache_dir => global.cache_dir = try takeValue(args, index, name, problem),
        .format => global.format = try parseFormat(args, index, problem),
        .color => global.color = try parseColor(args, index, problem),
        .addr => options.addr = try takeValue(args, index, name, problem),
        .depth => options.depth = try parseNumber(u32, args, index, name, problem),
        .raw => options.raw = true,
        .literal => options.literal = true,
        .ignore_case => options.ignore_case = true,
        .max_matches => options.max_matches = try parseNumber(u64, args, index, name, problem),
        .rollup => options.rollup = try parseRollup(args, index, problem),
        .context => options.context = try parseNumber(u32, args, index, name, problem),
        .count => options.count = true,
        .unique => options.unique = try takeValue(args, index, name, problem),
        .range => options.range = try takeValue(args, index, name, problem),
        .nulls => options.nulls = try takeValue(args, index, name, problem),
        .by => options.by = try takeValue(args, index, name, problem),
        .where => options.where = try parseWhere(args, index, problem),
        .top => options.top = try parseNumber(u64, args, index, name, problem),
    }
}

/// Returns the value argument after the flag at `index`, advancing `index`.
///
/// The next argument is always taken as the value, even when it starts with
/// `-`: only the end of the argument list is a missing value.
fn takeValue(
    args: []const []const u8,
    index: *usize,
    flag: []const u8,
    problem: ?*Problem,
) ParseError![]const u8 {
    const next = index.* + 1;
    if (next >= args.len) {
        return fail(problem, .{ .reason = .missing_value, .flag = flag });
    }
    index.* = next;
    return args[next];
}

/// Reads and validates a numeric flag value.
fn parseNumber(
    comptime T: type,
    args: []const []const u8,
    index: *usize,
    flag: []const u8,
    problem: ?*Problem,
) ParseError!T {
    const text = try takeValue(args, index, flag, problem);
    return std.fmt.parseInt(T, text, 10) catch {
        return fail(problem, .{
            .reason = .invalid_number,
            .token = text,
            .flag = flag,
        });
    };
}

/// Reads `--format` and accepts only a known format tag.
fn parseFormat(
    args: []const []const u8,
    index: *usize,
    problem: ?*Problem,
) ParseError![]const u8 {
    const text = try takeValue(args, index, "format", problem);
    for (format_tags) |tag| {
        if (std.mem.eql(u8, text, tag)) return text;
    }
    return fail(problem, .{ .reason = .invalid_format, .token = text });
}

/// Reads and validates `--color`.
fn parseColor(
    args: []const []const u8,
    index: *usize,
    problem: ?*Problem,
) ParseError!Color {
    const text = try takeValue(args, index, "color", problem);
    if (colorFromText(text)) |color| return color;
    return fail(problem, .{ .reason = .invalid_color, .token = text });
}

/// Reads and validates `--rollup`.
fn parseRollup(
    args: []const []const u8,
    index: *usize,
    problem: ?*Problem,
) ParseError!Rollup {
    const text = try takeValue(args, index, "rollup", problem);
    if (rollupFromText(text)) |rollup| return rollup;
    return fail(problem, .{ .reason = .invalid_rollup, .token = text });
}

/// Reads `--where` and splits it into path, operator and value.
fn parseWhere(
    args: []const []const u8,
    index: *usize,
    problem: ?*Problem,
) ParseError!Where {
    const text = try takeValue(args, index, "where", problem);
    return parseWhereText(text) orelse
        fail(problem, .{ .reason = .invalid_where, .token = text });
}

/// Splits `PATH=OPVALUE` at the first `=`, `!`, `<` or `>`.
///
/// The operator is that character plus an optional following `=`, so
/// `status=200`, `status==200`, `price>=10` and `name!=bob` all split the
/// same way. The value may be empty; the path and the operator may not.
fn parseWhereText(text: []const u8) ?Where {
    const start = std.mem.indexOfAny(u8, text, "=!<>") orelse return null;
    if (start == 0) return null;
    var end = start + 1;
    if (end < text.len and text[end] == '=') end += 1;
    const op = text[start..end];
    if (std.mem.eql(u8, op, "!")) return null;
    return .{ .path = text[0..start], .op = op, .value = text[end..] };
}

/// Rejects every verb-specific flag the selected verb does not accept.
fn validateVerbOptions(
    verb: Verb,
    options: Options,
    problem: ?*Problem,
) ParseError!void {
    if (options.addr != null) try rejectFlag(verb, "addr", &.{ .outline, .find }, problem);
    if (options.depth != null) try rejectFlag(verb, "depth", &.{.outline}, problem);
    if (options.raw) try rejectFlag(verb, "raw", &.{.slice}, problem);
    if (options.literal) try rejectFlag(verb, "literal", &.{.find}, problem);
    if (options.ignore_case) try rejectFlag(verb, "ignore-case", &.{.find}, problem);
    if (options.max_matches != null) try rejectFlag(verb, "max-matches", &.{.find}, problem);
    if (options.rollup != null) try rejectFlag(verb, "rollup", &.{.find}, problem);
    if (options.context != null) try rejectFlag(verb, "context", &.{.find}, problem);
    if (options.count) try rejectFlag(verb, "count", &.{.query}, problem);
    if (options.unique != null) try rejectFlag(verb, "unique", &.{.query}, problem);
    if (options.range != null) try rejectFlag(verb, "range", &.{.query}, problem);
    if (options.nulls != null) try rejectFlag(verb, "nulls", &.{.query}, problem);
    if (options.by != null) try rejectFlag(verb, "by", &.{.query}, problem);
    if (options.where != null) try rejectFlag(verb, "where", &.{.query}, problem);
    if (options.top != null) try rejectFlag(verb, "top", &.{.query}, problem);
}

/// Fails with `UnsupportedFlag` unless `verb` is one of `allowed`.
fn rejectFlag(
    verb: Verb,
    flag: []const u8,
    allowed: []const Verb,
    problem: ?*Problem,
) ParseError!void {
    for (allowed) |candidate| {
        if (candidate == verb) return;
    }
    return fail(problem, .{ .reason = .unsupported_flag, .verb = verb, .flag = flag });
}

/// Checks the positional count and assembles the command.
fn buildCommand(
    verb: Verb,
    positionals: []const []const u8,
    global: Global,
    options: Options,
    problem: ?*Problem,
) ParseError!Command {
    switch (verb) {
        .help => {
            try expectPositionals(verb, positionals, 0, problem);
            return .help;
        },
        .version => {
            try expectPositionals(verb, positionals, 0, problem);
            return .version;
        },
        .outline => {
            try expectPositionals(verb, positionals, 1, problem);
            return .{ .outline = .{
                .file = positionals[0],
                .addr = options.addr,
                .depth = options.depth,
                .global = global,
            } };
        },
        .slice => {
            try expectPositionals(verb, positionals, 2, problem);
            return .{ .slice = .{
                .file = positionals[0],
                .addr = positionals[1],
                .raw = options.raw,
                .global = global,
            } };
        },
        .find => {
            try expectPositionals(verb, positionals, 2, problem);
            return .{ .find = .{
                .file = positionals[0],
                .pattern = positionals[1],
                .literal = options.literal,
                .ignore_case = options.ignore_case,
                .addr = options.addr,
                .max_matches = options.max_matches,
                .rollup = options.rollup orelse .auto,
                .context = options.context,
                .global = global,
            } };
        },
        .query => {
            try expectPositionals(verb, positionals, 1, problem);
            return .{ .query = .{
                .file = positionals[0],
                .count = options.count,
                .unique = options.unique,
                .range = options.range,
                .nulls = options.nulls,
                .by = options.by,
                .where = options.where,
                .top = options.top,
                .global = global,
            } };
        },
    }
}

/// Requires exactly `count` positionals, naming the missing one or the extra.
fn expectPositionals(
    verb: Verb,
    positionals: []const []const u8,
    count: usize,
    problem: ?*Problem,
) ParseError!void {
    if (positionals.len < count) {
        return fail(problem, .{
            .reason = .missing_argument,
            .verb = verb,
            .token = argumentName(verb, positionals.len),
        });
    }
    if (positionals.len > count) {
        return fail(problem, .{
            .reason = .unexpected_argument,
            .verb = verb,
            .token = positionals[count],
        });
    }
}

/// The name of the `index`-th positional of `verb`, for error messages.
fn argumentName(verb: Verb, index: usize) []const u8 {
    return switch (verb) {
        .outline, .query => "FILE",
        .slice => if (index == 0) "FILE" else "ADDR",
        .find => if (index == 0) "FILE" else "PATTERN",
        .help, .version => "",
    };
}

/// Records the problem, if the caller wants it, and returns its error.
fn fail(problem: ?*Problem, detail: Problem) ParseError {
    if (problem) |out| out.* = detail;
    return reasonToError(detail.reason);
}

/// Maps a reason to the public error it becomes.
fn reasonToError(reason: Reason) ParseError {
    return switch (reason) {
        .missing_verb => error.MissingVerb,
        .unknown_verb => error.UnknownVerb,
        .unknown_flag => error.UnknownFlag,
        .unsupported_flag => error.UnsupportedFlag,
        .missing_value => error.MissingValue,
        .missing_argument => error.MissingArgument,
        .unexpected_argument => error.UnexpectedArgument,
        .invalid_number => error.InvalidNumber,
        .invalid_color => error.InvalidColor,
        .invalid_rollup => error.InvalidRollup,
        .invalid_format => error.InvalidFormat,
        .invalid_where => error.InvalidWhere,
    };
}

/// Maps a public error back to a reason, for when `diagnose` must start
/// without a recorded problem.
fn reasonOf(err: ParseError) Reason {
    return switch (err) {
        error.MissingVerb => .missing_verb,
        error.UnknownVerb => .unknown_verb,
        error.UnknownFlag => .unknown_flag,
        error.UnsupportedFlag => .unsupported_flag,
        error.MissingValue => .missing_value,
        error.MissingArgument => .missing_argument,
        error.UnexpectedArgument => .unexpected_argument,
        error.InvalidNumber => .invalid_number,
        error.InvalidColor => .invalid_color,
        error.InvalidRollup => .invalid_rollup,
        error.InvalidFormat => .invalid_format,
        error.InvalidWhere => .invalid_where,
    };
}

/// Builds the message and hints for a recorded problem.
fn buildDiagnostic(gpa: Allocator, problem: Problem) Allocator.Error!Diagnostic {
    switch (problem.reason) {
        .missing_verb => return Diagnostic.init(.usage, "missing verb")
            .withHint("try: scry --help")
            .withHint("verbs: outline, slice, find, query, help, version"),
        .unknown_verb => {
            var diagnostic = Diagnostic.init(
                .usage,
                try std.fmt.allocPrint(gpa, "unknown verb: {s}", .{problem.token}),
            );
            if (nearestSpelling(problem.token, &verb_spellings)) |nearest| {
                diagnostic = diagnostic.withHint(
                    try std.fmt.allocPrint(gpa, "did you mean {s}?", .{nearest}),
                );
            }
            return diagnostic.withHint(
                "verbs: outline, slice, find, query, help, version",
            );
        },
        .unknown_flag => {
            var diagnostic = Diagnostic.init(
                .usage,
                try std.fmt.allocPrint(gpa, "unknown flag: {s}", .{problem.token}),
            );
            if (nearestSpelling(flagNameOf(problem.token), &flag_spellings)) |nearest| {
                diagnostic = diagnostic.withHint(
                    try std.fmt.allocPrint(gpa, "did you mean --{s}?", .{nearest}),
                );
            }
            return diagnostic.withHint("try: scry --help");
        },
        .unsupported_flag => return Diagnostic.init(
            .usage,
            try std.fmt.allocPrint(
                gpa,
                "flag not accepted by {s}: --{s}",
                .{ @tagName(problem.verb), problem.flag },
            ),
        ).withHint(
            try std.fmt.allocPrint(
                gpa,
                "{s} accepts: {s}",
                .{ @tagName(problem.verb), verbFlagList(problem.verb) },
            ),
        ).withHint("global flags are accepted anywhere"),
        .missing_value => {
            var diagnostic = Diagnostic.init(
                .usage,
                try std.fmt.allocPrint(gpa, "missing value for --{s}", .{problem.flag}),
            ).withHint(
                try std.fmt.allocPrint(gpa, "expected a value after --{s}", .{problem.flag}),
            );
            if (std.mem.eql(u8, problem.flag, "max-tokens")) {
                diagnostic = diagnostic.withHint("one token is about 4 bytes, an estimate");
            }
            return diagnostic;
        },
        .missing_argument => return Diagnostic.init(
            .usage,
            try std.fmt.allocPrint(
                gpa,
                "missing argument for {s}: {s}",
                .{ @tagName(problem.verb), problem.token },
            ),
        ).withHint(
            try std.fmt.allocPrint(gpa, "try: {s}", .{verbUsage(problem.verb)}),
        ),
        .unexpected_argument => return Diagnostic.init(
            .usage,
            try std.fmt.allocPrint(gpa, "unexpected argument: {s}", .{problem.token}),
        ).withHint("try: scry --help"),
        .invalid_number => {
            var diagnostic = Diagnostic.init(
                .usage,
                try std.fmt.allocPrint(
                    gpa,
                    "invalid number for --{s}: {s}",
                    .{ problem.flag, problem.token },
                ),
            ).withHint("expected a non-negative integer");
            if (std.mem.eql(u8, problem.flag, "max-tokens")) {
                diagnostic = diagnostic.withHint("one token is about 4 bytes, an estimate");
            }
            return diagnostic;
        },
        .invalid_color => {
            var diagnostic = Diagnostic.init(
                .usage,
                try std.fmt.allocPrint(gpa, "invalid color: {s}", .{problem.token}),
            );
            if (nearestSpelling(problem.token, &color_spellings)) |nearest| {
                diagnostic = diagnostic.withHint(
                    try std.fmt.allocPrint(gpa, "did you mean {s}?", .{nearest}),
                );
            }
            return diagnostic.withHint("expected auto, never or always");
        },
        .invalid_rollup => {
            var diagnostic = Diagnostic.init(
                .usage,
                try std.fmt.allocPrint(gpa, "invalid rollup: {s}", .{problem.token}),
            );
            if (nearestSpelling(problem.token, &rollup_spellings)) |nearest| {
                diagnostic = diagnostic.withHint(
                    try std.fmt.allocPrint(gpa, "did you mean {s}?", .{nearest}),
                );
            }
            return diagnostic.withHint("expected auto, always or never");
        },
        .invalid_format => {
            var diagnostic = Diagnostic.init(
                .usage,
                try std.fmt.allocPrint(gpa, "unknown format: {s}", .{problem.token}),
            );
            if (nearestSpelling(problem.token, &format_tags)) |nearest| {
                diagnostic = diagnostic.withHint(
                    try std.fmt.allocPrint(gpa, "did you mean {s}?", .{nearest}),
                );
            }
            return diagnostic.withHint(
                "formats: text, markdown, json, jsonl, csv, log, transcript, code, binary",
            );
        },
        .invalid_where => return Diagnostic.init(
            .usage,
            try std.fmt.allocPrint(gpa, "invalid --where: {s}", .{problem.token}),
        ).withHint("expected PATH=OPVALUE, for example --where status=200"),
    }
}

/// The verb-specific flags `verb` accepts, as a readable list.
fn verbFlagList(verb: Verb) []const u8 {
    return switch (verb) {
        .outline => "--addr, --depth",
        .slice => "--raw",
        .find => "--addr, --context, --ignore-case, --literal, --max-matches, --rollup",
        .query => "--by, --count, --nulls, --range, --top, --unique, --where",
        .help, .version => "none",
    };
}

/// A one-line usage synopsis for `verb`.
fn verbUsage(verb: Verb) []const u8 {
    return switch (verb) {
        .outline => "scry outline FILE [--addr ADDR] [--depth N]",
        .slice => "scry slice FILE ADDR [--raw]",
        .find => "scry find FILE PATTERN [--literal] [--ignore-case] ...",
        .query => "scry query FILE [--count] [--unique PATH] ...",
        .help => "scry help",
        .version => "scry version",
    };
}

/// Returns the bare flag name of a `-`-prefixed token.
fn flagNameOf(token: []const u8) []const u8 {
    if (std.mem.startsWith(u8, token, "--")) return token[2..];
    return token[1..];
}

/// Looks up a flag by its bare name.
fn flagFromName(name: []const u8) ?Flag {
    for (flag_table) |entry| {
        if (std.mem.eql(u8, name, entry.name)) return entry.flag;
    }
    return null;
}

/// Looks up a verb by its spelling.
fn parseVerb(text: []const u8) ?Verb {
    if (std.mem.eql(u8, text, "outline")) return .outline;
    if (std.mem.eql(u8, text, "slice")) return .slice;
    if (std.mem.eql(u8, text, "find")) return .find;
    if (std.mem.eql(u8, text, "query")) return .query;
    if (std.mem.eql(u8, text, "help")) return .help;
    if (std.mem.eql(u8, text, "version")) return .version;
    return null;
}

/// Looks up a `--color` value.
fn colorFromText(text: []const u8) ?Color {
    if (std.mem.eql(u8, text, "auto")) return .auto;
    if (std.mem.eql(u8, text, "never")) return .never;
    if (std.mem.eql(u8, text, "always")) return .always;
    return null;
}

/// Looks up a `--rollup` value.
fn rollupFromText(text: []const u8) ?Rollup {
    if (std.mem.eql(u8, text, "auto")) return .auto;
    if (std.mem.eql(u8, text, "always")) return .always;
    if (std.mem.eql(u8, text, "never")) return .never;
    return null;
}

test "outline parses every flag" {
    const command = try parse(std.testing.allocator, &.{
        "outline",     "minified.json", "--addr",       "$.messages", "--depth",  "4",
        "--max-bytes", "4096",          "--max-tokens", "1024",       "--format", "json",
        "--no-cache",  "--cache-dir",   "cache",        "--color",    "never",    "--json",
    });
    switch (command) {
        .outline => |outline| {
            try std.testing.expectEqualStrings("minified.json", outline.file);
            try std.testing.expectEqualStrings("$.messages", outline.addr.?);
            try std.testing.expectEqual(@as(u32, 4), outline.depth.?);
            try std.testing.expectEqual(@as(u64, 4096), outline.global.max_bytes.?);
            try std.testing.expectEqual(@as(u64, 1024), outline.global.max_tokens.?);
            try std.testing.expectEqualStrings("json", outline.global.format.?);
            try std.testing.expect(outline.global.no_cache);
            try std.testing.expectEqualStrings("cache", outline.global.cache_dir.?);
            try std.testing.expectEqual(Color.never, outline.global.color);
            try std.testing.expect(outline.global.json);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "slice parses every flag" {
    const command = try parse(std.testing.allocator, &.{
        "slice", "f.json", "$.messages[0:2]", "--raw", "--max-bytes", "100",
    });
    switch (command) {
        .slice => |slice| {
            try std.testing.expectEqualStrings("f.json", slice.file);
            try std.testing.expectEqualStrings("$.messages[0:2]", slice.addr);
            try std.testing.expect(slice.raw);
            try std.testing.expectEqual(@as(u64, 100), slice.global.max_bytes.?);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "find parses every flag" {
    const command = try parse(std.testing.allocator, &.{
        "find",          "app.log", "error",    "--literal", "--ignore-case", "--addr", "L10",
        "--max-matches", "5",       "--rollup", "always",    "--context",     "2",
    });
    switch (command) {
        .find => |find| {
            try std.testing.expectEqualStrings("app.log", find.file);
            try std.testing.expectEqualStrings("error", find.pattern);
            try std.testing.expect(find.literal);
            try std.testing.expect(find.ignore_case);
            try std.testing.expectEqualStrings("L10", find.addr.?);
            try std.testing.expectEqual(@as(u64, 5), find.max_matches.?);
            try std.testing.expectEqual(Rollup.always, find.rollup);
            try std.testing.expectEqual(@as(u32, 2), find.context.?);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "query parses every flag" {
    const command = try parse(std.testing.allocator, &.{
        "query",       "lines.jsonl", "--count", "--unique", "status", "--range",
        "latency",     "--nulls",     "user",    "--by",     "level",  "--where",
        "status>=500", "--top",       "10",
    });
    switch (command) {
        .query => |query| {
            try std.testing.expectEqualStrings("lines.jsonl", query.file);
            try std.testing.expect(query.count);
            try std.testing.expectEqualStrings("status", query.unique.?);
            try std.testing.expectEqualStrings("latency", query.range.?);
            try std.testing.expectEqualStrings("user", query.nulls.?);
            try std.testing.expectEqualStrings("level", query.by.?);
            try std.testing.expectEqualStrings("status", query.where.?.path);
            try std.testing.expectEqualStrings(">=", query.where.?.op);
            try std.testing.expectEqualStrings("500", query.where.?.value);
            try std.testing.expectEqual(@as(u64, 10), query.top.?);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "help and version parse both as verbs and as flags" {
    try std.testing.expectEqual(Command.help, try parse(std.testing.allocator, &.{"help"}));
    try std.testing.expectEqual(Command.help, try parse(std.testing.allocator, &.{"--help"}));
    try std.testing.expectEqual(Command.version, try parse(std.testing.allocator, &.{"version"}));
    try std.testing.expectEqual(Command.version, try parse(std.testing.allocator, &.{"--version"}));
}

test "global flags may precede the verb" {
    const command = try parse(std.testing.allocator, &.{
        "--json", "--color", "never", "query", "f.jsonl", "--count",
    });
    switch (command) {
        .query => |query| {
            try std.testing.expect(query.global.json);
            try std.testing.expectEqual(Color.never, query.global.color);
            try std.testing.expect(query.count);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "flags may follow positional arguments" {
    const command = try parse(std.testing.allocator, &.{
        "outline", "f.json", "--depth", "2", "--json",
    });
    switch (command) {
        .outline => |outline| {
            try std.testing.expectEqualStrings("f.json", outline.file);
            try std.testing.expectEqual(@as(u32, 2), outline.depth.?);
            try std.testing.expect(outline.global.json);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "-- ends flag parsing" {
    const command = try parse(std.testing.allocator, &.{ "slice", "--", "--raw", "-" });
    switch (command) {
        .slice => |slice| {
            try std.testing.expectEqualStrings("--raw", slice.file);
            try std.testing.expectEqualStrings("-", slice.addr);
            try std.testing.expect(!slice.raw);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "a lone dash is the stdin file" {
    const command = try parse(std.testing.allocator, &.{ "find", "-", "needle" });
    switch (command) {
        .find => |find| try std.testing.expectEqualStrings("-", find.file),
        else => return error.TestUnexpectedResult,
    }
}

test "unknown flag suggests the nearest spelling" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(
        error.UnknownFlag,
        parse(gpa, &.{ "outline", "f.json", "--jsn" }),
    );
    try expectDiagnostic(
        &.{ "outline", "f.json", "--jsn" },
        error.UnknownFlag,
        "scry: unknown flag: --jsn\n" ++
            "hint: did you mean --json?\n" ++
            "hint: try: scry --help\n",
    );
}

test "unknown verb suggests the nearest spelling" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.UnknownVerb, parse(gpa, &.{"outlin"}));
    try expectDiagnostic(
        &.{"outlin"},
        error.UnknownVerb,
        "scry: unknown verb: outlin\n" ++
            "hint: did you mean outline?\n" ++
            "hint: verbs: outline, slice, find, query, help, version\n",
    );
}

test "missing verb is a usage error" {
    try std.testing.expectError(error.MissingVerb, parse(std.testing.allocator, &.{}));
    try expectDiagnostic(
        &.{},
        error.MissingVerb,
        "scry: missing verb\n" ++
            "hint: try: scry --help\n" ++
            "hint: verbs: outline, slice, find, query, help, version\n",
    );
}

test "missing value is an error" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(
        error.MissingValue,
        parse(gpa, &.{ "outline", "f", "--depth" }),
    );
    try expectDiagnostic(
        &.{ "outline", "f", "--depth" },
        error.MissingValue,
        "scry: missing value for --depth\n" ++
            "hint: expected a value after --depth\n",
    );
    try expectDiagnostic(
        &.{ "outline", "f", "--max-tokens" },
        error.MissingValue,
        "scry: missing value for --max-tokens\n" ++
            "hint: expected a value after --max-tokens\n" ++
            "hint: one token is about 4 bytes, an estimate\n",
    );
}

test "non-numeric number is an error" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(
        error.InvalidNumber,
        parse(gpa, &.{ "outline", "f", "--depth", "deep" }),
    );
    try expectDiagnostic(
        &.{ "outline", "f", "--depth", "deep" },
        error.InvalidNumber,
        "scry: invalid number for --depth: deep\n" ++
            "hint: expected a non-negative integer\n",
    );
}

test "both budget flags are kept and max-bytes wins by contract" {
    const command = try parse(std.testing.allocator, &.{
        "outline", "f", "--max-tokens", "100", "--max-bytes", "300",
    });
    switch (command) {
        .outline => |outline| {
            try std.testing.expectEqual(@as(u64, 300), outline.global.max_bytes.?);
            try std.testing.expectEqual(@as(u64, 100), outline.global.max_tokens.?);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "invalid color is an error" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(
        error.InvalidColor,
        parse(gpa, &.{ "outline", "f", "--color", "bogus" }),
    );
    try expectDiagnostic(
        &.{ "outline", "f", "--color", "bogus" },
        error.InvalidColor,
        "scry: invalid color: bogus\n" ++
            "hint: expected auto, never or always\n",
    );
}

test "invalid format is an error" {
    try std.testing.expectError(
        error.InvalidFormat,
        parse(std.testing.allocator, &.{ "outline", "f", "--format", "jsonn" }),
    );
    try expectDiagnostic(
        &.{ "outline", "f", "--format", "jsonn" },
        error.InvalidFormat,
        "scry: unknown format: jsonn\n" ++
            "hint: did you mean json?\n" ++
            "hint: formats: text, markdown, json, jsonl, csv, log, transcript, code, binary\n",
    );
}

test "verb-specific flag on another verb is rejected" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(
        error.UnsupportedFlag,
        parse(gpa, &.{ "outline", "f", "--raw" }),
    );
    try expectDiagnostic(
        &.{ "outline", "f", "--raw" },
        error.UnsupportedFlag,
        "scry: flag not accepted by outline: --raw\n" ++
            "hint: outline accepts: --addr, --depth\n" ++
            "hint: global flags are accepted anywhere\n",
    );
}

test "missing positional argument is an error" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.MissingArgument, parse(gpa, &.{ "slice", "f" }));
    try expectDiagnostic(
        &.{ "slice", "f" },
        error.MissingArgument,
        "scry: missing argument for slice: ADDR\n" ++
            "hint: try: scry slice FILE ADDR [--raw]\n",
    );
}

test "extra positional argument is an error" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(
        error.UnexpectedArgument,
        parse(gpa, &.{ "query", "f", "extra" }),
    );
    try expectDiagnostic(
        &.{ "query", "f", "extra" },
        error.UnexpectedArgument,
        "scry: unexpected argument: extra\n" ++
            "hint: try: scry --help\n",
    );
}

test "invalid where is an error" {
    try std.testing.expectError(
        error.InvalidWhere,
        parse(std.testing.allocator, &.{ "query", "f", "--where", "status" }),
    );
    try expectDiagnostic(
        &.{ "query", "f", "--where", "status" },
        error.InvalidWhere,
        "scry: invalid --where: status\n" ++
            "hint: expected PATH=OPVALUE, for example --where status=200\n",
    );
}

test "usage text mentions every flag" {
    const flags = [_][]const u8{
        "--json",     "--max-bytes",   "--max-tokens",  "--format",
        "--no-cache", "--cache-dir",   "--color",       "--help",
        "--version",  "--addr",        "--depth",       "--raw",
        "--literal",  "--ignore-case", "--max-matches", "--rollup",
        "--context",  "--count",       "--unique",      "--range",
        "--nulls",    "--by",          "--where",       "--top",
    };
    for (flags) |flag| {
        try std.testing.expect(std.mem.indexOf(u8, usage_text, flag) != null);
    }
}

/// Renders the diagnostic for `args` and compares the exact bytes.
fn expectDiagnostic(
    args: []const []const u8,
    err: ParseError,
    expected: []const u8,
) !void {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    const diagnostic = try diagnose(arena_state.allocator(), args, err);
    var buf: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try diagnostic.render(&writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}
