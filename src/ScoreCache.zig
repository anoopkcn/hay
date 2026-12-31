const ScoreCache = @This();
const std = @import("std");
const Io = std.Io;
const match = @import("match.zig");
const Chunk = @import("Store.zig").Chunk;

const budget = 16 * 1024 * 1024;
const block_bytes = 64 * 1024;
const max_blocks = budget / block_bytes - 1;
const sample_lines = 256;
pub const sample_words = sample_lines / 64;
const allocator = std.heap.page_allocator;

blocks: [max_blocks]?*Block = @splat(null),
term: ?match.Term = null,

comptime {
    std.debug.assert(@sizeOf(Block) <= block_bytes);
    std.debug.assert(max_blocks * block_bytes + @sizeOf(ScoreCache) <= budget);
}

pub fn deinit(cache: *ScoreCache) void {
    for (cache.blocks) |slot| if (slot) |block| allocator.destroy(block);
}

pub fn reset(cache: *ScoreCache) void {
    cache.term = null;
    for (cache.blocks) |slot| {
        if (slot) |block| block.state = .cold;
    }
}

pub fn canExtend(cache: *const ScoreCache, term: *const match.Term) bool {
    const prev = cache.term orelse return false;
    return prev.len + 1 == term.len and prev.case_sensitive == term.case_sensitive and
        std.mem.startsWith(u8, term.slice(), prev.slice());
}

pub const Block = struct {
    const State = enum { cold, ready, rest };

    rows: [Chunk.max_lines - sample_lines]match.PrefixScores = undefined,
    valid: [Chunk.max_lines / 64]u64 = @splat(0),
    state: State = .cold,

    pub fn row(block: *Block, pos: usize) *match.PrefixScores {
        return &block.rows[pos - sample_lines];
    }

    pub fn reusableBits(block: *const Block, word: usize) u64 {
        return if (block.state == .ready) block.valid[word] else 0;
    }

    pub fn finish(block: *Block, passes: usize, reused: usize) void {
        const poor_reuse = block.state == .ready and reused * 8 < passes;
        var saved: usize = 0;
        for (block.valid[sample_words..]) |bits| saved += @popCount(bits);
        block.state = if (saved < sample_lines or poor_reuse) .rest else .ready;
    }
};

pub const Sample = struct {
    slot: *?*Block,
    start: i96,
    warm: bool,

    pub fn activate(sample: Sample, io: Io, passes: usize) ?*Block {
        const threshold: usize = if (sample.warm) sample_lines / 8 else sample_lines / 2;
        if (passes < threshold) return null;
        if (!sample.warm and passes < sample_lines) {
            const elapsed = Io.Timestamp.now(io, .awake).nanoseconds - sample.start;
            if (elapsed < 8 * std.time.ns_per_us) return null;
        }
        const block = sample.slot.* orelse blk: {
            const b = allocator.create(Block) catch return null;
            b.* = .{};
            sample.slot.* = b;
            break :blk b;
        };
        block.state = if (sample.warm) .ready else .cold;
        return block;
    }
};

pub fn sampleChunk(cache: *ScoreCache, io: Io, c: usize, count: usize, reuse: bool) ?Sample {
    if (c >= max_blocks or count < sample_lines * 2) return null;
    const slot = &cache.blocks[c];
    var warm = false;
    if (slot.*) |block| {
        const previous = block.state;
        block.state = .cold;
        if (reuse and previous == .rest) return null;
        warm = reuse and previous == .ready;
    }
    return .{ .slot = slot, .start = if (warm) 0 else Io.Timestamp.now(io, .awake).nanoseconds, .warm = warm };
}

test "a block needs less work to stay active and rests after poor reuse" {
    const io = std.testing.io;
    var cache: ScoreCache = .{};
    defer cache.deinit();
    try std.testing.expect(cache.sampleChunk(io, max_blocks, Chunk.max_lines, false) == null);
    try std.testing.expect(cache.sampleChunk(io, 0, sample_lines, false) == null);
    const cold = cache.sampleChunk(io, 0, Chunk.max_lines, false).?;
    try std.testing.expect(cold.activate(io, sample_lines / 4) == null);
    try std.testing.expect(cache.blocks[0] == null);
    const block = cold.activate(io, sample_lines).?;
    @memset(block.valid[sample_words..], std.math.maxInt(u64));
    block.finish(Chunk.max_lines - sample_lines, 0);
    const warm = cache.sampleChunk(io, 0, Chunk.max_lines, true).?;
    try std.testing.expect(warm.activate(io, sample_lines / 4) == block);
    try std.testing.expectEqual(std.math.maxInt(u64), block.reusableBits(sample_words));
    block.finish(Chunk.max_lines - sample_lines, 1);
    try std.testing.expect(cache.sampleChunk(io, 0, Chunk.max_lines, true) == null);
    const resumed = cache.sampleChunk(io, 0, Chunk.max_lines, true).?;
    try std.testing.expect(resumed.activate(io, sample_lines) == block);
    try std.testing.expectEqual(0, block.reusableBits(sample_words));
    block.finish(Chunk.max_lines - sample_lines, 0);
    cache.term = match.Term.init("ab");
    cache.reset();
    try std.testing.expect(!cache.canExtend(&match.Term.init("abc")));
    try std.testing.expectEqual(0, block.reusableBits(sample_words));
}

test "only a single appended byte with unchanged case folding can reuse a row" {
    const cache: ScoreCache = .{ .term = match.Term.init("ab") };
    try std.testing.expect(cache.canExtend(&match.Term.init("abc")));
    for ([_][]const u8{ "a", "ab", "abC", "abcd", "xyz" }) |text| {
        try std.testing.expect(!cache.canExtend(&match.Term.init(text)));
    }
}
