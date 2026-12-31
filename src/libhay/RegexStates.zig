const States = @This();
const std = @import("std");

pub const max_nodes = 512;
pub const Set = std.bit_set.Static(max_nodes);
pub const Context = enum { edge, word, cr, other };
pub const State = struct { nodes: Set = .empty, context: Context = .other };

const table_len = 1 << 14;
const word_count = 1 << 12;
pub const max_states = 1 << 11;
const slot_count = 2 * max_states;
const bytes_per_step = 2;

pub const unknown = table_len;
pub const matched = unknown + 1;
pub const dead = unknown + 2;
pub const restart = unknown + 3;
pub const flag = 1 << 15;

table: [table_len]u16,
words: [word_count]usize,
contexts: [max_states]Context,
slots: [slot_count]u16,
count: u16,
limit: u16,
width: u8,
shift: u4,
steps: usize,
scanned: usize,

pub fn init(s: *States, node_count: usize, columns: usize) void {
    s.width = @intCast(std.math.divCeil(usize, node_count, @bitSizeOf(usize)) catch unreachable);
    s.shift = @intCast(std.math.log2_int_ceil(usize, columns));
    s.limit = @intCast(@min(max_states, word_count / @as(usize, s.width), @as(usize, table_len) >> s.shift));
    s.clear();
}

pub fn clear(s: *States) void {
    s.count = 0;
    s.steps = 0;
    s.scanned = 0;
    @memset(&s.slots, 0);
}

pub fn worthKeeping(s: *const States) bool {
    return s.scanned >= bytes_per_step * s.steps;
}

pub fn index(s: *const States, state: u16) usize {
    return state >> s.shift;
}

fn nodes(s: *const States, i: usize) []const usize {
    return s.words[i * s.width ..][0..s.width];
}

pub fn get(s: *const States, state: u16) State {
    const i = s.index(state);
    var result: State = .{ .context = s.contexts[i] };
    @memcpy(result.nodes.masks[0..s.width], s.nodes(i));
    return result;
}

pub fn add(s: *States, state: *const State) ?u16 {
    const wanted = state.nodes.masks[0..s.width];
    var slot = std.hash.Wyhash.hash(@backingInt(state.context), std.mem.sliceAsBytes(wanted)) % slot_count;
    while (s.slots[slot] != 0) : (slot = (slot + 1) % slot_count) {
        const i = s.slots[slot] - 1;
        if (s.contexts[i] == state.context and std.mem.eql(usize, s.nodes(i), wanted)) return i << s.shift;
    }
    if (s.count == s.limit) return null;
    const i = s.count;
    s.count += 1;
    s.slots[slot] = s.count;
    s.contexts[i] = state.context;
    @memcpy(s.words[i * @as(usize, s.width) ..][0..s.width], wanted);
    const id = i << s.shift;
    @memset(s.table[id..][0 .. @as(usize, 1) << s.shift], unknown);
    return id;
}
