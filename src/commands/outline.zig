//! `scry outline`: the structure of a file, breadth-first, within a byte
//! budget.
//!
//! The root unit is the frame of the walk, never a candidate, so the file
//! root's own header comes from the envelope and an addressed subtree is
//! wrapped in a synthetic parent to have it shown itself.

const std = @import("std");
const Allocator = std.mem.Allocator;

const address = @import("../Address.zig");
const budget = @import("../budget.zig");
const cli = @import("../cli.zig");
const output = @import("../output.zig");
const Source = @import("../Source.zig");
const Tree = @import("../Tree.zig");
const unit = @import("../Unit.zig");
const common = @import("common.zig");

const Unit = unit.Unit;

test "recoveryNote only fires for a recovered parse" {
    var root: Unit = .{
        .addr = .{ .line = .{ .start = 1, .end = 2 } },
        .kind = .file,
        .label = "zig",
        .span = .{ .start = 0, .end = 0, .line_start = 1, .line_end = 1 },
        .meta = .{},
        .children = .none,
    };
    try std.testing.expect(recoveryNote(root) == null);
    root.meta.role = "user";
    try std.testing.expect(recoveryNote(root) == null);
    root.meta.role = "recovered";
    try std.testing.expectEqualStrings(
        "parse recovered; structure is approximate",
        recoveryNote(root).?,
    );
}

/// Runs `scry outline` and returns its exit code.
///
/// One arena per command: `arena` owns the line index, the tree, the
/// selection and the formatted commands, and the caller frees it at exit.
pub fn run(arena: Allocator, io: std.Io, command: cli.Outline) common.RunError!u8 {
    var opened = common.open(arena, io, command.file, command.global) catch |err| {
        return common.reportOpenFailure(arena, io, command.file, err);
    };
    defer opened.source.deinit(arena, io);

    const index = try Source.LineIndex.init(arena, opened.source.bytes());
    var tree = Tree.init(arena, opened.root);
    defer tree.deinit();

    // Without --addr the file root is already the frame of the walk. With
    // --addr the resolved unit must be shown itself, so it is wrapped in a
    // synthetic parent whose only child is it; that wrapper adds one level,
    // which the depth limit below accounts for.
    var selection_root = opened.root;
    var depth_offset: u32 = 0;
    if (command.addr) |text| {
        const addr = address.parse(text) catch {
            return common.reportMalformedAddress(arena, io, text);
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
                text,
                "outline",
                err,
                tree_diagnostics,
            );
        };
        const only = try arena.alloc(Unit, 1);
        only[0] = resolved.unit;
        selection_root = .{
            .addr = resolved.unit.addr,
            .kind = .file,
            .label = "",
            .span = resolved.unit.span,
            .meta = .{},
            .children = .{ .eager = only },
        };
        depth_offset = 1;
    }

    const budget_bytes = common.budgetBytes(command.global);
    const selection = budget.selectWithOptions(arena, selection_root, .{
        .budget_bytes = budget_bytes,
        .order = .breadth_first,
        .max_depth = if (command.depth) |depth| depth +| depth_offset else null,
        // The budget bounds the summary lines actually printed, not the
        // spans they describe.
        .cost_fn = if (command.global.json) output.unitJsonCost else output.unitTextCost,
    }) catch |err| switch (err) {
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

    const next: ?output.Next = if (selection.next) |addr| .{
        .addr = addr,
        .command = try common.nextCommand(arena, command.file, addr),
    } else null;

    const envelope: output.Envelope = .{
        .path = command.file,
        .format = @tagName(opened.actual_format),
        .file_bytes = opened.source.bytes().len,
        .file_lines = index.count(),
        .units = selection.units,
        .depths = selection.depths,
        .shown_bytes = selection.shown_bytes,
        .total_units = selection.total_units,
        .note = recoveryNote(opened.root),
        .next = next,
        .truncated = selection.truncated,
    };

    var buffer: [8192]u8 = undefined;
    var writer = std.Io.File.stdout().writer(io, &buffer);
    const stdout = &writer.interface;
    if (command.global.json) {
        try output.renderJson(envelope, stdout);
    } else {
        try output.renderText(envelope, stdout);
    }
    try stdout.flush();

    if (selection.over_budget) {
        try noteOverBudget(arena, io, command.file, selection, budget_bytes);
    }
    return 0;
}

/// Returns the caveat to print when the code adapter recovered from a parse
/// error, or null when the structure is exact.
///
/// Only `code` sets `Meta.role` today, to "recovered" when the tree-sitter
/// tree contains an error; every other adapter leaves it null or uses it for
/// a content role such as "user", which is not a caveat.
fn recoveryNote(root: Unit) ?[]const u8 {
    const role = root.meta.role orelse return null;
    if (!std.mem.eql(u8, role, "recovered")) return null;
    return "parse recovered; structure is approximate";
}

/// Tells the user, on stderr, that the one shown unit exceeds the budget.
///
/// The unit is shown anyway, so the note says so and names the exact command
/// that slices it, truncated: its address stays resolvable.
fn noteOverBudget(
    arena: Allocator,
    io: std.Io,
    file: []const u8,
    selection: budget.Selection,
    budget_bytes: u64,
) common.RunError!void {
    const first = selection.units[0];
    const text = try std.fmt.allocPrint(
        arena,
        "note: {s} is {d} B, over the {d} B budget; shown anyway, slice it truncated with: {s}",
        .{
            try common.addressText(arena, first.addr),
            first.span.end -| first.span.start,
            budget_bytes,
            try common.nextCommand(arena, file, first.addr),
        },
    );
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.File.stderr().writer(io, &buffer);
    try writer.interface.writeAll(text);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
}
