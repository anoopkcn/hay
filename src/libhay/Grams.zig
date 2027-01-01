const Grams = @This();
const std = @import("std");
const Query = @import("match.zig").Query;
const Chunk = @import("Store.zig").Chunk;
const Filter = @import("RegexFilter.zig");

pub const block_lines = 64;
pub const all: u64 = std.math.maxInt(u64);
const bucket_bits = 10;
pub const Size = enum { full, compact };

bits: FullTable.Bits,

const FullTable = Table(Grams, 2);
pub const build = FullTable.build;
pub const lookup = FullTable.lookup;
pub const select = FullTable.select;

pub const Compact = struct {
    const CompactTable = Table(Compact, 1);
    bits: CompactTable.Bits,

    pub const build = CompactTable.build;
    pub const lookup = CompactTable.lookup;
    pub const select = CompactTable.select;
};

comptime {
    std.debug.assert(Chunk.max_lines == block_lines * @bitSizeOf(u64));
    std.debug.assert(@sizeOf(Grams) <= @sizeOf(Chunk.Index));
}

fn Table(comptime Self: type, comptime suffix_bits: comptime_int) type {
    return struct {
        const ways = 1 << suffix_bits;
        const Bits = [1 << (bucket_bits + suffix_bits)]u64;

        inline fn pair(raw: u32) usize {
            return (((raw & 0xffff) *% 0x9e3779b1) >> (32 - bucket_bits)) * ways;
        }

        inline fn triple(raw: u32) usize {
            return pair(raw) + ((raw *% 0x9e3779b1) >> (32 - suffix_bits));
        }

        pub fn build(table: *Self, chunk: *const Chunk, count: usize) void {
            @memset(&table.bits, 0);
            var line: usize = 0;
            while (line < count) : (line += block_lines) {
                const end = @min(count, line + block_lines);
                const data = chunk.slab[chunk.offsets[line]..chunk.offsets[end]];
                const bit = @as(u64, 1) << @intCast(line / block_lines);
                var at: usize = 0;
                while (at + 3 <= data.len) : (at += 1) {
                    const raw = std.mem.readInt(u24, data[at..][0..3], .little);
                    table.bits[triple(raw)] |= bit;
                }
            }
        }

        pub fn lookup(table: *const Self, raw: u32, comptime n: usize) u64 {
            if (n == 3) return table.bits[triple(raw)];
            const entries: @Vector(ways, u64) = table.bits[pair(raw)..][0..ways].*;
            return @reduce(.Or, entries);
        }

        pub fn select(table: *const Self, query: *const Query) u64 {
            const blocks = required(table, query);
            return if (selective(blocks)) blocks else all;
        }
    };
}

fn mask(table: anytype, text: []const u8, comptime n: usize, fold: bool) u64 {
    const raw = std.mem.readInt(@Int(.unsigned, 8 * n), text[0..n], .little);
    var result = table.lookup(raw, n);
    if (!fold) return result;
    var toggles: u32 = 0;
    inline for (0..n) |i| {
        if (std.ascii.isAlphabetic(text[i])) toggles |= @as(u32, 0x20) << (8 * i);
    }
    var subset = toggles;
    while (subset != 0) : (subset = (subset - 1) & toggles) result |= table.lookup(raw ^ subset, n);
    return result;
}

fn candidates(table: anytype, text: []const u8, fold: bool) u64 {
    if (text.len < 2) return all;
    if (text.len == 2) return mask(table, text, 2, fold);
    var found = all;
    const stride = 1 + (text.len - 3) / 16;
    var at: usize = 0;
    while (at + 3 <= text.len) : (at += stride) {
        found &= mask(table, text[at..], 3, fold);
        if (found == 0) return 0;
    }
    return found & mask(table, text[text.len - 2 ..], 2, fold);
}

pub fn useful(query: *const Query) bool {
    if (query.literal_text) |text| return text.len >= 2;
    const re = query.regex orelse return false;
    return re.filter.count != 0 and re.filter.probes[0].len >= 2;
}

fn selective(blocks: u64) bool {
    return @popCount(blocks) <= 48;
}

pub const Structures = struct {
    const Entry = struct { shape: Filter.Structure, blocks: u64 };
    entries: [4]Entry = undefined,
    len: u8 = 0,
    next: u2 = 0,

    pub fn select(cache: *const Structures, filter: *const Filter) u64 {
        var blocks = all;
        for (filter.structures()) |option| {
            const shape = option orelse continue;
            for (cache.entries[0..cache.len]) |*entry| {
                if (std.meta.eql(entry.shape, shape)) blocks &= entry.blocks;
            }
        }
        return blocks;
    }

    pub fn remember(cache: *Structures, shape: Filter.Structure, blocks: u64) void {
        if (!selective(blocks)) return;
        cache.entries[cache.next] = .{ .shape = shape, .blocks = blocks };
        cache.next +%= 1;
        cache.len = @min(cache.len + 1, cache.entries.len);
    }
};

pub fn required(table: anytype, query: *const Query) u64 {
    if (query.literal_text) |text| return candidates(table, text, query.ignore_case);
    const re = query.regex orelse return all;
    var result = all;
    for (re.filter.probes[0..re.filter.count]) |*probe| {
        if (probe.len < 2) continue;
        var choices: u64 = 0;
        for (probe.texts[0..probe.count]) |*text| choices |= candidates(table, text[0..probe.len], re.fold);
        result &= choices;
        if (result == 0) break;
    }
    return result;
}

pub fn nextRun(remaining: *u64, count: usize) ?struct { usize, usize } {
    if (remaining.* == 0) return null;
    const first: usize = @ctz(remaining.*);
    if (first * block_lines >= count) return null;
    const end = first + @ctz(~(remaining.* >> @intCast(first)));
    remaining.* &= if (end == 64) 0 else all << @intCast(end);
    return .{ first * block_lines, @min(count, end * block_lines) };
}

test "a dense scan leaves the four saved structures intact" {
    var cache: Structures = .{};
    var filter: Filter = .{ .spaced = .{ .first_bytes = .{'a'}, .last_bytes = .{'b'}, .distance = 2, .fold = false } };
    for (2..6) |distance| {
        var spaced = filter.spaced.?;
        spaced.distance = @intCast(distance);
        cache.remember(.{ .spaced = spaced }, distance);
    }
    const run: @import("ClassRun.zig") = .{ .kind = .digit, .len = 3 };
    cache.remember(.{ .class_run = run }, all);
    try std.testing.expectEqual(2, cache.select(&filter));
    cache.remember(.{ .class_run = run }, 0);
    try std.testing.expectEqual(all, cache.select(&filter));
    filter.spaced.?.distance = 3;
    try std.testing.expectEqual(3, cache.select(&filter));
    filter.class_run = run;
    try std.testing.expectEqual(0, cache.select(&filter));
}

test "the last pair of a block and all case variants survive the shared lookup" {
    const Store = @import("Store.zig");
    var store = try Store.init(std.testing.allocator);
    defer store.deinit();
    for (0..Chunk.max_lines) |i| try store.append(switch (i) {
        63 => "Qz\n",
        64 => "pQr\n",
        128 => "abx\n",
        192 => "abc\n",
        4095 => "PQR\n",
        else => ".\n",
    });
    const chunk = store.chunks[0];
    const last: u64 = 1 << 63;
    inline for (.{ Grams, Compact }) |T| {
        var table: T = undefined;
        table.build(chunk, Chunk.max_lines);
        try std.testing.expectEqual(1, candidates(&table, "qZ", true));
        try std.testing.expectEqual(2, candidates(&table, "pQr", false));
        try std.testing.expectEqual(last | 2, candidates(&table, "pqr", true));
        try std.testing.expectEqual(12, mask(&table, "abc", 3, false));
        try std.testing.expectEqual(8, candidates(&table, "abc", false));
    }
    var mask_bits = last | 3;
    try std.testing.expectEqual(.{ 0, 128 }, nextRun(&mask_bits, Chunk.max_lines).?);
    try std.testing.expectEqual(.{ 4032, 4096 }, nextRun(&mask_bits, Chunk.max_lines).?);
    try std.testing.expectEqual(null, nextRun(&mask_bits, Chunk.max_lines));
    mask_bits = all;
    try std.testing.expectEqual(.{ 0, 4096 }, nextRun(&mask_bits, Chunk.max_lines).?);
}
