const std = @import("std");
pub const width = std.simd.suggestVectorLength(u8) orelse 16;
const Block = @Vector(width, u8);
pub const neon_masks = @import("builtin").cpu.arch == .aarch64 and width == 16;

pub const Plan = struct {
    const window = 4096;
    const sample_size = 1024;
    const max_len = 64;
    const pair_vectors = if (width >= 32) 8 else 4;

    anchor: u8 = 0,
    offsets: [Choices.max_checks - 1]u8 = undefined,
    count: u8 = 0,
    progress: usize = 0,
    resume_at: usize = 0,
    len: usize = 0,

    pub fn begin(p: *Plan, data: []const u8, text: []const u8) ?*Plan {
        if (text.len < 3 or text.len > max_len or data.len < window) return null;
        p.* = .{ .len = text.len };
        return p;
    }

    fn endsRejectAll(sample: *const [sample_size]u8, text: []const u8, comptime fold: bool) bool {
        const last = text.len - 1;
        var pos: usize = 0;
        while (pos + width + last <= sample.len) : (pos += width) {
            const heads = matchesByte(sample[pos..][0..width].*, text[0], fold);
            const tails = matchesByte(sample[pos + last ..][0..width].*, text[last], fold);
            if (@reduce(.Or, heads & tails)) return false;
        }
        return true;
    }

    fn selectPair(sample: *const [sample_size]u8, text: []const u8, comptime fold: bool) ?[2]u8 {
        const groups = 4;
        const stride = (sample_size - max_len - block_len) / groups + 1;
        var starts: [max_len][groups]u64 = undefined;
        var rarest: usize = 0;
        var fewest: usize = std.math.maxInt(usize);
        for (text, 0..) |byte, j| {
            const check = ByteCheck.init(byte, fold);
            var count: usize = 0;
            inline for (0..groups) |i| {
                const block: Wide = sample[i * stride + j ..][0..block_len].*;
                starts[j][i] = mask64(check.matches(block));
                count += @popCount(starts[j][i]);
            }
            if (count <= fewest) {
                rarest = j;
                fewest = count;
            }
        }
        if (fewest >= groups) return null;

        var other: usize = 0;
        var best: usize = std.math.maxInt(usize);
        for (starts[0..text.len], 0..) |masks, j| {
            if (j == rarest) continue;
            var together: usize = 0;
            var count: usize = 0;
            inline for (masks, starts[rarest]) |mask, anchor| {
                together += @popCount(mask & anchor);
                count += @popCount(mask);
            }
            const score = together * (groups * block_len + 1) + count;
            if (score < best) {
                other = j;
                best = score;
            }
        }
        return .{ @intCast(@min(rarest, other)), @intCast(@max(rarest, other)) };
    }

    noinline fn learn(p: *Plan, remaining: []const u8, text: []const u8, comptime fold: bool) void {
        const sample = remaining[0..sample_size];
        const pair = if (p.count == 0 and text.len > Choices.max_checks) selectPair(sample, text, fold) else null;
        if (pair) |offsets| {
            p.anchor, p.offsets[0] = offsets;
            p.count = 1;
        } else if (p.count == 1 and endsRejectAll(sample, text, fold)) {
            p.anchor = 0;
            p.offsets[0] = @intCast(text.len - 1);
        } else {
            var j = text.len - 1;
            while (j > 0 and equal(remaining[j..][0..1], text[j..][0..1], fold)) j -= 1;
            p.offsets[p.count] = @intCast(j);
            p.count += 1;
        }
        p.resume_at = @intFromPtr(remaining.ptr) +| window;
        p.progress = 0;
    }

    pub fn scan(p: *Plan, data: []const u8, text: []const u8, fold: bool) ?usize {
        if (p.len == 0 or text.len != p.len) return first(data, text, fold);
        switch (p.count) {
            inline 0...Choices.max_checks - 1 => |learned| return switch (fold) {
                inline else => |f| p.run(data, text, f, learned),
            },
            else => unreachable,
        }
    }

    noinline fn run(p: *Plan, data: []const u8, text: []const u8, comptime fold: bool, comptime learned: usize) ?usize {
        if (text.len > data.len) return null;
        const credit: usize = switch (learned) {
            0 => if (text.len > Choices.max_checks) 1024 else 512,
            1 => if (text.len > Choices.max_checks) 512 else 256,
            2, 3 => 128,
            else => 0,
        };
        const vectors = if (learned < 2) pair_vectors else 4;
        const starts = data.len - text.len + 1;
        const anchor = if (learned == 0) 0 else p.anchor;
        const second = if (learned == 0) text.len - 1 else p.offsets[0];
        const right = data.ptr + second;
        const head = text[anchor];
        const tail = text[second];
        var progress = p.progress;
        var pos: usize = 0;
        while (pos + vectors * width <= starts) : (pos += vectors * width) {
            const a = data.ptr + pos;
            const b = right + pos;
            var hits: [vectors]@Vector(width, bool) = undefined;
            inline for (0..vectors) |i| {
                const off = i * width;
                hits[i] = matchesByte((a + anchor + off)[0..width].*, head, fold) & matchesByte((b + off)[0..width].*, tail, fold);
                inline for (1..@max(learned, 1)) |j| {
                    const offset = p.offsets[j];
                    hits[i] &= matchesByte((a + off + offset)[0..width].*, text[offset], fold);
                }
            }
            var any = (hits[0] | hits[1]) | (hits[2] | hits[3]);
            if (vectors == 8) any |= (hits[4] | hits[5]) | (hits[6] | hits[7]);
            if (!@reduce(.Or, any)) {
                @branchHint(.likely);
                continue;
            }
            inline for (0..vectors / 4) |j| {
                const base = j * 4;
                const join = std.simd.join;
                const lanes = join(join(hits[base], hits[base + 1]), join(hits[base + 2], hits[base + 3]));
                var mask: @Int(.unsigned, 4 * width) = if (neon_masks) mask64(lanes) else @bitCast(lanes);
                while (mask != 0) : (mask &= mask - 1) {
                    const at = pos + base * width + @ctz(mask);
                    const same = if (learned == 0)
                        equal(data[at + 1 ..][0 .. text.len - 2], text[1 .. text.len - 1], fold)
                    else
                        equal(data[at..][0..text.len], text, fold);
                    if (same) {
                        if (credit != 0) p.progress = progress;
                        return at;
                    }
                    if (credit != 0) {
                        const address = @intFromPtr(data.ptr + at);
                        if (learned != 0 and address < p.resume_at) continue;
                        progress = @max(progress, address -| window) +| credit;
                        if (progress > address and data.len - at >= sample_size) {
                            p.learn(data[at..], text, fold);
                            return at + 1 + (p.scan(data[at + 1 ..], text, fold) orelse return null);
                        }
                    }
                }
            }
        }
        return pos + (first(data[pos..], text, fold) orelse return null);
    }

    pub fn lines(p: *Plan, data: []const u8, text: []const u8, ignore_case: bool) Lines {
        return .init(data, text, ignore_case, p.begin(data, text));
    }

    pub fn find(p: *Plan, data: []const u8, text: []const u8, ignore_case: bool) ?usize {
        const it = p.lines(data, text, ignore_case);
        return it.locate(data);
    }
};

pub const Lines = struct {
    data: []const u8,
    text: []const u8,
    fold: bool,
    plan: ?*Plan = null,
    nearby: Nearby,
    block: usize = 0,
    budget: u8 = Nearby.budget,
    start: usize = 0,
    end: usize = 0,
    column: usize = 0,
    number: usize = 0,

    pub fn init(data: []const u8, text: []const u8, ignore_case: bool, plan: ?*Plan) Lines {
        return .{
            .data = data,
            .text = text,
            .fold = ignore_case,
            .plan = plan,
            .nearby = .init(text, ignore_case),
        };
    }

    pub fn locate(it: *const Lines, bytes: []const u8) ?usize {
        return locateIn(bytes, it.text, it.fold, it.plan);
    }

    fn locateIn(bytes: []const u8, text: []const u8, fold: bool, plan: ?*Plan) ?usize {
        if (plan) |p| return p.scan(bytes, text, fold);
        return first(bytes, text, fold);
    }

    pub inline fn next(it: *Lines) ?[]const u8 {
        if (it.end == it.data.len) return null;
        if (!it.nextNearby()) {
            const line = farLine(it.data, it.end, it.block, it.text, it.fold, it.plan) orelse {
                it.block = it.end;
                return null;
            };
            it.start = line.start;
            it.column = line.column;
            it.end = line.end;
            it.block = line.end;
        }
        return it.data[it.start .. it.end - 1];
    }

    inline fn nextNearby(it: *Lines) bool {
        const nearby = it.nearby;
        const data = it.data;
        const from = it.end;
        var block = it.block;
        var budget = it.budget;
        if (!nearby.usable or budget == 0 or block + Nearby.readable > data.len) return false;
        const limit = block + Nearby.reach;
        var hits = nearby.candidates(data, block) & ~lowBits(from - block);
        const offset = while (true) {
            while (hits != 0) : (hits &= hits - 1) {
                if (nearby.matches(data, block + @ctz(hits))) break;
                budget -|= 1;
            }
            if (hits != 0) break @as(usize, @ctz(hits));
            block += block_len;
            if (block == limit or budget == 0 or block + Nearby.readable > data.len) {
                it.block = block;
                it.budget = budget;
                return false;
            }
            hits = nearby.candidates(data, block);
        };
        it.budget = @min(budget + Nearby.earned, Nearby.budget);
        var newlines = newlineMask(data, block);
        const before = newlines & lowBits(offset);
        const start = if (before != 0)
            block + block_len - @clz(before)
        else if (block <= from)
            from
        else
            lineStart(data, from, block);
        it.start = start;
        it.column = block + offset - start;
        var skipped = offset + it.text.len;
        newlines &= ~lowBits(skipped);
        for (0..4) |_| {
            if (newlines != 0) break;
            block += block_len;
            if (block + block_len > data.len) break;
            skipped -|= block_len;
            newlines = newlineMask(data, block) & ~lowBits(skipped);
        }
        if (newlines == 0) {
            it.end = farNewline(data, start + it.column + it.text.len) + 1;
            it.block = it.end;
        } else {
            it.end = block + @ctz(newlines) + 1;
            it.block = block;
        }
        return true;
    }

    const Line = struct { start: usize, column: usize, end: usize };

    noinline fn farLine(data: []const u8, from: usize, block: usize, text: []const u8, fold: bool, plan: ?*Plan) ?Line {
        const past = @max(from, block);
        const at = past + (locateIn(data[past..], text, fold, plan) orelse return null);
        const start = from + afterLastNewline(data[from..at]);
        return .{
            .start = start,
            .column = at - start,
            .end = std.mem.findScalarPos(u8, data, at + text.len, '\n').? + 1,
        };
    }

    pub fn nextNumbered(it: *Lines) ?[]const u8 {
        const previous = it.end;
        const line = it.next() orelse return null;
        if (it.start != previous) it.number += std.mem.countScalar(u8, it.data[previous..it.start], '\n');
        it.number += 1;
        return line;
    }
};

const block_len = 64;
const Wide = @Vector(block_len, u8);

const ByteCheck = struct {
    ignored: u8,
    wanted: u8,

    fn init(c: u8, fold: bool) ByteCheck {
        const ignored: u8 = if (fold and std.ascii.isAlphabetic(c)) 0x20 else 0;
        return .{ .ignored = ignored, .wanted = c | ignored };
    }

    inline fn matches(b: ByteCheck, bytes: Wide) @Vector(block_len, bool) {
        return (bytes | @as(Wide, @splat(b.ignored))) == @as(Wide, @splat(b.wanted));
    }
};

const Nearby = struct {
    const Text = @Vector(16, u8);
    const reach = 16 * block_len;
    const readable = block_len + @sizeOf(Text);
    const budget = 64;
    const earned = 8;

    usable: bool = false,
    first: ByteCheck = undefined,
    last: ByteCheck = undefined,
    gap: usize = undefined,
    ignored: Text = undefined,
    wanted: Text = undefined,

    fn init(text: []const u8, fold: bool) Nearby {
        if (text.len == 0 or text.len > @sizeOf(Text)) return .{};
        var ignored: [@sizeOf(Text)]u8 = @splat(0xff);
        var wanted = ignored;
        for (ignored[0..text.len], wanted[0..text.len], text) |*i, *w, c| {
            const byte = ByteCheck.init(c, fold);
            i.* = byte.ignored;
            w.* = byte.wanted;
        }
        const gap = text.len - 1;
        return .{
            .usable = true,
            .first = .{ .ignored = ignored[0], .wanted = wanted[0] },
            .last = .{ .ignored = ignored[gap], .wanted = wanted[gap] },
            .gap = gap,
            .ignored = ignored,
            .wanted = wanted,
        };
    }

    inline fn candidates(n: Nearby, data: []const u8, block: usize) u64 {
        const heads = n.first.matches(data[block..][0..block_len].*);
        return mask64(heads & n.last.matches(data[block + n.gap ..][0..block_len].*));
    }

    inline fn matches(n: Nearby, data: []const u8, at: usize) bool {
        const text: Text = data[at..][0..@sizeOf(Text)].*;
        return @reduce(.And, (text | n.ignored) == n.wanted);
    }
};

inline fn lowBits(n: usize) u64 {
    return if (n >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(n)) - 1;
}

inline fn newlineMask(data: []const u8, at: usize) u64 {
    return mask64(@as(Wide, data[at..][0..block_len].*) == @as(Wide, @splat('\n')));
}

noinline fn farNewline(data: []const u8, from: usize) usize {
    return std.mem.findScalarPos(u8, data, from, '\n').?;
}

noinline fn lineStart(data: []const u8, from: usize, at: usize) usize {
    return from + afterLastNewline(data[from..at]);
}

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

pub const Spaced = struct {
    first_bytes: [1]u8,
    last_bytes: [1]u8,
    distance: u16,
    fold: bool,

    pub fn find(pair: Spaced, bytes: []const u8) ?usize {
        return switch (pair.fold) {
            inline else => |fold| search(bytes, pair, fold),
        };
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

inline fn span(needle: anytype) usize {
    return switch (@TypeOf(needle)) {
        *const Alternatives => Alternatives.word_size,
        Spaced => @as(usize, needle.distance) + 1,
        else => needle.text.len,
    };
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
        matchesAny(at + span(needle) - 1, needle.last_bytes, ignore_case);
}

fn search(bytes: []const u8, needle: anytype, comptime ignore_case: bool) ?usize {
    const len = span(needle);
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
    if (@TypeOf(needle) == Spaced) return true;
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

test "a plan can learn from frequent misses and accept a new query" {
    const sample: [8192]u8 = @splat('a');
    var plan: Plan = .{};
    const text = "aaaaaaaZaaaaaaa";
    try std.testing.expectEqual(null, plan.find(&sample, text, false));
    try std.testing.expect(plan.count != 0);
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

test "the first real match can overlap the rejection that changes the plan" {
    var data: [8192]u8 = @splat('a');
    var plan: Plan = .{};
    for (0..Plan.pair_vectors * width) |pad| {
        @memset(data[0..pad], '.');
        data[pad + 11] = 'X';
        try std.testing.expectEqual(pad + 10, plan.find(&data, "aXaa", false));
        try std.testing.expectEqual(1, plan.count);
        try std.testing.expectEqual(pad + 10, plan.find(&data, "AxAA", true));
        try std.testing.expectEqual(1, plan.count);
        data[pad + 11] = 'a';
    }
}

test "a changing mismatch can activate every byte check" {
    var blocks: [5][1024][8]u8 = .{
        @splat("axcde..\n".*),
        @splat("abxde..\n".*),
        @splat("abcxe..\n".*),
        @splat("abcdx..\n".*),
        @splat("axcde..\n".*),
    };
    const data = std.mem.asBytes(&blocks);
    var plan: Plan = .{};
    try std.testing.expectEqual(null, plan.find(data, "abcde", false));
    try std.testing.expectEqual(Choices.max_checks - 1, plan.count);
    @memcpy(data[data.len - 6 ..][0..5], "AbCdE");
    try std.testing.expectEqual(data.len - 6, plan.find(data, "abcde", true));
    try std.testing.expectEqual(null, plan.find(data, "abcde", false));
}

test "a short burst of failures does not keep adding checks" {
    const burst: [128][32]u8 = @splat("aXcde..\nabXde..\nabcXe..\nabcdX..\n".*);
    const quiet: [8192]u8 = @splat('.');
    const data = std.mem.asBytes(&burst) ++ &quiet ++ "abcde";
    var plan: Plan = .{};
    try std.testing.expectEqual(data.len - 5, plan.find(data, "abcde", false));
    try std.testing.expectEqual(1, plan.count);
}

test "a sampled pair prefers the byte that rejects more starts at the required distance" {
    var sample: [Plan.sample_size]u8 = @splat('a');
    @memcpy(sample[8..][0..8], "bcaacddd");
    try std.testing.expectEqual([2]u8{ 1, 3 }, Plan.selectPair(&sample, "abcdaa", false).?);
    try std.testing.expectEqual([2]u8{ 1, 3 }, Plan.selectPair(&sample, "aBCDaA", true).?);
    const common: [Plan.sample_size / 4][4]u8 = @splat("abcd".*);
    try std.testing.expectEqual(null, Plan.selectPair(std.mem.asBytes(&common), "abcdaa", false));
}

test "a sampled pair can move both checks inside the word and then relearn the first byte" {
    const prefix: [8192]u8 = @splat('a');
    const changed: [1024][16]u8 = @splat("bXaaYa..a....a..".*);
    const data = &prefix ++ std.mem.asBytes(&changed) ++ "aXaaYa";
    for ([_]bool{ false, true }) |fold| {
        const text = if (fold) "AxAAyA" else "aXaaYa";
        var plan: Plan = .{};
        _ = plan.begin(data, text).?;
        try std.testing.expectEqual(null, plan.scan(data[0..prefix.len], text, fold));
        try std.testing.expectEqual(1, plan.anchor);
        try std.testing.expectEqual(4, plan.offsets[0]);
        const rest = data[prefix.len..];
        try std.testing.expectEqual(rest.len - text.len, plan.scan(rest, text, fold));
        try std.testing.expectEqual(2, plan.count);
        try std.testing.expectEqual(0, plan.offsets[1]);
    }
}

test "a sampled pair can return to the endpoints after the input changes" {
    const prefix: [8192]u8 = @splat('a');
    const changed: [1024][8]u8 = @splat("bXaaYb..".*);
    const data = &prefix ++ std.mem.asBytes(&changed) ++ "aXaaYa";
    var plan: Plan = .{};
    try std.testing.expectEqual(data.len - 6, plan.find(data, "aXaaYa", false));
    try std.testing.expectEqual(1, plan.count);
    try std.testing.expectEqual(0, plan.anchor);
    try std.testing.expectEqual(5, plan.offsets[0]);
}

test "long adaptive searches keep overlapping starts and check the last possible start" {
    var data: [8192]u8 = @splat('a');
    var pattern: [Plan.max_len + 1]u8 = @splat('a');
    pattern[1] = 'X';
    pattern[10] = 'Y';
    var plan: Plan = .{};
    for ([_]usize{ 17, 32, Plan.max_len, Plan.max_len + 1 }) |len| {
        const text = pattern[0..len];
        for ([_]usize{ 5, data.len - len }) |at| {
            @memcpy(data[at..][0..len], text);
            defer @memset(data[at..][0..len], 'a');
            try std.testing.expectEqual(at, plan.find(&data, text, false));
            data[at + 1] = 'x';
            try std.testing.expectEqual(null, plan.find(&data, text, false));
            try std.testing.expectEqual(at, plan.find(&data, text, true));
        }
    }
}

test "a poor replacement can restore the last byte once and still add checks later" {
    const prefix: [256][8]u8 = @splat("aXcde..\n".*);
    const changed: [1024][8]u8 = @splat("abcdX..\n".*);
    const data = std.mem.asBytes(&prefix) ++ std.mem.asBytes(&changed);
    var plan: Plan = .{};
    for ([_]bool{ false, true }) |fold| {
        const text = if (fold) "AbCdE" else "abcde";
        try std.testing.expectEqual(null, plan.find(data, text, fold));
        try std.testing.expectEqual(1, plan.count);
        try std.testing.expectEqual(4, plan.offsets[0]);

        const again = data ++ std.mem.asBytes(&prefix) ++ "abcde";
        try std.testing.expectEqual(again.len - 5, plan.find(again, text, fold));
        try std.testing.expectEqual(2, plan.count);
        try std.testing.expectEqualSlices(u8, &.{ 4, 1 }, plan.offsets[0..2]);
    }
}

test "retain both checks when neither pair rejects enough candidates" {
    const rows: [1024][16]u8 = @splat("aXcde..\nabcdX..\n".*);
    const data = std.mem.asBytes(&rows) ++ "abcde";
    var plan: Plan = .{};
    try std.testing.expectEqual(data.len - 5, plan.find(data, "abcde", false));
    try std.testing.expectEqual(2, plan.count);
    try std.testing.expectEqualSlices(u8, &.{ 1, 4 }, plan.offsets[0..2]);
}

test "adaptive search matches direct search on binary and folded inputs" {
    var random = std.Random.DefaultPrng.init(4250);
    const rand = random.random();
    var input: [8192 + width * 4]u8 = undefined;
    var pattern: [Plan.max_len + 1]u8 = undefined;
    for (0..400) |i| {
        const text = pattern[0 .. 1 + i % pattern.len];
        const data = input[0 .. 4095 + rand.uintLessThan(usize, input.len - 4094)];
        const fold = i % 2 == 0;
        const alphabet = "aA\x00\xffzZ";
        for (text) |*b| b.* = alphabet[rand.uintLessThan(usize, alphabet.len)];
        for (data) |*b| b.* = alphabet[rand.uintLessThan(usize, alphabet.len)];
        if (i % 3 != 0) {
            const pos = if (i % 3 == 1) data.len - text.len else rand.uintLessThan(usize, data.len - text.len + 1);
            @memcpy(data[pos..][0..text.len], text);
        }
        var plan: Plan = .{};
        const expected = if (fold) std.ascii.findIgnoreCase(data, text) else std.mem.find(u8, data, text);
        try std.testing.expectEqual(expected, plan.find(data, text, fold));
    }
}

test "sparse failures stay cheap and a late burst can still change the plan" {
    var data: [96 << 10]u8 = @splat('.');
    const pattern = "abcde";
    var plan: Plan = .{};
    for (0..data.len / 1024) |i| @memcpy(data[i * 1024 ..][0..5], "abXde");
    try std.testing.expectEqual(null, plan.find(&data, pattern, false));
    try std.testing.expectEqual(0, plan.count);
    for (0..1024) |i| @memcpy(data[(64 << 10) + i * 16 ..][0..5], "abcXe");
    @memcpy(data[data.len - 5 ..], pattern);
    try std.testing.expectEqual(data.len - 5, plan.find(&data, pattern, false));
    try std.testing.expect(plan.count != 0);
}

test "matching lines preserve evidence of earlier failures" {
    const misses: [12][10]u8 = @splat("abcXe.....".*);
    const row = std.mem.asBytes(&misses) ++ "abcde\n";
    const rows: [256][row.len]u8 = @splat(row.*);
    var plan: Plan = .{};
    var lines = plan.lines(std.mem.asBytes(&rows), "abcde", false);
    for (1..rows.len + 1) |n| {
        try std.testing.expectEqualStrings(row[0 .. row.len - 1], lines.nextNumbered().?);
        try std.testing.expectEqual(n, lines.number);
        try std.testing.expectEqual(120, lines.column);
    }
    try std.testing.expectEqual(null, lines.nextNumbered());
    try std.testing.expectEqual(1, plan.count);
}

test "matching lines agree with a plain search for any spacing" {
    var prng: std.Random.DefaultPrng = .init(0x11e5);
    const rand = prng.random();
    var buffer: [12 << 10]u8 = undefined;
    const pattern = "aBcaBcaBcaBcaBcaBca";
    for (0..1500) |i| {
        const fold = i % 2 == 0;
        const text = pattern[0..rand.intRangeAtMost(usize, 1, pattern.len)];
        const data = buffer[0..rand.intRangeAtMost(usize, 1, buffer.len)];
        for (data) |*b| b.* = if (rand.uintLessThan(u8, 8) == 0) "aAbBcC"[rand.uintLessThan(usize, 6)] else '.';
        const line_len = ([_]usize{ 3, 40, 200, 3000 })[rand.uintLessThan(usize, 4)];
        for (0..data.len / line_len) |_| data[rand.uintLessThan(usize, data.len)] = '\n';
        const spacing = ([_]usize{ 30, 300, 5000 })[rand.uintLessThan(usize, 3)];
        if (data.len > text.len) for (0..data.len / spacing + 1) |_| {
            const at = rand.uintLessThan(usize, data.len - text.len);
            @memcpy(data[at..][0..text.len], text);
            if (rand.boolean()) data[at + rand.uintLessThan(usize, text.len)] = 'x';
        };
        data[data.len - 1] = '\n';

        var plan: Plan = .{};
        var lines = plan.lines(data, text, fold);
        var start: usize = 0;
        var number: usize = 0;
        while (start < data.len) {
            const end = std.mem.findScalarPos(u8, data, start, '\n').?;
            const line = data[start..end];
            number += 1;
            if (if (fold) std.ascii.findIgnoreCase(line, text) else std.mem.find(u8, line, text)) |column| {
                try std.testing.expectEqualStrings(line, lines.nextNumbered().?);
                try std.testing.expectEqual(start, lines.start);
                try std.testing.expectEqual(end + 1, lines.end);
                try std.testing.expectEqual(column, lines.column);
                try std.testing.expectEqual(number, lines.number);
            }
            start = end + 1;
        }
        try std.testing.expectEqual(null, lines.nextNumbered());
        try std.testing.expectEqual(null, lines.next());
    }
}

test "short literals match across the last full vector group" {
    const group_len = Plan.pair_vectors * width;
    var buffer: [Plan.window + group_len + Choices.max_len]u8 = undefined;
    const pattern = "aBCDefgHIjkLmnoa";
    var plan: Plan = .{};
    for (3..pattern.len + 1) |len| {
        const text = pattern[0..len];
        for (0..group_len + 1) |extra| {
            const data = buffer[0 .. Plan.window + len - 1 + extra];
            @memset(data, '.');
            @memcpy(data[data.len - len ..], text);
            try std.testing.expectEqual(data.len - len, plan.find(data, text, false));
            try std.testing.expectEqual(data.len - len, plan.find(data, text, true));
        }
    }
}
