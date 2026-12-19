//! Smoke test proving the test step discovers and runs files under tests/.

const std = @import("std");

test "the test harness runs" {
    try std.testing.expectEqual(@as(u32, 2), 1 + 1);
}
