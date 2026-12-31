const std = @import("std");

const width = std.simd.suggestVectorLength(u8) orelse 16;
const Block = @Vector(width, u8);
const Bits = @Int(.unsigned, width);

pub const Info = struct {
    cr: bool = false,
    lines: usize = 0,
};

inline fn valid(previous: Block, current: Block) bool {
    const prev = std.simd.mergeShift(previous, current, width - 1);
    const prev2 = std.simd.mergeShift(previous, current, width - 2);
    const prev3 = std.simd.mergeShift(previous, current, width - 3);
    const continuation: Bits = @bitCast((current & @as(Block, @splat(0xc0))) == @as(Block, @splat(0x80)));
    const expected = @as(Bits, @bitCast(prev >= @as(Block, @splat(0xc0)))) |
        @as(Bits, @bitCast(prev2 >= @as(Block, @splat(0xe0)))) |
        @as(Bits, @bitCast(prev3 >= @as(Block, @splat(0xf0))));
    const invalid = @as(Bits, @bitCast(current -% @as(Block, @splat(0xc0)) < @as(Block, @splat(2)))) |
        @as(Bits, @bitCast(current > @as(Block, @splat(0xf4)))) |
        outside(prev, current, 0xe0, 0xa0, 0xbf) |
        outside(prev, current, 0xed, 0x80, 0x9f) |
        outside(prev, current, 0xf0, 0x90, 0xbf) |
        outside(prev, current, 0xf4, 0x80, 0x8f);
    return (expected ^ continuation) | invalid == 0;
}

inline fn outside(prev: Block, current: Block, lead: u8, low: u8, high: u8) Bits {
    return @as(Bits, @bitCast(prev == @as(Block, @splat(lead)))) &
        @as(Bits, @bitCast(current -% @as(Block, @splat(low)) > @as(Block, @splat(high - low))));
}

pub fn inspect(bytes: []const u8, comptime numbered: bool) ?Info {
    var info: Info = .{};
    var prev: Block = @splat(0);
    var at: usize = 0;
    var check_next = false;
    while (at + width <= bytes.len) : (at += width) {
        const block: Block = bytes[at..][0..width].*;
        if (@reduce(.Or, block == @as(Block, @splat(0)))) return null;
        info.cr = info.cr or @reduce(.Or, block == @as(Block, @splat('\r')));
        if (numbered) info.lines += @reduce(.Add, @as(Block, @intFromBool(block == @as(Block, @splat('\n')))));
        if (check_next or @reduce(.Or, block >= @as(Block, @splat(0x80)))) {
            if (!valid(prev, block)) return null;
            check_next = block[width - 1] >= 0x80;
        }
        prev = block;
    }
    const tail = bytes[at..];
    if (check_next) {
        at -= 1;
        while (bytes[at] & 0xc0 == 0x80) at -= 1;
    }
    if (!std.unicode.utf8ValidateSlice(bytes[at..]) or std.mem.findScalar(u8, tail, 0) != null) return null;
    info.cr = info.cr or std.mem.findScalar(u8, tail, '\r') != null;
    if (numbered) info.lines += std.mem.countScalar(u8, tail, '\n');
    return info;
}

pub fn normalize(buffer: *std.ArrayList(u8), cr: bool) []const u8 {
    if (cr) {
        const bytes = buffer.items;
        var start: usize = 0;
        var pos: usize = 0;
        var removed: usize = 0;
        while (std.mem.findScalarPos(u8, bytes, pos, '\r')) |i| {
            pos = i + 1;
            if (pos == bytes.len or bytes[pos] != '\n') continue;
            if (removed != 0) @memmove(bytes[start - removed ..][0 .. i - start], bytes[start..i]);
            removed += 1;
            start = pos;
        }
        if (removed != 0) {
            @memmove(bytes[start - removed ..][0 .. bytes.len - start], bytes[start..]);
            buffer.items.len -= removed;
        }
    }
    if (buffer.getLast() != '\n') buffer.appendAssumeCapacity('\n');
    return buffer.items;
}

test "text validation agrees with UTF-8 at vector boundaries" {
    var bytes: [3 * width + 7]u8 = undefined;
    for (0..width + 1) |at| {
        for ([_][]const u8{ "é", "漢", "🌍", "\xc0\x80", "\xed\xa0\x80", "\xf4\x90\x80\x80", "\xe0\x80\x80", "\x80", "\xf0\x8f\x80\x80", "\x00", "\xff" }) |seq| {
            @memset(&bytes, 'a');
            @memcpy(bytes[at..][0..seq.len], seq);
            for (0..seq.len + 2) |len| {
                const input = bytes[0 .. at + len];
                const expected = std.mem.findScalar(u8, input, 0) == null and std.unicode.utf8ValidateSlice(input);
                try std.testing.expectEqual(expected, inspect(input, true) != null);
            }
            try std.testing.expectEqual(seq[0] != 0 and std.unicode.utf8ValidateSlice(seq), inspect(&bytes, false) != null);
        }
    }
}

test "remove only CR before an existing newline" {
    var bytes = ("a\rb\r\n\r\r\n\r\nend\r" ++ " ").*;
    var buf = std.ArrayList(u8).initBuffer(&bytes);
    buf.items.len = bytes.len - 1;
    const info = inspect(buf.items, true).?;
    try std.testing.expectEqual(3, info.lines);
    try std.testing.expectEqualStrings("a\rb\n\r\n\nend\r\n", normalize(&buf, info.cr));
}
