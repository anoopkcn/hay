const LiteralSet = @This();
const std = @import("std");
const builtin = @import("builtin");
const literal = @import("literal.zig");
const width = literal.width;
const neon_masks = literal.neon_masks;
const max_len = @import("limits.zig").max_query_len;
const Block = @Vector(width, u8);
const Mask = @Int(.unsigned, width);
const Hit = @import("Regex.zig").Match;
const max_pairs = 24;

const Shuffle = enum { none, neon, avx2, ssse3 };
pub const shuffle: Shuffle = if (builtin.cpu.arch == .aarch64 and width == 16)
    .neon
else if (builtin.cpu.arch == .x86_64 and width == 32 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx2))
    .avx2
else if (builtin.cpu.arch == .x86_64 and width == 16 and std.Target.x86.featureSetHas(builtin.cpu.features, .ssse3))
    .ssse3
else
    .none;

const Node = struct {
    byte: u8,
    depth: u16,
    child: u16 = 0,
    sibling: u16 = 0,
    failure: u16 = 0,
    output: u16 = 0,
    priority: u16 = 0,
};

nodes: [max_len + 1]Node = undefined,
roots: [256]u16 = @splat(0),
count: u16 = 0,
shortest: u16 = max_len,
longest: u16 = 0,
fold: bool,
pairs: [max_pairs][2]u8 = undefined,
pair_count: usize = 0,
lo0: [16]u8 = @splat(0),
hi0: [16]u8 = @splat(0),
lo1: [16]u8 = @splat(0),
hi1: [16]u8 = @splat(0),

pub fn init(pattern: []const u8, fold: bool, fits_dfa: bool) ?LiteralSet {
    if (std.mem.findScalar(u8, pattern, '|') == null or
        std.mem.findAny(u8, pattern, "\\[]()^$.*+?{}\n") != null) return null;
    var set: LiteralSet = .{ .fold = fold };
    var parts = std.mem.splitScalar(u8, pattern, '|');
    var priority: u16 = 0;
    while (parts.next()) |part| : (priority += 1) {
        if (part.len == 0) return null;
        set.add(part, priority);
    }
    if (fits_dfa and set.shortest == 1) return null;
    parts.reset();
    pairs: while (parts.next()) |part| {
        const pair = [2]u8{ set.normalize(part[0]), set.normalize(part[set.shortest - 1]) };
        for (set.pairs[0..set.pair_count]) |previous| {
            if (std.mem.eql(u8, &pair, &previous)) continue :pairs;
        }
        if (set.pair_count == max_pairs) {
            if (fits_dfa) return null;
            set.pair_count = 0;
            break;
        }
        set.pairs[set.pair_count] = pair;
        set.pair_count += 1;
    }
    if (comptime shuffle != .none) {
        if (set.pair_count >= 3) {
            for (set.pairs[0..set.pair_count], 0..) |pair, i| {
                const bit: u8 = @as(u8, 1) << @intCast(i & 7);
                addMask(&set.lo0, &set.hi0, pair[0], bit, fold);
                addMask(&set.lo1, &set.hi1, pair[1], bit, fold);
            }
        }
    }
    set.link();
    return set;
}

fn addMask(lo: *[16]u8, hi: *[16]u8, byte: u8, bit: u8, fold: bool) void {
    lo[byte & 0x0f] |= bit;
    hi[byte >> 4] |= bit;
    if (fold and std.ascii.isAlphabetic(byte)) {
        const other = byte ^ 0x20;
        lo[other & 0x0f] |= bit;
        hi[other >> 4] |= bit;
    }
}

fn normalize(set: *const LiteralSet, c: u8) u8 {
    return if (set.fold) std.ascii.toLower(c) else c;
}

fn child(set: *const LiteralSet, parent: u16, c: u8) u16 {
    if (parent == 0) return set.roots[c];
    var id = set.nodes[parent].child;
    while (id != 0 and set.nodes[id].byte != c) id = set.nodes[id].sibling;
    return id;
}

fn add(set: *LiteralSet, text: []const u8, priority: u16) void {
    var parent: u16 = 0;
    for (text, 1..) |raw, depth| {
        const c = set.normalize(raw);
        var id = set.child(parent, c);
        if (id == 0) {
            set.count += 1;
            id = set.count;
            set.nodes[id] = .{ .byte = c, .depth = @intCast(depth) };
            if (parent == 0) {
                set.roots[c] = id;
            } else {
                set.nodes[id].sibling = set.nodes[parent].child;
                set.nodes[parent].child = id;
            }
        }
        parent = id;
    }
    const node = &set.nodes[parent];
    if (node.output == 0) {
        node.output = parent;
        node.priority = priority;
    }
    set.shortest = @min(set.shortest, @as(u16, @intCast(text.len)));
    set.longest = @max(set.longest, @as(u16, @intCast(text.len)));
}

fn advance(set: *const LiteralSet, from: u16, c: u8) u16 {
    var state = from;
    while (state != 0) : (state = set.nodes[state].failure) {
        const next = set.child(state, c);
        if (next != 0) return next;
    }
    return set.roots[c];
}

fn link(set: *LiteralSet) void {
    var pending: [max_len]u16 = undefined;
    var n: usize = 0;
    for (set.roots) |id| {
        if (id == 0) continue;
        pending[n] = id;
        n += 1;
    }
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const parent = &set.nodes[pending[i]];
        var id = parent.child;
        while (id != 0) : (id = set.nodes[id].sibling) {
            const node = &set.nodes[id];
            node.failure = set.advance(parent.failure, node.byte);
            if (node.output == 0 and node.failure != 0) node.output = set.nodes[node.failure].output;
            pending[n] = id;
            n += 1;
        }
    }
}

fn automaton(set: *const LiteralSet, data: []const u8, offset: usize) ?Hit {
    var state: u16 = 0;
    var best: ?Hit = null;
    var priority: u16 = 0;
    for (data[offset..], offset + 1..) |c, end| {
        state = set.advance(state, set.normalize(c));
        if (state == 0) {
            if (best != null) break;
            continue;
        }
        const id = set.nodes[state].output;
        if (id != 0) {
            const node = &set.nodes[id];
            const start = end - node.depth;
            if (best == null or start < best.?.start or (start == best.?.start and node.priority < priority)) {
                best = .{ .start = start, .end = end };
                priority = node.priority;
            }
        }
        if (best != null and end - best.?.start >= set.longest) break;
    }
    return best;
}

fn at(set: *const LiteralSet, data: []const u8, start: usize, comptime fold: bool) ?Hit {
    var id: u16 = 0;
    var best: ?Hit = null;
    var priority: u16 = std.math.maxInt(u16);
    for (data[start..], start + 1..) |c, end| {
        id = set.child(id, if (fold) std.ascii.toLower(c) else c);
        if (id == 0) break;
        const node = &set.nodes[id];
        if (node.output == id and node.priority < priority) {
            best = .{ .start = start, .end = end };
            priority = node.priority;
        }
        if (node.child == 0) break;
    }
    return best;
}

pub inline fn shuffle16(lut: @Vector(16, u8), idx: Block) Block {
    return switch (shuffle) {
        .neon => asm ("tbl %[out].16b, { %[lut].16b }, %[idx].16b"
            : [out] "=w" (-> Block),
            : [lut] "w" (lut),
              [idx] "w" (idx),
        ),
        .avx2 => asm ("vpshufb %[idx], %[lut], %[out]"
            : [out] "=x" (-> Block),
            : [lut] "x" (std.simd.join(lut, lut)),
              [idx] "x" (idx),
        ),
        .ssse3 => asm ("pshufb %[idx], %[out]"
            : [out] "=x" (-> Block),
            : [idx] "x" (idx),
              [_] "0" (lut),
        ),
        .none => unreachable,
    };
}

inline fn verifyBlock(
    set: *const LiteralSet,
    data: []const u8,
    pos: usize,
    hits: @Vector(width, bool),
    checked: *usize,
    comptime fold: bool,
) union(enum) { none, hit: Hit, fallback: usize } {
    var bits = if (neon_masks) literal.neonMask(hits) else @as(Mask, @bitCast(hits));
    while (bits != 0) : (bits &= bits - 1) {
        const start = pos + @ctz(bits) / (if (neon_masks) 4 else 1);
        if (set.at(data, start, fold)) |hit| return .{ .hit = hit };
        checked.* += set.longest;
        if (checked.* > start + 256) return .{ .fallback = start + 1 };
    }
    return .none;
}

inline fn teddyBlock(
    ptr: [*]const u8,
    gap: usize,
    lo0: @Vector(16, u8),
    hi0: @Vector(16, u8),
    lo1: @Vector(16, u8),
    hi1: @Vector(16, u8),
) Block {
    const low_mask: Block = @splat(0x0f);
    const a: Block = ptr[0..width].*;
    const b: Block = (ptr + gap)[0..width].*;
    const ma = shuffle16(lo0, a & low_mask) & shuffle16(hi0, a >> @splat(4));
    const mb = shuffle16(lo1, b & low_mask) & shuffle16(hi1, b >> @splat(4));
    return ma & mb;
}

fn scanTeddy(set: *const LiteralSet, data: []const u8, comptime fold: bool) ?Hit {
    const gap = set.shortest - 1;
    const lo0: @Vector(16, u8) = set.lo0;
    const hi0: @Vector(16, u8) = set.hi0;
    const lo1: @Vector(16, u8) = set.lo1;
    const hi1: @Vector(16, u8) = set.hi1;
    const zero: Block = @splat(0);
    var pos: usize = 0;
    var checked: usize = 0;
    while (pos + gap + 4 * width <= data.len) : (pos += 4 * width) {
        const ptr = data.ptr + pos;
        const c0 = teddyBlock(ptr, gap, lo0, hi0, lo1, hi1);
        const c1 = teddyBlock(ptr + width, gap, lo0, hi0, lo1, hi1);
        const c2 = teddyBlock(ptr + 2 * width, gap, lo0, hi0, lo1, hi1);
        const c3 = teddyBlock(ptr + 3 * width, gap, lo0, hi0, lo1, hi1);
        if (@reduce(.Max, (c0 | c1) | (c2 | c3)) == 0) continue;
        inline for (.{ c0, c1, c2, c3 }, 0..) |c, lane| {
            if (@reduce(.Max, c) != 0) {
                switch (set.verifyBlock(data, pos + lane * width, c != zero, &checked, fold)) {
                    .none => {},
                    .hit => |h| return h,
                    .fallback => |at_pos| return set.automaton(data, at_pos),
                }
            }
        }
    }
    while (pos + gap + width <= data.len) : (pos += width) {
        const c = teddyBlock(data.ptr + pos, gap, lo0, hi0, lo1, hi1);
        if (@reduce(.Max, c) == 0) continue;
        switch (set.verifyBlock(data, pos, c != zero, &checked, fold)) {
            .none => {},
            .hit => |h| return h,
            .fallback => |at_pos| return set.automaton(data, at_pos),
        }
    }
    return set.automaton(data, pos);
}

inline fn pairHits(
    ptr: [*]const u8,
    gap: usize,
    comptime n: usize,
    first: [n]Block,
    last: [n]Block,
    comptime fold: bool,
) @Vector(width, bool) {
    const raw_a: Block = ptr[0..width].*;
    const raw_b: Block = (ptr + gap)[0..width].*;
    const a = if (fold) raw_a | @as(Block, @splat(0x20)) else raw_a;
    const b = if (fold) raw_b | @as(Block, @splat(0x20)) else raw_b;
    var hits: @Vector(width, bool) = @splat(false);
    inline for (0..n) |i| hits |= (a == first[i]) & (b == last[i]);
    return hits;
}

fn scan(set: *const LiteralSet, data: []const u8, comptime n: usize, comptime fold: bool) ?Hit {
    const gap = set.shortest - 1;
    var first: [n]Block = undefined;
    var last: [n]Block = undefined;
    const mask: u8 = if (fold) 0x20 else 0;
    inline for (0..n) |i| {
        const pair = set.pairs[@min(i, set.pair_count - 1)];
        first[i] = @splat(pair[0] | mask);
        last[i] = @splat(pair[1] | mask);
    }
    var pos: usize = 0;
    var checked: usize = 0;
    while (pos + gap + 4 * width <= data.len) : (pos += 4 * width) {
        const ptr = data.ptr + pos;
        const h0 = pairHits(ptr, gap, n, first, last, fold);
        const h1 = pairHits(ptr + width, gap, n, first, last, fold);
        const h2 = pairHits(ptr + 2 * width, gap, n, first, last, fold);
        const h3 = pairHits(ptr + 3 * width, gap, n, first, last, fold);
        if (!@reduce(.Or, (h0 | h1) | (h2 | h3))) continue;
        inline for (.{ h0, h1, h2, h3 }, 0..) |h, lane| {
            if (@reduce(.Or, h)) {
                switch (set.verifyBlock(data, pos + lane * width, h, &checked, fold)) {
                    .none => {},
                    .hit => |hit| return hit,
                    .fallback => |at_pos| return set.automaton(data, at_pos),
                }
            }
        }
    }
    while (pos + gap + width <= data.len) : (pos += width) {
        const h = pairHits(data.ptr + pos, gap, n, first, last, fold);
        if (!@reduce(.Or, h)) continue;
        switch (set.verifyBlock(data, pos, h, &checked, fold)) {
            .none => {},
            .hit => |hit| return hit,
            .fallback => |at_pos| return set.automaton(data, at_pos),
        }
    }
    return set.automaton(data, pos);
}

pub fn find(set: *const LiteralSet, data: []const u8) ?Hit {
    if (set.pair_count == 0) return set.automaton(data, 0);
    return switch (set.fold) {
        inline else => |fold| switch (set.pair_count) {
            1 => set.scan(data, 1, fold),
            2 => set.scan(data, 2, fold),
            else => if (comptime shuffle != .none)
                set.scanTeddy(data, fold)
            else switch (set.pair_count) {
                3, 4 => set.scan(data, 4, fold),
                5, 6 => set.scan(data, 6, fold),
                7, 8 => set.scan(data, 8, fold),
                9...12 => set.scan(data, 12, fold),
                13...16 => set.scan(data, 16, fold),
                else => set.scan(data, max_pairs, fold),
            },
        },
    };
}
