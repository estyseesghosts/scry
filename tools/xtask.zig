//! The scry style gate: a static check over Zig sources, plus a mechanical
//! fix mode for whitespace that carries no semantics.
//!
//! `check FILE...` parses every file with `std.zig.Ast` and reports each
//! violation on stderr as `path:line:col: rule: detail`, exiting 1 if any
//! were found. `fix FILE...` rewrites only whitespace: trailing spaces,
//! runs of blank lines, CRLF endings, and the final newline.

const std = @import("std");
const Ast = std.zig.Ast;
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;

/// The longest line the style guide allows, in bytes.
const line_length_max = 100;

/// The largest source file the gate reads, guarding against a wrong path.
const source_size_max = 16 * 1024 * 1024;

const usage =
    \\Usage: xtask <command> FILE...
    \\
    \\Commands:
    \\  check FILE...  Report style violations; exit 1 if any.
    \\  fix FILE...    Rewrite whitespace-only issues in place.
    \\
;

/// Runs the subcommand named by the first argument over the file paths that
/// follow it.
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buffer: [4096]u8 = undefined;
    var stderr_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    var stderr_writer = std.Io.File.stderr().writer(init.io, &stderr_buffer);
    const stdout = &stdout_writer.interface;
    const stderr = &stderr_writer.interface;

    if (args.len < 2) usageError(stderr);
    const command = args[1];
    const files = args[2..];
    if (files.len == 0) usageError(stderr);

    if (std.mem.eql(u8, command, "check")) {
        var checker: Checker = .{ .gpa = arena, .io = init.io, .stderr = stderr };
        try checker.checkToolchain();
        for (files) |path| try checker.checkFile(path);
        if (checker.violations != 0) {
            try stderr.flush();
            std.process.exit(1);
        }
        try stdout.print("{d} files clean\n", .{files.len});
        try stdout.flush();
        return;
    }

    if (std.mem.eql(u8, command, "fix")) {
        for (files) |path| try fixFile(init.io, arena, stdout, path);
        try stdout.flush();
        return;
    }

    usageError(stderr);
}

/// Prints the usage block to `stderr` and exits with the usage error code.
fn usageError(stderr: *std.Io.Writer) noreturn {
    // A failed write has no further channel to report through; the exit code
    // carries the outcome.
    stderr.writeAll(usage) catch {};
    stderr.flush() catch {};
    std.process.exit(2);
}

/// Collects the violations found in one run and prints them as it goes.
const Checker = struct {
    gpa: Allocator,
    io: std.Io,
    stderr: *std.Io.Writer,
    violations: usize = 0,

    /// Prints one violation in the `path:line:col: rule: detail` shape.
    fn report(
        self: *Checker,
        path: []const u8,
        source: []const u8,
        offset: usize,
        rule: []const u8,
        comptime detail: []const u8,
        args: anytype,
    ) !void {
        const position = location(source, offset);
        try self.stderr.print("{s}:{d}:{d}: {s}: ", .{
            path,
            position.line,
            position.column,
            rule,
        });
        try self.stderr.print(detail, args);
        try self.stderr.writeByte('\n');
        self.violations += 1;
    }

    /// Compares the `minimum_zig_version` pinned in `build.zig.zon` against the
    /// running compiler. Only major and minor must match.
    fn checkToolchain(self: *Checker) !void {
        const manifest = std.Io.Dir.cwd().readFileAllocOptions(
            self.io,
            "build.zig.zon",
            self.gpa,
            .limited(source_size_max),
            .of(u8),
            0,
        ) catch |err| {
            try self.stderr.print(
                "build.zig.zon:1:1: toolchain: cannot read the manifest from the repo root: {s}\n",
                .{@errorName(err)},
            );
            self.violations += 1;
            return;
        };

        const key = std.mem.indexOf(u8, manifest, "minimum_zig_version");
        const minimum = if (key) |offset| findQuoted(manifest, offset) else null;
        const pinned = std.SemanticVersion.parse(minimum orelse "") catch {
            try self.report(
                "build.zig.zon",
                manifest,
                key orelse 0,
                "toolchain",
                "the manifest has no readable `minimum_zig_version`",
                .{},
            );
            return;
        };

        const running = builtin.zig_version;
        if (pinned.major != running.major or pinned.minor != running.minor) {
            try self.report(
                "build.zig.zon",
                manifest,
                key orelse 0,
                "toolchain",
                "pins Zig {d}.{d} but this is Zig {d}.{d}.{d}",
                .{ pinned.major, pinned.minor, running.major, running.minor, running.patch },
            );
        }
    }

    /// Checks every rule that applies to the file at `path`.
    fn checkFile(self: *Checker, path: []const u8) !void {
        const source = std.Io.Dir.cwd().readFileAllocOptions(
            self.io,
            path,
            self.gpa,
            .limited(source_size_max),
            .of(u8),
            0,
        ) catch |err| {
            try self.stderr.print("{s}:1:1: read: {s}\n", .{ path, @errorName(err) });
            self.violations += 1;
            return;
        };

        var tree = try Ast.parse(self.gpa, source, .{});
        defer tree.deinit(self.gpa);

        try self.checkLines(path, source);
        try self.checkFileDocComment(path, source, tree);
        try self.checkParseErrors(path, source, tree);
        try self.checkBannedTokens(path, source, tree);
        // The remaining rules trust the AST, which is only complete when the
        // file parsed without errors.
        if (tree.errors.len == 0) try self.checkRootDecls(path, source, tree);
    }

    /// Reports lines longer than `line_length_max`, except URL comments and
    /// import paths, which the guide exempts.
    fn checkLines(self: *Checker, path: []const u8, source: []const u8) !void {
        var start: usize = 0;
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line| {
            defer start += line.len + 1;
            if (line.len <= line_length_max) continue;
            const trimmed = std.mem.trimStart(u8, line, " \t");
            if (std.mem.startsWith(u8, trimmed, "//") and
                std.mem.indexOf(u8, line, "http") != null) continue;
            if (std.mem.indexOf(u8, line, "@import") != null) continue;
            try self.report(
                path,
                source,
                start + line_length_max,
                "line-length",
                "line is {d} bytes; at most {d} are allowed",
                .{ line.len, line_length_max },
            );
        }
    }

    /// Requires a `//!` comment before the first content token, and in a file
    /// that holds only comments.
    fn checkFileDocComment(
        self: *Checker,
        path: []const u8,
        source: []const u8,
        tree: Ast,
    ) !void {
        var documented = false;
        for (0..tree.tokens.len) |index| {
            const token: Ast.TokenIndex = @intCast(index);
            switch (tree.tokenTag(token)) {
                .container_doc_comment => documented = true,
                .doc_comment => {},
                .eof => {
                    if (!documented) {
                        try self.report(
                            path,
                            source,
                            0,
                            "file-doc-comment",
                            "a file with only comments still needs a `//!` comment",
                            .{},
                        );
                    }
                    return;
                },
                else => {
                    if (!documented) {
                        try self.report(
                            path,
                            source,
                            tree.tokenStart(token),
                            "file-doc-comment",
                            "the file must start with a `//!` doc comment",
                            .{},
                        );
                    }
                    return;
                },
            }
        }
    }

    /// Reports each parser error at the token it points at.
    fn checkParseErrors(self: *Checker, path: []const u8, source: []const u8, tree: Ast) !void {
        for (tree.errors) |parse_error| {
            var message_buffer: [512]u8 = undefined;
            var message_writer: std.Io.Writer = .fixed(&message_buffer);
            // A 512-byte buffer holds every parse-error message; on failure the
            // buffer keeps whatever was written.
            tree.renderError(parse_error, &message_writer) catch {};
            try self.report(
                path,
                source,
                tree.tokenStart(parse_error.token),
                "syntax",
                "{s}",
                .{message_writer.buffered()},
            );
        }
    }

    /// Reports `usingnamespace` and `@cImport`, both removed from Zig.
    fn checkBannedTokens(self: *Checker, path: []const u8, source: []const u8, tree: Ast) !void {
        for (0..tree.tokens.len) |index| {
            const token: Ast.TokenIndex = @intCast(index);
            const tag = tree.tokenTag(token);
            const slice = tree.tokenSlice(token);
            if (tag == .identifier and std.mem.eql(u8, slice, "usingnamespace")) {
                try self.report(
                    path,
                    source,
                    tree.tokenStart(token),
                    "banned-token",
                    "`usingnamespace` was removed from Zig in 0.15",
                    .{},
                );
            }
            if (tag == .builtin and std.mem.eql(u8, slice, "@cImport")) {
                try self.report(
                    path,
                    source,
                    tree.tokenStart(token),
                    "banned-token",
                    "`@cImport` was removed in 0.17; translate the header in the build",
                    .{},
                );
            }
        }
    }

    /// Checks file-scope declarations: public ones need doc comments, and
    /// constants anywhere at container level need `snake_case` names.
    fn checkRootDecls(self: *Checker, path: []const u8, source: []const u8, tree: Ast) !void {
        var proto_buffer: [1]Ast.Node.Index = undefined;
        for (tree.rootDecls()) |member| {
            if (tree.fullFnProto(&proto_buffer, member)) |fn_proto| {
                if (fn_proto.visib_token != null and fn_proto.name_token != null) {
                    try self.requireDocComment(
                        path,
                        source,
                        tree,
                        fn_proto.firstToken(),
                        "function",
                    );
                }
                continue;
            }
            const var_decl = tree.fullVarDecl(member) orelse continue;
            if (var_decl.visib_token != null and !isSelfType(tree, var_decl)) {
                try self.requireDocComment(
                    path,
                    source,
                    tree,
                    var_decl.firstToken(),
                    "declaration",
                );
            }
        }
        try self.checkContainerMembers(path, source, tree, tree.rootDecls());
    }

    /// Walks container members, including nested container declarations, with
    /// an explicit stack so nesting depth cannot overflow the call stack.
    fn checkContainerMembers(
        self: *Checker,
        path: []const u8,
        source: []const u8,
        tree: Ast,
        members: []const Ast.Node.Index,
    ) !void {
        var pending: std.ArrayList(Ast.Node.Index) = .empty;
        defer pending.deinit(self.gpa);
        try pending.appendSlice(self.gpa, members);

        while (pending.pop()) |member| {
            const var_decl = tree.fullVarDecl(member) orelse continue;
            try self.checkConstantName(path, source, tree, var_decl);
            const init_node = var_decl.ast.init_node.unwrap() orelse continue;
            var container_buffer: [2]Ast.Node.Index = undefined;
            const container = tree.fullContainerDecl(&container_buffer, init_node) orelse continue;
            // Copy the members now: `container_buffer` is reused next iteration.
            try pending.appendSlice(self.gpa, container.ast.members);
        }
    }

    /// Reports a container-level `const` whose name has no lowercase letter,
    /// such as `MAX_LEN`. Single letters such as `T` are allowed.
    fn checkConstantName(
        self: *Checker,
        path: []const u8,
        source: []const u8,
        tree: Ast,
        var_decl: Ast.full.VarDecl,
    ) !void {
        if (tree.tokenTag(var_decl.ast.mut_token) != .keyword_const) return;
        const name_token = var_decl.ast.mut_token + 1;
        if (tree.tokenTag(name_token) != .identifier) return;
        const name = tree.tokenSlice(name_token);
        if (name.len <= 1) return;
        for (name) |byte| {
            if (std.ascii.isLower(byte)) return;
        }
        try self.report(
            path,
            source,
            tree.tokenStart(name_token),
            "constant-case",
            "`{s}` is SCREAMING_SNAKE_CASE; name constants in snake_case",
            .{name},
        );
    }

    /// Reports a public declaration whose preceding token is not a `///`.
    fn requireDocComment(
        self: *Checker,
        path: []const u8,
        source: []const u8,
        tree: Ast,
        first_token: Ast.TokenIndex,
        kind: []const u8,
    ) !void {
        if (first_token == 0) return;
        if (tree.tokenTag(first_token - 1) == .doc_comment) return;
        try self.report(
            path,
            source,
            tree.tokenStart(first_token),
            "pub-doc",
            "public {s} is missing a `///` doc comment",
            .{kind},
        );
    }
};

/// Returns true for `const Name = @This();`, the self-binding of a file type.
fn isSelfType(tree: Ast, var_decl: Ast.full.VarDecl) bool {
    const init_node = var_decl.ast.init_node.unwrap() orelse return false;
    return switch (tree.nodeTag(init_node)) {
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
            const token = tree.nodeMainToken(init_node);
            return std.mem.eql(u8, tree.tokenSlice(token), "@This");
        },
        else => false,
    };
}

/// Returns the text between the first pair of double quotes at or after
/// `offset`, or null when there is no such pair.
fn findQuoted(text: []const u8, offset: usize) ?[]const u8 {
    const open = std.mem.indexOfScalarPos(u8, text, offset, '"') orelse return null;
    const close = std.mem.indexOfScalarPos(u8, text, open + 1, '"') orelse return null;
    if (close == open + 1) return null;
    return text[open + 1 .. close];
}

/// Maps a byte offset to a 1-based line and column.
fn location(source: []const u8, offset: usize) struct { line: usize, column: usize } {
    const clamped = @min(offset, source.len);
    var line: usize = 1;
    var line_start: usize = 0;
    for (source[0..clamped], 0..) |byte, index| {
        if (byte == '\n') {
            line += 1;
            line_start = index + 1;
        }
    }
    return .{ .line = line, .column = clamped - line_start + 1 };
}

/// Rewrites `path` in place when its whitespace is not canonical, and prints
/// each path it changed. An unreadable file is reported and skipped.
fn fixFile(io: std.Io, gpa: Allocator, stdout: *std.Io.Writer, path: []const u8) !void {
    const dir = std.Io.Dir.cwd();
    const source = dir.readFileAlloc(io, path, gpa, .limited(source_size_max)) catch |err| {
        try stdout.print("{s}: skipped: {s}\n", .{ path, @errorName(err) });
        return;
    };
    const fixed = try normalizeWhitespace(gpa, source);
    if (std.mem.eql(u8, source, fixed)) return;
    try dir.writeFile(io, .{ .sub_path = path, .data = fixed });
    try stdout.print("{s}: fixed\n", .{path});
}

/// Returns `source` with CRLF endings turned into LF, trailing whitespace
/// stripped from every line, runs of blank lines collapsed to one, and exactly
/// one final newline. An empty file stays empty.
fn normalizeWhitespace(gpa: Allocator, source: []const u8) ![]u8 {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(gpa);

    var first = true;
    var previous_blank = false;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        var line = raw_line;
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        line = std.mem.trimEnd(u8, line, " \t");
        const is_blank = line.len == 0;
        if (is_blank and previous_blank) continue;
        if (!first) try output.append(gpa, '\n');
        first = false;
        try output.appendSlice(gpa, line);
        previous_blank = is_blank;
    }

    // Drop the blank lines that ended the file, then restore one newline.
    var end = output.items.len;
    while (end > 0 and output.items[end - 1] == '\n') end -= 1;
    output.shrinkRetainingCapacity(end);
    if (end > 0) try output.append(gpa, '\n');
    return output.toOwnedSlice(gpa);
}

test "normalizeWhitespace collapses blank runs and ends with one newline" {
    const gpa = std.testing.allocator;
    const fixed = try normalizeWhitespace(gpa, "a  \r\n\r\n\r\nb\n\n\n");
    defer gpa.free(fixed);
    try std.testing.expectEqualStrings("a\n\nb\n", fixed);
}

test "normalizeWhitespace leaves an empty file empty" {
    const gpa = std.testing.allocator;
    const fixed = try normalizeWhitespace(gpa, "");
    defer gpa.free(fixed);
    try std.testing.expectEqualStrings("", fixed);
}

test "findQuoted returns the first quoted text after the offset" {
    try std.testing.expectEqualStrings(
        "0.17.0",
        findQuoted(".minimum_zig_version = \"0.17.0\",", 0).?,
    );
    try std.testing.expect(findQuoted("no quotes here", 0) == null);
}
