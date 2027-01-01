const Grep = @This();
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Discovery = @import("Discovery.zig");
const Store = @import("Store.zig");
const Summary = @import("Summary.zig");
const Page = @import("Page.zig");
const match = @import("match.zig");
const literal = @import("literal.zig");
const text = @import("text.zig");
const threads = @import("threads.zig");

const os = @import("builtin").os.tag;
const max_readers: usize = if (os == .macos) 12 else 8;
const probe_size = 16 << 10;
const summary_reserve = 512;

pub const Options = struct {
    thread_limit: ?usize = null,
    max_file_size: usize = 1 << 20,
    memory: usize = 256 << 20,
    summaries_only: bool = false,
    oversized: ?*std.atomic.Value(usize) = null,
    any_encoding: bool = false,
    destination: ?Io.File = null,

    pub fn setLimits(options: *Options, max_file_size: ?u32, memory_mib: ?u32) void {
        if (max_file_size) |size| options.max_file_size = size;
        if (memory_mib) |mib| {
            options.memory = @as(usize, mib) << 20;
            options.summaries_only = false;
        }
    }
};

pub const Location = struct {
    path: []const u8,
    line: u64,
};

const Stamp = Discovery.Stamp;

const File = struct {
    path: []const u8,
    stamp: Stamp,
    data: []const u8,
    first: u64,
    count: u64,
    seen: bool = true,
    live: bool = true,
};

const Uncached = struct {
    stamp: Stamp,
    cost: usize,
    summary: ?Summary = null,
    misses: u8 = 0,
    seen: bool = true,
};

const LiteralMisses = struct {
    const Term = struct {
        bytes: [match.max_term_len]u8 = undefined,
        len: usize = 0,
        ignore_case: bool = false,
    };

    const Masks = struct { check: u8 = 0, record: u8 = 0 };
    terms: [8]Term = @splat(.{}),
    next: u3 = 0,

    fn prepare(recent: *LiteralMisses, query: *const match.Query, files: []Uncached) Masks {
        const needle = query.literal_text orelse return .{};
        if (needle.len < 3) return .{};
        var masks: Masks = .{};
        for (&recent.terms, 0..) |*term, i| {
            if (term.len == 0 or term.ignore_case != query.ignore_case) continue;
            if (std.mem.find(u8, needle, term.bytes[0..term.len]) == null) continue;
            const bit = @as(u8, 1) << @intCast(i);
            masks.check |= bit;
            if (needle.len == term.len) masks.record = bit;
        }
        if (masks.record != 0 or needle.len > match.max_term_len) return masks;
        const slot = &recent.terms[recent.next];
        masks.record = @as(u8, 1) << recent.next;
        recent.next +%= 1;
        if (slot.len != 0) {
            for (files) |*file| file.misses &= ~masks.record;
            masks.check &= ~masks.record;
        }
        @memcpy(slot.bytes[0..needle.len], needle);
        slot.len = needle.len;
        slot.ignore_case = query.ignore_case;
        return masks;
    }
};

store: *Store,
io: Io,
options: Options,
print_query: ?*const match.Query = null,
files: std.ArrayList(File) = .empty,
by_path: std.StringHashMapUnmanaged(usize) = .empty,
overflow: std.StringArrayHashMapUnmanaged(Uncached) = .empty,
recent: LiteralMisses = .{},
overflow_changed: bool = false,
used: std.atomic.Value(usize) = .init(0),
reserved: usize = 0,
summarized: std.atomic.Value(usize) = .init(0),
crowded: std.atomic.Value(bool) = .init(false),
garbage: usize = 0,
mutex: Io.Mutex = .init,
progress: ?struct {
    ctx: *anyopaque,
    notify: *const fn (*anyopaque) void,
} = null,
next_update: i96 = 0,
refreshing: bool = false,

pub fn deinit(g: *Grep) void {
    const gpa = g.store.gpa;
    for (g.files.items) |file| gpa.free(file.path);
    for (g.overflow.keys(), g.overflow.values()) |path, *file| {
        g.forget(file);
        gpa.free(path);
    }
    g.files.deinit(gpa);
    g.by_path.deinit(gpa);
    g.overflow.deinit(gpa);
}

pub fn location(g: *Grep, index: Store.LineIndex) Location {
    g.mutex.lockUncancelable(g.io);
    defer g.mutex.unlock(g.io);
    return g.loadedLocation(index);
}

pub fn loadedLocation(g: *const Grep, index: Store.LineIndex) Location {
    const ordinal = g.store.chunks[index.chunk].first_line + index.pos;
    var start: usize = 0;
    var end = g.files.items.len;
    while (start + 1 < end) {
        const mid = start + (end - start) / 2;
        if (g.files.items[mid].first <= ordinal) start = mid else end = mid;
    }
    const file = g.files.items[start];
    return .{ .path = file.path, .line = ordinal - file.first + 1 };
}

fn room(g: *const Grep) usize {
    if (g.options.summaries_only) return 0;
    return g.options.memory - g.reserved -| g.used.load(.monotonic);
}

pub fn readPageFile(g: *Grep, entry: Page.Matches.File, range: Page.Matches.Range, buffer: *std.ArrayList(u8)) !?[]const u8 {
    if (entry.cached) return g.files.items[g.by_path.get(entry.path) orelse return null].data;
    const Reader = Readers(*Grep);
    const file = Reader.open(Io.Dir.cwd(), entry.path) catch return null;
    defer file.close(g.io);
    const stat = file.stat(g.io) catch return null;
    if (stat.kind != .file or !std.meta.eql(entry.stamp, Stamp.from(stat))) return null;
    const end = range.end orelse stat.size;
    if (end > stat.size or range.start > end) return null;
    const len = end - range.start;
    try buffer.ensureTotalCapacity(g.store.gpa, len + 1);
    buffer.items.len = len;
    Reader.readExact(g.io, file, buffer.items, range.start) catch return null;
    const info = text.inspect(buffer.items, false) orelse return null;
    return text.normalize(buffer, info.cr);
}

fn forget(g: *Grep, file: *Uncached) void {
    const summary = file.summary orelse return;
    _ = g.summarized.fetchSub(@sizeOf(u64) * summary.bits.len, .monotonic);
    g.store.gpa.free(summary.bits);
    file.summary = null;
    file.misses = 0;
}

fn summarize(g: *Grep, scratch: *Summary.Scratch, stamp: Stamp, data: ?[]const u8) !?Summary {
    const settled = Io.Timestamp.now(g.io, .real).nanoseconds - std.time.ns_per_s;
    if (stamp.modified > settled or stamp.changed > settled) return null;
    const bytes = data orelse return .{ .bits = &.{} };
    if (g.crowded.load(.monotonic)) return null;
    const limit = @min(g.reserved, g.options.memory -| g.used.load(.monotonic));
    const available = limit -| g.summarized.load(.monotonic);
    const detailed = g.reserved < g.options.memory / 2 and available >= Summary.max_size;
    const bits = Summary.collect(scratch, bytes, if (detailed) .detailed else .compact).bits;
    const size = @sizeOf(u64) * bits.len;
    if (g.summarized.fetchAdd(size, .monotonic) + size > limit) {
        _ = g.summarized.fetchSub(size, .monotonic);
        g.crowded.store(true, .monotonic);
        return null;
    }
    errdefer _ = g.summarized.fetchSub(size, .monotonic);
    return .{ .bits = try g.store.gpa.dupe(u64, bits) };
}

fn attach(g: *Grep, file: *Uncached, stamp: Stamp, summary: Summary) void {
    g.forget(file);
    if (!std.meta.eql(file.stamp, stamp)) file.cost = @intCast(stamp.size);
    file.stamp = stamp;
    file.summary = summary;
}

fn ruledOut(g: *const Grep, path: []const u8, file: *const Uncached, query: *const match.Query, checked: bool, misses: u8) bool {
    const summary = file.summary orelse return false;
    if (file.misses & misses == 0 and !summary.rulesOut(query)) return false;
    if (checked) return true;
    const stat = Io.Dir.cwd().statFile(g.io, path, .{ .follow_symlinks = false }) catch return false;
    return std.meta.eql(file.stamp, Stamp.from(stat));
}

fn keep(g: *Grep, path: []const u8, stamp: Stamp) bool {
    g.mutex.lockUncancelable(g.io);
    defer g.mutex.unlock(g.io);
    if (g.overflow.getPtr(path)) |file| {
        if (file.cost <= g.room() or !std.meta.eql(file.stamp, stamp)) return false;
        file.seen = true;
        return true;
    }
    const i = g.by_path.get(path) orelse return false;
    const file = &g.files.items[i];
    if (!std.meta.eql(file.stamp, stamp)) {
        g.retire(file);
        return false;
    }
    file.seen = true;
    return true;
}

const bytes_per_line = @sizeOf(u32) + 2 * @sizeOf(u64);

fn cacheCost(data: []const u8, count: u64) usize {
    const structures = std.math.divCeil(usize, count * @sizeOf(Store.Grams.Structures), Store.Chunk.max_lines) catch unreachable;
    return data.len + bytes_per_line * count + structures;
}

fn retire(g: *Grep, file: *File) void {
    file.live = false;
    _ = g.by_path.remove(file.path);
    g.store.retire(file.first, file.count);
    const cost = cacheCost(file.data, file.count);
    g.used.store(g.used.raw - cost, .monotonic);
    g.garbage += cost;
}

fn deferFile(g: *Grep, path: []const u8, stamp: Stamp, cost: usize) !void {
    g.overflow_changed = true;
    const uncached: Uncached = .{ .stamp = stamp, .cost = cost };
    if (g.overflow.getPtr(path)) |file| {
        g.forget(file);
        file.* = uncached;
        return;
    }
    const name = try g.store.gpa.dupe(u8, path);
    errdefer g.store.gpa.free(name);
    try g.overflow.put(g.store.gpa, name, uncached);
}

fn deferRead(g: *Grep, path: []const u8, stamp: Stamp) !bool {
    if (stamp.size <= g.room()) return false;
    g.mutex.lockUncancelable(g.io);
    defer g.mutex.unlock(g.io);
    try g.deferFile(path, stamp, @intCast(stamp.size));
    return true;
}

const CacheSource = union(enum) {
    indexed: ?*Store.FileIndex,
    slab: struct { index: *Store.FileIndex, parts: ?[]const []const u32 },
};

fn consume(g: *Grep, path: []const u8, stamp: Stamp, data: []const u8, index: *Store.FileIndex) !bool {
    const limit = (g.options.memory -| data.len) / bytes_per_line;
    const count = try index.split(g.store.gpa, data, limit);
    return g.consumeSource(path, stamp, data, count, .{ .indexed = index });
}

fn consumeSlab(g: *Grep, path: []const u8, stamp: Stamp, index: *Store.FileIndex, len: usize, count: u64, parts: ?[]const []const u32) !bool {
    return g.consumeSource(path, stamp, index.slab.?[0..len], count, .{ .slab = .{ .index = index, .parts = parts } });
}

fn consumeSource(g: *Grep, path: []const u8, stamp: Stamp, data: []const u8, count: u64, source: CacheSource) !bool {
    var announce = false;
    defer if (announce) g.progress.?.notify(g.progress.?.ctx);
    g.mutex.lockUncancelable(g.io);
    defer g.mutex.unlock(g.io);
    const cost = cacheCost(data, count);
    if (cost > g.room()) {
        try g.deferFile(path, stamp, cost);
        return false;
    }
    try g.addSource(path, stamp, data, count, source);
    if (g.progress != null) {
        const now = Io.Timestamp.now(g.io, .awake).nanoseconds;
        if (now >= g.next_update) {
            g.next_update = now + 8 * std.time.ns_per_ms;
            announce = true;
        }
    }
    return true;
}

fn add(g: *Grep, path: []const u8, stamp: Stamp, data: []const u8, count: u64, index: ?*Store.FileIndex) !void {
    return g.addSource(path, stamp, data, count, .{ .indexed = index });
}

fn addSource(g: *Grep, path: []const u8, stamp: Stamp, data: []const u8, count: u64, source: CacheSource) !void {
    const gpa = g.store.gpa;
    const name = try gpa.dupe(u8, path);
    errdefer gpa.free(name);
    try g.files.ensureUnusedCapacity(gpa, 1);
    try g.by_path.ensureUnusedCapacity(gpa, 1);
    const first = g.store.lineCount();
    const stored = switch (source) {
        .indexed => |index| try g.store.appendIndexed(data, index),
        .slab => |slab| if (slab.parts) |parts|
            try g.store.appendSlabParts(slab.index, data.len, parts)
        else
            try g.store.appendSlab(g.io, slab.index, data.len),
    };
    g.by_path.putAssumeCapacity(name, g.files.items.len);
    g.files.appendAssumeCapacity(.{ .path = name, .stamp = stamp, .data = stored, .first = first, .count = count });
    g.used.store(g.used.raw + cacheCost(data, count), .monotonic);
}

pub fn load(g: *Grep, source: Source) !void {
    try scan(g.store.gpa, g.io, source, g.options, g, null);
}

pub fn refresh(g: *Grep, source: Source) !bool {
    return g.refreshWithStamps(source, &.{});
}

pub fn refreshWithStamps(g: *Grep, source: Source, stamps: []const ?Stamp) !bool {
    const gpa = g.store.gpa;
    const before = g.files.items.len;
    const garbage = g.garbage;
    g.overflow_changed = false;
    g.crowded.store(false, .monotonic);
    for (g.overflow.values()) |*file| file.seen = false;
    for (g.files.items) |*file| file.seen = false;
    g.refreshing = true;
    defer g.refreshing = false;
    try scanWithStamps(gpa, g.io, source, g.options, g, null, stamps);
    var changed = g.overflow_changed or before != g.files.items.len or garbage != g.garbage;
    var remaining = g.overflow.count();
    while (remaining > 0) {
        remaining -= 1;
        if (g.overflow.values()[remaining].seen) continue;
        const path = g.overflow.keys()[remaining];
        g.forget(&g.overflow.values()[remaining]);
        g.overflow.swapRemoveAt(remaining);
        gpa.free(path);
        changed = true;
    }
    for (g.files.items[0..before]) |*file| {
        if (!file.live or file.seen) continue;
        g.retire(file);
        changed = true;
    }
    if (g.garbage != 0 and (g.garbage > g.used.raw / 4 or g.garbage > g.room() or g.overflow.count() != 0)) {
        var store: Store = try .init(gpa);
        store.thread_limit = g.store.thread_limit;
        errdefer store.deinit();
        var fresh: Grep = .{ .store = &store, .io = g.io, .options = g.options };
        errdefer fresh.deinit();
        for (g.files.items) |file| {
            if (file.live) try fresh.add(file.path, file.stamp, file.data, file.count, null);
        }
        fresh.overflow = g.overflow;
        fresh.recent = g.recent;
        fresh.reserved = g.reserved;
        fresh.summarized = g.summarized;
        g.overflow = .empty;
        const dest = g.store;
        g.deinit();
        dest.deinit();
        dest.* = store;
        fresh.store = dest;
        g.* = fresh;
    }
    return changed;
}

const Destination = struct {
    file: Io.File,
    inode: Io.File.INode,

    fn init(io: Io, destination: ?Io.File) ?Destination {
        const file = destination orelse return null;
        const stat = file.stat(io) catch return null;
        return .{ .file = file, .inode = stat.inode };
    }

    fn matches(d: Destination, io: Io, file: Io.File, inode: Io.File.INode) bool {
        if (d.inode != inode) return false;
        var paths: [2][Io.Dir.max_path_bytes]u8 = undefined;
        const expected = d.file.realPath(io, &paths[0]) catch return false;
        const actual = file.realPath(io, &paths[1]) catch return false;
        return std.mem.eql(u8, paths[0][0..expected], paths[1][0..actual]);
    }
};

pub const Source = union(enum) {
    tree: Discovery,
    snapshot: []const *Store.Chunk,
    uncached: *Grep,
};

fn scoreFiles(g: *Grep, page: *Page, next: *std.atomic.Value(usize)) anyerror!void {
    const state = try page.gpa.create(Page.State);
    defer page.gpa.destroy(state);
    state.* = .{ .cached = true };
    while (!page.canceled.load(.monotonic)) {
        const i = next.fetchAdd(1, .monotonic);
        if (i >= g.files.items.len) return;
        const file = g.files.items[i];
        if (!file.live) continue;
        state.stamp = file.stamp;
        try page.scoreFile(state, file.path, file.data);
    }
}

pub fn scoreCached(g: *Grep, page: *Page) !void {
    if (g.files.items.len == 0) return;
    var next: std.atomic.Value(usize) = .init(0);
    var tasks: [max_readers - 1]Io.Future(anyerror!void) = undefined;
    const workers = threads.count(g.options.thread_limit, @min(max_readers, g.files.items.len));
    var started: usize = 0;
    while (started < workers - 1) : (started += 1)
        tasks[started] = g.io.concurrent(scoreFiles, .{ g, page, &next }) catch break;
    var result = g.scoreFiles(page, &next);
    for (tasks[0..started]) |*task| task.await(g.io) catch |err| {
        result = err;
    };
    return result;
}

pub fn scan(gpa: Allocator, io: Io, source: Source, options: Options, sink: anytype, canceled: ?*const std.atomic.Value(bool)) !void {
    return scanWithStamps(gpa, io, source, options, sink, canceled, &.{});
}

fn scanWithStamps(gpa: Allocator, io: Io, source: Source, options: Options, sink: anytype, canceled: ?*const std.atomic.Value(bool), stamps: []const ?Stamp) !void {
    const max_size = options.max_file_size;
    const Pool = Readers(@TypeOf(sink));
    var pool: Pool = .{
        .gpa = gpa,
        .io = io,
        .sink = sink,
        .cache = if (@TypeOf(sink) == *Grep) sink else if (Pool.scoring) sink.cache else null,
        .max_size = max_size,
        .oversized = options.oversized,
        .any_encoding = options.any_encoding,
        .destination = Destination.init(io, options.destination),
        .source = source,
        .stamps = stamps,
        .canceled = canceled,
    };
    const reader_limit = if (os == .linux and Pool.filtering and source == .tree) 12 else max_readers;
    const count = threads.count(options.thread_limit, reader_limit);
    if (source == .tree) {
        var tree = source.tree;
        const prefiltered = if (Pool.filtering)
            sink.query.hasLiteralFilter()
        else
            @TypeOf(sink) == *Grep and sink.print_query != null;
        const initial_limit = if (os == .macos and prefiltered and options.thread_limit == null) 6 else max_readers;
        tree.max_threads = @min(count, initial_limit);
        tree.spare_threads = count - tree.max_threads;
        if (os == .macos and max_size <= 64 << 10 and options.oversized == null) tree.max_file_size = max_size;
        defer {
            for (pool.large.items) |path| gpa.free(path);
            pool.large.deinit(gpa);
        }
        try tree.walk(gpa, io, &pool);
        return pool.splitLargeFiles();
    }
    const workers = switch (source) {
        .tree => unreachable,
        .snapshot => |chunks| if (chunks.len == 0) 0 else @min(count, chunks[0].count.load(.acquire)),
        .uncached => |g| @min(count, g.overflow.count()),
    };
    if (workers == 0) return;
    if (Pool.tracks_misses) {
        const owner = if (source == .uncached) source.uncached else pool.cache;
        if (owner) |grep| pool.misses = grep.recent.prepare(sink.query, grep.overflow.values());
    }
    if (pool.cache) |cache| {
        var files: usize = 0;
        for (source.snapshot) |chunk| files += chunk.count.load(.acquire);
        if (stamps.len != files) pool.stamps = &.{};
        cache.reserved = if (options.summaries_only) options.memory else @max(cache.reserved, @min(options.memory / 2, files * summary_reserve + Summary.max_size));
    }
    pool.unstarted = .init(workers - 1);
    pool.run();
    try pool.group.await(io);
    if (pool.failure) |err| return err;
}

fn Readers(comptime Sink: type) type {
    return struct {
        const Pool = @This();
        const Consumer = @typeInfo(Sink).pointer.child;
        const scoring = @hasDecl(Consumer, "scoreFile");
        const filtering = Consumer != Grep and !scoring;
        const State = if (scoring or filtering) Consumer.State else void;
        const tracks_misses = scoring and @hasField(State, "missed_literal");
        const split_size = 16 << 20;
        const piecewise_size = if (filtering and Consumer.buffered) 1 << 20 else split_size;

        gpa: Allocator,
        io: Io,
        sink: Sink,
        cache: ?*Grep,
        max_size: usize,
        oversized: ?*std.atomic.Value(usize),
        any_encoding: bool,
        destination: ?Destination,
        source: Source,
        stamps: []const ?Stamp,
        misses: LiteralMisses.Masks = .{},
        next: std.atomic.Value(usize) = .init(0),
        unstarted: std.atomic.Value(usize) = .init(0),
        group: Io.Group = .init,
        canceled: ?*const std.atomic.Value(bool),
        mutex: Io.Mutex = .init,
        failure: ?anyerror = null,
        large: std.ArrayList([]const u8) = .empty,

        pub const Worker = struct {
            buffer: std.ArrayList(u8) = .empty,
            state: State,
            index: Store.FileIndex,
            scratch: if (scoring) Summary.Scratch else void,
            uncached: ?*Uncached,
            files_for_expansion: usize,
            rejected: usize,

            fn create(pool: *Pool) !*Worker {
                const worker = try pool.gpa.create(Worker);
                worker.buffer = .empty;
                worker.index = .{};
                worker.files_for_expansion = 0;
                worker.rejected = 0;
                worker.uncached = null;
                if (filtering) worker.state.init(pool.gpa, pool.sink.query) else worker.state = if (scoring) .{} else {};
                return worker;
            }

            pub fn wantsMoreWorkers(worker: *const Worker) bool {
                if (os == .linux) return worker.files_for_expansion >= 1024;
                return worker.files_for_expansion >= 4;
            }

            pub fn destroy(worker: *Worker, gpa: Allocator) void {
                if (filtering) worker.state.output.deinit();
                worker.index.deinit(gpa);
                worker.buffer.deinit(gpa);
                gpa.destroy(worker);
            }

            fn readRange(worker: *Worker, pool: *Pool, file: Io.File, start: usize, end: usize) ![]u8 {
                try worker.buffer.ensureTotalCapacity(pool.gpa, end - start + 1);
                worker.buffer.items.len = end - start;
                const data = worker.buffer.items;
                try readExact(pool.io, file, data, start);
                return data;
            }
        };

        const Pieces = struct {
            const size = threads.piece_size;
            const stream_size = if (os == .macos) threads.large_piece_size else size;
            const Hit = struct {
                number: usize,
                span: match.Regex.Match,
                line: []const u8,
            };
            const Piece = struct {
                end: usize = 0,
                lines: usize = 0,
                saved: ?[]Hit = null,
                cr: bool = false,
                prepared: Io.Event = .unset,
                done: Io.Event = .unset,
            };

            pool: *Pool,
            file: Io.File,
            path: []const u8,
            len: usize,
            stamp: Stamp,
            allowance: usize,
            streaming: bool,
            tail: std.ArrayList(u8) = .empty,
            lines: usize = 0,
            items: []Piece,
            next: std.atomic.Value(usize) = .init(0),
            stopped: std.atomic.Value(bool) = .init(false),
            indexing: std.atomic.Value(usize) = .init(1),
            ready: Io.Event = .unset,
            unread: std.atomic.Value(bool) = .init(false),
            failure: ?anyerror = null,

            fn search(pool: *Pool, worker: *Worker, file: Io.File, path: []const u8, stamp: Stamp, plan: threads.FilePlan, head: []const u8) !void {
                const len = stamp.size;
                const streaming = head.len != 0;
                const bytes: usize = if (streaming) stream_size else size;
                const count = (len - head.len + bytes - 1) / bytes;
                var single: [1]Piece = undefined;
                const items = if (count == 1) &single else try pool.gpa.alloc(Piece, count);
                defer if (count != 1) pool.gpa.free(items);
                @memset(items, .{});
                var p: Pieces = .{
                    .pool = pool,
                    .file = file,
                    .path = path,
                    .len = len,
                    .stamp = stamp,
                    .allowance = if (plan.collect) @min(8192, (8 << 20) / items.len) else 0,
                    .streaming = streaming,
                    .items = items,
                };
                defer p.tail.deinit(pool.gpa);
                defer if (p.allowance != 0) for (p.items) |piece| {
                    if (piece.saved) |hits| {
                        for (hits) |hit| pool.gpa.free(hit.line);
                        pool.gpa.free(hits);
                    }
                };
                worker.state.keep_lock = streaming and plan.workers == 1 and pool.source.tree.dir != null;
                defer {
                    worker.state.keep_lock = false;
                    pool.sink.unlock(&worker.state);
                }
                if (streaming) {
                    const end = literal.afterLastNewline(head);
                    try p.tail.appendSlice(pool.gpa, head[end..]);
                    if (end != 0) {
                        worker.buffer.items.len = end;
                        p.lines = std.mem.countScalar(u8, head, '\n');
                        try pool.sink.consume(&worker.state, path, &worker.buffer, .{ .validated = null }, 0, true);
                    }
                }
                var group: Io.Group = .init;
                for (1..plan.workers) |_| {
                    if (!streaming) _ = p.indexing.fetchAdd(1, .monotonic);
                    group.concurrent(pool.io, work, .{ &p, null }) catch {
                        if (!streaming) _ = p.indexing.fetchSub(1, .monotonic);
                        break;
                    };
                }
                p.work(worker);
                try group.await(pool.io);
                if (worker.state.keep_lock) {
                    worker.state.keep_lock = false;
                    try pool.sink.flush(&worker.state);
                }
                const err = p.failure orelse {
                    if (streaming and pool.source.tree.dir == null and !p.stopped.load(.monotonic)) try p.checkStamp();
                    return;
                };
                if (pool.source.tree.dir == null or !p.unread.load(.monotonic)) return err;
                return if (err == error.FileChanged) pool.readWhole(worker, file, path, len) else pool.readFailed(err);
            }

            fn fail(p: *Pieces, err: anyerror) void {
                p.pool.mutex.lockUncancelable(p.pool.io);
                defer p.pool.mutex.unlock(p.pool.io);
                p.failure = err;
            }

            fn readRange(p: *Pieces, worker: *Worker, start: usize, end: usize) ![]u8 {
                errdefer p.unread.store(true, .monotonic);
                return worker.readRange(p.pool, p.file, start, end);
            }

            fn work(p: *Pieces, existing: ?*Worker) void {
                const worker = existing orelse Worker.create(p.pool) catch {
                    if (!p.streaming) p.finishIndex();
                    return;
                };
                defer if (existing == null) worker.destroy(p.pool.gpa);
                if (p.streaming) return p.process(worker, filter);
                p.process(worker, index);
                p.finishIndex();
                p.ready.waitUncancelable(p.pool.io);
                if (p.stopped.load(.monotonic)) return;
                p.process(worker, filter);
            }

            fn process(p: *Pieces, worker: *Worker, comptime visit: anytype) void {
                while (!p.stopped.load(.monotonic)) {
                    if (p.pool.stopped()) {
                        p.stopped.store(true, .monotonic);
                        return;
                    }
                    const i = p.next.fetchAdd(1, .monotonic);
                    if (i >= p.items.len) return;
                    visit(p, worker, i) catch |err| {
                        p.stopped.store(true, .monotonic);
                        return p.fail(err);
                    };
                }
            }

            fn finishIndex(p: *Pieces) void {
                if (p.indexing.fetchSub(1, .acq_rel) != 1) return;
                defer p.ready.set(p.pool.io);
                if (p.stopped.load(.monotonic)) return;
                p.checkStamp() catch |err| {
                    p.unread.store(true, .monotonic);
                    p.stopped.store(true, .monotonic);
                    return p.fail(err);
                };
                var lines: usize = 0;
                var used: usize = 0;
                for (p.items) |piece| {
                    if (piece.end == 0) continue;
                    p.items[used] = .{ .end = piece.end, .lines = lines, .saved = piece.saved };
                    lines += piece.lines;
                    used += 1;
                }
                p.items.len = used;
                p.next.store(0, .monotonic);
            }

            fn checkStamp(p: *const Pieces) !void {
                const stat = try p.file.stat(p.pool.io);
                if (std.meta.eql(p.stamp, Stamp.from(stat))) return;
                if (p.streaming) {
                    if (p.pool.destination) |d| if (d.matches(p.pool.io, p.file, stat.inode)) return;
                }
                return error.FileChanged;
            }

            fn index(p: *Pieces, worker: *Worker, i: usize) !void {
                const start = i * size;
                const len = @min(size, p.len - start);
                const lookback = if (p.allowance > 0) @min(start, 512) else 0;
                const input = try p.readRange(worker, start - lookback, @min(start + len + 3, p.len));
                const bytes = input[lookback..];
                const info = p.pool.inspectPiece(bytes, len, i == 0) orelse {
                    p.stopped.store(true, .monotonic);
                    return;
                };
                const end = if (start + len == p.len) len else literal.afterLastNewline(bytes[0..len]);
                if (end == 0) return;
                const piece = &p.items[i];
                piece.end = start + end;
                piece.lines = info.lines;
                if (p.allowance == 0) return;
                const head = literal.afterLastNewline(input[0..lookback]);
                if (start != 0 and head == 0) return;
                var buffer = std.ArrayList(u8).initBuffer(input.ptr[head..worker.buffer.capacity]);
                buffer.items.len = lookback + end - head;
                const cr = info.cr or std.mem.findScalar(u8, input[head..lookback], '\r') != null;
                piece.saved = try p.collect(&worker.state, &buffer, cr);
            }

            fn prepare(p: *Pieces, worker: *Worker, i: usize) !?std.ArrayList(u8) {
                const piece = &p.items[i];
                defer piece.prepared.set(p.pool.io);
                errdefer p.stopped.store(true, .monotonic);
                const start = probe_size + i * stream_size;
                const len = @min(stream_size, p.len - start);
                const pad = 512;
                const gpa = p.pool.gpa;
                const buffer = &worker.buffer;
                try buffer.ensureTotalCapacity(gpa, pad + len + 1);
                buffer.items.len = pad + len;
                const bytes = buffer.items[pad..];
                readExact(p.pool.io, p.file, bytes, start) catch |err| {
                    p.unread.store(true, .monotonic);
                    return err;
                };
                const last = start + len == p.len;
                const info = if (last) text.inspectBytes(bytes, false) else text.inspectBytes(bytes, true);
                const valid = if (info == null) bytes[0..std.mem.findScalar(u8, bytes, 0).?] else bytes;
                const end = if (info != null and last) len else literal.afterLastNewline(valid);
                if (i != 0) p.items[i - 1].prepared.waitUncancelable(p.pool.io);
                if (p.stopped.load(.monotonic)) return null;
                if (info == null) p.stopped.store(true, .monotonic);
                if (end == 0) {
                    if (info != null) try p.tail.appendSlice(gpa, bytes);
                    return null;
                }
                piece.lines = p.lines;
                if (info) |part| p.lines += part.lines;
                piece.cr = info == null or info.?.cr or std.mem.findScalar(u8, p.tail.items, '\r') != null;
                const remaining = if (info != null) bytes[end..] else &.{};
                const prefix = p.tail.items.len;
                if (prefix > pad) {
                    try p.tail.ensureUnusedCapacity(gpa, end + 1);
                    p.tail.appendSliceAssumeCapacity(bytes[0..end]);
                    std.mem.swap(std.ArrayList(u8), buffer, &p.tail);
                    @memmove(p.tail.items[0..remaining.len], remaining);
                    p.tail.items.len = remaining.len;
                    return buffer.*;
                }
                var lines = std.ArrayList(u8).initBuffer(buffer.allocatedSlice()[pad - prefix ..]);
                lines.appendSliceAssumeCapacity(p.tail.items);
                lines.items.len += end;
                p.tail.clearRetainingCapacity();
                try p.tail.appendSlice(gpa, remaining);
                return lines;
            }

            fn collect(p: *Pieces, state: *State, buffer: *std.ArrayList(u8), cr: bool) !?[]Hit {
                const sink = p.pool.sink;
                const raw_len = buffer.items.len;
                var lines = state.candidates(sink.query, text.normalize(buffer, false));
                const trim_cr_until = if (cr and lines.matcher == null) raw_len else 0;
                if (cr and lines.matcher != null) {
                    buffer.items.len = raw_len;
                    lines = state.candidates(sink.query, text.normalize(buffer, true));
                }
                var hits: [16]Hit = undefined;
                var n: usize = 0;
                var left = p.allowance;
                while (lines.nextNumbered()) |raw| {
                    const line = if (lines.end <= trim_cr_until) std.mem.cutSuffix(u8, raw, "\r") orelse raw else raw;
                    if (n == hits.len or @sizeOf(Hit) + line.len > left) return null;
                    const exact = lines.exactSpan();
                    const span = if (exact != null and exact.?.end <= line.len)
                        exact.?
                    else
                        state.find(sink.query, line, sink.full_span) orelse continue;
                    hits[n] = .{ .number = lines.number, .span = span, .line = line };
                    n += 1;
                    left -= @sizeOf(Hit) + line.len;
                }
                const gpa = p.pool.gpa;
                const saved = try gpa.alloc(Hit, n);
                errdefer gpa.free(saved);
                var copied: usize = 0;
                errdefer for (saved[0..copied]) |hit| gpa.free(hit.line);
                for (saved, hits[0..n]) |*dest, src| {
                    dest.* = src;
                    dest.line = try gpa.dupe(u8, src.line);
                    copied += 1;
                }
                return saved;
            }

            fn continuations(bytes: []const u8) usize {
                for (bytes, 0..) |c, i| if (c & 0xc0 != 0x80) return i;
                return bytes.len;
            }

            fn filter(p: *Pieces, worker: *Worker, i: usize) !void {
                const piece = &p.items[i];
                const prev = if (i == 0) null else &p.items[i - 1];
                worker.state.previous = if (prev) |before| &before.done else null;
                defer {
                    worker.state.waitTurn(p.pool.io);
                    piece.done.set(p.pool.io);
                }
                if (p.streaming) {
                    var lines = try p.prepare(worker, i) orelse return;
                    try p.pool.sink.flushOverdue();
                    return p.pool.sink.consume(&worker.state, p.path, &lines, .{ .validated = piece.cr }, piece.lines, true);
                }
                try p.pool.sink.flushOverdue();
                if (piece.saved) |hits| {
                    const sink = p.pool.sink;
                    defer sink.unlock(&worker.state);
                    for (hits) |hit| try sink.write(&worker.state, p.path, piece.lines + hit.number, hit.line, hit.span);
                    return sink.flush(&worker.state);
                }
                _ = try p.readRange(worker, if (prev) |before| before.end else 0, piece.end);
                try p.pool.sink.consume(&worker.state, p.path, &worker.buffer, .{ .validated = null }, piece.lines, p.pool.any_encoding);
            }
        };

        const ParallelLoad = struct {
            const chunk_size = 1 << 20;
            const Seam = struct {
                first: usize = 0,
                last: usize = 0,
                lines: u64 = 0,
                ends: []u32 = &.{},
            };

            const Result = struct {
                cr: bool,
                lines: u64,
                parts: ?[][]u32,

                fn deinit(r: *Result, gpa: Allocator) void {
                    if (r.parts) |parts| {
                        for (parts) |p| gpa.free(p);
                        gpa.free(parts);
                    }
                }
            };

            pool: *Pool,
            buf: []u8,
            seams: []Seam,
            collect_ends: bool,
            queue: Io.Queue(usize),
            invalid: std.atomic.Value(bool) = .init(false),
            has_cr: std.atomic.Value(bool) = .init(false),

            fn work(job: *ParallelLoad) void {
                while (job.queue.getOneUncancelable(job.pool.io)) |i| {
                    if (job.invalid.load(.monotonic) or job.pool.stopped()) continue;
                    const start = i * chunk_size;
                    const end = @min(job.buf.len, start + chunk_size);
                    const piece = job.buf[start..end];
                    const first = if (i == 0) 0 else Pieces.continuations(piece);
                    var last = piece.len;
                    if (end < job.buf.len and last > first and piece[last - 1] >= 0x80) {
                        var back: usize = 0;
                        while (last > first and back < 3 and piece[last - 1] & 0xc0 == 0x80) {
                            last -= 1;
                            back += 1;
                        }
                        if (last > first and piece[last - 1] >= 0xc0) last -= 1;
                    }
                    const valid = if (first > 3) null else text.inspect(piece[first..last], true);
                    const info = valid orelse job.pool.inspectBytes(piece, true) orelse {
                        job.invalid.store(true, .monotonic);
                        continue;
                    };
                    if (info.cr) job.has_cr.store(true, .monotonic);
                    var ends: []u32 = &.{};
                    const extra: usize = @intFromBool(end == job.buf.len and piece[piece.len - 1] != '\n');
                    const end_count = info.lines + extra;
                    if (job.collect_ends and !job.has_cr.load(.monotonic) and end_count != 0) {
                        ends = job.pool.gpa.alloc(u32, end_count) catch |err| {
                            job.invalid.store(true, .monotonic);
                            job.pool.fail(err);
                            continue;
                        };
                        var newlines: Store.Newlines = .{ .bytes = piece, .at = 0 };
                        var k: usize = 0;
                        while (newlines.next()) |nl| {
                            ends[k] = @intCast(start + nl + 1);
                            k += 1;
                        }
                        if (extra != 0) ends[k] = @intCast(end + 1);
                    }
                    job.seams[i] = .{ .first = start + first, .last = start + last, .lines = info.lines, .ends = ends };
                } else |_| {}
            }

            fn run(pool: *Pool, file: Io.File, buf: []u8, workers: usize, collect_ends: bool, fuzzy: ?*const match.Query) !?Result {
                const loaded = if (fuzzy) |query| blk: {
                    const prefix = buf[0..chunk_size];
                    try readExact(pool.io, file, prefix, 0);
                    if (query.hasFuzzyMatch(prefix)) break :blk prefix.len;
                    if (pool.stopped()) return null;
                    try readExact(pool.io, file, buf[prefix.len..], prefix.len);
                    if (!query.hasFuzzyMatch(buf[literal.afterLastNewline(prefix)..])) return null;
                    break :blk buf.len;
                } else 0;
                const count = (buf.len + chunk_size - 1) / chunk_size;
                const seams = try pool.gpa.alloc(Seam, count);
                defer pool.gpa.free(seams);
                @memset(seams, .{});
                var kept = false;
                defer if (!kept) {
                    for (seams) |seam| pool.gpa.free(seam.ends);
                };
                const qbuf = try pool.gpa.alloc(usize, count);
                defer pool.gpa.free(qbuf);
                var job: ParallelLoad = .{
                    .pool = pool,
                    .buf = buf,
                    .seams = seams,
                    .collect_ends = collect_ends,
                    .queue = .init(qbuf),
                };
                var group: Io.Group = .init;
                for (1..workers) |_| group.concurrent(pool.io, work, .{&job}) catch break;
                for (0..count) |i| {
                    if (job.invalid.load(.monotonic) or pool.stopped()) break;
                    const start = i * chunk_size;
                    if (start >= loaded) {
                        const end = @min(buf.len, start + chunk_size);
                        readExact(pool.io, file, buf[start..end], start) catch |err| {
                            job.invalid.store(true, .monotonic);
                            pool.fail(err);
                            break;
                        };
                    }
                    job.queue.putOneUncancelable(pool.io, i) catch break;
                }
                job.queue.close(pool.io);
                job.work();
                try group.await(pool.io);
                if (pool.failure) |err| return err;
                if (job.invalid.load(.monotonic) or pool.stopped()) return null;
                var lines: u64 = seams[0].lines;
                for (1..count) |i| {
                    const seam = buf[seams[i - 1].last..seams[i].first];
                    if (!pool.any_encoding and !std.unicode.utf8ValidateSlice(seam)) return null;
                    lines += seams[i].lines;
                }
                const cr = job.has_cr.load(.monotonic);
                var parts: ?[][]u32 = null;
                if (collect_ends and !cr) {
                    const slice = try pool.gpa.alloc([]u32, count);
                    for (slice, seams) |*dst, seam| dst.* = seam.ends;
                    parts = slice;
                    kept = true;
                }
                return .{ .cr = cr, .lines = lines, .parts = parts };
            }
        };

        const ParallelPage = struct {
            const size = threads.piece_size;
            const Hit = struct {
                rel_line: u64,
                text: []const u8,
                span: ?match.Regex.Match,
            };
            const Piece = struct {
                end: usize = 0,
                lines: u64 = 0,
                matched: u64 = 0,
                reread: bool = false,
                hits: []Hit = &.{},
            };

            pool: *Pool,
            file: Io.File,
            path: []const u8,
            len: usize,
            items: []Piece,
            next: std.atomic.Value(usize) = .init(0),
            invalid: std.atomic.Value(bool) = .init(false),
            stop_search: std.atomic.Value(usize) = .init(std.math.maxInt(usize)),

            fn work(p: *ParallelPage, existing: ?*Worker) void {
                const worker = existing orelse Worker.create(p.pool) catch |err| {
                    p.invalid.store(true, .monotonic);
                    return p.pool.fail(err);
                };
                defer if (existing == null) worker.destroy(p.pool.gpa);
                const sink = p.pool.sink;
                const state = &worker.state;
                if (!state.ready) {
                    _ = sink.query.regexMatcher(&state.regex);
                    state.ready = true;
                }
                const regex = if (sink.query.regex != null) &state.regex else null;
                while (!p.invalid.load(.monotonic) and !p.pool.stopped()) {
                    const i = p.next.fetchAdd(1, .monotonic);
                    if (i >= p.items.len) return;
                    p.scanPiece(worker, regex, i) catch |err| {
                        p.invalid.store(true, .monotonic);
                        return p.pool.fail(err);
                    };
                }
            }

            fn scanPiece(p: *ParallelPage, worker: *Worker, regex: ?*match.Regex.Matcher, i: usize) !void {
                const start = i * size;
                const len = @min(size, p.len - start);
                const lookback = @min(start, 512);
                const input = try worker.readRange(p.pool, p.file, start - lookback, @min(start + len + 3, p.len));
                const bytes = input[lookback..];
                const info = p.pool.inspectPiece(bytes, len, i == 0) orelse {
                    p.invalid.store(true, .monotonic);
                    return;
                };
                const end = if (start + len == p.len) len else literal.afterLastNewline(bytes[0..len]);
                if (end == 0) return;
                const piece = &p.items[i];
                piece.end = start + end;
                piece.lines = info.lines;
                const save_hits = i <= p.stop_search.load(.monotonic);
                if (!save_hits and p.pool.sink.matches == null) return;
                const head = literal.afterLastNewline(input[0..lookback]);
                if (start != 0 and head == 0) {
                    piece.reread = true;
                    return;
                }
                var buffer = std.ArrayList(u8).initBuffer(input.ptr[head..worker.buffer.capacity]);
                buffer.items.len = lookback + end - head;
                const raw_len = buffer.items.len;
                const cr = info.cr or std.mem.findScalar(u8, input[head..lookback], '\r') != null;
                const sink = p.pool.sink;
                const state = &worker.state;
                var lines: match.Regex.Filter.Lines = if (sink.query.literal_text) |lit|
                    .{ .data = text.normalize(&buffer, false), .fixed = state.selector.fixed.lines(buffer.items, lit, sink.query.ignore_case) }
                else
                    match.Query.candidateLines(regex, &state.selector, text.normalize(&buffer, false));
                const trim_cr_until = if (cr and lines.matcher == null) raw_len else 0;
                if (cr and lines.matcher != null) {
                    buffer.items.len = raw_len;
                    lines = match.Query.candidateLines(regex, &state.selector, text.normalize(&buffer, true));
                }
                var found: std.ArrayList(Hit) = .empty;
                errdefer {
                    for (found.items) |h| p.pool.gpa.free(h.text);
                    found.deinit(p.pool.gpa);
                }
                while (lines.nextNumbered()) |raw| {
                    if (p.invalid.load(.monotonic) or p.pool.stopped()) return;
                    const line = if (lines.end <= trim_cr_until) std.mem.cutSuffix(u8, raw, "\r") orelse raw else raw;
                    if (!lines.confirmed() and !regex.?.matches(line)) continue;
                    piece.matched += 1;
                    if (!save_hits or found.items.len == sink.limit) continue;
                    const exact = lines.exactSpan();
                    const span = if (exact != null and exact.?.end <= line.len) exact else null;
                    try found.append(p.pool.gpa, .{
                        .rel_line = lines.number,
                        .text = try p.pool.gpa.dupe(u8, line),
                        .span = span,
                    });
                    if (found.items.len >= sink.limit) {
                        _ = p.stop_search.fetchMin(i, .monotonic);
                        if (sink.matches == null) break;
                    }
                }
                piece.hits = try found.toOwnedSlice(p.pool.gpa);
            }

            fn run(pool: *Pool, worker: *Worker, file: Io.File, path: []const u8, len: usize, workers: usize) !void {
                const items = try pool.gpa.alloc(Piece, (len + size - 1) / size);
                defer pool.gpa.free(items);
                @memset(items, .{});
                var p: ParallelPage = .{ .pool = pool, .file = file, .path = path, .len = len, .items = items };
                defer for (p.items) |piece| {
                    for (piece.hits) |h| pool.gpa.free(h.text);
                    pool.gpa.free(piece.hits);
                };
                var group: Io.Group = .init;
                for (1..workers) |_| group.concurrent(pool.io, work, .{ &p, null }) catch break;
                p.work(worker);
                try group.await(pool.io);
                if (pool.failure) |err| return err;
                if (p.invalid.load(.monotonic) or pool.stopped()) return;

                const sink = pool.sink;
                var line_offset: u64 = 0;
                var prev_end: usize = 0;
                for (p.items) |piece| {
                    if (piece.end == 0) continue;
                    if (sink.full() or sink.canceled.load(.monotonic)) break;
                    worker.state.range = .{ .start = prev_end, .end = piece.end, .line_offset = line_offset };
                    if (piece.reread) {
                        _ = try worker.readRange(pool, file, prev_end, piece.end);
                        const cr = std.mem.findScalar(u8, worker.buffer.items, '\r') != null;
                        const data = text.normalize(&worker.buffer, cr);
                        try sink.scoreFileAt(&worker.state, path, data, line_offset);
                    } else {
                        if (sink.matches) |results| {
                            if (piece.matched != 0) {
                                _ = sink.matched.fetchAdd(piece.matched, .monotonic);
                                try results.addRun(sink.gpa, .{ .path = path, .cached = false, .stamp = worker.state.stamp }, piece.matched, worker.state.range);
                            }
                        }
                        for (piece.hits) |h| {
                            if (sink.len == sink.limit or sink.canceled.load(.monotonic)) break;
                            _ = try sink.saveHit(.{
                                .loc = .{ .path = path, .line = line_offset + h.rel_line },
                                .text = h.text,
                                .score = 0,
                                .span = h.span,
                            });
                        }
                    }
                    line_offset += piece.lines;
                    prev_end = piece.end;
                }
            }
        };

        fn summarize(pool: *Pool, worker: *Worker, path: []const u8, stat: Io.File.Stat, data: ?[]const u8, miss: u8) !void {
            if (!scoring or pool.stopped()) return;
            const stamp: Stamp = .from(stat);
            if (worker.uncached) |file| {
                if (file.summary == null or !std.meta.eql(file.stamp, stamp)) {
                    const grep = pool.source.uncached;
                    grep.attach(file, stamp, try grep.summarize(&worker.scratch, stamp, data) orelse return);
                }
                file.misses |= miss;
                return;
            }
            const grep = pool.cache orelse return;
            const summary = try grep.summarize(&worker.scratch, stamp, data) orelse return;
            grep.mutex.lockUncancelable(pool.io);
            defer grep.mutex.unlock(pool.io);
            if (grep.overflow.getPtr(path)) |file| {
                grep.attach(file, stamp, summary);
                file.misses = miss;
            }
        }

        fn stopped(pool: *Pool) bool {
            if (scoring and pool.cache == null and pool.sink.full()) return true;
            return if (pool.canceled) |flag| flag.load(.monotonic) else false;
        }

        fn startReader(pool: *Pool) !void {
            var left = pool.unstarted.load(.monotonic);
            while (left != 0) {
                left = pool.unstarted.cmpxchgWeak(left, left - 1, .monotonic, .monotonic) orelse
                    return pool.group.concurrent(pool.io, run, .{pool});
            }
        }

        fn nextPath(pool: *Pool, worker: *Worker) ?[]const u8 {
            switch (pool.source) {
                .tree => unreachable,
                .uncached => |g| while (true) {
                    const i = pool.next.fetchAdd(1, .monotonic);
                    if (pool.stopped() or i >= g.overflow.count()) return null;
                    const path = g.overflow.keys()[i];
                    worker.uncached = &g.overflow.values()[i];
                    const checked = @hasField(Consumer, "checked_contents") and pool.sink.checked_contents;
                    if (!scoring or !g.ruledOut(path, worker.uncached.?, pool.sink.query, checked, pool.misses.check)) return path;
                },
                .snapshot => |chunks| {
                    const stride = Store.Chunk.max_lines;
                    while (true) {
                        const n = pool.next.fetchAdd(1, .monotonic);
                        const i = n / stride;
                        if (i >= chunks.len) return null;
                        const chunk = chunks[i];
                        const pos = n % stride;
                        if (pos >= chunk.count.load(.acquire)) {
                            _ = pool.next.fetchMax((i + 1) * stride, .monotonic);
                            continue;
                        }
                        const path = chunk.line(pos);
                        if (Sink != *Grep or pool.stamps.len == 0) return path;
                        const stamp = pool.stamps[chunk.first_line + pos] orelse return path;
                        if (stamp.size == 0 or stamp.size > pool.max_size) continue;
                        if (!pool.sink.keep(path, stamp)) return path;
                    }
                },
            }
        }

        pub fn append(pool: *Pool, path: []const u8) !void {
            var reader: ?*Worker = null;
            defer if (reader) |worker| worker.destroy(pool.gpa);
            try pool.readPaths(&reader, null, path);
        }

        pub fn readPaths(pool: *Pool, reader: *?*Worker, dir: ?Io.Dir, batch: []const u8) !void {
            if (reader.* == null) reader.* = try Worker.create(pool);
            const tree = pool.source.tree;
            const base = dir orelse tree.dir orelse Io.Dir.cwd();
            var names = std.mem.tokenizeScalar(u8, batch, '\n');
            while (names.next()) |path| {
                if (pool.stopped()) return;
                if (!pool.any_encoding and !std.unicode.utf8ValidateSlice(path)) continue;
                const name = if (dir != null)
                    std.fs.path.basename(path)
                else if (tree.dir != null)
                    std.mem.trimStart(u8, path[tree.prefix.len..], "/")
                else
                    path;
                try pool.read(path, base, name, reader.*.?);
            }
        }

        fn run(pool: *Pool) void {
            const worker = Worker.create(pool) catch |err| return pool.fail(err);
            defer worker.destroy(pool.gpa);
            if (pool.source == .uncached) pool.startReader() catch {};
            while (!pool.stopped()) {
                const path = pool.nextPath(worker) orelse return;
                pool.startReader() catch {};
                pool.read(path, Io.Dir.cwd(), path, worker) catch |err| return pool.fail(err);
            }
        }

        fn fail(pool: *Pool, err: anyerror) void {
            pool.mutex.lockUncancelable(pool.io);
            pool.failure = err;
            pool.mutex.unlock(pool.io);
        }

        fn readFailed(pool: *Pool, err: anyerror) !void {
            if (pool.source != .tree) return;
            if (pool.source.tree.dir == null) return err;
            switch (err) {
                error.FileNotFound, error.NotDir, error.SymLinkLoop => {},
                else => pool.source.tree.options.countUnreadable(),
            }
        }

        fn readExact(io: Io, file: Io.File, bytes: []u8, offset: usize) !void {
            if (try file.readPositionalAll(io, bytes, offset) != bytes.len) return error.UnexpectedEndOfFile;
        }

        fn eligible(pool: *const Pool, stat: Io.File.Stat) bool {
            return stat.kind == .file and stat.size != 0 and stat.size <= pool.max_size;
        }

        fn inspectBytes(pool: *const Pool, bytes: []const u8, comptime numbered: bool) ?text.Info {
            return if (pool.any_encoding) text.inspectBytes(bytes, numbered) else null;
        }

        fn inspectPiece(pool: *const Pool, bytes: []const u8, len: usize, first_piece: bool) ?text.Info {
            const first = if (first_piece) 0 else Pieces.continuations(bytes);
            const last = len + Pieces.continuations(bytes[len..]);
            const valid = if (first > 3) null else text.inspect(bytes[first..last], true);
            return valid orelse pool.inspectBytes(bytes[0..len], true);
        }

        fn isBinary(bytes: []const u8) bool {
            return std.mem.findScalar(u8, bytes, 0) != null;
        }

        fn countOversized(pool: *Pool, worker: *Worker, file: Io.File, stat: Io.File.Stat) !void {
            const count = pool.oversized orelse return;
            if (stat.kind != .file or stat.size <= pool.max_size) return;
            const head = worker.readRange(pool, file, 0, @min(stat.size, probe_size)) catch |err| return pool.readFailed(err);
            if (!isBinary(head)) _ = count.fetchAdd(1, .monotonic);
        }

        fn open(dir: Io.Dir, name: []const u8) !Io.File {
            const handle = try std.posix.openat(dir.handle, name, .{
                .ACCMODE = .RDONLY,
                .CLOEXEC = true,
                .NOCTTY = true,
                .NOFOLLOW = true,
                .NONBLOCK = true,
            }, 0);
            return .{ .handle = handle, .flags = .{ .nonblocking = true } };
        }

        fn setAside(pool: *Pool, path: []const u8) !void {
            const copy = try pool.gpa.dupe(u8, path);
            errdefer pool.gpa.free(copy);
            pool.mutex.lockUncancelable(pool.io);
            defer pool.mutex.unlock(pool.io);
            try pool.large.append(pool.gpa, copy);
        }

        fn splitLargeFiles(pool: *Pool) !void {
            if (!filtering or pool.large.items.len == 0) return;
            const worker = try Worker.create(pool);
            defer worker.destroy(pool.gpa);
            for (pool.large.items) |path| {
                if (pool.stopped()) return error.Canceled;
                try pool.sink.flushOverdue();
                try pool.split(worker, path);
            }
        }

        fn split(pool: *Pool, worker: *Worker, path: []const u8) !void {
            const file = open(Io.Dir.cwd(), path) catch |err| return pool.readFailed(err);
            defer file.close(pool.io);
            const stat = file.stat(pool.io) catch |err| return pool.readFailed(err);
            if (!pool.eligible(stat)) return;
            if (Consumer.buffered and pool.any_encoding and stat.size > probe_size)
                return pool.streamFile(worker, file, path, stat);
            const plan = threads.planFile(pool.source.tree.options.thread_limit, pool.io, file, stat.size, pool.sink.query, .path);
            if (plan.workers == 0) return pool.readWhole(worker, file, path, stat.size);
            return Pieces.search(pool, worker, file, path, .from(stat), plan, &.{});
        }

        fn streamFile(pool: *Pool, worker: *Worker, file: Io.File, path: []const u8, stat: Io.File.Stat) !void {
            const head = worker.readRange(pool, file, 0, probe_size) catch |err| return pool.readFailed(err);
            if (isBinary(head)) return;
            const tree = pool.source.tree;
            const workers = if (tree.dir == null or stat.size >= split_size)
                threads.planPathFromSample(tree.options.thread_limit, stat.size, pool.sink.query, head).workers
            else
                1;
            return Pieces.search(pool, worker, file, path, .from(stat), .{ .workers = @max(1, workers) }, head);
        }

        fn readWhole(pool: *Pool, worker: *Worker, file: Io.File, path: []const u8, size: usize) !void {
            _ = worker.readRange(pool, file, 0, size) catch |err| return pool.readFailed(err);
            return pool.sink.consume(&worker.state, path, &worker.buffer, .file, 0, pool.any_encoding);
        }

        fn read(pool: *Pool, path: []const u8, dir: Io.Dir, name: []const u8, worker: *Worker) !void {
            const io = pool.io;
            const state = &worker.state;
            if (filtering) try pool.sink.flushOverdue();
            const score = scoring and !pool.sink.full() and !pool.sink.canceled.load(.monotonic);
            const check_cache = if (pool.cache) |cache|
                cache.refreshing or (!score and cache.room() < pool.max_size)
            else
                false;
            if (check_cache or (os == .linux and worker.rejected >= 4 and pool.oversized == null)) {
                const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| return pool.readFailed(err);
                if (!pool.eligible(stat)) return;
                if (pool.cache) |cache| {
                    if (cache.refreshing and cache.keep(path, .from(stat))) return;
                    if (!score and try cache.deferRead(path, .from(stat))) return;
                }
            }
            const file = open(dir, name) catch |err| return pool.readFailed(err);
            defer file.close(io);
            const stat = file.stat(io) catch |err| return pool.readFailed(err);
            if (!pool.eligible(stat)) {
                if (os == .linux) worker.rejected += 1;
                return pool.countOversized(worker, file, stat);
            }
            worker.rejected = 0;
            if (pool.source == .tree and pool.source.tree.dir != null) {
                if (pool.destination) |d| if (d.matches(io, file, stat.inode)) return;
            }
            const cacheable = if (pool.cache) |cache| !try cache.deferRead(path, .from(stat)) else false;
            if (!filtering and !score and !cacheable) return;
            if (os == .macos and (filtering or Sink == *Grep))
                worker.files_for_expansion = if (stat.size >= 128 << 10) worker.files_for_expansion + 1 else 0;
            if (os == .linux and filtering) worker.files_for_expansion +|= 1;
            if (filtering and Consumer.buffered and pool.any_encoding and pool.source == .tree and stat.size > probe_size) {
                if (pool.source.tree.dir != null and stat.size >= split_size) return pool.setAside(path);
                return pool.streamFile(worker, file, path, stat);
            }
            if (filtering and pool.source == .tree and pool.source.tree.dir == null) {
                const plan = threads.planFile(pool.source.tree.options.thread_limit, io, file, stat.size, pool.sink.query, .path);
                if (plan.workers != 0) return Pieces.search(pool, worker, file, path, .from(stat), plan, &.{});
            }
            if (filtering and stat.size >= piecewise_size and pool.source == .tree and pool.source.tree.dir != null) {
                const head = worker.readRange(pool, file, 0, probe_size) catch |err| return pool.readFailed(err);
                if (isBinary(head)) return;
                if (stat.size >= split_size) return pool.setAside(path);
                return Pieces.search(pool, worker, file, path, .from(stat), .{ .workers = 1 }, &.{});
            }
            const single_large = !filtering and pool.source == .tree and pool.source.tree.dir == null and stat.size >= 4 << 20;
            const par_workers = if (single_large) threads.count(pool.source.tree.options.thread_limit, max_readers) else 1;
            if (scoring) state.stamp = .from(stat);
            if (scoring and score and !cacheable and par_workers > 1 and !pool.sink.query.isRanked()) {
                return ParallelPage.run(pool, worker, file, path, stat.size, par_workers);
            }
            const direct = cacheable and stat.size >= 1 << 20;
            var owned: std.ArrayList(u8) = if (direct) try worker.index.allocate(stat.size) else undefined;
            defer if (direct) worker.index.release();
            const buffer = if (direct) &owned else &worker.buffer;
            try buffer.ensureTotalCapacity(pool.gpa, stat.size + 1);
            buffer.items.len = stat.size;
            const fuzzy = if (Sink == *Grep)
                pool.sink.print_query
            else if (scoring and !cacheable and pool.sink.query.isRanked())
                pool.sink.query
            else
                null;
            if (par_workers > 1) {
                var loaded = (ParallelLoad.run(pool, file, buffer.items, par_workers, direct, fuzzy) catch |err| return pool.readFailed(err)) orelse return;
                defer loaded.deinit(pool.gpa);
                const had_nl = buffer.getLast() == '\n';
                const data = text.normalize(buffer, loaded.cr);
                const line_count = loaded.lines + @intFromBool(!had_nl);
                const parts: ?[]const []const u32 = if (loaded.parts) |p| @ptrCast(p) else null;
                if (direct and try pool.cache.?.consumeSlab(path, .from(stat), &worker.index, data.len, line_count, parts)) return;
                if (scoring and score) try pool.sink.scoreFile(state, path, data);
                return;
            }
            const probed: usize = if (stat.size >= 4 * probe_size) probe_size else 0;
            if (probed != 0) {
                readExact(io, file, buffer.items[0..probed], 0) catch |err| return pool.readFailed(err);
                if (isBinary(buffer.items[0..probed])) return pool.summarize(worker, path, stat, null, 0);
            }
            readExact(io, file, buffer.items[probed..], probed) catch |err| return pool.readFailed(err);
            if (filtering) return pool.sink.consume(state, path, buffer, .file, 0, pool.any_encoding);
            if (fuzzy) |query| if (!query.hasFuzzyMatch(buffer.items)) return;
            const info = text.inspect(buffer.items, false) orelse pool.inspectBytes(buffer.items, false) orelse
                return pool.summarize(worker, path, stat, null, 0);
            const data = text.normalize(buffer, info.cr);
            if (cacheable and try pool.cache.?.consume(path, .from(stat), data, &worker.index)) return;
            var miss: u8 = 0;
            if (scoring and score) {
                try pool.sink.scoreFile(state, path, data);
                if (tracks_misses and state.missed_literal) miss = pool.misses.record;
            }
            return pool.summarize(worker, path, stat, data, miss);
        }
    };
}

pub fn Filter(comptime Output: type) type {
    return struct {
        const Self = @This();
        pub const buffered = @hasDecl(Output, "format");
        io: Io,
        output: Output,
        query: *const match.Query,
        full_span: bool,
        mutex: Io.Mutex = .init,
        printed: bool = false,
        failed: bool = false,
        next_flush: i64 = 0,
        overdue_at: std.atomic.Value(i64) = .init(never),

        const flush_size = 4 << 20;
        const never = std.math.maxInt(i64);

        const State = struct {
            output: Io.Writer.Allocating,
            locator: ?match.Regex.Locator,
            selector: match.Regex.Filter.Selector,
            locked: bool,
            keep_lock: bool,
            previous: ?*Io.Event,

            fn init(state: *State, gpa: Allocator, query: *const match.Query) void {
                state.output = .init(gpa);
                state.selector = .{};
                state.locked = false;
                state.keep_lock = false;
                state.previous = null;
                const re = query.regex orelse {
                    state.locator = null;
                    return;
                };
                state.locator = @as(match.Regex.Locator, undefined);
                state.locator.?.init(re);
            }

            fn waitTurn(state: *State, io: Io) void {
                if (state.previous) |event| event.waitUncancelable(io);
                state.previous = null;
            }

            fn find(state: *State, query: *const match.Query, line: []const u8, full_span: bool) ?match.Regex.Match {
                const locator = if (state.locator) |*l| l else return query.findRange(line);
                if (full_span) return locator.find(line);
                const start = locator.start(line) orelse return null;
                return .{ .start = start, .end = start };
            }

            fn candidates(state: *State, query: *const match.Query, data: []const u8) match.Regex.Filter.Lines {
                if (state.locator) |*locator| return match.Regex.candidateLines(&locator.matcher, &state.selector, data);
                return .{ .data = data, .fixed = state.selector.fixed.lines(data, query.literal_text orelse "", query.ignore_case) };
            }
        };

        fn consume(
            s: *Self,
            state: *State,
            path: []const u8,
            buffer: *std.ArrayList(u8),
            input: union(enum) { file, validated: ?bool },
            preceding_lines: usize,
            any_encoding: bool,
        ) !void {
            const bytes = buffer.items;
            var lines = state.candidates(s.query, text.normalize(buffer, false));
            lines.number = preceding_lines;
            var next: ?[]const u8 = null;
            if (input == .file and (lines.fixed != null or lines.probe != null or lines.literals != null)) {
                next = lines.nextNumbered() orelse return;
            }
            const cr = switch (input) {
                .file => file: {
                    const info = text.inspect(bytes, false) orelse if (any_encoding) text.inspectBytes(bytes, false) else null;
                    break :file (info orelse return).cr;
                },
                .validated => |cr| cr orelse (std.mem.findScalar(u8, bytes, '\r') != null),
            };
            const trim_cr_until = if (cr and lines.matcher == null) bytes.len else 0;
            if (cr and lines.matcher != null) {
                buffer.items.len = bytes.len;
                lines = state.candidates(s.query, text.normalize(buffer, true));
                lines.number = preceding_lines;
            }
            if (next == null) next = lines.nextNumbered();
            defer s.unlock(state);
            while (next) |raw| : (next = lines.nextNumbered()) {
                const line = if (lines.end <= trim_cr_until) std.mem.cutSuffix(u8, raw, "\r") orelse raw else raw;
                const exact = lines.exactSpan();
                const span = if (exact != null and exact.?.end <= line.len)
                    exact.?
                else
                    state.find(s.query, line, s.full_span) orelse continue;
                try s.write(state, path, lines.number, line, span);
            }
            try s.flush(state);
        }

        fn unlock(s: *Self, state: *State) void {
            if (!state.locked or state.keep_lock) return;
            state.locked = false;
            s.mutex.unlock(s.io);
        }

        fn write(s: *Self, state: *State, path: []const u8, number: usize, line: []const u8, span: match.Regex.Match) !void {
            if (!buffered) {
                s.lock(state);
                return s.output.emit(path, number, line, span);
            }
            const out = &state.output.writer;
            s.output.format(out, s.query, path, number, line, span) catch return error.OutOfMemory;
            if (out.end < flush_size) return;
            try s.flush(state);
        }

        fn lock(s: *Self, state: *State) void {
            if (!state.locked) {
                state.waitTurn(s.io);
                s.mutex.lockUncancelable(s.io);
                state.locked = true;
            }
        }

        fn flush(s: *Self, state: *State) !void {
            if (!buffered or state.output.writer.end == 0) return;
            if (state.keep_lock and !state.locked and state.output.writer.end < flush_size) {
                if (s.overdue_at.load(.monotonic) != never or !s.mutex.tryLock()) return;
                state.locked = true;
            } else s.lock(state);
            if (s.failed) return error.WriteFailed;
            errdefer s.failed = true;
            try s.output.out.writeAll(state.output.written());
            const now = s.timestamp();
            if (now >= s.next_flush)
                try s.flushOutput(now)
            else
                s.overdue_at.store(s.next_flush, .monotonic);
            s.printed = true;
            state.output.clearRetainingCapacity();
        }

        fn flushOverdue(s: *Self) !void {
            if (!buffered) return;
            const due = s.overdue_at.load(.monotonic);
            if (due == never) return;
            const now = s.timestamp();
            if (now < due or !s.mutex.tryLock()) return;
            defer s.mutex.unlock(s.io);
            if (s.failed) return error.WriteFailed;
            errdefer s.failed = true;
            try s.flushOutput(now);
        }

        fn flushOutput(s: *Self, now: i64) !void {
            s.overdue_at.store(never, .monotonic);
            try s.output.out.flush();
            s.next_flush = now + std.time.ns_per_ms;
        }

        fn timestamp(s: *const Self) i64 {
            return @intCast(Io.Timestamp.now(s.io, .awake).nanoseconds);
        }
    };
}

test "literal misses apply to longer queries and expire when a slot is reused" {
    const testing = std.testing;
    var recent: LiteralMisses = .{};
    const stamp: Stamp = .{ .size = 42, .modified = 0, .changed = 0, .inode = 0 };
    var files = [_]Uncached{.{ .stamp = stamp, .cost = 42 }};
    const first = recent.prepare(&.{ .literal_text = "needle" }, &files);
    files[0].misses = first.record;
    try testing.expect(first.record != 0);
    try testing.expectEqual(first.record, recent.prepare(&.{ .literal_text = "needle" }, &files).check);
    try testing.expectEqual(first.record, recent.prepare(&.{ .literal_text = "a needle!" }, &files).check);
    const shorter = recent.prepare(&.{ .literal_text = "need" }, &files);
    try testing.expectEqual(0, shorter.check);
    files[0].misses |= shorter.record;
    try testing.expectEqual(0, recent.prepare(&.{ .literal_text = "needle", .ignore_case = true }, &files).check);
    for ([_][]const u8{ "one", "two", "three", "four" }) |word| _ = recent.prepare(&.{ .literal_text = word }, &files);
    const replacement = recent.prepare(&.{ .literal_text = "five" }, &files);
    try testing.expectEqual(first.record, replacement.record);
    try testing.expectEqual(shorter.record, files[0].misses);
    try testing.expectEqual(shorter.record, recent.prepare(&.{ .literal_text = "needle" }, &files).check);
}

test "summaries keep more bits when the reservation has room" {
    const testing = std.testing;
    var store = try Store.init(testing.allocator);
    defer store.deinit();
    var g: Grep = .{
        .store = &store,
        .io = testing.io,
        .options = .{ .memory = 4 * Summary.max_size },
    };
    defer g.deinit();
    const data = "The third byte selects a mask and the first pair picks the bucket.\n";
    const stamp: Stamp = .{ .size = data.len, .modified = 0, .changed = 0, .inode = 0 };
    var file: Uncached = .{ .stamp = stamp, .cost = data.len };
    defer g.forget(&file);
    var scratch: Summary.Scratch = undefined;
    for ([_]usize{ Summary.max_size, Summary.max_size - 1, g.options.memory / 2 }, [_]usize{ 2, 1, 1 }) |reserved, words| {
        g.reserved = reserved;
        const summary = (try g.summarize(&scratch, stamp, data)).?;
        g.attach(&file, stamp, summary);
        try testing.expectEqual(words, summary.bits.len);
        try testing.expectEqual(words * @sizeOf(u64), g.summarized.raw);
        try testing.expect(!summary.rulesOut(&.{ .literal_text = "picks the bucket" }));
        g.forget(&file);
        try testing.expectEqual(0, g.summarized.raw);
    }
}

test "parallel single-file load and uncached score preserve UTF-8 seams, CRLF and line numbers" {
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const size = (4 << 20) + 12345;
    const buf = try gpa.alloc(u8, size);
    defer gpa.free(buf);
    @memset(buf, 'a');
    var p: usize = 63;
    while (p < buf.len) : (p += 64) buf[p] = '\n';
    const seam = 1 << 20;
    @memcpy(buf[seam - 1 ..][0..4], "🌍");
    const target_line = 12345;
    @memcpy(buf[target_line * 64 ..][0..8], "NEEDLE_X");
    const line_no = std.mem.countScalar(u8, buf, '\n');
    try tmp.dir.writeFile(io, .{ .sub_path = "big.txt", .data = buf });
    const full_path = try tmp.dir.realPathFileAlloc(io, "big.txt", gpa);
    defer gpa.free(full_path);

    var store: Store = try .init(gpa);
    defer store.deinit();
    var grep: Grep = .{ .store = &store, .io = io, .options = .{ .max_file_size = size + 16, .memory = 16 << 20 } };
    defer grep.deinit();
    try grep.load(.{ .tree = try Discovery.open(io, full_path, .{}) });
    try testing.expectEqual(line_no + 1, store.lineCount());
    try testing.expect(std.mem.startsWith(u8, store.line(store.nth(target_line).?), "NEEDLE_X"));

    var canceled: std.atomic.Value(bool) = .init(false);
    const query: match.Query = .{ .literal_text = "NEEDLE_X", .content = true };
    var page: Page = .{ .gpa = gpa, .io = io, .query = &query, .limit = 8, .canceled = &canceled };
    defer page.deinit();
    try scan(gpa, io, .{ .tree = try Discovery.open(io, full_path, .{}) }, .{ .max_file_size = size + 16, .memory = 0 }, &page, &canceled);
    try testing.expectEqual(1, page.len);
    try testing.expectEqual(target_line + 1, page.items[0].loc.line);

    buf[62] = '\r';
    try tmp.dir.writeFile(io, .{ .sub_path = "crlf.txt", .data = buf });
    const crlf_path = try tmp.dir.realPathFileAlloc(io, "crlf.txt", gpa);
    defer gpa.free(crlf_path);
    var crlf_store: Store = try .init(gpa);
    defer crlf_store.deinit();
    var crlf_grep: Grep = .{ .store = &crlf_store, .io = io, .options = .{ .max_file_size = size + 16, .memory = 16 << 20 } };
    defer crlf_grep.deinit();
    try crlf_grep.load(.{ .tree = try Discovery.open(io, crlf_path, .{}) });
    try testing.expectEqual(line_no + 1, crlf_store.lineCount());
    try testing.expectEqual(62, crlf_store.line(crlf_store.nth(0).?).len);

    buf[seam - 1] = 0xf0;
    buf[seam] = 'x';
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.txt", .data = buf });
    const bad_path = try tmp.dir.realPathFileAlloc(io, "bad.txt", gpa);
    defer gpa.free(bad_path);
    var bad_store: Store = try .init(gpa);
    defer bad_store.deinit();
    var bad_grep: Grep = .{ .store = &bad_store, .io = io, .options = .{ .max_file_size = size + 16, .memory = 16 << 20 } };
    defer bad_grep.deinit();
    try bad_grep.load(.{ .tree = try Discovery.open(io, bad_path, .{}) });
    try testing.expectEqual(0, bad_store.lineCount());
}
