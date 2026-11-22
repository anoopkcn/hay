//! Line storage. Input is appended into large slabs that never move once they
//! hold a line, so search threads can read them while more input arrives.
//! Lines are grouped into chunks, which are the units a search hands out.

const Store = @This();

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const match = @import("match.zig");

gpa: Allocator,
/// A fixed table, so that readers never see it move.
chunks: []*Chunk,
chunk_count: std.atomic.Value(u32) = .init(0),
line_count: std.atomic.Value(u64) = .init(0),
/// How large a slab is, unless one line needs more.
slab_len: usize = default_slab_len,

// The reader's position: the slab being filled, which is the last one, the
// bytes used in it, where its unfinished last line starts, and the chunk
// that takes the next line.
slabs: std.ArrayList(Slab) = .empty,
used: usize = 0,
line_start: usize = 0,
open: ?*Chunk = null,

pub const max_chunks = 1 << @bitSizeOf(@FieldType(LineIndex, "chunk"));

/// Slabs start on a huge page boundary, so that the kernel can back them
/// with huge pages. That takes one page fault per 2 MiB of input instead of
/// one per 4 KiB.
const slab_alignment = 2 << 20;
const Slab = []align(slab_alignment) u8;
const default_slab_len = 32 << 20;
/// Bounds how much input arrives before its lines are visible to readers.
const max_read = 1 << 20;
/// Bytes searched for newlines at once, one bit of a word for each.
const block_len = 64;
const page_allocator = std.heap.page_allocator;

/// Names a line by its chunk and its position there. As an integer it orders
/// lines by their place in the input.
pub const LineIndex = packed struct(u32) {
    pos: Chunk.Pos,
    chunk: u20,
};

pub const Chunk = struct {
    /// The slab that holds the bytes of the chunk's lines, each followed by
    /// its newline.
    slab: [*]const u8,
    /// Lines visible to readers. Only the reader thread writes it.
    count: std.atomic.Value(u32) = .init(0),
    /// Lines whose offsets are set, which the reader thread publishes to
    /// `count` in batches.
    offsets_set: u32 = 0,
    /// Line `i` starts at `offsets[i]` in the slab, and its newline is at
    /// `offsets[i + 1] - 1`.
    offsets: [max_lines + 1]u32,
    /// How many lines have their mask computed. Search threads own this and
    /// `masks`, so that the reader thread does not pay for them.
    masked: u32 = 0,
    masks: [max_lines]u64,

    /// The position of a line in its chunk.
    pub const Pos = u12;
    /// A multiple of 64, so that each chunk owns whole words of a match bitmap.
    pub const max_lines = 1 << @bitSizeOf(Pos);

    comptime {
        assert(max_lines % 64 == 0);
    }

    pub fn line(c: *const Chunk, i: usize) []const u8 {
        return c.slab[c.offsets[i] .. c.offsets[i + 1] - 1];
    }

    /// The bytes of the first `count` lines, newlines included.
    pub fn byteCount(c: *const Chunk, count: u32) usize {
        return c.offsets[count] - c.offsets[0];
    }

    /// Computes the masks of the first `count` lines that lack one, and zeroes
    /// the rest of the last word of 64, since a search reads masks a word at
    /// a time. Assumes that no other thread uses the chunk's masks meanwhile.
    /// A search ensures that by giving each chunk to one worker.
    pub fn ensureMasks(c: *Chunk, count: u32) void {
        if (c.masked >= count) return;
        for (c.masks[c.masked..count], c.masked..) |*mask, i| mask.* = match.lineMask(c.line(i));
        @memset(c.masks[count..std.mem.alignForward(u32, count, 64)], 0);
        c.masked = count;
    }
};

pub fn init(gpa: Allocator) Allocator.Error!Store {
    // Only the pages that get used are ever backed by memory.
    return .{ .gpa = gpa, .chunks = try page_allocator.alloc(*Chunk, max_chunks) };
}

pub fn deinit(s: *Store) void {
    for (s.chunks[0..s.chunk_count.raw]) |c| s.gpa.destroy(c);
    for (s.slabs.items) |slab| page_allocator.free(slab);
    s.slabs.deinit(s.gpa);
    page_allocator.free(s.chunks);
    s.* = undefined;
}

/// The chunks that exist so far. The last one may still be growing.
pub fn chunkSlice(s: *const Store) []const *Chunk {
    return s.chunks[0..s.chunk_count.load(.acquire)];
}

pub fn lineCount(s: *const Store) u64 {
    return s.line_count.load(.acquire);
}

pub fn line(s: *const Store, index: LineIndex) []const u8 {
    return s.chunks[index.chunk].line(index.pos);
}

/// The line at position `n` of the input, counting from 0, or null when the
/// input does not have that many lines yet.
pub fn nth(s: *const Store, n: u64) ?LineIndex {
    var before: u64 = 0;
    for (s.chunkSlice(), 0..) |c, chunk| {
        const count = c.count.load(.acquire);
        if (n < before + count) return .{ .chunk = @intCast(chunk), .pos = @intCast(n - before) };
        before += count;
    }
    return null;
}

/// Reads `file` to its end.
pub fn readAll(s: *Store, io: Io, file: Io.File) !void {
    while (true) {
        const buffer = try s.writable();
        const n = file.readStreaming(io, &.{buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
        try s.commit(n);
    }
    try s.finish();
}

/// Appends bytes that are already in memory.
pub fn append(s: *Store, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const buffer = try s.writable();
        const n = @min(buffer.len, rest.len);
        @memcpy(buffer[0..n], rest[0..n]);
        try s.commit(n);
        rest = rest[n..];
    }
}

/// Free space to read input into. Follow with `commit`.
pub fn writable(s: *Store) ![]u8 {
    var slab = s.slabs.getLastOrNull() orelse try s.addSlab(0);
    if (s.used == slab.len - match.pad) {
        // The slab is full, and what follows `line_start` is a line that is
        // still arriving. It moves to a new slab, where it has room to end.
        const tail = slab[s.line_start..s.used];
        const next = try s.addSlab(2 * tail.len);
        @memcpy(next[0..tail.len], tail);
        if (s.line_start == 0) {
            // The whole slab was that one line, so no chunk refers to it.
            _ = s.slabs.orderedRemove(s.slabs.items.len - 2);
            page_allocator.free(slab);
        }
        // A chunk's lines are all in one slab, so the next line starts one.
        s.open = null;
        s.used = tail.len;
        s.line_start = 0;
        slab = next;
    }
    return slab[s.used..@min(slab.len - match.pad, s.used + max_read)];
}

/// Records the lines in the `n` bytes just written to `writable`'s slice.
pub fn commit(s: *Store, n: usize) !void {
    const slab = s.slabs.getLast();
    const end = s.used + n;
    var at = s.used;
    // Lines are short, so a search per line would mostly be overhead. One
    // comparison finds every newline in a block of the input instead.
    const Block = @Vector(block_len, u8);
    while (at + block_len <= end) : (at += block_len) {
        const block: Block = slab[at..][0..block_len].*;
        var newlines: u64 = @bitCast(block == @as(Block, @splat('\n')));
        while (newlines != 0) : (newlines &= newlines - 1) {
            try s.addLine(slab, at + @ctz(newlines) + 1);
        }
    }
    for (slab[at..end], at + 1..) |c, next_start| {
        if (c == '\n') try s.addLine(slab, next_start);
    }
    s.used = end;
    s.publish();
}

/// Ends the input. A last line without a newline still counts.
pub fn finish(s: *Store) !void {
    if (s.used == s.line_start) return;
    // The padding after the slab's bytes has room for the newline the line
    // lacks.
    try s.addLine(s.slabs.getLast(), s.used + 1);
    s.publish();
}

/// Adds the line from `line_start` to the newline before `next_start` to the
/// open chunk. Readers do not see it until `publish`.
fn addLine(s: *Store, slab: Slab, next_start: usize) !void {
    const c = s.open orelse try s.addChunk(slab);
    const count = c.offsets_set;
    c.offsets[count + 1] = @intCast(next_start);
    c.offsets_set = count + 1;
    s.line_start = next_start;
    if (count + 1 == Chunk.max_lines) {
        s.publish();
        s.open = null;
    }
}

/// Makes the lines added to the open chunk visible to readers.
fn publish(s: *Store) void {
    const c = s.open orelse return;
    const added = c.offsets_set - c.count.raw;
    if (added == 0) return;
    c.count.store(c.offsets_set, .release);
    _ = s.line_count.fetchAdd(added, .release);
}

/// Starts a chunk whose first line is the one at `line_start`.
fn addChunk(s: *Store, slab: Slab) !*Chunk {
    const index = s.chunk_count.raw;
    if (index == max_chunks) return error.TooManyLines;
    const c = try s.gpa.create(Chunk);
    c.* = .{ .slab = slab.ptr, .offsets = undefined, .masks = undefined };
    c.offsets[0] = @intCast(s.line_start);
    s.chunks[index] = c;
    s.open = c;
    s.chunk_count.store(index + 1, .release);
    return c;
}

/// Allocates a slab of at least `min_len` bytes and makes it the one being
/// filled.
fn addSlab(s: *Store, min_len: usize) !Slab {
    const len = @max(s.slab_len, min_len) + match.pad;
    if (len > std.math.maxInt(u32)) return error.LineTooLong;
    const slab = try page_allocator.alignedAlloc(u8, .fromByteUnits(slab_alignment), len);
    errdefer page_allocator.free(slab);
    // Where huge pages are given only on request, this is the request.
    if (builtin.os.tag == .linux) {
        _ = std.os.linux.madvise(slab.ptr, slab.len, std.os.linux.MADV.HUGEPAGE);
    }
    try s.slabs.append(s.gpa, slab);
    return slab;
}

const testing = std.testing;

fn lineAt(chunk: u20, pos: Chunk.Pos) LineIndex {
    return .{ .chunk = chunk, .pos = pos };
}

test "lines are split and indexed" {
    var s: Store = try .init(testing.allocator);
    defer s.deinit();
    try s.append("alpha\nbeta\n\ngam");
    try s.append("ma\nlast");
    try s.finish();
    try testing.expectEqual(5, s.lineCount());
    try testing.expectEqualStrings("alpha", s.line(lineAt(0, 0)));
    try testing.expectEqualStrings("beta", s.line(lineAt(0, 1)));
    try testing.expectEqualStrings("", s.line(lineAt(0, 2)));
    try testing.expectEqualStrings("gamma", s.line(lineAt(0, 3)));
    try testing.expectEqualStrings("last", s.line(lineAt(0, 4)));
    // 18 characters and 5 newlines, the last of which the input lacked.
    try testing.expectEqual(18 + 5, s.chunks[0].byteCount(5));
    s.chunks[0].ensureMasks(4);
    try testing.expectEqual(match.lineMask("gamma"), s.chunks[0].masks[3]);
    s.chunks[0].ensureMasks(5);
    try testing.expectEqual(match.lineMask("last"), s.chunks[0].masks[4]);
    try testing.expectEqual(0, s.chunks[0].masks[5]);
    try testing.expectEqual(0, s.chunks[0].masks[63]);
}

test "a chunk fills with lines and the next one continues in the slab" {
    var s: Store = try .init(testing.allocator);
    defer s.deinit();
    var buffer: [64]u8 = undefined;
    const n = Chunk.max_lines * 2 + 10;
    for (0..n) |i| try s.append(try std.fmt.bufPrint(&buffer, "line {d}\n", .{i}));
    try s.finish();

    try testing.expectEqual(n, s.lineCount());
    try testing.expectEqual(3, s.chunkSlice().len);
    try testing.expectEqual(1, s.slabs.items.len);
    try testing.expectEqualStrings("line 0", s.line(lineAt(0, 0)));
    try testing.expectEqualStrings("line 4095", s.line(lineAt(0, 4095)));
    try testing.expectEqualStrings("line 4096", s.line(lineAt(1, 0)));
    try testing.expectEqualStrings("line 8201", s.line(lineAt(2, 9)));
    try testing.expect(@as(u32, @bitCast(lineAt(0, 4095))) < @as(u32, @bitCast(lineAt(1, 0))));
    try testing.expectEqual(lineAt(0, 7), s.nth(7).?);
    try testing.expectEqual(lineAt(2, 9), s.nth(8201).?);
    try testing.expectEqual(null, s.nth(n));
}

test "lines continue across slabs and a long line gets a slab of its own" {
    var s: Store = try .init(testing.allocator);
    defer s.deinit();
    s.slab_len = 1000;
    var buffer: [64]u8 = undefined;
    // Each line is 10 bytes with its newline, so a line straddles the end of
    // every slab.
    for (0..250) |i| try s.append(try std.fmt.bufPrint(&buffer, "line {d:0>4}\n", .{i}));
    const long: [5000]u8 = @splat('x');
    try s.append(&long);
    try s.append("\nafter\n");
    try s.append("no newline");
    try s.finish();

    try testing.expectEqual(253, s.lineCount());
    try testing.expect(s.slabs.items.len >= 3);
    var seen: usize = 0;
    for (s.chunkSlice()) |c| {
        for (0..c.count.raw) |i| {
            const text = c.line(i);
            if (seen < 250) {
                const expected = try std.fmt.bufPrint(&buffer, "line {d:0>4}", .{seen});
                try testing.expectEqualStrings(expected, text);
            } else if (seen == 250) {
                try testing.expectEqualSlices(u8, &long, text);
            } else {
                try testing.expectEqualStrings(if (seen == 251) "after" else "no newline", text);
            }
            seen += 1;
        }
    }
    try testing.expectEqual(253, seen);
    try testing.expectEqualStrings("line 0100", s.line(s.nth(100).?));
}
