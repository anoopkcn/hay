const RegexFilter = @This();
const std = @import("std");
const literal = @import("literal.zig");

const max_probes = 4;
probes: [max_probes]Probe = undefined,
count: usize = 0,

pub const Probe = struct {
    const Bytes = [16]u8;

    bytes: Bytes = undefined,
    len: usize = 0,
    other: ?Bytes = null,

    pub fn append(p: *Probe, byte: u8) void {
        if (p.len == p.bytes.len) return;
        p.bytes[p.len] = byte;
        p.len += 1;
    }

    pub fn find(p: *const Probe, data: []const u8, fold: bool) ?usize {
        const text = p.bytes[0..p.len];
        if (p.other) |*other| return literal.firstEither(data, text, other[0..p.len], fold);
        return literal.first(data, text, fold);
    }
};

pub fn add(f: *RegexFilter, probe: Probe) void {
    if (probe.len == 0) return;
    var i: usize = 0;
    while (i < f.count and f.probes[i].len >= probe.len) : (i += 1) {
        const p = &f.probes[i];
        if (p.other == null and probe.other == null and std.mem.eql(u8, p.bytes[0..p.len], probe.bytes[0..probe.len])) return;
    }
    if (i == max_probes) return;
    f.count = @min(f.count + 1, max_probes);
    @memmove(f.probes[i + 1 .. f.count], f.probes[i .. f.count - 1]);
    f.probes[i] = probe;
}

pub fn alternation(left: *const RegexFilter, right: *const RegexFilter) RegexFilter {
    if (left.count == 0 or right.count == 0) return .{};
    const a = &left.probes[0];
    const b = &right.probes[0];
    if (a.other != null or b.other != null) return .{};
    var result: RegexFilter = .{};
    result.add(.{ .bytes = a.bytes, .other = b.bytes, .len = @min(a.len, b.len) });
    return result;
}

pub const Selector = struct {
    const sample_size = 8192;
    const sample_hits = 64;
    const sample_interval = 256 * 1024;

    selected: usize = 0,
    remaining: usize = 0,

    pub fn choose(s: *Selector, f: *const RegexFilter, data: []const u8, fold: bool) ?*const Probe {
        if (f.count == 0) return null;
        if (f.count == 1) return &f.probes[0];
        if (s.remaining == 0) {
            const sample = data[0..@min(data.len, sample_size)];
            var fewest: usize = sample_hits + 1;
            for (f.probes[0..f.count], 0..) |*probe, i| {
                var rest = sample;
                var hits: usize = 0;
                while (hits < fewest and hits < sample_hits) {
                    const at = probe.find(rest, fold) orelse break;
                    rest = rest[at + probe.len ..];
                    hits += 1;
                }
                if (hits < fewest) {
                    s.selected = i;
                    fewest = hits;
                    if (hits == 0) break;
                }
            }
            s.remaining = sample_interval;
        }
        s.remaining -|= data.len;
        return &f.probes[s.selected];
    }
};

pub const Lines = struct {
    data: []const u8,
    probe: ?*const Probe,
    fold: bool,
    start: usize = 0,
    end: usize = 0,
    number: usize = 0,

    pub fn next(it: *Lines) ?[]const u8 {
        if (it.end == it.data.len) return null;
        const rest = it.data[it.end..];
        const at = if (it.probe) |p| p.find(rest, it.fold) orelse return null else 0;
        it.start = it.end + literal.afterLastNewline(rest[0..at]);
        it.end += std.mem.findScalarPos(u8, rest, at, '\n').? + 1;
        return it.data[it.start .. it.end - 1];
    }

    pub fn nextNumbered(it: *Lines) ?[]const u8 {
        const previous = it.end;
        const line = it.next() orelse return null;
        if (it.start != previous) it.number += std.mem.countScalar(u8, it.data[previous..it.start], '\n');
        it.number += 1;
        return line;
    }
};
