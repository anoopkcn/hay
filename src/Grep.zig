const Grep = @This();
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Discovery = @import("Discovery.zig");
const Store = @import("Store.zig");
const match = @import("match.zig");
const literal = @import("literal.zig");
const text = @import("text.zig");
const threads = @import("threads.zig");

const os = @import("builtin").os.tag;
const max_readers = if (os == .macos) 12 else 8;

pub const Options = struct {
    max_file_size: usize = 1 << 20,
    memory: usize = 256 << 20,

    pub fn setLimits(options: *Options, max_file_size: ?u32, memory_mib: ?u32) void {
        if (max_file_size) |size| options.max_file_size = size;
        if (memory_mib) |mib| options.memory = @as(usize, mib) << 20;
    }
};

pub const Location = struct {
    path: []const u8,
    line: u64,
};

const Stamp = struct {
    size: u64,
    modified: i96,
    changed: i96,
    inode: Io.File.INode,

    fn from(stat: Io.File.Stat) Stamp {
        return .{ .size = stat.size, .modified = stat.mtime.nanoseconds, .changed = stat.ctime.nanoseconds, .inode = stat.inode };
    }
};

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
    seen: bool = true,
};

store: *Store,
io: Io,
options: Options,
files: std.ArrayList(File) = .empty,
by_path: std.StringHashMapUnmanaged(usize) = .empty,
overflow: std.StringArrayHashMapUnmanaged(Uncached) = .empty,
overflow_changed: bool = false,
used: std.atomic.Value(usize) = .init(0),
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
    for (g.overflow.keys()) |path| gpa.free(path);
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

fn keep(g: *Grep, path: []const u8, stamp: Stamp) bool {
    g.mutex.lockUncancelable(g.io);
    defer g.mutex.unlock(g.io);
    if (g.overflow.getPtr(path)) |file| {
        if (file.cost <= g.options.memory -| g.used.raw or !std.meta.eql(file.stamp, stamp)) return false;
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
    return data.len + bytes_per_line * count;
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
        file.* = uncached;
        return;
    }
    const name = try g.store.gpa.dupe(u8, path);
    errdefer g.store.gpa.free(name);
    try g.overflow.put(g.store.gpa, name, uncached);
}

fn deferRead(g: *Grep, path: []const u8, stamp: Stamp) !bool {
    if (stamp.size <= g.options.memory -| g.used.load(.monotonic)) return false;
    g.mutex.lockUncancelable(g.io);
    defer g.mutex.unlock(g.io);
    try g.deferFile(path, stamp, @intCast(stamp.size));
    return true;
}

fn consume(g: *Grep, path: []const u8, stamp: Stamp, data: []const u8, index: *Store.FileIndex) !bool {
    const limit = (g.options.memory -| data.len) / bytes_per_line;
    const count = try index.split(g.store.gpa, data, limit);
    var announce = false;
    defer if (announce) g.progress.?.notify(g.progress.?.ctx);
    g.mutex.lockUncancelable(g.io);
    defer g.mutex.unlock(g.io);
    const cost = cacheCost(data, count);
    if (cost > g.options.memory -| g.used.raw) {
        try g.deferFile(path, stamp, cost);
        return false;
    }
    try g.add(path, stamp, data, count, index);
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
    const gpa = g.store.gpa;
    const name = try gpa.dupe(u8, path);
    errdefer gpa.free(name);
    try g.files.ensureUnusedCapacity(gpa, 1);
    try g.by_path.ensureUnusedCapacity(gpa, 1);
    const first = g.store.lineCount();
    const stored = try g.store.appendIndexed(data, index);
    g.by_path.putAssumeCapacity(name, g.files.items.len);
    g.files.appendAssumeCapacity(.{ .path = name, .stamp = stamp, .data = stored, .first = first, .count = count });
    g.used.store(g.used.raw + cacheCost(data, count), .monotonic);
}

pub fn load(g: *Grep, source: Source) !void {
    try scan(g.store.gpa, g.io, source, g.options.max_file_size, g, null);
}

pub fn refresh(g: *Grep, source: Source) !bool {
    const gpa = g.store.gpa;
    const before = g.files.items.len;
    const garbage = g.garbage;
    g.overflow_changed = false;
    for (g.overflow.values()) |*file| file.seen = false;
    for (g.files.items) |*file| file.seen = false;
    g.refreshing = true;
    defer g.refreshing = false;
    try g.load(source);
    var changed = g.overflow_changed or before != g.files.items.len or garbage != g.garbage;
    var remaining = g.overflow.count();
    while (remaining > 0) {
        remaining -= 1;
        if (g.overflow.values()[remaining].seen) continue;
        const path = g.overflow.keys()[remaining];
        g.overflow.swapRemoveAt(remaining);
        gpa.free(path);
        changed = true;
    }
    for (g.files.items[0..before]) |*file| {
        if (!file.live or file.seen) continue;
        g.retire(file);
        changed = true;
    }
    if (g.garbage != 0 and (g.garbage > g.used.raw / 4 or g.garbage > g.options.memory - g.used.raw or g.overflow.count() != 0)) {
        var store: Store = try .init(gpa);
        errdefer store.deinit();
        var fresh: Grep = .{ .store = &store, .io = g.io, .options = g.options };
        errdefer fresh.deinit();
        for (g.files.items) |file| {
            if (file.live) try fresh.add(file.path, file.stamp, file.data, file.count, null);
        }
        fresh.overflow = g.overflow;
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

pub const Source = union(enum) {
    tree: Discovery,
    snapshot: []const *Store.Chunk,
    paths: []const []const u8,
};

pub fn scan(gpa: Allocator, io: Io, source: Source, max_size: usize, sink: anytype, canceled: ?*const std.atomic.Value(bool)) !void {
    const Pool = Readers(@TypeOf(sink));
    var queue: [128][]const u8 = undefined;
    var pool: Pool = .{
        .gpa = gpa,
        .io = io,
        .sink = sink,
        .cache = if (@TypeOf(sink) == *Grep) sink else if (Pool.scoring) sink.cache else null,
        .max_size = max_size,
        .jobs = .init(&queue),
        .source = source,
        .canceled = canceled,
    };
    var count = threads.count(max_readers);
    const limited = threads.limit != null;
    const walking = source == .tree and source.tree.dir != null;
    if (os == .macos and @TypeOf(sink) == *Filter and
        walking and !limited and count > 6 and sink.query.hasLiteralFilter())
    {
        pool.spare = .init(count - 6);
        count = 6;
    }
    const workers = switch (source) {
        .tree => |tree| if (tree.dir == null) 1 else count,
        .snapshot => |chunks| if (chunks.len == 0) 0 else @min(count, chunks[0].count.load(.acquire)),
        .paths => |paths| @min(count, paths.len),
    };
    if (workers == 0) return;
    if (os == .macos and walking and max_size <= 64 << 10) pool.source.tree.max_file_size = max_size;
    if (source == .tree and workers == 1) {
        const worker = try Pool.Worker.create(&pool);
        defer worker.destroy(gpa);
        pool.walker = worker;
        return pool.source.tree.walk(gpa, io, &pool);
    }
    const walkers = if (!walking or limited) 1 else @max(1, workers / 4);
    pool.unstarted = .init(workers - walkers);
    if (walking) try pool.startReader();
    const result = if (source == .tree) walk: {
        var tree = pool.source.tree;
        tree.max_threads = walkers;
        break :walk tree.walk(gpa, io, &pool);
    } else {};
    if (walkers > 1) _ = pool.unstarted.fetchAdd(walkers - 1, .monotonic);
    pool.jobs.close(io);
    pool.run();
    try pool.group.await(io);
    while (pool.jobs.getOneUncancelable(io)) |path| gpa.free(path) else |_| {}
    if (pool.failure) |err| return err;
    try result;
}

fn Readers(comptime Sink: type) type {
    return struct {
        const Pool = @This();
        const scoring = @hasDecl(@typeInfo(Sink).pointer.child, "scoreFile");
        const State = if (scoring) @typeInfo(Sink).pointer.child.State else if (Sink == *Filter) Filter.State else void;

        gpa: Allocator,
        io: Io,
        sink: Sink,
        cache: ?*Grep,
        max_size: usize,
        jobs: Io.Queue([]const u8),
        source: Source,
        next: std.atomic.Value(usize) = .init(0),
        waiting: std.atomic.Value(usize) = .init(0),
        spare: std.atomic.Value(usize) = .init(0),
        unstarted: std.atomic.Value(usize) = .init(0),
        group: Io.Group = .init,
        canceled: ?*const std.atomic.Value(bool),
        mutex: Io.Mutex = .init,
        failure: ?anyerror = null,
        walker: ?*Worker = null,

        const Worker = struct {
            buffer: std.ArrayList(u8) = .empty,
            state: State,
            index: Store.FileIndex,
            large_files: usize,
            rejected: usize,

            fn create(pool: *Pool) !*Worker {
                const worker = try pool.gpa.create(Worker);
                worker.buffer = .empty;
                worker.index = .{};
                worker.large_files = 0;
                worker.rejected = 0;
                if (Sink == *Filter) worker.state.init(pool.gpa, pool.sink.query) else worker.state = if (scoring) .{} else {};
                return worker;
            }

            fn destroy(worker: *Worker, gpa: Allocator) void {
                if (Sink == *Filter) worker.state.output.deinit();
                worker.index.deinit(gpa);
                worker.buffer.deinit(gpa);
                gpa.destroy(worker);
            }

            fn readRange(worker: *Worker, pool: *Pool, file: Io.File, start: usize, end: usize) ![]u8 {
                try worker.buffer.ensureTotalCapacity(pool.gpa, end - start + 1);
                worker.buffer.items.len = end - start;
                const data = worker.buffer.items;
                if (try file.readPositionalAll(pool.io, data, start) != data.len) return error.UnexpectedEndOfFile;
                return data;
            }
        };

        const Pieces = struct {
            const size = threads.piece_size;
            const Hit = struct {
                number: usize,
                span: match.Regex.Match,
                line: []const u8,
            };
            const Piece = struct {
                end: usize = 0,
                lines: usize = 0,
                saved: ?[]Hit = null,
                done: Io.Event = .unset,
            };

            pool: *Pool,
            file: Io.File,
            path: []const u8,
            len: usize,
            stamp: Stamp,
            allowance: usize,
            items: []Piece,
            next: std.atomic.Value(usize) = .init(0),
            stopped: std.atomic.Value(bool) = .init(false),
            indexing: std.atomic.Value(usize) = .init(1),
            ready: Io.Event = .unset,

            fn search(pool: *Pool, worker: *Worker, file: Io.File, path: []const u8, stamp: Stamp, plan: threads.FilePlan) !void {
                const len = stamp.size;
                const items = try pool.gpa.alloc(Piece, (len + size - 1) / size);
                defer pool.gpa.free(items);
                @memset(items, .{});
                var p: Pieces = .{
                    .pool = pool,
                    .file = file,
                    .path = path,
                    .len = len,
                    .stamp = stamp,
                    .allowance = if (plan.collect) @min(8192, (8 << 20) / items.len) else 0,
                    .items = items,
                };
                defer for (p.items) |piece| {
                    if (piece.saved) |hits| {
                        for (hits) |hit| pool.gpa.free(hit.line);
                        pool.gpa.free(hits);
                    }
                };
                var group: Io.Group = .init;
                for (1..plan.workers) |_| {
                    _ = p.indexing.fetchAdd(1, .monotonic);
                    group.concurrent(pool.io, work, .{ &p, null }) catch {
                        _ = p.indexing.fetchSub(1, .monotonic);
                        break;
                    };
                }
                p.work(worker);
                try group.await(pool.io);
                if (pool.failure) |err| return err;
            }

            fn work(p: *Pieces, existing: ?*Worker) void {
                const worker = existing orelse Worker.create(p.pool) catch return p.finishIndex();
                defer if (existing == null) worker.destroy(p.pool.gpa);
                p.process(worker, index);
                p.finishIndex();
                p.ready.waitUncancelable(p.pool.io);
                p.process(worker, filter);
            }

            fn process(p: *Pieces, worker: *Worker, comptime visit: anytype) void {
                while (!p.stopped.load(.monotonic)) {
                    const i = p.next.fetchAdd(1, .monotonic);
                    if (i >= p.items.len) return;
                    visit(p, worker, i) catch |err| {
                        p.stopped.store(true, .monotonic);
                        return p.pool.fail(err);
                    };
                }
            }

            fn finishIndex(p: *Pieces) void {
                if (p.indexing.fetchSub(1, .acq_rel) != 1) return;
                defer p.ready.set(p.pool.io);
                if (p.stopped.load(.monotonic)) return;
                const stat = p.file.stat(p.pool.io) catch |err| {
                    p.stopped.store(true, .monotonic);
                    return p.pool.fail(err);
                };
                if (!std.meta.eql(p.stamp, Stamp.from(stat))) {
                    p.stopped.store(true, .monotonic);
                    return p.pool.fail(error.FileChanged);
                }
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

            fn index(p: *Pieces, worker: *Worker, i: usize) !void {
                const start = i * size;
                const len = @min(size, p.len - start);
                const lookback = if (p.allowance > 0) @min(start, 512) else 0;
                const input = try worker.readRange(p.pool, p.file, start - lookback, @min(start + len + 3, p.len));
                const bytes = input[lookback..];
                const first = if (i == 0) 0 else continuations(bytes);
                const last = len + continuations(bytes[len..]);
                const info = if (first > 3) null else text.inspect(bytes[first..last], true);
                if (info == null) {
                    p.stopped.store(true, .monotonic);
                    return;
                }
                const end = if (start + len == p.len) len else literal.afterLastNewline(bytes[0..len]);
                if (end == 0) return;
                const piece = &p.items[i];
                piece.end = start + end;
                piece.lines = info.?.lines;
                if (p.allowance == 0) return;
                const head = literal.afterLastNewline(input[0..lookback]);
                if (start != 0 and head == 0) return;
                var buffer = std.ArrayList(u8).initBuffer(input.ptr[head..worker.buffer.capacity]);
                buffer.items.len = lookback + end - head;
                const cr = info.?.cr or std.mem.findScalar(u8, input[head..lookback], '\r') != null;
                piece.saved = try p.collect(&worker.state, text.normalize(&buffer, cr));
            }

            fn collect(p: *Pieces, state: *Filter.State, data: []const u8) !?[]Hit {
                const sink = p.pool.sink;
                var lines = state.candidates(sink.query, data);
                var hits: [16]Hit = undefined;
                var n: usize = 0;
                var left = p.allowance;
                while (lines.nextNumbered()) |line| {
                    if (n == hits.len or @sizeOf(Hit) + line.len > left) return null;
                    const span = lines.exactSpan() orelse state.find(sink.query, line, sink.color) orelse continue;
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
                if (piece.saved) |hits| {
                    const sink = p.pool.sink;
                    defer sink.unlock(&worker.state);
                    for (hits) |hit| try sink.write(&worker.state, p.path, piece.lines + hit.number, hit.line, hit.span);
                    return sink.flush(&worker.state);
                }
                _ = try worker.readRange(p.pool, p.file, if (prev) |before| before.end else 0, piece.end);
                const cr = std.mem.findScalar(u8, worker.buffer.items, '\r') != null;
                try p.pool.sink.consume(&worker.state, p.path, text.normalize(&worker.buffer, cr), piece.lines);
            }
        };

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

        fn nextPath(pool: *Pool) ?[]const u8 {
            switch (pool.source) {
                .tree => {
                    const path = pool.jobs.getOneUncancelable(pool.io) catch return null;
                    _ = pool.waiting.fetchSub(1, .monotonic);
                    return path;
                },
                .paths => |paths| {
                    const i = pool.next.fetchAdd(1, .monotonic);
                    return if (i < paths.len) paths[i] else null;
                },
                .snapshot => |chunks| {
                    const stride = Store.Chunk.max_lines;
                    while (true) {
                        const n = pool.next.fetchAdd(1, .monotonic);
                        const i = n / stride;
                        if (i >= chunks.len) return null;
                        const chunk = chunks[i];
                        if (n % stride < chunk.count.load(.acquire)) return chunk.line(n % stride);
                        _ = pool.next.fetchMax((i + 1) * stride, .monotonic);
                    }
                },
            }
        }

        pub fn append(pool: *Pool, paths: []const u8) !void {
            if (pool.walker) |worker| return pool.readBatch(worker, paths);
            var names = std.mem.tokenizeScalar(u8, paths, '\n');
            while (names.next()) |first| {
                const start = names.index - first.len;
                const batch: usize = switch (pool.waiting.load(.monotonic)) {
                    0, 1 => 1,
                    2...15 => 4,
                    else => 8,
                };
                for (1..batch) |_| _ = names.next() orelse break;
                const copy = try pool.gpa.dupe(u8, paths[start..names.index]);
                errdefer pool.gpa.free(copy);
                const pending = pool.waiting.fetchAdd(1, .monotonic);
                try pool.jobs.putOne(pool.io, copy);
                if (pending == 2 or pending == 8) pool.startReader() catch {};
            }
        }

        pub const concurrent_append = true;

        fn readBatch(pool: *Pool, worker: *Worker, batch: []const u8) !void {
            var names = std.mem.tokenizeScalar(u8, batch, '\n');
            while (names.next()) |path| {
                if (pool.stopped()) return;
                if (!std.unicode.utf8ValidateSlice(path)) continue;
                try pool.read(path, worker);
            }
        }

        fn run(pool: *Pool) void {
            const worker = Worker.create(pool) catch |err| return pool.fail(err);
            defer worker.destroy(pool.gpa);
            while (pool.nextPath()) |job| {
                if (pool.source == .tree) {
                    defer pool.gpa.free(job);
                    if (pool.waiting.load(.monotonic) >= 4) pool.startReader() catch {};
                    pool.readBatch(worker, job) catch |err| return pool.fail(err);
                } else {
                    if (pool.stopped()) return;
                    pool.startReader() catch {};
                    pool.read(job, worker) catch |err| return pool.fail(err);
                }
            }
        }

        fn fail(pool: *Pool, err: anyerror) void {
            pool.mutex.lockUncancelable(pool.io);
            pool.failure = err;
            pool.mutex.unlock(pool.io);
            pool.jobs.close(pool.io);
        }

        fn readFailed(pool: *Pool, err: anyerror) !void {
            if (pool.source == .tree and pool.source.tree.dir == null) return err;
        }

        fn eligible(pool: *const Pool, stat: Io.File.Stat) bool {
            return stat.kind == .file and stat.size != 0 and stat.size <= pool.max_size;
        }

        fn read(pool: *Pool, path: []const u8, worker: *Worker) !void {
            const io = pool.io;
            const state = &worker.state;
            const score = scoring and !pool.sink.full() and !pool.sink.canceled.load(.monotonic);
            const check_cache = if (pool.cache) |cache|
                cache.refreshing or (!score and cache.options.memory -| cache.used.load(.monotonic) < pool.max_size)
            else
                false;
            if (check_cache or (os == .linux and worker.rejected >= 4)) {
                const stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| return pool.readFailed(err);
                if (!pool.eligible(stat)) return;
                if (pool.cache) |cache| {
                    if (cache.refreshing and cache.keep(path, .from(stat))) return;
                    if (!score and try cache.deferRead(path, .from(stat))) return;
                }
            }
            const handle = std.posix.openat(Io.Dir.cwd().handle, path, .{
                .ACCMODE = .RDONLY,
                .CLOEXEC = true,
                .NOCTTY = true,
                .NOFOLLOW = true,
                .NONBLOCK = true,
            }, 0) catch |err| return pool.readFailed(err);
            const file: Io.File = .{ .handle = handle, .flags = .{ .nonblocking = true } };
            defer file.close(io);
            const stat = file.stat(io) catch |err| return pool.readFailed(err);
            if (!pool.eligible(stat)) {
                if (os == .linux) worker.rejected += 1;
                return;
            }
            worker.rejected = 0;
            const cacheable = if (pool.cache) |cache| !try cache.deferRead(path, .from(stat)) else false;
            if (Sink != *Filter and !score and !cacheable) return;
            if (pool.source == .tree and stat.size >= 128 << 10) {
                if (os == .macos and Sink == *Filter) {
                    worker.large_files += 1;
                    if (worker.large_files == 4) {
                        const extra = pool.spare.swap(0, .monotonic);
                        _ = pool.unstarted.fetchAdd(extra, .monotonic);
                    }
                }
                if (pool.waiting.load(.monotonic) > 0) pool.startReader() catch {};
            } else worker.large_files = 0;
            if (Sink == *Filter and pool.source == .tree and pool.source.tree.dir == null) {
                const plan = threads.planFile(io, file, stat.size, pool.sink.query, .path);
                if (plan.workers != 0) return Pieces.search(pool, worker, file, path, .from(stat), plan);
            }
            const direct = cacheable and stat.size >= 1 << 20;
            var owned: std.ArrayList(u8) = if (direct) try worker.index.allocate(stat.size) else undefined;
            defer if (direct) worker.index.release();
            const buffer = if (direct) &owned else &worker.buffer;
            try buffer.ensureTotalCapacity(pool.gpa, stat.size + 1);
            buffer.items.len = stat.size;
            const n = file.readPositionalAll(io, buffer.items, 0) catch |err| return pool.readFailed(err);
            if (n != stat.size) return pool.readFailed(error.UnexpectedEndOfFile);
            const info = text.inspect(buffer.items, false) orelse return;
            const data = text.normalize(buffer, info.cr);
            if (Sink == *Filter) return pool.sink.consume(state, path, data, 0);
            if (cacheable and try pool.cache.?.consume(path, .from(stat), data, &worker.index)) return;
            if (scoring and score) try pool.sink.scoreFile(state, path, data);
        }
    };
}

pub const Filter = struct {
    io: Io,
    out: *Io.Writer,
    query: *const match.Query,
    color: bool,
    mutex: Io.Mutex = .init,
    printed: bool = false,
    failed: bool = false,

    const flush_size = 4 << 20;

    const State = struct {
        output: Io.Writer.Allocating,
        locator: ?match.Regex.Locator,
        selector: match.Regex.Filter.Selector,
        locked: bool,
        previous: ?*Io.Event,

        fn init(state: *State, gpa: Allocator, query: *const match.Query) void {
            state.output = .init(gpa);
            state.selector = .{};
            state.locked = false;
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

        fn find(state: *State, query: *const match.Query, line: []const u8, color: bool) ?match.Regex.Match {
            const locator = if (state.locator) |*l| l else return query.findRange(line);
            if (color) return locator.find(line);
            const start = locator.start(line) orelse return null;
            return .{ .start = start, .end = start };
        }

        fn candidates(state: *State, query: *const match.Query, data: []const u8) match.Regex.Filter.Lines {
            if (state.locator) |*locator| return match.Regex.candidateLines(&locator.matcher, &state.selector, data);
            return .{ .data = data, .fixed = state.selector.fixed.lines(data, query.literal_text orelse "", query.ignore_case) };
        }
    };

    fn consume(s: *Filter, state: *State, path: []const u8, data: []const u8, preceding_lines: usize) !void {
        var lines = state.candidates(s.query, data);
        lines.number = preceding_lines;
        defer s.unlock(state);
        while (lines.nextNumbered()) |line| {
            const span = lines.exactSpan() orelse state.find(s.query, line, s.color) orelse continue;
            try s.write(state, path, lines.number, line, span);
        }
        try s.flush(state);
    }

    fn unlock(s: *Filter, state: *State) void {
        if (!state.locked) return;
        state.locked = false;
        s.mutex.unlock(s.io);
    }

    fn write(s: *Filter, state: *State, path: []const u8, number: usize, line: []const u8, span: match.Regex.Match) !void {
        const out = &state.output.writer;
        out.print("{s}:{d}:{d}:", .{ path, number, span.start + 1 }) catch return error.OutOfMemory;
        s.query.writeLine(line, span, out, s.color) catch return error.OutOfMemory;
        if (out.end >= flush_size) try s.flush(state);
    }

    fn flush(s: *Filter, state: *State) !void {
        if (state.output.writer.end == 0) return;
        if (!state.locked) {
            state.waitTurn(s.io);
            s.mutex.lockUncancelable(s.io);
            state.locked = true;
        }
        if (s.failed) return error.WriteFailed;
        errdefer s.failed = true;
        try s.out.writeAll(state.output.written());
        s.printed = true;
        state.output.clearRetainingCapacity();
    }
};

pub fn writeLocation(g: *Grep, index: Store.LineIndex, column: u32, out: *Io.Writer) !void {
    const loc = g.location(index);
    try out.print("{s}:{d}:{d}:", .{ loc.path, loc.line, column });
}
