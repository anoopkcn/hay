const LiteralSet = @This();
const std = @import("std");
const width = @import("literal.zig").width;
const max_len = @import("limits.zig").max_query_len;
const Block = @Vector(width, u8);
const Mask = @Int(.unsigned, width);
const Hit = @import("Regex.zig").Match;
const max_pairs = 24;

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
    set.link();
    return set;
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

fn at(set: *const LiteralSet, data: []const u8, start: usize) ?Hit {
    var id: u16 = 0;
    var best: ?Hit = null;
    var priority: u16 = std.math.maxInt(u16);
    for (data[start..], start + 1..) |c, end| {
        id = set.child(id, set.normalize(c));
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

fn scan(set: *const LiteralSet, data: []const u8, comptime n: usize) ?Hit {
    const gap = set.shortest - 1;
    var first: [n]Block = undefined;
    var last: [n]Block = undefined;
    const mask: u8 = if (set.fold) 0x20 else 0;
    inline for (0..n) |i| {
        const pair = set.pairs[@min(i, set.pair_count - 1)];
        first[i] = @splat(pair[0] | mask);
        last[i] = @splat(pair[1] | mask);
    }
    const fold: Block = @splat(mask);
    var pos: usize = 0;
    var checked: usize = 0;
    while (pos + gap + width <= data.len) : (pos += width) {
        const a = @as(Block, data[pos..][0..width].*) | fold;
        const b = @as(Block, data[pos + gap ..][0..width].*) | fold;
        var hits: @Vector(width, bool) = @splat(false);
        inline for (0..n) |i| hits |= (a == first[i]) & (b == last[i]);
        if (!@reduce(.Or, hits)) continue;
        var bits: Mask = @bitCast(hits);
        while (bits != 0) : (bits &= bits - 1) {
            const start = pos + @ctz(bits);
            if (set.at(data, start)) |hit| return hit;
            checked += set.longest;
            if (checked > start + 256) return set.automaton(data, start + 1);
        }
    }
    return set.automaton(data, pos);
}

pub fn find(set: *const LiteralSet, data: []const u8) ?Hit {
    return switch (set.pair_count) {
        0 => set.automaton(data, 0),
        1, 2 => set.scan(data, 2),
        3, 4 => set.scan(data, 4),
        5, 6 => set.scan(data, 6),
        7, 8 => set.scan(data, 8),
        9...12 => set.scan(data, 12),
        13...16 => set.scan(data, 16),
        else => set.scan(data, max_pairs),
    };
}
