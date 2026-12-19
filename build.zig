//! Build graph for scry: the executable, the style gate, and the tests.

const std = @import("std");

/// Declares the executable, the style gate, and the check, test, fmt and fix
/// steps.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "scry",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    // find links the PCRE2 wrapper, which is C: the executable needs libc and
    // the 8-bit PCRE2 library, like the regex test root.
    exe.root_module.link_libc = true;
    exe.root_module.linkSystemLibrary("pcre2-8", .{});
    b.installArtifact(exe);

    const zig_files = collectZigFiles(b, &.{ "src", "tests", "tools" });
    const fmt_files = collectFormatFiles(b, zig_files);

    // The style gate is a host tool: it reads source text, never target code.
    const xtask = b.addExecutable(.{
        .name = "xtask",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/xtask.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });

    const check_step = b.step("check", "Check formatting and style without writing anything");
    const fmt_check = b.addSystemCommand(&.{ b.graph.zig_exe, "fmt", "--check" });
    for (fmt_files) |file| fmt_check.addFileArg(b.path(file));
    check_step.dependOn(&fmt_check.step);

    const xtask_check = b.addRunArtifact(xtask);
    xtask_check.addArg("check");
    for (zig_files) |file| xtask_check.addFileArg(b.path(file));
    // The toolchain rule reads build.zig.zon from the working directory, so
    // pin it to the build root however zig build was invoked.
    xtask_check.setCwd(b.path("."));
    check_step.dependOn(&xtask_check.step);

    const test_step = b.step("test", "Check formatting and style, then run every test");
    test_step.dependOn(check_step);

    for (zig_files) |file| {
        if (!isStandaloneTestRoot(file)) continue;
        const test_module = b.createModule(.{
            .root_source_file = b.path(file),
            .target = target,
            .optimize = optimize,
        });
        // The regex wrapper calls PCRE2 directly, so its test root needs libc
        // and the 8-bit PCRE2 library. No other root links them.
        if (needsPcre2(file)) {
            test_module.link_libc = true;
            test_module.linkSystemLibrary("pcre2-8", .{});
        }
        const unit_tests = b.addTest(.{ .root_module = test_module });
        const run_unit_tests = b.addRunArtifact(unit_tests);
        test_step.dependOn(&run_unit_tests.step);
    }

    const fmt_step = b.step("fmt", "Format every Zig file in place");
    const fmt = b.addSystemCommand(&.{ b.graph.zig_exe, "fmt" });
    for (fmt_files) |file| fmt.addFileArg(b.path(file));
    // Formatting rewrites source files, so the step must always run.
    fmt.has_side_effects = true;
    fmt_step.dependOn(&fmt.step);

    const fix_step = b.step("fix", "Format and fix mechanical style issues in place");
    const xtask_fix = b.addRunArtifact(xtask);
    xtask_fix.addArg("fix");
    for (zig_files) |file| xtask_fix.addFileArg(b.path(file));
    xtask_fix.setCwd(b.path("."));
    // Both halves rewrite source files, so the step must always run, and the
    // formatting half runs first.
    xtask_fix.has_side_effects = true;
    xtask_fix.step.dependOn(&fmt.step);
    fix_step.dependOn(&xtask_fix.step);
}

/// Returns whether `file`, used as a test root, needs libc and PCRE2:
/// `src/search/regex.zig` is the one file that calls the C library.
fn needsPcre2(file: []const u8) bool {
    return std.mem.eql(u8, file, "src/search/regex.zig");
}

/// Returns whether `file` can be compiled as a standalone test root.
///
/// Files under `src/formats/` and `src/commands/` import their siblings with
/// `../`, which escapes the module path when the file itself is the root:
/// the compiler rejects that with "import of file outside module path". Their
/// tests run through `src/format.zig` and `src/main.zig`, whose test blocks
/// reference them. They still get the fmt and xtask checks.
fn isStandaloneTestRoot(file: []const u8) bool {
    return !std.mem.startsWith(u8, file, "src/formats/") and
        !std.mem.startsWith(u8, file, "src/commands/");
}

/// Returns every `.zig` file under `directories`, as paths relative to the
/// build root, sorted for a deterministic build graph.
fn collectZigFiles(b: *std.Build, directories: []const []const u8) []const []const u8 {
    const io = b.graph.io;
    const arena = b.graph.arena;

    var files: std.ArrayList([]const u8) = .empty;
    for (directories) |directory| {
        var dir = b.root.openDir(io, directory, .{ .iterate = true }) catch |err|
            std.debug.panic("failed to open {s}: {s}", .{ directory, @errorName(err) });
        defer dir.close(io);

        var walker = dir.walk(arena) catch |err|
            std.debug.panic("failed to walk {s}: {s}", .{ directory, @errorName(err) });
        defer walker.deinit();

        while (true) {
            const entry = walker.next(io) catch |err|
                std.debug.panic("failed to walk {s}: {s}", .{ directory, @errorName(err) });
            if (entry == null) break;
            if (entry.?.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.?.basename, ".zig")) continue;
            const path = b.pathJoin(&.{ directory, entry.?.path });
            files.append(arena, path) catch @panic("out of memory");
        }
    }

    const result = files.toOwnedSlice(arena) catch @panic("out of memory");
    std.mem.sort([]const u8, result, {}, lessThanPath);
    return result;
}

/// Returns `zig_files` plus the build files that `zig fmt` also formats.
fn collectFormatFiles(b: *std.Build, zig_files: []const []const u8) []const []const u8 {
    const arena = b.graph.arena;
    var files: std.ArrayList([]const u8) = .empty;
    files.appendSlice(arena, &.{ "build.zig", "build.zig.zon" }) catch @panic("out of memory");
    files.appendSlice(arena, zig_files) catch @panic("out of memory");
    return files.toOwnedSlice(arena) catch @panic("out of memory");
}

fn lessThanPath(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}
