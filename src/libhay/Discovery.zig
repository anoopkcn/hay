const Discovery = @This();
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Ignore = @import("Ignore.zig");
const threads = @import("threads.zig");
const DarwinEntries = @import("DarwinEntries.zig");
const macos = @import("builtin").os.tag == .macos;

dir: ?Io.Dir,
prefix: []const u8,
options: Options,
max_threads: usize = if (macos) 6 else 12,
max_file_size: ?usize = null,
spare_threads: usize = 0,

pub const Stamp = struct {
    size: u64,
    modified: i96,
    changed: i96,
    inode: Io.File.INode,

    pub fn from(stat: Io.File.Stat) Stamp {
        return .{ .size = stat.size, .modified = stat.mtime.nanoseconds, .changed = stat.ctime.nanoseconds, .inode = stat.inode };
    }
};

pub const Target = struct {
    path: []const u8,
    pattern: ?[]const u8 = null,

    fn selects(target: Target, path: []const u8, directory: bool) bool {
        const rest = below(path, target.path) orelse return false;
        const pattern = target.pattern orelse return true;
        return directory or Ignore.componentMatch(pattern, rest) or
            (std.mem.startsWith(u8, pattern, "**/") and Ignore.componentMatch(pattern[3..], rest));
    }
};

pub fn below(path: []const u8, folder: []const u8) ?[]const u8 {
    if (folder.len == 0) return path;
    if (!std.mem.startsWith(u8, path, folder)) return null;
    const rest = path[folder.len..];
    if (rest.len == 0 or folder[folder.len - 1] == '/') return rest;
    return if (rest[0] == '/') rest[1..] else null;
}

pub const Options = struct {
    thread_limit: ?usize = null,
    canceled: ?*const std.atomic.Value(bool) = null,
    hidden: bool = false,
    no_ignore: bool = false,
    global_ignore: ?[]const u8 = null,
    targets: []const Target = &.{},
    unreadable: ?*std.atomic.Value(usize) = null,

    pub fn countUnreadable(options: Options) void {
        if (options.unreadable) |count| _ = count.fetchAdd(1, .monotonic);
    }
};

pub fn open(io: Io, path: []const u8, options: Options) !Discovery {
    return openDirectory(io, path, options) catch |err| {
        if (err != error.NotDir) return err;
        const stat = try Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
        if (stat.kind != .file) return error.NotFile;
        return .{ .dir = null, .prefix = path, .options = options };
    };
}

pub fn reopen(source: Discovery, io: Io) !Discovery {
    if (source.dir == null) return source;
    return openDirectory(io, if (source.prefix.len == 0) "." else source.prefix, source.options);
}

fn openDirectory(io: Io, path: []const u8, options: Options) !Discovery {
    const dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    const trimmed = std.mem.trimEnd(u8, path, "/");
    return .{
        .dir = dir,
        .prefix = if (std.mem.eql(u8, trimmed, ".")) "" else if (trimmed.len == 0) "/" else trimmed,
        .options = options,
    };
}

fn choose(targets: []const Target, path: []const u8, directory: bool) enum { skip, search, named } {
    if (targets.len == 0) return .search;
    for (targets) |target| if (below(target.path, path) != null) return .named;
    for (targets) |target| if (target.selects(path, directory)) return .search;
    return .skip;
}

const Job = struct {
    path: []const u8,
    rules: Ignore.Rules = .{},
    files: bool = false,
};

fn ancestors(io: Io, arena: Allocator, path: []const u8, global: []const Ignore.Rule) !Ignore.Rules {
    var parents: std.ArrayList([]const u8) = .empty;
    var repository: ?usize = null;
    var next: ?[]const u8 = path;
    while (next) |current| : (next = std.fs.path.dirname(current)) {
        if (repository == null) {
            const git = try std.fs.path.join(arena, &.{ current, ".git" });
            if (Io.Dir.cwd().access(io, git, .{})) |_| repository = current.len else |_| {}
        }
        if (current.len != path.len) try parents.append(arena, current);
    }
    const top = repository orelse std.math.maxInt(usize);
    var rules: Ignore.Rules = .{};
    while (parents.pop()) |parent| {
        const dir = Io.Dir.openDirAbsolute(io, parent, .{}) catch continue;
        defer dir.close(io);
        const base = if (parent.len == 1) 1 else parent.len + 1;
        rules = try rules.enter(arena, io, dir, base, global, .{
            .repository = parent.len == top,
            .gitignore = parent.len >= top,
            .ignore = true,
        });
    }
    return rules;
}

pub fn walk(source: Discovery, gpa: Allocator, io: Io, sink: anytype) !void {
    const dir = source.dir orelse return sink.append(source.prefix);
    defer dir.close(io);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const len = if (source.options.no_ignore) 0 else dir.realPath(io, &buf) catch 0;
    const root = std.mem.trimEnd(u8, buf[0..len], "/");
    const global = if (source.options.global_ignore) |path|
        try Ignore.read(arena.allocator(), io, Io.Dir.cwd(), path, true)
    else
        &.{};
    const rules: Ignore.Rules = if (root.len != 0) try ancestors(io, arena.allocator(), root, global) else .{};
    const Pool = Workers(@TypeOf(sink));
    const capacity = threads.count(source.options.thread_limit, source.max_threads + source.spare_threads);
    const queues = try gpa.alloc(Queue, capacity);
    @memset(queues, .{});
    defer {
        for (queues) |*queue| {
            while (queue.jobs.popFront()) |job| gpa.free(job.path);
            queue.jobs.deinit(gpa);
        }
        gpa.free(queues);
    }
    var pool: Pool = .{
        .io = io,
        .gpa = gpa,
        .arena = arena.allocator(),
        .source = source,
        .global = global,
        .root_len = root.len + 1,
        .sink = sink,
        .queues = queues,
        .limit = .init(@min(capacity, source.max_threads)),
    };
    try pool.push(0, .{ .path = root, .rules = rules });
    pool.run(0);
    try pool.group.await(io);
    if (pool.failure) |err| return err;
}

const Queue = struct {
    mutex: Io.Mutex align(std.atomic.cache_line) = .init,
    jobs: std.Deque(Job) = .empty,
};

const Worker = struct {
    const batch_size = 512;
    const read_size = 128;

    names: std.ArrayList(u8) = .empty,
    entries: std.ArrayList(struct { end: usize, directory: bool }) = .empty,
    stamps: []?Stamp = &.{},
    path: std.ArrayList(u8) = .empty,
    output: std.ArrayList(u8) = .empty,
    matches: std.ArrayList(u8) = .empty,

    fn deinit(w: *Worker, gpa: Allocator) void {
        w.names.deinit(gpa);
        w.entries.deinit(gpa);
        gpa.free(w.stamps);
        w.path.deinit(gpa);
        w.output.deinit(gpa);
        w.matches.deinit(gpa);
    }

    fn readBatch(w: *Worker, gpa: Allocator, io: Io, reader: *Io.Dir.Reader, bulk: *DarwinEntries, options: Options) !Ignore.Rules.Files {
        var entries: [read_size]Io.Dir.Entry = undefined;
        w.names.clearRetainingCapacity();
        w.entries.clearRetainingCapacity();
        var found: Ignore.Rules.Files = .{ .repository = false, .gitignore = false, .ignore = false };
        while (reader.state != .finished and w.entries.items.len < batch_size) {
            const start = w.entries.items.len;
            const n = if (macos)
                try bulk.read(io, reader, &entries, if (w.stamps.len > 0) w.stamps[start..] else null)
            else
                try reader.read(io, &entries);
            for (entries[0..n], start..) |entry, i| {
                const name = entry.name;
                if (name[0] == '.') {
                    if (std.mem.eql(u8, name, ".git")) found.repository = true;
                    if (std.mem.eql(u8, name, ".gitignore")) found.gitignore = true;
                    if (std.mem.eql(u8, name, ".ignore")) found.ignore = true;
                    if (!options.hidden and options.targets.len == 0) continue;
                }
                if (std.mem.findScalar(u8, name, '\n') != null) continue;
                const kind = if (entry.kind == .unknown)
                    (reader.dir.statFile(io, name, .{ .follow_symlinks = false }) catch continue).kind
                else
                    entry.kind;
                if (kind != .directory and kind != .file) continue;
                try w.names.appendSlice(gpa, name);
                if (macos and w.stamps.len > 0) w.stamps[w.entries.items.len] = w.stamps[i];
                try w.entries.append(gpa, .{ .end = w.names.items.len, .directory = kind == .directory });
            }
        }
        return if (reader.state == .finished) found else .{ .repository = true, .gitignore = true, .ignore = true };
    }
};

fn Workers(comptime Sink: type) type {
    return struct {
        const Pool = @This();
        const Output = @typeInfo(Sink).pointer.child;
        const reads_files = @hasDecl(Output, "readPaths");
        const can_stamp = macos and @hasDecl(Output, "appendStamped");
        const Local = struct {
            id: usize,
            busy: bool = false,
            listing: Worker = .{},
            reader: if (reads_files) ?*Output.Worker else void = if (reads_files) null else {},

            fn deinit(local: *Local, gpa: Allocator) void {
                local.listing.deinit(gpa);
                if (reads_files) {
                    if (local.reader) |reader| reader.destroy(gpa);
                }
            }
        };

        io: Io,
        gpa: Allocator,
        arena: Allocator,
        source: Discovery,
        global: []const Ignore.Rule,
        root_len: usize,
        sink: Sink,
        queues: []Queue,
        group: Io.Group = .init,
        mutex: Io.Mutex = .init,
        ready: Io.Condition = .init,
        pending: std.atomic.Value(usize) = .init(0),
        active: std.atomic.Value(usize) = .init(1),
        limit: std.atomic.Value(usize),
        busy_readers: std.atomic.Value(usize) = .init(0),
        started: usize = 1,
        failed: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,
        output_mutex: Io.Mutex = .init,
        output_error: ?anyerror = null,

        fn run(pool: *Pool, id: usize) void {
            var worker: Local = .{ .id = id };
            defer worker.deinit(pool.gpa);
            while (!pool.failed.load(.monotonic)) {
                if (pool.take(id)) |job| {
                    defer pool.gpa.free(job.path);
                    pool.visit(&worker, job) catch |err| {
                        pool.mutex.lockUncancelable(pool.io);
                        defer pool.mutex.unlock(pool.io);
                        if (pool.failure == null) pool.failure = err;
                        pool.failed.store(true, .monotonic);
                        pool.ready.broadcast(pool.io);
                        return;
                    };
                } else if (!pool.waitForWork()) break;
            }
        }

        fn take(pool: *Pool, id: usize) ?Job {
            var index = id;
            for (0..pool.queues.len) |_| {
                if (pool.pending.load(.monotonic) == 0) break;
                const queue = &pool.queues[index];
                queue.mutex.lockUncancelable(pool.io);
                defer queue.mutex.unlock(pool.io);
                const job = if (index == id) queue.jobs.popBack() else queue.jobs.popFront();
                if (job) |item| {
                    _ = pool.pending.fetchSub(1, .monotonic);
                    return item;
                }
                index = if (index + 1 == pool.queues.len) 0 else index + 1;
            }
            return null;
        }

        fn waitForWork(pool: *Pool) bool {
            pool.mutex.lockUncancelable(pool.io);
            defer pool.mutex.unlock(pool.io);
            _ = pool.active.fetchSub(1, .seq_cst);
            while (pool.failure == null and pool.pending.load(.seq_cst) == 0) {
                if (pool.active.load(.monotonic) == 0) {
                    pool.ready.broadcast(pool.io);
                    return false;
                }
                pool.ready.waitUncancelable(pool.io, &pool.mutex);
            }
            if (pool.failure != null) return false;
            _ = pool.active.fetchAdd(1, .monotonic);
            return true;
        }

        fn wake(pool: *Pool) void {
            if (pool.active.load(.seq_cst) >= pool.limit.load(.monotonic)) return;
            pool.mutex.lockUncancelable(pool.io);
            defer pool.mutex.unlock(pool.io);
            if (pool.started < pool.limit.load(.monotonic)) {
                const id = pool.started;
                pool.started += 1;
                _ = pool.active.fetchAdd(1, .monotonic);
                pool.group.concurrent(pool.io, run, .{ pool, id }) catch {
                    _ = pool.active.fetchSub(1, .monotonic);
                    pool.ready.signal(pool.io);
                };
            } else pool.ready.signal(pool.io);
        }

        fn readFiles(pool: *Pool, local: *Local, dir: ?Io.Dir, paths: []const u8) !void {
            try pool.sink.readPaths(&local.reader, dir, paths);
            if (pool.source.spare_threads == 0 or pool.limit.load(.monotonic) == pool.queues.len) return;
            const busy = local.reader.?.wantsMoreWorkers();
            if (busy == local.busy) return;
            local.busy = busy;
            if (busy) {
                const count = pool.busy_readers.fetchAdd(1, .monotonic) + 1;
                if (count * 2 >= pool.source.max_threads) pool.limit.store(pool.queues.len, .monotonic);
            } else {
                _ = pool.busy_readers.fetchSub(1, .monotonic);
            }
        }

        fn shareFiles(pool: *Pool, local: *Local, paths: []const u8) !bool {
            if (pool.pending.load(.monotonic) >= pool.source.max_threads) return false;
            try pool.push(local.id, .{ .path = paths, .files = true });
            pool.wake();
            return true;
        }

        fn push(pool: *Pool, id: usize, job: Job) !void {
            const copy = try pool.gpa.dupe(u8, job.path);
            errdefer pool.gpa.free(copy);
            const queue = &pool.queues[id];
            queue.mutex.lockUncancelable(pool.io);
            defer queue.mutex.unlock(pool.io);
            try queue.jobs.pushBack(pool.gpa, .{ .path = copy, .rules = job.rules, .files = job.files });
            _ = pool.pending.fetchAdd(1, .seq_cst);
        }

        fn visit(pool: *Pool, w: *Local, job: Job) !void {
            if (pool.source.options.canceled) |flag| if (flag.load(.monotonic)) return error.Canceled;
            if (reads_files and job.files) return pool.readFiles(w, null, job.path);
            if (job.path.len < pool.root_len) return pool.scan(w, pool.source.dir.?, job);
            const dir = pool.source.dir.?.openDir(pool.io, job.path[pool.root_len..], .{
                .iterate = true,
                .follow_symlinks = false,
            }) catch |err| switch (err) {
                error.FileNotFound, error.NotDir, error.SymLinkLoop => return,
                error.AccessDenied, error.PermissionDenied => return pool.source.options.countUnreadable(),
                else => |e| return e,
            };
            defer dir.close(pool.io);
            try pool.scan(w, dir, job);
        }

        fn scan(pool: *Pool, local: *Local, dir: Io.Dir, job: Job) !void {
            const w = &local.listing;
            const options = pool.source.options;
            if (can_stamp and pool.sink.stamps != null and w.stamps.len == 0)
                w.stamps = try pool.gpa.alloc(?Stamp, Worker.batch_size + Worker.read_size);
            const base = job.path.len + 1;
            w.path.clearRetainingCapacity();
            try w.path.appendSlice(pool.gpa, job.path);
            try w.path.append(pool.gpa, '/');
            var buf: [32768]u8 align(@alignOf(usize)) = undefined;
            var reader: Io.Dir.Reader = .init(dir, &buf);
            reader.state = .reading;
            var bulk: DarwinEntries = .{ .limit = pool.source.max_file_size };
            var rules = job.rules;
            var first = true;
            while (reader.state != .finished) {
                const found = try w.readBatch(pool.gpa, pool.io, &reader, &bulk, options);
                if (first and !options.no_ignore) {
                    rules = try rules.enter(pool.arena, pool.io, dir, base, pool.global, found);
                    first = false;
                }
                var start: usize = 0;
                var count: usize = 0;
                for (w.entries.items, 0..) |entry, i| {
                    const name = w.names.items[start..entry.end];
                    start = entry.end;
                    w.path.items.len = base;
                    try w.path.appendSlice(pool.gpa, name);
                    const path = w.path.items;
                    const choice = choose(options.targets, path[pool.root_len..], entry.directory);
                    if (choice == .skip) continue;
                    if (choice == .search and ((name[0] == '.' and !options.hidden) or rules.excludes(path, name, entry.directory))) continue;
                    if (entry.directory) {
                        try pool.push(local.id, .{ .path = path, .rules = rules });
                        pool.wake();
                        continue;
                    }
                    const prefix = pool.source.prefix;
                    try w.output.appendSlice(pool.gpa, prefix);
                    if (prefix.len > 0 and prefix[prefix.len - 1] != '/') try w.output.append(pool.gpa, '/');
                    try w.output.appendSlice(pool.gpa, path[pool.root_len..]);
                    try w.output.append(pool.gpa, '\n');
                    if (can_stamp and w.stamps.len != 0) {
                        w.stamps[count] = w.stamps[i];
                        count += 1;
                    }
                    if (w.output.items.len >= 32768) {
                        try pool.flush(local, dir, count);
                        count = 0;
                    }
                }
                try pool.flush(local, dir, count);
            }
        }

        fn processFiles(pool: *Pool, local: *Local, dir: Io.Dir, paths: []const u8) !void {
            const count = pool.source.max_threads;
            const chunk = paths.len / count / count;
            var rest = paths;
            while (count > 1 and rest.len > chunk) {
                const end = (std.mem.findScalarPos(u8, rest, chunk, '\n') orelse break) + 1;
                if (end == rest.len) break;
                if (!try pool.shareFiles(local, rest[0..end])) {
                    try pool.readFiles(local, dir, rest[0..end]);
                }
                rest = rest[end..];
            }
            try pool.readFiles(local, dir, rest);
        }

        fn flush(pool: *Pool, local: *Local, dir: Io.Dir, count: usize) !void {
            const w = &local.listing;
            if (w.output.items.len == 0) return;
            defer w.output.clearRetainingCapacity();
            if (reads_files) return pool.processFiles(local, dir, w.output.items);
            const filter = @hasDecl(Output, "filterPaths");
            const ready = filter and pool.source.max_threads > 1 and try pool.sink.filterPaths(pool.gpa, w.output.items, &w.matches);
            if (ready and w.matches.items.len == 0) return;
            pool.output_mutex.lockUncancelable(pool.io);
            defer pool.output_mutex.unlock(pool.io);
            if (pool.output_error) |err| return err;
            const result = if (can_stamp and count != 0)
                pool.sink.appendStamped(w.output.items, w.stamps[0..count])
            else if (filter and ready)
                pool.sink.writeBatch(w.matches.items)
            else
                pool.sink.append(w.output.items);
            result catch |err| {
                pool.output_error = err;
                return err;
            };
        }
    };
}

test {
    _ = Ignore;
}
