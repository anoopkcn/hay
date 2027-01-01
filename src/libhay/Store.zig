//! Line storage. Input is appended into large slabs that never move once they
//! hold a line, so search threads can read them while more input arrives.
//! Lines are grouped into chunks, which are the units a search hands out.
//! A regular file that is read whole is mapped instead, as one slab, and
//! split into lines on every CPU.

const Store = @This();

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const literal = @import("literal.zig");
const match = @import("match.zig");
const threads = @import("threads.zig");
pub const Grams = @import("Grams.zig");

gpa: Allocator,
thread_limit: ?usize = null,
gram_size: Grams.Size = .full,
/// A fixed table, so that readers never see it move.
chunks: []*Chunk,
chunk_count: std.atomic.Value(u32) = .init(0),
line_count: std.atomic.Value(u64) = .init(0),
/// How large a slab is, unless one line needs more.
slab_len: usize = default_slab_len,
/// How much of a mapped file one task splits into lines at a time. A smaller
/// file is read like any other input.
piece_len: usize = default_piece_len,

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
const default_piece_len = 2 << 20;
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
    masks: ?*[max_lines]u64 = null,
    first_line: u64 = 0,
    retired: [max_lines / 64]u64 = @splat(0),
    index: ?*Index = null,
    gram_index: ?*Grams = null,
    compact_grams: ?*Grams.Compact = null,
    grams_ready: bool = false,
    structures: Grams.Structures = .{},
    gram_scans: u8 = 0,
    gram: struct {
        key: u32 = 0,
        covered: u16 = 0,
        len: u16 = 0,
        positions: [16]u16 = undefined,
    } = .{},

    pub const Index = struct {
        bits: [64][max_lines / 64]u64 = undefined,
        ready: u64 = 0,

        pub fn intersect(index: *Index, chunk: *const Chunk, wanted: u64) [max_lines / 64]u64 {
            var result: [max_lines / 64]u64 = @splat(~@as(u64, 0));
            var remaining = wanted;
            const masks = chunk.masks.?;
            while (remaining != 0) {
                const available = remaining & index.ready;
                const choices = if (available == 0) remaining else available;
                const bit = choices & (0 -% choices);
                remaining ^= bit;
                const words = &index.bits[@ctz(choices)];
                if (index.ready & bit == 0) {
                    const mask: @Vector(64, u64) = @splat(bit);
                    for (words, 0..) |*word, i| {
                        const values: @Vector(64, u64) = masks[i * 64 ..][0..64].*;
                        word.* = @bitCast((values & mask) == mask);
                    }
                    index.ready |= bit;
                }
                for (&result, words) |*r, matches| r.* &= matches;
                if (remaining != 0 and @reduce(.Or, @as(@Vector(64, u64), result)) == 0) break;
            }
            return result;
        }
    };

    /// The position of a line in its chunk.
    pub const Pos = u12;
    /// A multiple of 64, so that each chunk owns whole words of a match bitmap.
    pub const max_lines = 1 << @bitSizeOf(Pos);

    comptime {
        assert(max_lines % 64 == 0);
    }

    /// Makes an empty chunk whose first line starts at `first_start` in
    /// `slab`.
    fn create(gpa: Allocator, slab: [*]const u8, first_start: usize) Allocator.Error!*Chunk {
        const c = try gpa.create(Chunk);
        c.* = .{ .slab = slab, .offsets = undefined };
        c.offsets[0] = @intCast(first_start);
        return c;
    }

    /// Sets the offset of the line that follows the ones set so far: it ends
    /// with the newline before `next_start`. Returns whether the chunk is
    /// full now.
    fn addLine(c: *Chunk, next_start: usize) bool {
        const set = c.offsets_set + 1;
        c.offsets[set] = @intCast(next_start);
        c.offsets_set = set;
        return set == max_lines;
    }

    pub fn line(c: *const Chunk, i: usize) []const u8 {
        return c.slab[c.offsets[i] .. c.offsets[i + 1] - 1];
    }

    /// The bytes of the first `count` lines, newlines included.
    pub fn byteCount(c: *const Chunk, count: u32) usize {
        return c.offsets[count] - c.offsets[0];
    }

    pub fn allocateMasks(c: *Chunk, gpa: Allocator) Allocator.Error!void {
        if (c.masks == null) c.masks = try gpa.create([max_lines]u64);
    }

    pub fn reserveGrams(c: *Chunk, gpa: Allocator, count: u32) void {
        c.reserveBlockIndex(gpa, count, .full);
    }

    pub fn reserveBlockIndex(c: *Chunk, gpa: Allocator, count: u32, size: Grams.Size) void {
        if (count != max_lines or c.index != null or c.byteCount(count) > 1 << 20) return;
        if (size == .full and c.gram_index != null) return;
        if (size == .compact and c.compact_grams != null) return;
        c.freeBlockIndex(gpa);
        switch (size) {
            .full => c.gram_index = gpa.create(Grams) catch null,
            .compact => c.compact_grams = gpa.create(Grams.Compact) catch null,
        }
    }

    fn freeBlockIndex(c: *Chunk, gpa: Allocator) void {
        if (c.gram_index) |table| gpa.destroy(table);
        if (c.compact_grams) |table| gpa.destroy(table);
        c.gram_index = null;
        c.compact_grams = null;
        c.grams_ready = false;
    }

    pub fn ensureBlockIndex(c: *Chunk) bool {
        if (c.grams_ready) return true;
        inline for (.{ c.gram_index, c.compact_grams }) |index| {
            if (index) |table| {
                table.build(c, max_lines);
                c.grams_ready = true;
                return true;
            }
        }
        return false;
    }

    pub fn ensureGrams(c: *Chunk) ?*const Grams {
        _ = c.ensureBlockIndex();
        return c.gram_index;
    }

    pub fn selectBlocks(c: *Chunk, query: *const match.Query) ?u64 {
        if (!c.ensureBlockIndex()) return null;
        if (c.gram_index) |table| return table.select(query);
        return c.compact_grams.?.select(query);
    }

    /// Computes the masks of the first `count` lines that lack one, and zeroes
    /// the rest of the last word of 64, since a search reads masks a word at
    /// a time. Assumes that no other thread uses the chunk's masks meanwhile.
    /// A search ensures that by giving each chunk to one worker.
    pub fn ensureMasks(c: *Chunk, count: u32) void {
        if (c.masked >= count) return;
        const masks = c.masks.?;
        for (masks[c.masked..count], c.masked..) |*mask, i| mask.* = match.lineMask(c.line(i));
        @memset(masks[count..std.mem.alignForward(u32, count, 64)], 0);
        c.masked = count;
    }
};

pub fn init(gpa: Allocator) Allocator.Error!Store {
    // Only the pages that get used are ever backed by memory.
    return .{ .gpa = gpa, .chunks = try page_allocator.alloc(*Chunk, max_chunks) };
}

pub fn deinit(s: *Store) void {
    for (s.chunks[0..s.chunk_count.raw]) |c| {
        if (c.index) |index| s.gpa.destroy(index);
        c.freeBlockIndex(s.gpa);
        if (c.masks) |masks| s.gpa.destroy(masks);
        s.gpa.destroy(c);
    }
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
    const chunks = s.chunkSlice();
    var lo: usize = 0;
    var hi = chunks.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (chunks[mid].first_line <= n) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return null;
    const c = chunks[lo - 1];
    const pos = n - c.first_line;
    if (pos >= c.count.load(.acquire)) return null;
    return .{ .chunk = @intCast(lo - 1), .pos = @intCast(pos) };
}

/// The line after `index` in the input, or null when no line follows it yet.
pub fn after(s: *const Store, index: LineIndex) ?LineIndex {
    const chunks = s.chunkSlice();
    var chunk: usize = index.chunk;
    var pos: u32 = @as(u32, index.pos) + 1;
    while (chunk < chunks.len) : ({
        chunk += 1;
        pos = 0;
    }) {
        if (pos < chunks[chunk].count.load(.acquire)) {
            return .{ .chunk = @intCast(chunk), .pos = @intCast(pos) };
        }
    }
    return null;
}

/// Reads `file` to its end.
pub fn readAll(s: *Store, io: Io, file: Io.File) !void {
    _ = try s.readInitial(io, file, std.math.maxInt(usize));
}

pub fn readInitial(s: *Store, io: Io, file: Io.File, chunk_limit: usize) !bool {
    try s.mapFile(io, file);
    if (s.slabs.items.len > 0) {
        // A mapped file is usually already at EOF; probe before `writable`
        // allocates a new slab.
        var extra: [4096]u8 = undefined;
        const n = file.readStreaming(io, &.{&extra}) catch |err| switch (err) {
            error.EndOfStream => {
                try s.finish();
                return true;
            },
            else => |e| return e,
        };
        try s.append(extra[0..n]);
        return s.readUntil(io, file, std.math.maxInt(usize));
    }
    return s.readUntil(io, file, chunk_limit);
}

pub fn readUntil(s: *Store, io: Io, file: Io.File, chunk_limit: usize) !bool {
    while (s.chunk_count.raw < chunk_limit) {
        const buffer = try s.writable();
        const n = file.readStreaming(io, &.{buffer}) catch |err| switch (err) {
            error.EndOfStream => {
                try s.finish();
                return true;
            },
            else => |e| return e,
        };
        try s.commit(n);
    }
    return false;
}

/// Takes a regular file by mapping it, and splits it into lines on every
/// CPU. That spares copying the file and the page faults of the memory to
/// copy it to, which were most of the time it took to read one. The file
/// position moves to the end of what was taken, so that reading on from
/// there finds what the file gained meanwhile.
///
/// It takes nothing, and leaves the input to be read, when the store holds
/// input already, when `file` is not a regular file at its start, as a pipe
/// is not, and when the file is smaller than a piece or too large for a
/// slab.
///
/// The lines are the file's pages, not a copy. When another process cuts the
/// file short, reading a line that was lost ends this process with SIGBUS.
fn mapFile(s: *Store, io: Io, file: Io.File) !void {
    if (s.slabs.items.len != 0) return;
    const len = mappableSize(io, file) orelse return;
    if (len < s.piece_len or len > std.math.maxInt(u32) - match.pad) return;

    // The slab is memory first and the file is mapped over its start, so
    // that the padding after the last line is readable whatever the file's
    // length is.
    try s.slabs.ensureUnusedCapacity(s.gpa, 1);
    const slab = try page_allocator.alignedAlloc(u8, .fromByteUnits(slab_alignment), len + match.pad);
    const protection: posix.PROT = .{ .READ = true, .WRITE = true };
    _ = posix.mmap(slab.ptr, len, protection, .{ .TYPE = .PRIVATE, .FIXED = true }, file.handle, 0) catch {
        page_allocator.free(slab);
        return;
    };
    s.slabs.appendAssumeCapacity(slab);
    try s.splitMapped(io, slab, len);
    _ = seek(file, len, .start);
}

pub fn mappableSize(io: Io, file: Io.File) ?usize {
    const stat = file.stat(io) catch return null;
    if (stat.kind != .file or (seek(file, 0, .current) orelse return null) != 0) return null;
    return std.math.cast(usize, stat.size);
}

/// Moves the file position to `offset` from the start of the file or from
/// where it is, and returns the new position. Returns null for a file that
/// has no position.
pub fn seek(file: Io.File, offset: u64, from: enum { start, current }) ?u64 {
    switch (builtin.os.tag) {
        .linux => {
            const linux = std.os.linux;
            const whence: u32 = if (from == .start) linux.SEEK.SET else linux.SEEK.CUR;
            const result = linux.lseek(file.handle, @intCast(offset), whence);
            return if (linux.errno(result) == .SUCCESS) result else null;
        },
        else => {
            const c = std.c;
            const result = c.lseek(file.handle, @intCast(offset), if (from == .start) c.SEEK.SET else c.SEEK.CUR);
            return if (result >= 0) @intCast(result) else null;
        },
    }
}

pub const Newlines = struct {
    bytes: []const u8,
    at: usize,
    mask: u64 = 0,

    pub inline fn next(it: *Newlines) ?usize {
        while (it.mask == 0) {
            if (it.at + block_len > it.bytes.len) {
                const end = std.mem.findScalarPos(u8, it.bytes, it.at, '\n') orelse return null;
                it.at = end + 1;
                return end;
            }
            const Block = @Vector(block_len, u8);
            const block: Block = it.bytes[it.at..][0..block_len].*;
            const hits = block == @as(Block, @splat('\n'));
            it.at += block_len;
            it.mask = literal.mask64(hits);
        }
        const index = it.at - block_len + @ctz(it.mask);
        it.mask &= it.mask - 1;
        return index;
    }
};

/// What the tasks that split a mapped file share.
const Split = struct {
    gpa: Allocator,
    bytes: []const u8,
    piece_len: usize,
    /// The chunks of each piece's lines, in order.
    pieces: []std.ArrayList(*Chunk),
    next: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),

    fn work(split: *Split) void {
        while (!split.failed.load(.monotonic)) {
            const piece = split.next.fetchAdd(1, .monotonic);
            if (piece >= split.pieces.len) return;
            split.splitPiece(piece) catch split.failed.store(true, .monotonic);
        }
    }

    /// Makes the chunks of the lines that start in a piece and end with a
    /// newline. A line belongs to the piece it starts in, however far it
    /// runs on, so the pieces need nothing from each other.
    fn splitPiece(split: *Split, piece: usize) Allocator.Error!void {
        const bytes = split.bytes;
        const piece_start = piece * split.piece_len;
        const piece_end = @min(bytes.len, piece_start + split.piece_len);
        // The first line of a later piece follows the first newline at or
        // after the byte before the piece.
        var line_start: usize = 0;
        if (piece > 0) {
            const newline = std.mem.findScalarPos(u8, bytes[0..piece_end], piece_start - 1, '\n') orelse return;
            line_start = newline + 1;
        }
        if (line_start >= piece_end) return;

        const chunks = &split.pieces[piece];
        var open: ?*Chunk = null;
        var newlines: Newlines = .{ .bytes = bytes, .at = line_start };
        while (newlines.next()) |newline| {
            const c = open orelse c: {
                try chunks.ensureUnusedCapacity(split.gpa, 1);
                const c = try Chunk.create(split.gpa, bytes.ptr, line_start);
                chunks.appendAssumeCapacity(c);
                break :c c;
            };
            line_start = newline + 1;
            open = if (c.addLine(line_start)) null else c;
            if (line_start >= piece_end) return;
        }
    }
};

/// Splits the first `len` bytes of a mapped slab into lines. A last line
/// without a newline is left unfinished, as it is after `commit`.
fn splitMapped(s: *Store, io: Io, slab: Slab, len: usize) !void {
    const tasks = threads.count(s.thread_limit, std.math.maxInt(usize));
    const piece_len = if (s.piece_len == default_piece_len and tasks > 1)
        @min(s.piece_len, @max(256 << 10, (len + tasks - 1) / tasks))
    else
        s.piece_len;
    const piece_count = (len + piece_len - 1) / piece_len;
    const pieces = try s.gpa.alloc(std.ArrayList(*Chunk), piece_count);
    defer s.gpa.free(pieces);
    @memset(pieces, .empty);
    var kept = false;
    defer for (pieces) |*piece| {
        if (!kept) for (piece.items) |c| s.gpa.destroy(c);
        piece.deinit(s.gpa);
    };

    var split: Split = .{ .gpa = s.gpa, .bytes = slab[0..len], .piece_len = piece_len, .pieces = pieces };
    var group: Io.Group = .init;
    const workers = threads.count(s.thread_limit, piece_count);
    // Without a free thread, the tasks that run take every piece.
    for (1..workers) |_| group.concurrent(io, Split.work, .{&split}) catch break;
    split.work();
    try group.await(io);
    if (split.failed.load(.monotonic)) return error.OutOfMemory;

    var index: usize = s.chunk_count.raw;
    const base_lines = s.line_count.raw;
    var lines: u64 = base_lines;
    for (pieces) |piece| index += piece.items.len;
    if (index > max_chunks) return error.TooManyLines;
    index = s.chunk_count.raw;
    for (pieces) |piece| {
        for (piece.items) |c| {
            c.first_line = lines;
            c.count.raw = c.offsets_set;
            lines += c.offsets_set;
            s.chunks[index] = c;
            index += 1;
        }
    }
    kept = true;
    s.chunk_count.store(@intCast(index), .release);
    _ = s.line_count.fetchAdd(lines - base_lines, .release);
    s.used = len;
    s.line_start = if (index == 0) 0 else last: {
        const c = s.chunks[index - 1];
        break :last c.offsets[c.offsets_set];
    };
    s.open = null;
}

pub fn appendSlab(s: *Store, io: Io, index: *FileIndex, len: usize) ![]const u8 {
    const slab = index.slab.?;
    assert(len != 0 and slab[len - 1] == '\n');
    try s.slabs.ensureUnusedCapacity(s.gpa, 1);
    try s.splitMapped(io, slab, len);
    s.slabs.appendAssumeCapacity(slab);
    index.slab = null;
    return slab[0..len];
}

pub fn appendSlabParts(s: *Store, index: *FileIndex, len: usize, parts: []const []const u32) ![]const u8 {
    const slab = index.slab.?;
    assert(len != 0 and slab[len - 1] == '\n');
    try s.slabs.append(s.gpa, slab);
    index.slab = null;
    s.open = null;
    s.used = 0;
    s.line_start = 0;
    for (parts) |part| {
        var ends = part;
        while (ends.len != 0) {
            const c = s.open orelse try s.addChunk(slab);
            const n = @min(ends.len, Chunk.max_lines - c.offsets_set);
            @memcpy(c.offsets[c.offsets_set + 1 ..][0..n], ends[0..n]);
            c.offsets_set += @intCast(n);
            s.line_start = ends[n - 1];
            s.publish();
            if (c.offsets_set == Chunk.max_lines) s.open = null;
            ends = ends[n..];
        }
    }
    s.used = len;
    return slab[0..len];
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

pub fn appendLine(s: *Store, bytes: []const u8) !void {
    assert(s.line_start == s.used);
    if (std.mem.findScalar(u8, bytes, '\n') != null) return error.InvalidLine;
    if (bytes.len >= std.math.maxInt(u32) - match.pad) return error.LineTooLong;
    var slab = s.slabs.getLastOrNull() orelse try s.addSlab(bytes.len + 1);
    if (slab.len - match.pad - s.used <= bytes.len) {
        slab = try s.addSlab(bytes.len + 1);
        s.used = 0;
        s.line_start = 0;
        s.open = null;
    }
    const end = s.used + bytes.len;
    @memcpy(slab[s.used..end], bytes);
    slab[end] = '\n';
    try s.addLine(slab, end + 1);
    s.used = end + 1;
    s.publish();
}

pub const FileIndex = struct {
    ends: std.ArrayList(u32) = .empty,
    slab: ?Slab = null,

    pub fn deinit(index: *FileIndex, gpa: Allocator) void {
        index.ends.deinit(gpa);
        index.release();
    }

    pub fn release(index: *FileIndex) void {
        if (index.slab) |slab| page_allocator.free(slab);
        index.slab = null;
    }

    pub fn allocate(index: *FileIndex, len: usize) !std.ArrayList(u8) {
        index.slab = try allocateSlab(len + 1);
        return .initBuffer(index.slab.?);
    }

    pub fn split(index: *FileIndex, gpa: Allocator, bytes: []const u8, limit: usize) !usize {
        index.ends.clearRetainingCapacity();
        var newlines: Newlines = .{ .bytes = bytes, .at = 0 };
        while (newlines.next()) |newline| {
            if (index.ends.items.len == limit) return limit + std.mem.countScalar(u8, bytes[newline..], '\n');
            try index.ends.append(gpa, @intCast(newline + 1));
        }
        return index.ends.items.len;
    }
};

pub fn appendFile(s: *Store, bytes: []const u8) ![]const u8 {
    return s.appendIndexed(bytes, null);
}

pub fn appendIndexed(s: *Store, bytes: []const u8, index: ?*FileIndex) ![]const u8 {
    assert(bytes.len != 0 and bytes[bytes.len - 1] == '\n');
    const owned = if (index) |idx| idx.slab else null;
    if (owned != null or s.slabs.items.len == 0 or s.used + bytes.len + match.pad > s.slabs.getLast().len) {
        if (owned) |slab| {
            assert(bytes.ptr == slab.ptr);
            try s.slabs.append(s.gpa, slab);
            index.?.slab = null;
        } else _ = try s.addSlab(bytes.len);
        s.open = null;
        s.used = 0;
        s.line_start = 0;
    }
    const slab = s.slabs.getLast();
    const data = slab[s.used..][0..bytes.len];
    if (owned == null) @memcpy(data, bytes);
    const idx = index orelse {
        try s.commit(data.len);
        return data;
    };
    var ends: []const u32 = idx.ends.items;
    assert(ends[ends.len - 1] == data.len);
    const base: u32 = @intCast(s.used);
    while (ends.len != 0) {
        const c = s.open orelse try s.addChunk(slab);
        const n = @min(ends.len, Chunk.max_lines - c.offsets_set);
        const dst = c.offsets[c.offsets_set + 1 ..][0..n];
        for (dst, ends[0..n]) |*offset, end| offset.* = base + end;
        c.offsets_set += @intCast(n);
        s.line_start = dst[n - 1];
        s.publish();
        if (c.offsets_set == Chunk.max_lines) s.open = null;
        ends = ends[n..];
    }
    s.used += data.len;
    return data;
}

pub fn retire(s: *Store, first: u64, len: u64) void {
    const start = s.nth(first).?;
    var remaining = len;
    var pos: usize = start.pos;
    for (s.chunkSlice()[start.chunk..]) |chunk| {
        const n = @min(remaining, chunk.count.raw - pos);
        for (pos..pos + n) |i| chunk.retired[i / 64] |= @as(u64, 1) << @intCast(i % 64);
        remaining -= n;
        if (remaining == 0) return;
        pos = 0;
    }
    unreachable;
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
    var newlines: Newlines = .{ .bytes = slab[0..end], .at = s.used };
    while (newlines.next()) |newline| try s.addLine(slab, newline + 1);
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
    s.line_start = next_start;
    if (c.addLine(next_start)) {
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
    const c = try Chunk.create(s.gpa, slab.ptr, s.line_start);
    c.first_line = s.line_count.raw;
    s.chunks[index] = c;
    s.open = c;
    s.chunk_count.store(index + 1, .release);
    return c;
}

/// Allocates a slab of at least `min_len` bytes and makes it the one being
/// filled.
fn addSlab(s: *Store, min_len: usize) !Slab {
    const slab = try allocateSlab(@max(s.slab_len, min_len));
    errdefer page_allocator.free(slab);
    try s.slabs.append(s.gpa, slab);
    return slab;
}

fn allocateSlab(size: usize) !Slab {
    const len = size + match.pad;
    if (len > std.math.maxInt(u32)) return error.LineTooLong;
    const slab = try page_allocator.alignedAlloc(u8, .fromByteUnits(slab_alignment), len);
    // Where huge pages are given only on request, this is the request.
    if (builtin.os.tag == .linux) {
        _ = std.os.linux.madvise(slab.ptr, slab.len, std.os.linux.MADV.HUGEPAGE);
    }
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
    try s.chunks[0].allocateMasks(testing.allocator);
    s.chunks[0].ensureMasks(4);
    try testing.expectEqual(match.lineMask("gamma"), s.chunks[0].masks.?[3]);
    s.chunks[0].ensureMasks(5);
    try testing.expectEqual(match.lineMask("last"), s.chunks[0].masks.?[4]);
    try testing.expectEqual(0, s.chunks[0].masks.?[5]);
    try testing.expectEqual(0, s.chunks[0].masks.?[63]);
}

test "a chunk keeps at most one block index and drops it if resizing fails" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const gpa = failing.allocator();
    var store: Store = try .init(gpa);
    defer store.deinit();
    const lines: [Chunk.max_lines]u8 = @splat('\n');
    _ = try store.appendFile(&lines);
    const chunk = store.chunks[0];
    const query: match.Query = .{ .literal_text = "abc" };
    const before = failing.allocated_bytes - failing.freed_bytes;
    for ([_]Grams.Size{ .full, .compact, .full }) |size| {
        chunk.reserveBlockIndex(gpa, Chunk.max_lines, size);
        try testing.expect(!chunk.grams_ready);
        const bytes: usize = if (size == .full) 32 << 10 else 16 << 10;
        try testing.expectEqual(before + bytes, failing.allocated_bytes - failing.freed_bytes);
        try testing.expectEqual(0, chunk.selectBlocks(&query).?);
        chunk.reserveBlockIndex(gpa, Chunk.max_lines, size);
        try testing.expect(chunk.grams_ready);
    }
    failing.fail_index = failing.alloc_index;
    chunk.reserveBlockIndex(gpa, Chunk.max_lines, .compact);
    try testing.expectEqual(null, chunk.selectBlocks(&query));
    try testing.expectEqual(before, failing.allocated_bytes - failing.freed_bytes);
}

test "the grep index intersects character masks like a scan of all lines" {
    var s: Store = try .init(testing.allocator);
    defer s.deinit();
    const data: [Chunk.max_lines]u8 = @splat('\n');
    _ = try s.appendFile(&data);
    const chunk = s.chunks[0];
    try chunk.allocateMasks(testing.allocator);
    var random: std.Random.DefaultPrng = .init(91);
    var index: Chunk.Index = .{};
    for (chunk.masks.?) |*mask| mask.* = random.random().int(u64);
    for (0..66) |n| {
        const wanted = if (n < 64) @as(u64, 1) << @intCast(n) else if (n == 64) @as(u64, 0) else @as(u64, 0x8000000000400002);
        const words = index.intersect(chunk, wanted);
        for (chunk.masks.?, 0..) |mask, i| {
            const found = words[i / 64] >> @intCast(i % 64) & 1 != 0;
            try testing.expectEqual(mask & wanted == wanted, found);
        }
    }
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
    try testing.expectEqual(lineAt(0, 8), s.after(lineAt(0, 7)).?);
    try testing.expectEqual(lineAt(1, 0), s.after(lineAt(0, 4095)).?);
    try testing.expectEqual(null, s.after(s.nth(n - 1).?));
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

test "a mapped file gives the same lines as input that is read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var prng: std.Random.DefaultPrng = .init(3);
    const rand = prng.random();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);

    for ([_]bool{ true, false }) |ends_with_newline| {
        // Short lines, empty ones, and a few that run over several pieces.
        text.clearRetainingCapacity();
        for (0..3000) |i| {
            const len = if (i % 500 == 7) 700 else rand.uintLessThan(usize, 40);
            for (0..len) |_| try text.append(testing.allocator, rand.intRangeAtMost(u8, 'a', 'z'));
            try text.append(testing.allocator, '\n');
        }
        if (!ends_with_newline) try text.appendSlice(testing.allocator, "no newline");
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "lines", .data = text.items });

        var read: Store = try .init(testing.allocator);
        defer read.deinit();
        try read.append(text.items);
        try read.finish();

        var mapped: Store = try .init(testing.allocator);
        defer mapped.deinit();
        mapped.piece_len = 256;
        const file = try tmp.dir.openFile(testing.io, "lines", .{});
        defer file.close(testing.io);
        try mapped.readAll(testing.io, file);

        // Each piece starts a chunk, so a mapped file has more of them, and
        // reading to EOF does not allocate an extra slab.
        try testing.expect(mapped.chunkSlice().len > read.chunkSlice().len);
        try testing.expectEqual(1, mapped.slabs.items.len);
        try testing.expectEqual(read.lineCount(), mapped.lineCount());
        for (0..read.lineCount()) |n| {
            try testing.expectEqualStrings(read.line(read.nth(n).?), mapped.line(mapped.nth(n).?));
        }
    }
}

test "mapped input preserves lines spanning many boundaries and the last offset" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]?usize{ null, 0, 62, 63, 64, 65, 4095, 4096 }) |boundary| {
        var bytes: [4097]u8 = @splat('x');
        if (boundary) |at| bytes[at] = '\n';
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "lines", .data = &bytes });
        const file = try tmp.dir.openFile(testing.io, "lines", .{});
        defer file.close(testing.io);
        var mapped: Store = try .init(testing.allocator);
        defer mapped.deinit();
        mapped.piece_len = 64;
        try mapped.readAll(testing.io, file);
        const first = boundary orelse bytes.len;
        try testing.expectEqualStrings(bytes[0..first], mapped.line(mapped.nth(0).?));
        if (first + 1 < bytes.len) {
            try testing.expectEqual(2, mapped.lineCount());
            try testing.expectEqualStrings(bytes[first + 1 ..], mapped.line(mapped.nth(1).?));
        } else try testing.expectEqual(1, mapped.lineCount());
    }
}

test "indexed files span chunks and transfer large buffers to the store" {
    const gpa = testing.allocator;
    var store = try Store.init(gpa);
    defer store.deinit();
    var index: FileIndex = .{};
    defer index.deinit(gpa);
    _ = try store.appendFile("first\n");
    const repeated: [Chunk.max_lines][2]u8 = @splat("r\n".*);
    const rows = std.mem.asBytes(&repeated);
    try testing.expectEqual(Chunk.max_lines, try index.split(gpa, rows, 2));
    try testing.expectEqual(2, index.ends.items.len);
    _ = try index.split(gpa, rows, rows.len);
    _ = try store.appendIndexed(rows, &index);
    var owned = try index.allocate(5);
    owned.appendSliceAssumeCapacity("last\n");
    _ = try index.split(gpa, owned.items, 1);
    const saved = try store.appendIndexed(owned.items, &index);
    try testing.expect(saved.ptr == owned.items.ptr);
    try testing.expect(index.slab == null);
    try testing.expectEqualStrings("first", store.line(store.nth(0).?));
    try testing.expectEqualStrings("r", store.line(store.nth(Chunk.max_lines).?));
    try testing.expectEqualStrings("last", store.line(store.nth(Chunk.max_lines + 1).?));
    try testing.expectEqual(null, store.nth(Chunk.max_lines + 2));
}
