const std = @import("std");

const width = std.simd.suggestVectorLength(u8) orelse 16;
const Block = @Vector(width, u8);
const Bits = @Int(.unsigned, width);

pub const Info = struct {
    cr: bool = false,
    lines: usize = 0,
};

inline fn invalidMask(previous: Block, current: Block) @Vector(width, bool) {
    const prev = std.simd.mergeShift(previous, current, width - 1);
    const prev2 = std.simd.mergeShift(previous, current, width - 2);
    const prev3 = std.simd.mergeShift(previous, current, width - 3);
    const continuation = (current & @as(Block, @splat(0xc0))) == @as(Block, @splat(0x80));
    const expected = (prev >= @as(Block, @splat(0xc0))) |
        (prev2 >= @as(Block, @splat(0xe0))) |
        (prev3 >= @as(Block, @splat(0xf0)));
    const invalid = (current -% @as(Block, @splat(0xc0)) < @as(Block, @splat(2))) |
        (current > @as(Block, @splat(0xf4))) |
        outside(prev, current, 0xe0, 0xa0, 0xbf) |
        outside(prev, current, 0xed, 0x80, 0x9f) |
        outside(prev, current, 0xf0, 0x90, 0xbf) |
        outside(prev, current, 0xf4, 0x80, 0x8f);
    return (expected != continuation) | invalid;
}

inline fn outside(prev: Block, current: Block, lead: u8, low: u8, high: u8) @Vector(width, bool) {
    return (prev == @as(Block, @splat(lead))) &
        (current -% @as(Block, @splat(low)) > @as(Block, @splat(high - low)));
}

pub fn inspect(bytes: []const u8, comptime numbered: bool) ?Info {
    return scan(bytes, numbered, true);
}

fn scan(bytes: []const u8, comptime numbered: bool, comptime utf8: bool) ?Info {
    var info: Info = .{};
    var prev: Block = @splat(0);
    var at: usize = 0;
    var check_next = false;
    var cr_acc: @Vector(width, bool) = @splat(false);
    const cr_vec: Block = @splat('\r');
    const nl_vec: Block = @splat('\n');
    const high_vec: Block = @splat(0x80);
    const stride = 4 * width;
    const batch_iters = 63;

    while (at + stride <= bytes.len) {
        const remaining_iters = (bytes.len - at) / stride;
        const iters = @min(remaining_iters, batch_iters);
        var min_acc: Block = @splat(255);
        var nl_acc: Block = @splat(0);
        for (0..iters) |_| {
            const b0: Block = bytes[at..][0..width].*;
            const b1: Block = bytes[at + width ..][0..width].*;
            const b2: Block = bytes[at + 2 * width ..][0..width].*;
            const b3: Block = bytes[at + 3 * width ..][0..width].*;
            at += stride;
            min_acc = @min(min_acc, @min(@min(b0, b1), @min(b2, b3)));
            cr_acc |= ((b0 == cr_vec) | (b1 == cr_vec)) | ((b2 == cr_vec) | (b3 == cr_vec));
            if (numbered) {
                const c0: Block = @intFromBool(b0 == nl_vec);
                const c1: Block = @intFromBool(b1 == nl_vec);
                const c2: Block = @intFromBool(b2 == nl_vec);
                const c3: Block = @intFromBool(b3 == nl_vec);
                nl_acc += (c0 + c1) + (c2 + c3);
            }
            const any_high = (b0 | b1) | (b2 | b3);
            if (utf8 and (check_next or @reduce(.Or, any_high >= high_vec))) {
                if (check_next or @reduce(.Or, b0 >= high_vec)) {
                    if (@reduce(.Or, invalidMask(prev, b0))) return null;
                    check_next = b0[width - 1] >= 0x80;
                }
                if (check_next or @reduce(.Or, b1 >= high_vec)) {
                    if (@reduce(.Or, invalidMask(b0, b1))) return null;
                    check_next = b1[width - 1] >= 0x80;
                }
                if (check_next or @reduce(.Or, b2 >= high_vec)) {
                    if (@reduce(.Or, invalidMask(b1, b2))) return null;
                    check_next = b2[width - 1] >= 0x80;
                }
                if (check_next or @reduce(.Or, b3 >= high_vec)) {
                    if (@reduce(.Or, invalidMask(b2, b3))) return null;
                    check_next = b3[width - 1] >= 0x80;
                }
            }
            prev = b3;
        }
        if (@reduce(.Min, min_acc) == 0) return null;
        if (numbered) info.lines += @reduce(.Add, @as(@Vector(width, u16), nl_acc));
    }

    while (at + width <= bytes.len) : (at += width) {
        const block: Block = bytes[at..][0..width].*;
        if (@reduce(.Or, block == @as(Block, @splat(0)))) return null;
        cr_acc |= block == cr_vec;
        if (numbered) info.lines += @reduce(.Add, @as(@Vector(width, u16), @intFromBool(block == nl_vec)));
        if (utf8 and (check_next or @reduce(.Or, block >= high_vec))) {
            if (@reduce(.Or, invalidMask(prev, block))) return null;
            check_next = block[width - 1] >= 0x80;
        }
        prev = block;
    }
    info.cr = @reduce(.Or, cr_acc);
    const tail = bytes[at..];
    if (check_next) {
        at -= 1;
        while (bytes[at] & 0xc0 == 0x80) at -= 1;
    }
    if (utf8 and !std.unicode.utf8ValidateSlice(bytes[at..])) return null;
    if (std.mem.findScalar(u8, tail, 0) != null) return null;
    info.cr = info.cr or std.mem.findScalar(u8, tail, '\r') != null;
    if (numbered) info.lines += std.mem.countScalar(u8, tail, '\n');
    return info;
}

pub fn inspectBytes(bytes: []const u8, comptime numbered: bool) ?Info {
    return scan(bytes, numbered, false);
}

pub fn normalize(buffer: *std.ArrayList(u8), cr: bool) []const u8 {
    if (cr) {
        const bytes = buffer.items;
        var pos: usize = 0;
        const first: ?usize = while (std.mem.findScalarPos(u8, bytes, pos, '\r')) |i| {
            pos = i + 1;
            if (pos < bytes.len and bytes[pos] == '\n') break i;
        } else null;
        if (first) |start| {
            var dst = start;
            var src = start + 1;
            const cr_vec: Block = @splat('\r');
            const nl_vec: Block = @splat('\n');
            const iota = std.simd.iota(u8, width);
            while (src + width < bytes.len) {
                const block: Block = bytes[src..][0..width].*;
                const crs = block == cr_vec;
                if (!@reduce(.Or, crs)) {
                    bytes[dst..][0..width].* = block;
                    dst += width;
                    src += width;
                    continue;
                }
                const next: Block = bytes[src + 1 ..][0..width].*;
                const crlf = crs & (next == nl_vec);
                const mask: Bits = @bitCast(crlf);
                if (mask == 0) {
                    bytes[dst..][0..width].* = block;
                    dst += width;
                    src += width;
                } else if (mask & (mask - 1) == 0) {
                    const k: u8 = @intCast(@ctz(mask));
                    const shifted = std.simd.shiftElementsLeft(block, 1, 0);
                    bytes[dst..][0..width].* = @select(u8, iota < @as(Block, @splat(k)), block, shifted);
                    dst += width - 1;
                    src += width;
                } else {
                    var rem = mask;
                    var lane: usize = 0;
                    const arr: [width]u8 = block;
                    while (rem != 0) : (rem &= rem - 1) {
                        const k: usize = @ctz(rem);
                        const n = k - lane;
                        @memcpy(bytes[dst..][0..n], arr[lane..k]);
                        dst += n;
                        lane = k + 1;
                    }
                    const tail_n = width - lane;
                    @memcpy(bytes[dst..][0..tail_n], arr[lane..]);
                    dst += tail_n;
                    src += width;
                }
            }
            while (src < bytes.len) : (src += 1) {
                if (bytes[src] == '\r' and src + 1 < bytes.len and bytes[src + 1] == '\n') continue;
                bytes[dst] = bytes[src];
                dst += 1;
            }
            buffer.items.len = dst;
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
                try std.testing.expectEqual(std.mem.findScalar(u8, input, 0) == null, inspectBytes(input, true) != null);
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

test "inspect handles 64-byte batches, high newline counts, and multi-byte seams" {
    var big: [4 * width * 70 + 19]u8 = @splat('\n');
    const all_nl = inspect(&big, true).?;
    try std.testing.expectEqual(big.len, all_nl.lines);
    try std.testing.expect(!all_nl.cr);

    big[4 * width * 65 + 3] = 0;
    try std.testing.expectEqual(null, inspect(&big, true));
    big[4 * width * 65 + 3] = '\r';
    const with_cr = inspect(&big, true).?;
    try std.testing.expect(with_cr.cr);
    try std.testing.expectEqual(big.len - 1, with_cr.lines);
    big[0] = 0xff;
    const raw = inspectBytes(&big, true).?;
    try std.testing.expect(raw.cr);
    try std.testing.expectEqual(big.len - 2, raw.lines);

    @memset(&big, 'a');
    for ([_]usize{ 4 * width - 1, 4 * width - 2, 4 * width - 3, width - 1, width - 2 }) |at| {
        for ([_][]const u8{ "é", "漢", "🌍" }) |seq| {
            @memcpy(big[at..][0..seq.len], seq);
            try std.testing.expect(inspect(&big, true) != null);
            @memset(big[at..][0..seq.len], 'a');
        }
        big[at] = 0xf0;
        try std.testing.expectEqual(null, inspect(&big, true));
        big[at] = 'a';
    }
}

test "normalize strips CRLF across vector boundaries and multiple hits per vector" {
    var raw: [5 * width + 16]u8 = undefined;
    var expected: [5 * width + 16]u8 = undefined;
    for ([_]usize{ 0, 1, width - 1, width, width + 1, 2 * width - 1 }) |offset| {
        var rlen: usize = 0;
        var elen: usize = 0;
        @memset(raw[0..offset], 'x');
        @memset(expected[0..offset], 'x');
        rlen = offset;
        elen = offset;
        const seq = "a\r\nb\r\n\r\n\r\nc\rd\r\n";
        for (0..3) |_| {
            @memcpy(raw[rlen..][0..seq.len], seq);
            rlen += seq.len;
            const out = "a\nb\n\n\nc\rd\n";
            @memcpy(expected[elen..][0..out.len], out);
            elen += out.len;
        }
        raw[rlen] = '\r';
        rlen += 1;
        expected[elen] = '\r';
        expected[elen + 1] = '\n';
        elen += 2;
        var buf = std.ArrayList(u8).initBuffer(&raw);
        buf.items.len = rlen;
        try std.testing.expectEqualStrings(expected[0..elen], normalize(&buf, true));
    }
}
