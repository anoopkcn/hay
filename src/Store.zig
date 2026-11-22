//! Line storage. Input is appended into chunks that never move once they hold
//! a line, so search threads can read them while more input arrives.

const Store = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const match = @import("match.zig");

gpa: Allocator,
/// A fixed table, so that readers never see it move.
chunks: []*Chunk,
chunk_count: std.atomic.Value(u32) = .init(0),
line_count: std.atomic.Value(u64) = .init(0),

// The reader's position: the chunk being filled, the bytes used in it, and
// where its unfinished last line starts.
open: ?*Chunk = null,
used: usize = 0,
line_start: usize = 0,

pub const max_chunks = 1 << @bitSizeOf(@FieldType(LineIndex, "chunk"));

const default_capacity = 256 * 1024;
/// Bounds how many bytes move to the next chunk when a chunk fills with lines.
const max_read = 64 * 1024;
const page_allocator = std.heap.page_allocator;

/// Names a line by its chunk and its position there. As an integer it orders
/// lines by their place in the input.
pub const LineIndex = packed struct(u32) {
    pos: Chunk.Pos,
    chunk: u20,
};

pub const Chunk = struct {
    /// The lines' bytes, each followed by its newline, then `match.pad` bytes.
    data: []u8,
    /// Lines visible to readers. Only the reader thread writes it.
    count: std.atomic.Value(u32) = .init(0),
    /// Line `i` starts at `offsets[i]`, and its newline is at `offsets[i + 1] - 1`.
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
        return c.data[c.offsets[i] .. c.offsets[i + 1] - 1];
    }

    /// Computes the masks of the first `count` lines that lack one. Assumes
    /// that no other thread uses the chunk's masks meanwhile. A search
    /// ensures that by giving each chunk to one worker.
    pub fn ensureMasks(c: *Chunk, count: u32) void {
        for (c.masks[c.masked..count], c.masked..) |*mask, i| mask.* = match.lineMask(c.line(i));
        c.masked = @max(c.masked, count);
    }

    fn capacity(c: *const Chunk) usize {
        return c.data.len - match.pad;
    }

    /// Returns the unused end of a finished chunk. Shrinking in place keeps
    /// the lines where readers expect them.
    fn shrink(c: *Chunk, used: usize) void {
        const wanted = used + match.pad;
        if (wanted < c.data.len and page_allocator.resize(c.data, wanted)) {
            c.data = c.data[0..wanted];
        }
    }
};

pub fn init(gpa: Allocator) Allocator.Error!Store {
    // Only the pages that get used are ever backed by memory.
    return .{ .gpa = gpa, .chunks = try page_allocator.alloc(*Chunk, max_chunks) };
}

pub fn deinit(s: *Store) void {
    for (s.chunks[0..s.chunk_count.raw]) |c| {
        page_allocator.free(c.data);
        s.gpa.destroy(c);
    }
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
    s.finish();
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
    var c = s.open orelse try s.addChunk(default_capacity, &.{});
    if (s.used == c.capacity()) {
        if (s.line_start == 0) {
            // One line fills the chunk. No reader can see a chunk without
            // lines, so it is safe to move it.
            c.data = try page_allocator.realloc(c.data, c.capacity() * 2 + match.pad);
        } else {
            c = try s.rollOver(c.data[s.line_start..s.used]);
        }
    }
    return c.data[s.used..@min(c.capacity(), s.used + max_read)];
}

/// Records the lines in the `n` bytes just written to `writable`'s slice.
pub fn commit(s: *Store, n: usize) !void {
    var c = s.open.?;
    var count = c.count.raw;
    var end = s.used + n;
    var at = s.used;
    while (std.mem.findScalarPos(u8, c.data[0..end], at, '\n')) |newline| {
        count += 1;
        c.offsets[count] = @intCast(newline + 1);
        s.line_start = newline + 1;
        at = newline + 1;
        if (count == Chunk.max_lines) {
            s.publish(c, count);
            c = try s.rollOver(c.data[s.line_start..end]);
            count = 0;
            end = s.used;
            at = 0;
        }
    }
    s.used = end;
    s.publish(c, count);
}

/// Ends the input. A last line without a newline still counts.
pub fn finish(s: *Store) void {
    const c = s.open orelse return;
    if (s.used > s.line_start) {
        const count = c.count.raw;
        // The padding has room for the newline the line lacks.
        c.offsets[count + 1] = @intCast(s.used + 1);
        s.line_start = s.used + 1;
        s.publish(c, count + 1);
    }
    c.shrink(@min(s.line_start, s.used));
}

/// Makes the first `count` lines of the chunk visible to readers.
fn publish(s: *Store, c: *Chunk, count: u32) void {
    const added = count - c.count.raw;
    if (added == 0) return;
    c.count.store(count, .release);
    _ = s.line_count.fetchAdd(added, .release);
}

/// Closes the open chunk and starts a new one with `tail`, the bytes of the
/// open chunk that belong to lines it does not hold.
fn rollOver(s: *Store, tail: []const u8) !*Chunk {
    const old = s.open.?;
    const next = try s.addChunk(@max(default_capacity, tail.len * 2), tail);
    old.shrink(old.offsets[old.count.raw]);
    return next;
}

fn addChunk(s: *Store, capacity: usize, tail: []const u8) !*Chunk {
    const index = s.chunk_count.raw;
    if (index == max_chunks) return error.TooManyLines;
    const c = try s.gpa.create(Chunk);
    errdefer s.gpa.destroy(c);
    c.* = .{
        .data = try page_allocator.alloc(u8, capacity + match.pad),
        .offsets = undefined,
        // Zeroed, because a search reads the masks a whole word at a time.
        .masks = @splat(0),
    };
    c.offsets[0] = 0;
    @memcpy(c.data[0..tail.len], tail);
    s.chunks[index] = c;
    s.open = c;
    s.used = tail.len;
    s.line_start = 0;
    s.chunk_count.store(index + 1, .release);
    return c;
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
    s.finish();
    try testing.expectEqual(5, s.lineCount());
    try testing.expectEqualStrings("alpha", s.line(lineAt(0, 0)));
    try testing.expectEqualStrings("beta", s.line(lineAt(0, 1)));
    try testing.expectEqualStrings("", s.line(lineAt(0, 2)));
    try testing.expectEqualStrings("gamma", s.line(lineAt(0, 3)));
    try testing.expectEqualStrings("last", s.line(lineAt(0, 4)));
    s.chunks[0].ensureMasks(4);
    try testing.expectEqual(match.lineMask("gamma"), s.chunks[0].masks[3]);
    s.chunks[0].ensureMasks(5);
    try testing.expectEqual(match.lineMask("last"), s.chunks[0].masks[4]);
}

test "lines continue across chunks and long lines grow a chunk" {
    var s: Store = try .init(testing.allocator);
    defer s.deinit();
    var buffer: [64]u8 = undefined;
    const n = Chunk.max_lines * 2 + 10;
    for (0..n) |i| try s.append(try std.fmt.bufPrint(&buffer, "line {d}\n", .{i}));
    const long = try testing.allocator.alloc(u8, default_capacity * 3);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    try s.append(long);
    try s.append("\nafter\n");
    s.finish();

    try testing.expectEqual(n + 2, s.lineCount());
    try testing.expectEqualStrings("line 0", s.line(lineAt(0, 0)));
    try testing.expectEqualStrings("line 4095", s.line(lineAt(0, 4095)));
    try testing.expectEqualStrings("line 4096", s.line(lineAt(1, 0)));
    try testing.expectEqualStrings("line 8201", s.line(lineAt(2, 9)));
    try testing.expectEqual(lineAt(0, 7), s.nth(7).?);
    try testing.expectEqual(lineAt(2, 9), s.nth(8201).?);
    try testing.expectEqual(null, s.nth(n + 2));
    try testing.expect(@as(u32, @bitCast(lineAt(0, 4095))) < @as(u32, @bitCast(lineAt(1, 0))));
    var total: u64 = 0;
    var found_long = false;
    for (s.chunkSlice()) |c| {
        for (0..c.count.raw) |i| {
            total += 1;
            if (c.line(i).len == long.len) found_long = true;
        }
    }
    try testing.expectEqual(n + 2, total);
    try testing.expect(found_long);
}
