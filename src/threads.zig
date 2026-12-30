const std = @import("std");

pub var limit: ?usize = null;

pub fn count(max: usize) usize {
    const cores = std.Thread.getCpuCount() catch 1;
    return @min(max, cores, limit orelse cores);
}

test "a thread limit lowers the count and never raises it" {
    defer limit = null;
    const default = count(4);
    limit = 1;
    try std.testing.expectEqual(1, count(4));
    limit = 1000;
    try std.testing.expectEqual(default, count(4));
}
