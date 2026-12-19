//! Composition root for scry: parses arguments, dispatches to the verbs and
//! turns every failure into a diagnostic and an exit code.

const std = @import("std");
const Allocator = std.mem.Allocator;

const cli = @import("cli.zig");
const common = @import("commands/common.zig");
const find = @import("commands/find.zig");
const outline = @import("commands/outline.zig");
const slice = @import("commands/slice.zig");

const version = "0.0.0";

/// Parses the arguments and runs the verb they name.
///
/// The arena behind `init` holds everything the command allocates and is
/// released by the runtime at exit.
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    // argv[0] is the program name; the parser takes only what follows it.
    const rest: []const []const u8 = if (args.len == 0) &.{} else args[1..];

    const command = cli.parse(arena, rest) catch |err| {
        const diagnostic = try cli.diagnose(arena, rest, err);
        std.process.exit(try common.renderDiagnostic(io, diagnostic));
    };

    const code: u8 = switch (command) {
        .outline => |outline_command| try outline.run(arena, io, outline_command),
        .slice => |slice_command| try slice.run(arena, io, slice_command),
        .find => |find_command| try find.run(arena, io, find_command),
        .query => try notImplemented(arena, io, "query"),
        .help => blk: {
            try print(io, cli.usage_text);
            break :blk 0;
        },
        .version => blk: {
            try print(io, "scry " ++ version ++ "\n");
            break :blk 0;
        },
    };
    if (code != 0) std.process.exit(code);
}

/// Reports a verb that has not landed yet and returns exit code 2.
fn notImplemented(
    arena: Allocator,
    io: std.Io,
    verb: []const u8,
) common.RunError!u8 {
    return common.fail(
        io,
        .usage,
        try std.fmt.allocPrint(arena, "{s} is not implemented yet", .{verb}),
        &.{"outline and slice are available today"},
    );
}

/// Writes `text` to stdout and flushes it.
fn print(io: std.Io, text: []const u8) common.RunError!void {
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.File.stdout().writer(io, &buffer);
    try writer.interface.writeAll(text);
    try writer.interface.flush();
}

test {
    // The command modules live under `commands/`, so referencing them here
    // is what includes their tests when main.zig is the test root.
    _ = @import("commands/common.zig");
    _ = @import("commands/find.zig");
    _ = @import("commands/outline.zig");
    _ = @import("commands/slice.zig");
}
