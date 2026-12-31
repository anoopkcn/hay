const std = @import("std");

pub var limit: ?usize = null;
pub const piece_size = 256 << 10;

pub fn fileWorkers(size: usize, comptime input: enum { stdin, path }) usize {
    if (size < 8 << 20) return 0;
    if (input == .path) return count(12);
    const total = count(if (limit == null) 12 else 13);
    if (total < 2) return 0;
    return if (limit == null) total else total - 1;
}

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
