const std = @import("std");
pub const width = std.simd.suggestVectorLength(u8) orelse 16;
const Block = @Vector(width, u8);
pub const neon_masks = @import("builtin").cpu.arch == .aarch64 and width == 16;

pub const Plan = struct {
    const sample_interval = 256 << 10;
    selected: Choices = undefined,
    remaining: usize = 0,

    fn choose(p: *Plan, data: []const u8, text: []const u8, fold: bool) ?*const Choices {
        if (text.len < 3 or text.len > Choices.max_len) return null;
        if (p.remaining != 0 and p.selected.check_count != 0) {
            const previous = p.selected.texts[0][0..p.selected.len];
            const same = if (fold) std.ascii.eqlIgnoreCase(previous, text) else std.mem.eql(u8, previous, text);
            if (!same) p.remaining = 0;
        }
        if (p.remaining == 0) {
            if (data.len < 4096) return null;
            p.selected = .{ .len = text.len };
            p.selected.add(text, fold);
            p.selected.selectBytes(data[0..@min(sample_interval, data.len)], fold);
            p.remaining = sample_interval;
        }
        p.remaining -|= data.len;
        return if (p.selected.check_count != 0) &p.selected else null;
    }

    pub fn lines(p: *Plan, data: []const u8, text: []const u8, ignore_case: bool) Lines {
        return .{
            .data = data,
            .text = text,
            .fold = ignore_case,
            .probe = p.choose(data, text, ignore_case),
        };
    }

    pub fn find(p: *Plan, data: []const u8, text: []const u8, ignore_case: bool) ?usize {
        if (p.choose(data, text, ignore_case)) |probe| return probe.find(data, ignore_case);
        return first(data, text, ignore_case);
    }
};

pub const Lines = struct {
    data: []const u8,
    text: []const u8,
    fold: bool,
    probe: ?*const Choices,
    start: usize = 0,
    end: usize = 0,
    column: usize = 0,
    number: usize = 0,
    consecutive: u8 = 0,

    pub fn locate(it: *const Lines, bytes: []const u8) ?usize {
        if (it.probe) |p| return p.find(bytes, it.fold);
        return first(bytes, it.text, it.fold);
    }

    pub fn next(it: *Lines) ?[]const u8 {
        if (it.end == it.data.len) return null;
        const rest = it.data[it.end..];
        const at = it.locate(rest) orelse return null;
        const start = afterLastNewline(rest[0..at]);
        it.start = it.end + start;
        it.column = at - start;
        it.end += std.mem.findScalarPos(u8, rest, at + it.text.len, '\n').? + 1;
        return it.data[it.start .. it.end - 1];
    }

    pub fn nextNumbered(it: *Lines) ?[]const u8 {
        if (it.consecutive >= 8 and it.end != it.data.len) {
            it.start = it.end;
            it.end = std.mem.findScalarPos(u8, it.data, it.start, '\n').? + 1;
            it.number += 1;
            const line = it.data[it.start .. it.end - 1];
            if (it.locate(line)) |at| {
                it.column = at;
                return line;
            }
            it.consecutive = 0;
        }
        const previous = it.end;
        const line = it.next() orelse return null;
        if (it.start == previous) {
            it.consecutive += 1;
        } else {
            it.consecutive = 0;
            it.number += std.mem.countScalar(u8, it.data[previous..it.start], '\n');
        }
        it.number += 1;
        return line;
    }
};

pub fn first(line: []const u8, text: []const u8, ignore_case: bool) ?usize {
    if (text.len == 0) return 0;
    if (text.len > line.len) return null;
    return switch (ignore_case) {
        inline else => |fold| find(line, text, fold),
    };
}

const TwoWay = struct {
    const limit = Choices.max_len;
    cut: usize = 0,
    period: usize = 1,
    overlap: usize = 0,

    fn byte(b: u8, fold: bool) u8 {
        return if (fold) std.ascii.toLower(b) else b;
    }

    fn suffix(text: []const u8, fold: bool, descending: bool) TwoWay {
        var result: TwoWay = .{};
        var pos: usize = 1;
        var k: usize = 0;
        while (pos + k < text.len) {
            const a = byte(text[result.cut + k], fold);
            const b = byte(text[pos + k], fold);
            if (a == b) {
                k += 1;
                if (k == result.period) {
                    pos += k;
                    k = 0;
                }
            } else if ((a < b) == descending) {
                pos += k + 1;
                k = 0;
                result.period = pos - result.cut;
            } else {
                result.cut = pos;
                pos += 1;
                k = 0;
                result.period = 1;
            }
        }
        return result;
    }

    fn init(text: []const u8, fold: bool) TwoWay {
        const a = suffix(text, fold, false);
        const b = suffix(text, fold, true);
        var result = if (a.cut > b.cut) a else b;
        const cut = result.cut;
        const repeats = if (fold)
            std.ascii.eqlIgnoreCase(text[0..cut], text[result.period..][0..cut])
        else
            std.mem.eql(u8, text[0..cut], text[result.period..][0..cut]);
        if (repeats) {
            result.overlap = text.len - result.period;
        } else {
            result.period = @max(cut, text.len - cut + 1);
        }
        return result;
    }

    fn searchFrom(pattern: TwoWay, bytes: []const u8, text: []const u8, fold: bool, known: usize) ?usize {
        var memory = known;
        var pos: usize = 0;
        while (pos + text.len <= bytes.len) {
            var k = @max(pattern.cut, memory);
            if (memory == 0) {
                const remaining = bytes[pos + k .. bytes.len - text.len + k + 1];
                pos += if (fold) find(remaining, text[k..][0..1], true) orelse return null else std.mem.findScalar(u8, remaining, text[k]) orelse return null;
                k += 1;
            }
            while (k < text.len and byte(text[k], fold) == byte(bytes[pos + k], fold)) k += 1;
            if (k != text.len) {
                pos += k - pattern.cut + 1;
                memory = 0;
                continue;
            }
            k = pattern.cut;
            while (k > memory and byte(text[k - 1], fold) == byte(bytes[pos + k - 1], fold)) k -= 1;
            if (k <= memory) return pos;
            pos += pattern.period;
            memory = pattern.overlap;
        }
        return null;
    }
};

pub const Choices = struct {
    pub const max_count = 8;
    pub const max_len = 16;
    const max_checks = 5;
    const Check = struct { byte: u8, offset: u8 };

    texts: [max_count][max_len]u8 = undefined,
    count: usize = 0,
    len: usize,
    first_bytes: Bytes = .{},
    last_bytes: Bytes = .{},
    same_beginning: bool = true,
    checks: [max_checks - 1][2]Check = undefined,
    check_count: u8 = 0,
    anchor: u8 = 0,
    class_run: ?@import("ClassRun.zig") = null,

    const Sample = struct {
        hits: [max_len]u64 = @splat(0),
        end_hits: usize = 0,
        starts: usize = 0,
    };

    fn sample(c: *const Choices, data: []const u8, text: *const [max_len]u8, comptime fold: bool) Sample {
        const stride = @max(64, data.len / 128) | 1;
        var result: Sample = .{};
        var bit: u64 = 1;
        var pos: usize = 0;
        while (pos + width + c.len - 1 <= data.len and bit != 0) : (pos += stride) {
            result.starts += width;
            const first_hits = matchesByte(data[pos..][0..width].*, text[0], fold);
            var mask: @Int(.unsigned, width) = @bitCast(first_hits);
            while (mask != 0 and bit != 0) : (mask &= mask - 1) {
                const at = pos + @ctz(mask);
                const last = data[at + c.len - 1];
                const value = if (fold) std.ascii.toLower(last) else last;
                if (std.mem.findScalar(u8, c.last_bytes.values[0..c.last_bytes.count], value) != null) result.end_hits += 1;
                for (1..c.len) |j| {
                    const b = data[at + j];
                    if ((if (fold) std.ascii.toLower(b) else b) == text[j]) result.hits[j] |= bit;
                }
                bit <<= 1;
            }
        }
        return result;
    }

    pub fn selectBytes(c: *Choices, data: []const u8, fold: bool) void {
        c.check_count = 0;
        c.anchor = 0;
        if (c.len < 3 or data.len < 1024) return;
        if (c.first_bytes.count <= 2) c.selectAnchored(data, fold);
        const cost = if (c.check_count == 0) c.comparisons() else c.check_count * c.first_bytes.count;
        if (cost <= 2) return;
        const text = c.texts[0][0..c.len];
        var shared = ~@as(u16, 0) >> @intCast(max_len - c.len);
        for (c.texts[1..c.count]) |*other| {
            for (text, 0..) |b, j| if (other[j] != b) {
                shared &= ~(@as(u16, 1) << @intCast(j));
            };
        }
        const samples = 8;
        const stride = data.len / samples;
        const sample_len = @min(256, stride);
        var offsets = shared & ~@as(u16, 1);
        for (2..@min(4, cost)) |len| {
            offsets &= shared >> @intCast(len - 1);
            var positions = offsets;
            while (positions != 0) : (positions &= positions - 1) {
                const at: usize = @ctz(positions);
                const gram = text[at..][0..len];
                for (0..samples) |i| {
                    if (first(data[i * stride ..][0..sample_len], gram, fold) != null) break;
                } else {
                    c.anchor = @intCast(at);
                    c.check_count = @intCast(len);
                    for (1..len) |j| c.checks[j - 1][0] = .{ .byte = gram[j], .offset = @intCast(at + j) };
                    return;
                }
            }
        }
    }

    fn selectAnchored(c: *Choices, data: []const u8, fold: bool) void {
        const bytes_per_rejection: usize = if (c.count == 1) 256 else 1024;
        var original: usize = 0;
        var survivors: [max_checks + 1]usize = @splat(0);
        var limit: usize = @min(max_checks, c.len);
        for (c.first_bytes.values[0..c.first_bytes.count], 0..) |byte, i| {
            const example = for (c.texts[0..c.count]) |*text| {
                if (text[0] == byte) break text;
            } else unreachable;
            const stats = switch (fold) {
                inline else => |ignore_case| c.sample(data, example, ignore_case),
            };
            original += stats.end_hits;
            var shared: [max_len]bool = @splat(true);
            for (c.texts[0..c.count]) |*text| {
                if (text[0] != byte) continue;
                for (1..c.len) |j| shared[j] = shared[j] and text[j] == example[j];
            }

            var remaining: u64 = ~@as(u64, 0);
            var n: usize = 1;
            while (n < limit) {
                var best: usize = 0;
                for (1..c.len) |j| {
                    if (!shared[j]) continue;
                    if (best == 0 or @popCount(remaining & stats.hits[j]) <= @popCount(remaining & stats.hits[best])) best = j;
                }
                if (best == 0) return;
                const next = remaining & stats.hits[best];
                if (n > 1 and @popCount(remaining ^ next) * bytes_per_rejection < stats.starts) break;
                c.checks[n - 1][i] = .{ .byte = example[best], .offset = @intCast(best) };
                n += 1;
                survivors[n] += @popCount(next);
                remaining = next;
                if (remaining == 0) break;
            }
            limit = n;
        }

        if (survivors[limit] < original or (survivors[limit] == original and c.comparisons() > limit * c.first_bytes.count))
            c.check_count = @intCast(limit);
    }

    const Bytes = struct {
        values: [max_count]u8 = undefined,
        count: usize = 0,

        fn add(b: *Bytes, byte: u8) void {
            if (std.mem.findScalar(u8, b.values[0..b.count], byte) != null) return;
            @memset(b.values[b.count..], byte);
            b.count += 1;
        }
    };

    pub fn add(c: *Choices, text: []const u8, ignore_case: bool) void {
        const copy = &c.texts[c.count];
        for (copy[0..c.len], text) |*to, from| to.* = if (ignore_case) std.ascii.toLower(from) else from;
        for (c.texts[0..c.count]) |*other| if (std.mem.eql(u8, other[0..c.len], copy[0..c.len])) return;
        c.check_count = 0;
        c.anchor = 0;
        if (!std.mem.eql(u8, copy[0 .. c.len - 1], c.texts[0][0 .. c.len - 1])) c.same_beginning = false;
        c.count += 1;
        c.first_bytes.add(copy[0]);
        c.last_bytes.add(copy[c.len - 1]);
    }

    pub fn comparisons(c: *const Choices) usize {
        return c.first_bytes.count + c.last_bytes.count;
    }

    fn findSelected(c: *const Choices, bytes: []const u8, ignore_case: bool) ?usize {
        switch (if (c.anchor == 0) c.first_bytes.count else 1) {
            inline 1, 2 => |groups| switch (c.check_count) {
                inline 2...max_checks => |n| {
                    const needle = .{
                        .text = c.texts[0][0..c.len],
                        .others = c.texts[1..c.count],
                        .anchor = c.anchor,
                        .firsts = if (groups == 1) [1]u8{c.texts[0][c.anchor]} else c.first_bytes.values[0..groups].*,
                        .checks = c.checks[0 .. n - 1].*,
                    };
                    return switch (ignore_case) {
                        inline else => |fold| search(bytes, needle, fold),
                    };
                },
                else => unreachable,
            },
            else => unreachable,
        }
    }

    pub inline fn find(c: *const Choices, bytes: []const u8, ignore_case: bool) ?usize {
        if (c.class_run) |run| return run.find(bytes);
        if (c.check_count != 0) return c.findSelected(bytes, ignore_case);
        return c.findEnds(bytes, ignore_case);
    }

    fn findEnds(c: *const Choices, bytes: []const u8, ignore_case: bool) ?usize {
        const text = c.texts[0][0..c.len];
        if (c.count == 1) return first(bytes, text, ignore_case);
        const others = c.texts[1..if (c.same_beginning) 1 else c.count];
        inline for (.{ 1, 2, 4, 8 }) |firsts| if (c.first_bytes.count <= firsts) {
            inline for (.{ 1, 2, 4, 8 }) |lasts| if (c.last_bytes.count <= lasts) {
                const needle: Needle(firsts, lasts) = .{
                    .text = text,
                    .others = others,
                    .first_bytes = c.first_bytes.values[0..firsts].*,
                    .last_bytes = c.last_bytes.values[0..lasts].*,
                };
                return switch (ignore_case) {
                    inline else => |fold| search(bytes, needle, fold),
                };
            };
        };
        unreachable;
    }
};

pub const Alternatives = struct {
    const word_size = @sizeOf(u64);
    const Group = struct {
        value: [word_size]u8 = @splat(0),
        mask: [word_size]u8 = @splat(0),
        len: usize = 0,
        variable: ?usize = null,
        allowed: std.StaticBitSet(256) = .empty,

        fn add(g: *Group, text: []const u8) bool {
            if (g.len == 0) {
                g.len = text.len;
                @memcpy(g.value[0..text.len], text);
                @memset(g.mask[0..text.len], 0xff);
                return true;
            }
            if (text.len != g.len or text[0] != g.value[0]) return false;
            for (text[1..], 1..) |byte, i| {
                if (g.variable != i) {
                    if (byte == g.value[i]) continue;
                    if (g.variable != null) return false;
                    g.variable = i;
                    g.allowed.set(g.value[i]);
                    g.mask[i] = 0;
                    g.value[i] = 0;
                }
                g.allowed.set(byte);
            }
            return true;
        }

        fn accepts(g: *const Group, word: u64, bytes: []const u8) bool {
            if (bytes.len < g.len or word & @as(u64, @bitCast(g.mask)) != @as(u64, @bitCast(g.value))) return false;
            return if (g.variable) |i| g.allowed.isSet(bytes[i]) else true;
        }
    };

    groups: [2]Group = @splat(.{}),
    firsts: [2]u8 = undefined,
    checks: [1][2]Choices.Check = undefined,

    pub fn init(texts: []const []const u8) ?Alternatives {
        var a: Alternatives = .{};
        for (texts) |text| {
            if (text.len < 3 or text.len > word_size) return null;
            const i = @intFromBool(text[0] != texts[0][0]);
            if (!a.groups[i].add(text)) return null;
        }
        if (a.groups[1].len == 0 or a.groups[0].len == a.groups[1].len) return null;
        for (&a.groups, 0..) |*g, i| {
            const last = g.len - 1;
            const offset = if (g.variable == last) last - 1 else last;
            a.firsts[i] = g.value[0];
            a.checks[0][i] = .{ .byte = g.value[offset], .offset = @intCast(offset) };
        }
        return a;
    }

    fn accepts(a: *const Alternatives, bytes: []const u8) bool {
        const word: u64 = if (bytes.len >= word_size) @bitCast(bytes[0..word_size].*) else tail: {
            var padded: [word_size]u8 = @splat(0);
            @memcpy(padded[0..bytes.len], bytes);
            break :tail @bitCast(padded);
        };
        return a.groups[0].accepts(word, bytes) or a.groups[1].accepts(word, bytes);
    }

    pub fn crowded(a: *const Alternatives, bytes: []const u8) bool {
        const sample_size = 1024;
        if (bytes.len < sample_size) return false;
        var hits: usize = 0;
        var pos: usize = 0;
        while (pos + width + word_size - 1 <= sample_size) : (pos += width) {
            const mask: @Int(.unsigned, width) = @bitCast(candidates(bytes.ptr + pos, a, false));
            hits += @popCount(mask);
            if (hits > sample_size / 32) return true;
        }
        return false;
    }

    pub fn matchLength(a: *const Alternatives, first_byte: u8) usize {
        return a.groups[@intFromBool(first_byte != a.firsts[0])].len;
    }

    pub fn findFirst(a: *const Alternatives, bytes: []const u8) ?usize {
        if (search(bytes, a, false)) |at| return at;
        for (bytes.len -| (word_size - 1)..bytes.len) |at| {
            if (a.accepts(bytes[at..])) return at;
        }
        return null;
    }
};

pub fn visitMatches(line: []const u8, text: []const u8, at: usize, ignore_case: bool, visitor: anytype) !void {
    if (text.len == 0) return;
    const pattern = if (text.len > TwoWay.limit) TwoWay.init(text, ignore_case) else null;
    var pos = at;
    while (true) {
        try visitor.add(pos, text.len);
        if (pattern) |long| {
            pos += long.period;
            pos += long.searchFrom(line[pos..], text, ignore_case, long.overlap) orelse break;
        } else {
            pos += 1;
            pos += first(line[pos..], text, ignore_case) orelse break;
        }
    }
}

pub fn afterLastNewline(bytes: []const u8) usize {
    var end = bytes.len;
    while (end >= width) {
        end -= width;
        const block: Block = bytes[end..][0..width].*;
        const newlines = block == @as(Block, @splat('\n'));
        if (neon_masks) {
            const mask = neonMask(newlines);
            if (mask != 0) return end + width - @as(usize, @clz(mask) / 4);
        } else if (std.simd.lastTrue(newlines)) |i| return end + i + 1;
    }
    return if (std.mem.findScalarLast(u8, bytes[0..end], '\n')) |i| i + 1 else 0;
}

fn Needle(comptime firsts: usize, comptime lasts: usize) type {
    return struct {
        text: []const u8,
        others: []const [Choices.max_len]u8 = &.{},
        first_bytes: [firsts]u8,
        last_bytes: [lasts]u8,
    };
}

inline fn matchesByte(block: Block, byte: u8, comptime ignore_case: bool) @Vector(width, bool) {
    const mask: u8 = if (ignore_case and std.ascii.isAlphabetic(byte)) 0x20 else 0;
    return (block | @as(Block, @splat(mask))) == @as(Block, @splat(byte | mask));
}

inline fn matchesAny(at: [*]const u8, bytes: anytype, comptime ignore_case: bool) @Vector(width, bool) {
    const block: Block = at[0..width].*;
    var hits: @Vector(width, bool) = @splat(false);
    inline for (bytes) |byte| hits |= matchesByte(block, byte, ignore_case);
    return hits;
}

inline fn equal(a: []const u8, b: []const u8, comptime ignore_case: bool) bool {
    return if (ignore_case) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

inline fn find(bytes: []const u8, text: []const u8, comptime ignore_case: bool) ?usize {
    if (!ignore_case and text.len == 1) return std.mem.findScalar(u8, bytes, text[0]);
    return search(bytes, Needle(1, 1){
        .text = text,
        .first_bytes = .{text[0]},
        .last_bytes = .{text[text.len - 1]},
    }, ignore_case);
}

fn hasChecks(comptime T: type) bool {
    return T == *const Alternatives or @hasField(T, "checks");
}

inline fn candidates(at: [*]const u8, needle: anytype, comptime ignore_case: bool) @Vector(width, bool) {
    if (comptime hasChecks(@TypeOf(needle))) {
        var hits: @Vector(width, bool) = @splat(false);
        const offset = if (@TypeOf(needle) == *const Alternatives) 0 else needle.anchor;
        inline for (needle.firsts, 0..) |byte, i| {
            var group = matchesByte((at + offset)[0..width].*, byte, ignore_case);
            inline for (needle.checks) |checks| {
                const check = checks[i];
                group &= matchesByte((at + check.offset)[0..width].*, check.byte, ignore_case);
            }
            hits |= group;
        }
        return hits;
    }
    return matchesAny(at, needle.first_bytes, ignore_case) &
        matchesAny(at + needle.text.len - 1, needle.last_bytes, ignore_case);
}

fn search(bytes: []const u8, needle: anytype, comptime ignore_case: bool) ?usize {
    const len = if (@TypeOf(needle) == *const Alternatives) Alternatives.word_size else needle.text.len;
    if (len > bytes.len) return null;
    const starts = bytes.len - len + 1;
    var checked: usize = 0;
    var pos: usize = 0;
    while (pos + 4 * width <= starts) : (pos += 4 * width) {
        const at = bytes.ptr + pos;
        const a = candidates(at, needle, ignore_case);
        const b = candidates(at + width, needle, ignore_case);
        const c = candidates(at + 2 * width, needle, ignore_case);
        const d = candidates(at + 3 * width, needle, ignore_case);
        if (!@reduce(.Or, (a | b) | (c | d))) continue;
        const join = std.simd.join;
        const hits = join(join(a, b), join(c, d));
        if (verify(bytes, pos, hits, needle, ignore_case)) |found| return found;
        if (@TypeOf(needle) == Needle(1, 1) and len > TwoWay.limit) {
            const mask: @Int(.unsigned, 4 * width) = @bitCast(hits);
            checked +|= @as(usize, @popCount(mask)) *| len;
            if (checked / 2 > pos +| len) {
                const pattern = TwoWay.init(needle.text, ignore_case);
                const offset = pos + 4 * width;
                return offset + (pattern.searchFrom(bytes[offset..], needle.text, ignore_case, 0) orelse return null);
            }
        }
    }
    while (pos + width <= starts) : (pos += width) {
        const hits = candidates(bytes.ptr + pos, needle, ignore_case);
        if (!@reduce(.Or, hits)) continue;
        if (verify(bytes, pos, hits, needle, ignore_case)) |at| return at;
    }
    if (pos == starts) return null;
    if (starts >= width) {
        pos = starts - width;
        const hits = candidates(bytes.ptr + pos, needle, ignore_case);
        if (!@reduce(.Or, hits)) return null;
        return verify(bytes, pos, hits, needle, ignore_case);
    }
    if (comptime hasChecks(@TypeOf(needle))) {
        for (0..starts) |i| if (confirms(bytes[i..], needle, ignore_case)) return i;
        return null;
    }
    while (pos < starts) : (pos += 1) {
        const last = bytes[pos + len - 1];
        for (needle.last_bytes) |byte| {
            if (equal(&.{last}, &.{byte}, ignore_case)) break;
        } else continue;
        for (needle.first_bytes) |byte| {
            if (equal(&.{bytes[pos]}, &.{byte}, ignore_case)) break;
        } else continue;
        if (confirms(bytes[pos..], needle, ignore_case)) return pos;
    }
    return null;
}

inline fn addp(a: @Vector(16, u8), b: @Vector(16, u8)) @Vector(16, u8) {
    return asm ("addp %[out].16b, %[a].16b, %[b].16b"
        : [out] "=w" (-> @Vector(16, u8)),
        : [a] "w" (a),
          [b] "w" (b),
    );
}

const neon_bits: @Vector(16, u8) = .{ 1, 2, 4, 8, 16, 32, 64, 128, 1, 2, 4, 8, 16, 32, 64, 128 };

pub inline fn mask32(hits: @Vector(32, bool)) u32 {
    if (!neon_masks) return @bitCast(hits);
    const bytes: @Vector(32, u8) = @select(u8, hits, @as(@Vector(32, u8), @splat(0xff)), @as(@Vector(32, u8), @splat(0)));
    const lo = std.simd.extract(bytes, 0, 16) & neon_bits;
    const hi = std.simd.extract(bytes, 16, 16) & neon_bits;
    const p0 = addp(lo, hi);
    const p1 = addp(p0, p0);
    const p2 = addp(p1, p1);
    return @as(@Vector(4, u32), @bitCast(p2))[0];
}

pub inline fn mask64(hits: @Vector(64, bool)) u64 {
    if (!neon_masks) return @bitCast(hits);
    const bytes: @Vector(64, u8) = @select(u8, hits, @as(@Vector(64, u8), @splat(0xff)), @as(@Vector(64, u8), @splat(0)));
    const t0 = std.simd.extract(bytes, 0, 16) & neon_bits;
    const t1 = std.simd.extract(bytes, 16, 16) & neon_bits;
    const t2 = std.simd.extract(bytes, 32, 16) & neon_bits;
    const t3 = std.simd.extract(bytes, 48, 16) & neon_bits;
    const p0 = addp(t0, t1);
    const p1 = addp(t2, t3);
    const p2 = addp(p0, p1);
    const p3 = addp(p2, p2);
    return @as(@Vector(2, u64), @bitCast(p3))[0];
}

pub inline fn neonMask(hits: @Vector(16, bool)) u64 {
    const bytes = @select(u8, hits, @as(@Vector(16, u8), @splat(0x11)), @as(@Vector(16, u8), @splat(0)));
    const words: @Vector(8, u16) = @bitCast(bytes);
    const packed_hits: @Vector(8, u8) = @truncate(words >> @splat(4));
    return @bitCast(packed_hits);
}

inline fn verify(bytes: []const u8, pos: usize, hits: anytype, needle: anytype, comptime ignore_case: bool) ?usize {
    const n = @typeInfo(@TypeOf(hits)).vector.len;
    const narrow = neon_masks and n == width;
    var mask = if (narrow) neonMask(hits) else @as(@Int(.unsigned, n), @bitCast(hits));
    while (mask != 0) : (mask &= mask - 1) {
        const at = pos + @ctz(mask) / (if (narrow) 4 else 1);
        if (confirms(bytes[at..], needle, ignore_case)) return at;
    }
    return null;
}

inline fn confirms(bytes: []const u8, needle: anytype, comptime ignore_case: bool) bool {
    if (@TypeOf(needle) == *const Alternatives) return needle.accepts(bytes);
    const text = needle.text;
    if (!hasChecks(@TypeOf(needle)) and needle.others.len == 0) {
        return text.len < 3 or equal(bytes[1 .. text.len - 1], text[1 .. text.len - 1], ignore_case);
    }
    return anyMatch(bytes[0..text.len], text, needle.others, ignore_case);
}

noinline fn anyMatch(bytes: []const u8, text: []const u8, others: []const [Choices.max_len]u8, comptime ignore_case: bool) bool {
    if (equal(bytes, text, ignore_case)) return true;
    for (others) |*other| if (equal(bytes, other[0..text.len], ignore_case)) return true;
    return false;
}

pub fn skipUntil(bytes: []const u8, stops: [3]u8, stop_non_ascii: bool) usize {
    const high_bit: Block = @splat(if (stop_non_ascii) 0x80 else 0);
    var pos: usize = 0;
    while (pos + width <= bytes.len) : (pos += width) {
        const block: Block = bytes[pos..][0..width].*;
        var hits = (block & high_bit) != @as(Block, @splat(0));
        inline for (stops) |stop| hits |= block == @as(Block, @splat(stop));
        if (neon_masks) {
            const mask = neonMask(hits);
            if (mask != 0) return pos + @ctz(mask) / 4;
        } else if (std.simd.firstTrue(hits)) |i| return pos + i;
    }
    return pos;
}

test "ignoring case only folds ASCII letters" {
    for (0..256) |i| {
        const byte: u8 = @intCast(i);
        const other = byte ^ 0x20;
        const block: Block = @splat(other);
        try std.testing.expectEqual(std.ascii.isAlphabetic(byte), @reduce(.And, matchesByte(block, byte, true)));
    }
}

test "searching for several texts agrees with checking every position" {
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    var data: [width * 9 + 7]u8 = undefined;
    for (0..12000) |iteration| {
        const alphabet = if (iteration % 3 == 0) "abAB." else "abcdefghijABCDEFGHIJ.";
        for (&data) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        const bytes = data[0..random.uintAtMost(usize, data.len)];
        const count = 1 + iteration % Choices.max_count;
        const len = 1 + random.uintLessThan(usize, 5);
        for ([_]bool{ false, true }) |ignore_case| {
            var texts: [Choices.max_count][5]u8 = undefined;
            var choices: Choices = .{ .len = len };
            for (texts[0..count], 0..) |*text, i| {
                for (text) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len - 1)];
                if (iteration % 2 == 0 and i != 0) @memcpy(text[0 .. len - 1], texts[0][0 .. len - 1]);
                choices.add(text[0..len], ignore_case);
            }
            const expected = for (0..bytes.len -| (len - 1)) |pos| {
                const here = bytes[pos..][0..len];
                for (texts[0..count]) |*text| {
                    if (if (ignore_case) std.ascii.eqlIgnoreCase(here, text[0..len]) else std.mem.eql(u8, here, text[0..len])) break;
                } else continue;
                break pos;
            } else null;
            try std.testing.expectEqual(expected, choices.find(bytes, ignore_case));
            const sample: [16]@TypeOf(data) = @splat(data);
            choices.selectBytes(std.mem.asBytes(&sample), ignore_case);
            try std.testing.expectEqual(expected, choices.find(bytes, ignore_case));
        }
    }
}

test "complete alternatives match across vector boundaries and at the end of short inputs" {
    const texts = [_][]const u8{ "x=8", "b0cdefg\x00", "x=9", "b1cdefg\x00", "b2cdefg\x00" };
    const alternatives = Alternatives.init(&texts).?;
    var data: [5 * width + 8]u8 = @splat('.');
    for (0..5 * width) |start| {
        for (texts) |text| {
            const end = start + text.len;
            @memcpy(data[start..end], text);
            try std.testing.expectEqual(start, alternatives.findFirst(&data));
            try std.testing.expectEqual(start, alternatives.findFirst(data[0..end]));
            try std.testing.expectEqual(null, alternatives.findFirst(data[0 .. end - 1]));
            const variable: usize = if (text.len == 3) 2 else 1;
            data[start + variable] = 0xff;
            try std.testing.expectEqual(null, alternatives.findFirst(&data));
            @memset(data[start..end], '.');
        }
    }
}

test "shared interior pairs and triples can replace more expensive anchored checks" {
    const texts = [_][]const u8{ "abcde", "vwxyz" };
    var data: [4096]u8 = undefined;
    for (1..3) |groups| {
        var choices: Choices = .{ .len = 5 };
        for (texts[0..groups]) |text| choices.add(text, false);
        for (2..6) |checks| {
            @memset(&data, '.');
            for (0..data.len / 8) |i| {
                @memcpy(data[8 * i ..][0..5], texts[i % groups]);
                data[8 * i + 1 + (i / groups) % (checks - 1)] = '!';
            }
            choices.selectBytes(&data, false);
            const inner = groups == 1 and (checks == 3 or checks == 4);
            try std.testing.expectEqual(if (inner) checks - 1 else checks, choices.check_count);
            try std.testing.expectEqual(inner, choices.anchor != 0);
            try std.testing.expectEqual(null, choices.find(&data, false));
            for (texts[0..groups]) |text| {
                @memcpy(data[data.len - 5 ..], text);
                try std.testing.expectEqual(data.len - 5, choices.find(&data, false));
            }
        }
    }
}

test "sparse near misses do not justify more byte checks" {
    var choices: Choices = .{ .len = 5 };
    choices.add("abcde", false);
    var data: [4096]u8 = @splat('.');
    @memcpy(data[0..10], "axcdeabxde");
    choices.selectBytes(&data, false);
    try std.testing.expectEqual(2, choices.check_count);
    try std.testing.expectEqual(null, choices.find(&data, false));
}

test "a sampled pair still checks the full text at every vector offset" {
    var choices: Choices = .{ .len = 4 };
    choices.add("axYb", true);
    const sample: [512][4]u8 = @splat("AzzB".*);
    choices.selectBytes(std.mem.asBytes(&sample), true);
    try std.testing.expectEqual(2, choices.check_count);
    var data: [width * 6 + 4]u8 = undefined;
    for (0..data.len - 3) |start| {
        @memset(&data, '.');
        @memcpy(data[start..][0..4], "AXyB");
        try std.testing.expectEqual(start, choices.find(&data, true));
        data[start + 3] = '!';
        try std.testing.expectEqual(null, choices.find(&data, true));
    }
}

test "each initial byte needs a pair that covers all its alternatives" {
    var choices: Choices = .{ .len = 3 };
    for ([_][]const u8{ "x=8", "x=9", "=17", "=27" }) |text| choices.add(text, true);
    const sample: [128][14]u8 = @splat("X:9 m=58 k=30\n".*);
    choices.selectBytes(std.mem.asBytes(&sample), true);
    try std.testing.expectEqual(2, choices.check_count);
    const skip: [10][16]u8 = @splat("X=7 =37 X:9 =16 ".*);
    const prefix = std.mem.asBytes(&skip);
    for ([_][]const u8{ "X=8", "x=9", "=17", "=27" }) |text| {
        var data: [prefix.len + 3]u8 = undefined;
        @memcpy(data[0..prefix.len], prefix);
        @memcpy(data[prefix.len..], text);
        try std.testing.expectEqual(prefix.len, choices.find(&data, true));
        try std.testing.expectEqual(0, choices.find(text, true));
    }
    choices.add("x:7", true);
    choices.selectBytes(std.mem.asBytes(&sample), true);
    try std.testing.expectEqual(0, choices.check_count);
}

test "several texts are found at every vector offset" {
    var choices: Choices = .{ .len = 5 };
    for ([_][]const u8{ "error", "debug", "trace" }) |text| choices.add(text, true);
    var data: [width * 6 + 5]u8 = undefined;
    for (0..data.len - 4) |start| {
        @memset(&data, '.');
        @memcpy(data[start..][0..5], "DeBuG");
        try std.testing.expectEqual(start, choices.find(&data, true));
        try std.testing.expectEqual(null, choices.find(&data, false));
        data[start + 2] = 'x';
        try std.testing.expectEqual(null, choices.find(&data, true));
    }
}

test "skipping stops at the first wanted or non-ASCII byte" {
    var data: [width * 3 + 5]u8 = @splat('.');
    for (0..data.len) |at| {
        for ("xyz\xc3") |stop| {
            data[at] = stop;
            defer data[at] = '.';
            const pos = skipUntil(&data, "xyz".*, true);
            try std.testing.expectEqual(@min(at, width * 3), pos);
        }
        data[at] = 0xc3;
        try std.testing.expectEqual(width * 3, skipUntil(&data, "xyz".*, false));
        data[at] = '.';
    }
}

test "numbered blocks keep offsets through sparse dense and folded matches" {
    const dense: [128][7]u8 = @splat("xxAbAB\n".*);
    const data = "skip\n\n" ++ std.mem.asBytes(&dense) ++ "xx\n\n\nxxabaB\nxx\nabAb\n";
    var plan: Plan = .{};
    var it = plan.lines(data, "aBaB", true);
    it.number = 55;
    var lines = std.mem.splitScalar(u8, data, '\n');
    var start: usize = 0;
    var number: usize = 55;
    while (lines.next()) |line| {
        defer start += line.len + 1;
        number += 1;
        const column = std.ascii.findIgnoreCase(line, "abab") orelse continue;
        try std.testing.expectEqualStrings(line, it.nextNumbered().?);
        try std.testing.expectEqual(start, it.start);
        try std.testing.expectEqual(start + line.len + 1, it.end);
        try std.testing.expectEqual(column, it.column);
        try std.testing.expectEqual(number, it.number);
    }
    try std.testing.expect(it.nextNumbered() == null);
}

test "a sampled plan can reject frequent endpoints and accept a new query" {
    const sample: [8192]u8 = @splat('a');
    var plan: Plan = .{};
    const text = "aaaaaaaZaaaaaaa";
    try std.testing.expectEqual(null, plan.find(&sample, text, false));
    try std.testing.expect(plan.selected.check_count != 0);
    try std.testing.expectEqual(3, plan.find("aaa" ++ text, text, false));
    try std.testing.expectEqual(1, plan.find("xAbCd", "abcd", true));
}

test "two way scans agree with direct search for overlapping and folded patterns" {
    var prng: std.Random.DefaultPrng = .init(22);
    const rand = prng.random();
    var input: [512]u8 = undefined;
    var pattern: [148]u8 = undefined;
    for (0..1600) |i| {
        const length = rand.intRangeAtMost(usize, 1, pattern.len);
        const text = pattern[0..length];
        const period = rand.intRangeAtMost(usize, 1, text.len);
        for (text, 0..) |*b, j| b.* = if (j < period) rand.intRangeAtMost(u8, 'a', 'd') else text[j - period];
        for (&input, 0..) |*b, j| {
            const c = if (i % 3 == 0) rand.intRangeAtMost(u8, 'a', 'd') else text[j % period];
            b.* = if (i % 2 == 0 and rand.boolean()) std.ascii.toUpper(c) else c;
        }
        if (i % 3 != 1) {
            const at = rand.uintAtMost(usize, input.len - length);
            @memcpy(input[at..][0..length], text);
        }
        if (i % 5 == 0) text[length / 2] = 'Z';
        const fold = i % 2 == 0;
        const tw = TwoWay.init(text, fold);
        var from: usize = 0;
        var known: usize = 0;
        var reference: usize = 0;
        while (true) {
            const expected = if (fold)
                std.ascii.findIgnoreCase(input[reference..], text)
            else
                std.mem.findPosLinear(u8, input[reference..], 0, text);
            const actual = tw.searchFrom(input[from..], text, fold, known);
            try std.testing.expectEqual(if (expected) |hit| reference + hit else null, if (actual) |hit| from + hit else null);
            const hit = from + (actual orelse break);
            reference = hit + 1;
            from = hit + tw.period;
            known = tw.overlap;
        }
    }
}

test "long SIMD scans preserve offsets when switching to two way search" {
    var data: [8 * width + 128]u8 = @splat('a');
    var pattern: [121]u8 = @splat('a');
    for ([_]usize{ 17, 33, 65, 121 }) |len| {
        const text = pattern[0..len];
        text[len / 2] = 'Z';
        defer text[len / 2] = 'a';
        try std.testing.expectEqual(null, first(&data, text, false));
        for (0..data.len - len + 1) |at| {
            const middle = &data[at + len / 2];
            defer middle.* = 'a';
            middle.* = 'Z';
            try std.testing.expectEqual(at, first(&data, text, false));
            middle.* = 'z';
            try std.testing.expectEqual(at, first(&data, text, true));
        }
    }
}

test "a sampled shared trigram still verifies every alternative including its first byte" {
    var c: Choices = .{ .len = 5 };
    for ([_][]const u8{ "xabc1", "yabc2", "zabc3" }) |text| c.add(text, true);
    const sample: [512][6]u8 = @splat("ab bc\n".*);
    c.selectBytes(std.mem.asBytes(&sample), true);
    try std.testing.expectEqual(1, c.anchor);
    try std.testing.expectEqual(3, c.check_count);
    try std.testing.expectEqual(null, c.find("aABC1 zABC1 xABC3", true));
    var data: [width * 6 + 5]u8 = undefined;
    for (0..data.len - 4) |i| {
        @memset(&data, '.');
        @memcpy(data[i..][0..5], "ZAbC3");
        try std.testing.expectEqual(i, c.find(&data, true));
    }
    const common: [512][4]u8 = @splat("ABC\n".*);
    c.selectBytes(std.mem.asBytes(&common), true);
    try std.testing.expectEqual(0, c.anchor);
    try std.testing.expectEqual(0, c.check_count);
}
