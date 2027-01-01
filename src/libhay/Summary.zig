const Summary = @This();
const std = @import("std");
const Grams = @import("Grams.zig");
const Query = @import("match.zig").Query;

bits: []const u64,

pub const Density = enum(u8) { detailed = 30, compact = 40 };

pub const max_size = 8 << 10;

pub const Scratch = struct {
    seen: [8 * max_size]u8,
    words: [max_size / 8]u64,
};

inline fn slots(comptime n: usize, low: @Vector(n, u16), high: @Vector(n, u16)) @Vector(n, u16) {
    const V = @Vector(n, u16);
    const first = low | @as(V, @splat(0x2020));
    const last = high | @as(V, @splat(0x20));
    return (first *% @as(V, @splat(0x9e37))) ^ ((first >> @splat(7)) +% last *% @as(V, @splat(0x6a4d)));
}

inline fn slot(raw: u32) u16 {
    return slots(1, .{@truncate(raw)}, .{@truncate(raw >> 16)})[0];
}

pub fn collect(scratch: *Scratch, data: []const u8, density: Density) Summary {
    const size: usize = @min(scratch.seen.len, std.math.ceilPowerOfTwoAssert(usize, @max(64, 4 * data.len)));
    const seen = scratch.seen[0..size];
    @memset(seen, 0);
    const n = 16;
    const V = @Vector(n, u16);
    var at: usize = 0;
    while (at + n + 2 <= data.len) : (at += n) {
        const bytes: [3]@Vector(n, u8) = .{ data[at..][0..n].*, data[at + 1 ..][0..n].*, data[at + 2 ..][0..n].* };
        const low = @as(V, bytes[0]) | @as(V, bytes[1]) << @splat(8);
        const found: [n]u16 = slots(n, low, bytes[2]) & @as(V, @splat(@intCast(size - 1)));
        inline for (found) |i| seen[i] = 1;
    }
    while (at + 3 <= data.len) : (at += 1) seen[slot(std.mem.readInt(u24, data[at..][0..3], .little)) & (size - 1)] = 1;
    var len = size / 64;
    const words = scratch.words[0..len];
    for (words, 0..) |*word, i| {
        const block: @Vector(64, u8) = seen[64 * i ..][0..64].*;
        word.* = @bitCast(block != @as(@Vector(64, u8), @splat(0)));
    }
    while (len > 1) {
        var used: usize = 0;
        for (words[0..len]) |word| used += @popCount(word);
        if (used * 100 > len * 64 * @backingInt(density)) break;
        len /= 2;
        for (words[0..len], words[len..][0..len]) |*low, high| low.* |= high;
    }
    return .{ .bits = words[0..len] };
}

pub fn lookup(s: Summary, raw: u32, comptime n: usize) u64 {
    if (n != 3) return Grams.all;
    const i = slot(raw);
    return if (s.bits[(i >> 6) & (s.bits.len - 1)] >> @truncate(i) & 1 != 0) Grams.all else 0;
}

pub fn rulesOut(s: Summary, query: *const Query) bool {
    return s.bits.len == 0 or Grams.required(s, query) == 0;
}

test "a summary never rules out text that the file contains" {
    const match = @import("match.zig");
    var random: std.Random.DefaultPrng = .init(17);
    const rng = random.random();
    var scratch: Scratch = undefined;
    var data: [40000]u8 = undefined;
    var ruled_out: usize = 0;
    for ([_]usize{ 0, 2, 3, 40, 700, 6000, data.len }) |len| {
        for (data[0..len]) |*c| c.* = rng.intRangeAtMost(u8, 'A', 'z');
        const summary = collect(&scratch, data[0..len], .compact);
        try std.testing.expect(std.math.isPowerOfTwo(summary.bits.len));
        for (0..200) |_| {
            const size = rng.intRangeAtMost(usize, 1, 24);
            var text: [24]u8 = undefined;
            if (size <= len) {
                const from = rng.uintAtMost(usize, len - size);
                for (text[0..size], data[from..][0..size]) |*t, c| t.* = std.ascii.toUpper(c);
                try std.testing.expect(!summary.rulesOut(&.{ .literal_text = data[from..][0..size] }));
                try std.testing.expect(!summary.rulesOut(&.{ .literal_text = text[0..size], .ignore_case = true }));
            }
            for (text[0..size]) |*c| c.* = rng.intRangeAtMost(u8, '!', '@');
            const absent = summary.rulesOut(&.{ .literal_text = text[0..size] });
            if (size < 3) try std.testing.expect(!absent);
            ruled_out += @intFromBool(absent);
        }
    }
    try std.testing.expect(ruled_out > 800);
    @memset(&data, 'x');
    try std.testing.expectEqual(1, collect(&scratch, &data, .detailed).bits.len);
    var re: match.Regex = undefined;
    const options: match.Options = .{ .content = true, .kind = .regex };
    const summary = collect(&scratch, "PM_SUSPEND\nmain\n", .detailed);
    try std.testing.expect(summary.rulesOut(&(try options.parse("[A-Z]+_RESUME", &re))));
    try std.testing.expect(!summary.rulesOut(&(try options.parse("[A-Z]+_SUSPEND|x", &re))));
    try std.testing.expect(!summary.rulesOut(&(try options.parse("\\w{5}", &re))));
    try std.testing.expect((Summary{ .bits = &.{} }).rulesOut(&.parse("m")));
}
