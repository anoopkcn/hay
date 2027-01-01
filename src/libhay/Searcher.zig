//! The parallel search. Worker tasks take chunks of lines from a shared
//! counter, reject most lines by their mask, score the rest, and add them to
//! the best hits of the search, which the workers share. Once enough good
//! hits are known, a line whose score bound is below them is counted as a
//! match without being scored. The set of matching lines is kept as a bitmap,
//! so that a query that extends the previous one searches only the lines
//! that matched.

const Searcher = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const literal = @import("literal.zig");
const match = @import("match.zig");
const Store = @import("Store.zig");
const Chunk = Store.Chunk;
const Grams = Store.Grams;
const ScoreCache = @import("ScoreCache.zig");
const threads = @import("threads.zig");

gpa: Allocator,
io: Io,
store: *const Store,
workers: []Worker,
/// The best hits of the search in progress, and those of the last search
/// that finished, best first.
best: std.ArrayList(Hit) = .empty,
result: std.ArrayList(Hit) = .empty,
/// Counters for `sortOrdered`, one for each value of a hit's score and one
/// for each value of its brevity.
counts: []u32 = &.{},
/// Cumulative line count before each chunk for the search in progress, used
/// to size and partition `best` in ordered searches.
chunk_starts: std.ArrayList(usize) = .empty,
/// Whether a search rejects lines by their masks before it scans them.
/// Computing the masks of a chunk costs more than one search of it saves,
/// so a caller that searches once turns this off.
use_masks: bool = true,
cache: ?ScoreCache = null,

/// The match bits of one chunk's lines.
const Words = [Chunk.max_lines / 64]u64;

pub const Hit = packed struct(u64) {
    /// The complement of the line's index, so that earlier lines rank higher.
    line_inverted: u32,
    /// What the line's length lacks to 65535, or 0 for a longer line.
    brevity: u16,
    score: u16,

    fn init(score: u32, len: usize, index: Store.LineIndex) Hit {
        const cap = std.math.maxInt(u16);
        return .{
            .score = @intCast(@min(score, cap)),
            .brevity = @intCast(cap - @min(len, cap)),
            .line_inverted = ~@as(u32, @bitCast(index)),
        };
    }

    pub fn line(hit: Hit) Store.LineIndex {
        return @bitCast(~hit.line_inverted);
    }

    fn rank(hit: Hit) u64 {
        return @bitCast(hit);
    }

    fn better(store: *const Store, a: Hit, b: Hit) bool {
        if (a.brevity == 0 and b.brevity == 0 and a.score == b.score) {
            const left = store.line(a.line()).len;
            const right = store.line(b.line()).len;
            if (left != right) return left < right;
        }
        return a.rank() > b.rank();
    }
};

/// The lines that matched a query, one bit per line.
pub const MatchSet = struct {
    const Columns = struct {
        starts: [][Chunk.max_lines / 64]u32,
        values: []u32,
        used: std.atomic.Value(usize) = .init(0),

        fn save(cols: *Columns, chunk: usize, word: usize, values: []const u32) void {
            const start = cols.used.fetchAdd(values.len, .monotonic);
            cols.starts[chunk][word] = @intCast(start);
            @memcpy(cols.values[start..][0..values.len], values);
        }
    };

    columns: ?Columns = null,
    bits: []Words = &.{},
    matched: []u32 = &.{},
    /// For each chunk, how many of its lines the search looked at. Lines that
    /// arrived later are not in the set either way.
    covered: []u32 = &.{},
    chunk_count: u32 = 0,
    count: u64 = 0,
    examined: u64 = 0,

    pub fn deinit(set: *MatchSet, gpa: Allocator) void {
        if (set.columns) |cols| {
            gpa.free(cols.starts);
            gpa.free(cols.values);
        }
        gpa.free(set.bits);
        gpa.free(set.matched);
        gpa.free(set.covered);
        set.* = undefined;
    }

    pub fn keepColumns(set: *MatchSet, gpa: Allocator, store: *const Store) !void {
        assert(set.columns == null);
        const starts = try gpa.alloc([Chunk.max_lines / 64]u32, store.chunkSlice().len);
        errdefer gpa.free(starts);
        set.columns = .{ .starts = starts, .values = try gpa.alloc(u32, store.lineCount()) };
    }

    pub fn column(set: *const MatchSet, index: Store.LineIndex) u32 {
        assert(set.contains(index));
        const word = index.pos / 64;
        const earlier = set.bits[index.chunk][word] & firstBits(index.pos % 64);
        const cols = &set.columns.?;
        return cols.values[cols.starts[index.chunk][word] + @popCount(earlier)];
    }

    fn reserve(set: *MatchSet, gpa: Allocator, chunk_count: usize) Allocator.Error!void {
        if (set.covered.len >= chunk_count) return;
        const n = @max(chunk_count, set.covered.len * 2);
        set.bits = try gpa.realloc(set.bits, n);
        set.matched = try gpa.realloc(set.matched, n);
        set.covered = try gpa.realloc(set.covered, n);
    }

    pub fn contains(set: *const MatchSet, index: Store.LineIndex) bool {
        const bit: u6 = @truncate(index.pos);
        return set.bits[index.chunk][index.pos / 64] >> bit & 1 != 0;
    }
};

const HitRange = struct {
    min_score: u16 = std.math.maxInt(u16),
    max_score: u16 = 0,
    min_brev: u16 = std.math.maxInt(u16),
    max_brev: u16 = 0,

    inline fn add(r: *HitRange, hit: Hit) void {
        r.min_score = @min(r.min_score, hit.score);
        r.max_score = @max(r.max_score, hit.score);
        r.min_brev = @min(r.min_brev, hit.brevity);
        r.max_brev = @max(r.max_brev, hit.brevity);
    }

    fn merge(r: *HitRange, other: HitRange) void {
        r.min_score = @min(r.min_score, other.min_score);
        r.max_score = @max(r.max_score, other.max_score);
        r.min_brev = @min(r.min_brev, other.min_brev);
        r.max_brev = @max(r.max_brev, other.max_brev);
    }
};

const Worker = struct {
    matcher: match.Matcher = .{},
    /// Hits found since the worker last moved its own to the job's. It does
    /// that at the end of every chunk, so the hits of one chunk always fit.
    batch: [Chunk.max_lines]Hit = undefined,
    batch_len: usize = 0,
    count: u64 = 0,
    range: HitRange = .{},
    /// How the tighter bound did on the last lines it was tried on, and how
    /// many lines go without it because it ruled out too few of them.
    bound: struct {
        tried: u32 = 0,
        ruled_out: u32 = 0,
        resting: u32 = 0,
    } = .{},

    /// The tighter bound is judged over this many lines. It costs about a
    /// third of what scoring does, so it must rule out more than a third of
    /// them. Otherwise it rests for several times as many lines, so that a
    /// query it cannot help pays little for it.
    const bound_window = 256;
    const bound_rest = 4 * bound_window;
};

/// What the workers of one search share.
const Job = struct {
    store: *const Store,
    chunks: []const *Chunk,
    query: *const match.Query,
    base: ?*const MatchSet,
    out: *MatchSet,
    limit: usize,
    same_query: bool,
    /// For an ordered search, `chunk_starts[c]` is where chunk `c`'s hits
    /// start in `best`, and `chunk_starts[c + 1] - chunk_starts[c]` is how
    /// many lines of chunk `c` this search inspects.
    chunk_starts: []const usize,
    /// Every hit is kept, so each chunk's hits go to a place of their own in
    /// `best`, where they lie in input order.
    ordered: bool,
    columns: ?*MatchSet.Columns = null,
    use_masks: bool,
    gram: ?Gram,
    fixed: ?Fixed,
    cache: ?*ScoreCache,
    reuse: bool,
    io: Io,
    canceled: *const std.atomic.Value(bool),
    next: std.atomic.Value(usize) = .init(0),
    mutex: Io.Mutex = .init,
    /// The best `limit` hits of all workers so far, a min-heap once it is
    /// full, so that most hits are dismissed by one comparison with the
    /// worst one kept. Guarded by `mutex`. It has room for every hit it can
    /// come to hold.
    best: *std.ArrayList(Hit),
    /// The rank of the worst hit in `best` once that is full, and 0 before.
    /// No worse hit can be in the result.
    floor: std.atomic.Value(u64) = .init(0),
};

/// A `count` of 0 uses every CPU that the thread limit allows.
pub fn init(gpa: Allocator, io: Io, store: *const Store, count: usize) Allocator.Error!Searcher {
    const n = if (count != 0) count else threads.count(store.thread_limit, std.math.maxInt(usize));
    const workers = try gpa.alloc(Worker, n);
    for (workers) |*w| w.* = .{};
    return .{ .gpa = gpa, .io = io, .store = store, .workers = workers };
}

pub fn deinit(s: *Searcher) void {
    if (s.cache) |*cache| cache.deinit();
    s.gpa.free(s.workers);
    s.gpa.free(s.counts);
    s.chunk_starts.deinit(s.gpa);
    s.best.deinit(s.gpa);
    s.result.deinit(s.gpa);
    s.* = undefined;
}

/// Searches the lines read so far and returns the best `limit` hits, best
/// first. The slice is valid until the next search. `out` receives the set of
/// every matching line.
///
/// `base` may be the set of an earlier query that the new query extends. Then
/// only its lines, and lines that arrived after it, are searched.
///
/// `same_query` says that `base` is the set of the last search this searcher
/// finished with this query and, for ranked hits, the same limit. Only
/// the lines that arrived after it are searched.
///
/// Returns null when `canceled` was set during the search. `out` is then
/// incomplete unless the search was extending it in place.
///
/// Asserts that the query is not empty and only `same_query` updates `base` in place. Assumes
/// that no other search runs on the store, because the workers fill in the
/// line masks of the chunks they visit.
pub fn search(
    s: *Searcher,
    query: *const match.Query,
    base: ?*const MatchSet,
    out: *MatchSet,
    limit: usize,
    same_query: bool,
    canceled: *const std.atomic.Value(bool),
) (Allocator.Error || Io.Cancelable)!?[]const Hit {
    assert(!query.isEmpty());
    assert(base != out or same_query);
    assert(limit > 0);
    assert(!same_query or base != null);
    const chunks = s.store.chunkSlice();
    const in_place = base == out;
    const keep_hits = same_query and (query.isRanked() or s.result.items.len == @min(limit, base.?.count));
    var start: usize = if (same_query) base.?.chunk_count else 0;
    if (start != 0 and base.?.covered[start - 1] != chunks[start - 1].count.load(.acquire)) start -= 1;
    if (in_place and start == chunks.len) {
        if (canceled.load(.monotonic)) return null;
        if (!keep_hits) try s.repage(out, limit);
        return s.result.items;
    }

    const reuse = query.len != 0 and base != null and s.cache != null and s.cache.?.canExtend(&query.terms[0]);
    if (s.cache) |*cache| cache.term = null;
    const use_masks = s.use_masks and query.isRanked();
    const learn_grams = s.use_masks and base == null and Grams.useful(query);
    try out.reserve(s.gpa, chunks.len);
    const previous = if (same_query) base.?.* else undefined;
    const growing = same_query and start < previous.chunk_count;
    const saved_bits = if (in_place and growing) previous.bits[start] else undefined;
    const saved_covered = if (growing) previous.covered[start] else 0;
    const saved_matched = if (growing) previous.matched[start] else 0;
    var rollback = in_place;
    defer if (rollback) {
        out.* = previous;
        if (growing) {
            out.bits[start] = saved_bits;
            out.covered[start] = saved_covered;
            out.matched[start] = saved_matched;
        }
    };
    const prior = if (in_place) &previous else base;
    out.chunk_count = @intCast(chunks.len);
    out.count = 0;

    // Snapshot each chunk's line count once so that ordered searches place
    // every chunk's hits tightly in `best` without over-allocating for
    // partially filled chunks.
    try s.chunk_starts.resize(s.gpa, chunks.len + 1);
    var total_lines: usize = 0;
    if (same_query) {
        total_lines = @intCast(previous.examined - saved_covered);
        out.count = previous.count - saved_matched;
        if (!in_place) {
            @memcpy(out.bits[0..start], previous.bits[0..start]);
            @memcpy(out.covered[0..start], previous.covered[0..start]);
            @memcpy(out.matched[0..start], previous.matched[0..start]);
        }
    }
    for (chunks[start..], start..) |chunk, i| {
        s.chunk_starts.items[i] = total_lines;
        const n = chunk.count.load(.acquire);
        total_lines += n;
        if (use_masks) try chunk.allocateMasks(s.store.gpa);
        if (!query.content or n != Chunk.max_lines or chunk.index != null or chunk.gram_index != null or chunk.compact_grams != null) continue;
        if (use_masks) {
            chunk.index = try s.store.gpa.create(Chunk.Index);
            chunk.index.?.ready = 0;
        } else if (learn_grams) {
            chunk.gram_scans +|= 1;
            if (chunk.gram_scans >= 3 + i % 8) chunk.reserveBlockIndex(s.store.gpa, n, s.store.gram_size);
        }
    }
    s.chunk_starts.items[chunks.len] = total_lines;
    out.examined = total_lines;
    if (same_query and start == chunks.len) {
        if (canceled.load(.monotonic)) return null;
        if (!keep_hits) try s.repage(out, limit);
        return s.result.items;
    }
    if (total_lines == 0) {
        out.chunk_count = 0;
        if (canceled.load(.monotonic)) return null;
        s.result.clearRetainingCapacity();
        return s.result.items;
    }

    // Room for every hit that can be kept, so that no worker allocates.
    if (out.columns) |*cols| {
        assert(base == null and query.content and query.isRanked() and limit >= total_lines);
        assert(cols.starts.len == chunks.len and cols.values.len == total_lines);
        cols.used.store(0, .monotonic);
    }
    const ordered = query.isRanked() and total_lines > 256 and limit >= total_lines and !same_query;
    s.best.clearRetainingCapacity();
    try s.best.ensureTotalCapacity(s.gpa, @min(limit, total_lines));
    const eligible = !ordered and !same_query and total_lines >= Chunk.max_lines and
        query.len == 1 and query.terms[0].len >= 2 and query.terms[0].continuations == 0;
    var job: Job = .{
        .store = s.store,
        .chunks = chunks,
        .query = query,
        .base = prior,
        .next = .init(start),
        .out = out,
        .limit = limit,
        .same_query = same_query,
        .chunk_starts = s.chunk_starts.items,
        .ordered = ordered,
        .columns = if (out.columns) |*cols| cols else null,
        .use_masks = use_masks,
        .gram = if (s.use_masks and !query.isRanked()) Gram.required(query) else null,
        .fixed = Fixed.fromQuery(query),
        .cache = if (eligible and s.cache != null) &s.cache.? else null,
        .reuse = reuse,
        .io = s.io,
        .canceled = canceled,
        .best = &s.best,
    };
    if (keep_hits) {
        // The hits of the last search are still the best among its lines.
        s.best.appendSliceAssumeCapacity(s.result.items);
        if (query.isRanked() and s.best.items.len == limit) heapify(&job);
    }
    const work_items = chunks.len - start;
    const workers = s.workers[0..@min(s.workers.len, work_items)];
    for (workers) |*w| {
        w.batch_len = 0;
        w.count = 0;
        w.range = .{};
        w.bound = .{};
    }

    var group: Io.Group = .init;
    for (workers[1..]) |*w| {
        // Without a free thread, the remaining workers get no chunks and the
        // ones that run take them all.
        group.concurrent(s.io, work, .{ &job, w }) catch break;
    }
    work(&job, &workers[0]);
    try group.await(s.io);
    if (canceled.load(.monotonic)) return null;

    if (job.cache) |cache| cache.term = query.terms[0];
    for (workers) |*w| out.count += w.count;
    if (!query.isRanked()) {
        s.collect(out, limit, if (keep_hits) start else 0, if (keep_hits) saved_covered else 0);
    } else if (ordered and out.count != 0) {
        try s.sortOrdered(workers, out.matched[0..out.chunk_count], @intCast(out.count), query.history);
        rollback = false;
        return s.result.items;
    } else {
        std.mem.sortUnstable(Hit, s.best.items, s.store, Hit.better);
    }
    // The hits of the last search that finished stay in `result` until the
    // next one finishes, canceled searches or not.
    rollback = false;
    std.mem.swap(std.ArrayList(Hit), &s.best, &s.result);
    return s.result.items;
}

pub const pipe_workers = 12;

fn rankChunk(w: *Worker, chunk: *const Chunk, c: usize, q: *const match.Query) void {
    w.batch_len = 0;
    for (0..chunk.count.load(.acquire)) |pos| {
        const line = chunk.line(pos);
        const score = w.matcher.score(q, line) orelse continue;
        const bonus = if (q.history) recencyBonus(chunk.first_line + pos) else 0;
        const index: Store.LineIndex = .{ .chunk = @intCast(c), .pos = @intCast(pos) };
        const hit: Hit = .init(score + bonus, if (q.history) 0 else line.len, index);
        w.range.add(hit);
        w.batch[w.batch_len] = hit;
        w.batch_len += 1;
    }
}

pub fn rankPipe(s: *Searcher, store: *Store, file: Io.File, q: *const match.Query) ![]const Hit {
    assert(s.store == store and q.isRanked() and !q.content);
    assert(s.workers.len > 1 and s.workers.len <= pipe_workers);
    s.best.clearRetainingCapacity();
    s.chunk_starts.clearRetainingCapacity();
    const workers = s.workers[1..];
    for (workers) |*w| w.range = .{};
    var pending: [pipe_workers - 1]?Io.Future(void) = @splat(null);
    defer for (&pending) |*task| {
        if (task.*) |*t| t.await(s.io);
    };
    var done: usize = 0;
    var sent: usize = 0;
    var eof = false;
    while (true) {
        const sealed = store.chunkSlice().len - @intFromBool(!eof);
        if (sent == sealed and !eof) {
            eof = try store.readUntil(s.io, file, sent + 2);
            continue;
        }
        if (sent - done == workers.len or sent == sealed) {
            if (done == sent) break;
            const i = done % workers.len;
            if (pending[i]) |*task| task.await(s.io);
            const w = &workers[i];
            try s.best.appendSlice(s.gpa, w.batch[0..w.batch_len]);
            done += 1;
            continue;
        }
        const i = sent % workers.len;
        const chunk = store.chunks[sent];
        pending[i] = s.io.concurrent(rankChunk, .{ &workers[i], chunk, sent, q }) catch blk: {
            rankChunk(&workers[i], chunk, sent, q);
            break :blk null;
        };
        sent += 1;
    }
    const total = s.best.items.len;
    if (total == 0) return s.best.items;
    try s.chunk_starts.append(s.gpa, 0);
    try s.sortOrdered(workers, &.{@intCast(total)}, total, q.history);
    return s.result.items;
}

fn repage(s: *Searcher, set: *const MatchSet, limit: usize) !void {
    s.best.clearRetainingCapacity();
    try s.best.ensureTotalCapacity(s.gpa, @intCast(@min(set.count, limit)));
    s.collect(set, limit, 0, 0);
    std.mem.swap(std.ArrayList(Hit), &s.best, &s.result);
}

fn collect(s: *Searcher, set: *const MatchSet, limit: usize, start: usize, skip: usize) void {
    const wanted = @min(limit, set.count);
    if (s.best.items.len == wanted) return;
    for (start..set.chunk_count) |c| {
        if (set.matched[c] == 0) continue;
        const first = if (c == start) skip else 0;
        for (first / 64..set.bits[c].len) |word| {
            var bits = set.bits[c][word] & ~firstBits(first -| word * 64);
            while (bits != 0) : (bits &= bits - 1) {
                const pos = word * 64 + @ctz(bits);
                s.best.appendAssumeCapacity(.init(0, 0, .{ .chunk = @intCast(c), .pos = @intCast(pos) }));
                if (s.best.items.len == wanted) return;
            }
        }
    }
}

const Fixed = struct {
    text: []const u8,
    fold: bool,

    fn fromQuery(query: *const match.Query) ?Fixed {
        const fixed: Fixed = if (query.literal_text) |text|
            .{ .text = text, .fold = query.ignore_case }
        else if (query.regex) |re| regex: {
            break :regex .{ .text = re.fixedText() orelse return null, .fold = re.fold };
        } else return null;
        if (fixed.text.len == 0 or std.mem.findScalar(u8, fixed.text, '\n') != null) return null;
        return fixed;
    }
};

const Scan = struct {
    selector: match.Regex.Filter.Selector = .{},
    regex: ?*match.Regex.Matcher,
};

fn work(job: *Job, w: *Worker) void {
    var matcher: match.Regex.Matcher = undefined;
    var scan: Scan = .{ .regex = job.query.regexMatcher(&matcher) };
    while (!job.canceled.load(.monotonic)) {
        const c = job.next.fetchAdd(1, .monotonic);
        if (c >= job.chunks.len) return;
        if (job.query.isRanked()) searchChunk(job, w, c, true, undefined) else searchChunk(job, w, c, false, &scan);
    }
}

/// A word with its first `n` bits set.
fn firstBits(n: usize) u64 {
    return if (n >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(n)) - 1;
}

fn lineAt(chunk: *const Chunk, first: usize, count: usize, at: usize) usize {
    var i = first;
    if (i + 8 < count and chunk.offsets[i + 8] <= at) {
        i += 8;
        var high = count;
        while (i + 1 < high) {
            const mid = i + (high - i) / 2;
            if (chunk.offsets[mid] <= at) i = mid else high = mid;
        }
    } else while (chunk.offsets[i + 1] <= at) i += 1;
    return i;
}

const Gram = struct {
    text: [3]u8,
    fold: bool,

    fn required(query: *const match.Query) ?Gram {
        if (query.literal_text) |text| {
            if (text.len < 3) return null;
            return .{ .text = text[0..3].*, .fold = query.ignore_case };
        }
        const re = query.regex orelse return null;
        for (re.filter.probes[0..re.filter.count]) |*probe| {
            if (probe.count == 1 and probe.len >= 3) return .{ .text = probe.texts[0][0..3].*, .fold = re.fold };
        }
        return null;
    }

    fn candidates(gram: Gram, chunk: *Chunk, count: u32, build: bool) ?Words {
        if (count < 128) return null;
        const key: u32 = @bitCast(gram.text ++ [_]u8{@intFromBool(gram.fold)});
        const saved = &chunk.gram;
        if (saved.covered != count or saved.key != key) {
            if (!build) return null;
            const end = chunk.offsets[count] - 1;
            var i: usize = 0;
            saved.len = 0;
            while (i < count) {
                const start = chunk.offsets[i];
                const at = literal.first(chunk.slab[start..end], &gram.text, gram.fold) orelse break;
                if (saved.len == saved.positions.len) {
                    saved.len += 1;
                    break;
                }
                i = lineAt(chunk, i, count, start + at);
                saved.positions[saved.len] = @intCast(i);
                saved.len += 1;
                i += 1;
            }
            saved.key = key;
            saved.covered = @intCast(count);
        }
        if (saved.len > saved.positions.len) return null;
        var words: Words = @splat(0);
        for (saved.positions[0..saved.len]) |i| words[i / 64] |= @as(u64, 1) << @intCast(i % 64);
        return words;
    }
};

const Candidates = struct {
    words: Words,
    exact: bool = false,
};

fn scanCandidates(scan: *Scan, job: *const Job, chunk: *Chunk, first: usize, count: u32, blocks: u64) ?Candidates {
    if (first == count) return null;
    var sample = blocks;
    const from_line, const to_line = Grams.nextRun(&sample, count) orelse return null;
    const data = chunk.slab[chunk.offsets[@max(first, from_line)] .. chunk.offsets[to_line] - 1];
    const re = job.query.regex;
    const literals = if (re) |r| if (r.literals) |*set| set else null else null;
    const probe = if (job.fixed != null or literals != null) null else blk: {
        const regex = re orelse return null;
        break :blk scan.selector.choose(&regex.filter, data, regex.fold) orelse return null;
    };
    const lines = if (job.fixed) |fixed| scan.selector.fixed.lines(data, fixed.text, fixed.fold) else undefined;
    var words: Words = @splat(0);
    var remaining = blocks;
    while (Grams.nextRun(&remaining, count)) |run| {
        const from, const to = run;
        var i = @max(first, from);
        while (i < to) {
            const start = chunk.offsets[i];
            const rest = chunk.slab[start .. chunk.offsets[to] - 1];
            const at = if (literals) |set|
                (set.find(rest) orelse break).start
            else if (probe) |p|
                scan.selector.find(p, rest, re.?.fold) orelse break
            else
                lines.locate(rest) orelse break;
            i = lineAt(chunk, i, to, start + at);
            words[i / 64] |= @as(u64, 1) << @intCast(i % 64);
            i += 1;
        }
    }
    if (first == 0 and count == Chunk.max_lines and blocks == Grams.all) {
        if (probe) |p| if (p.* == .structure) {
            const rows: @Vector(64, u64) = words;
            chunk.structures.remember(p.structure, @bitCast(rows != @as(@Vector(64, u64), @splat(0))));
        };
    }
    return .{ .words = words, .exact = probe == null };
}

fn recencyBonus(position: usize) u32 {
    return 8 -| std.math.log2_int(usize, position + 1);
}

fn searchChunk(job: *Job, w: *Worker, c: usize, comptime ranked: bool, scan: *Scan) void {
    const chunk = job.chunks[c];
    const count: u32 = @intCast(job.chunk_starts[c + 1] - job.chunk_starts[c]);
    const batch = if (job.ordered) job.best.items.ptr[job.chunk_starts[c]..][0..count] else &w.batch;
    if (job.use_masks) chunk.ensureMasks(count);
    const wanted: @Vector(64, u64) = @splat(job.query.mask);
    var known_words: ?*const Words = null;
    var known_count: usize = 0;
    if (job.base) |base| {
        if (c < base.chunk_count) {
            known_words = &base.bits[c];
            known_count = base.covered[c];
        }
    }
    const narrow = job.query.content and known_count == count;
    const gram_blocks = if (!ranked and known_count == 0) chunk.selectBlocks(job.query) else null;
    var blocks = gram_blocks orelse Grams.all;
    if (!ranked and known_count == 0 and count == Chunk.max_lines) {
        if (job.query.regex) |re| blocks &= chunk.structures.select(&re.filter);
    }
    if (blocks == 0) {
        job.out.bits[c] = @splat(0);
        job.out.matched[c] = 0;
        job.out.covered[c] = count;
        return;
    }
    const masked = job.use_masks or (job.query.literal_text != null and chunk.masked >= count and blocks == Grams.all);
    const indexed = if (job.query.content and !narrow and masked) chunk.index else null;
    const gram = if (!ranked and gram_blocks == null and indexed == null and known_count == 0 and job.gram != null)
        job.gram.?.candidates(chunk, count, !masked)
    else
        null;
    const selected: ?Candidates = if (indexed) |index|
        .{ .words = index.intersect(chunk, job.query.mask) }
    else if (gram) |words|
        .{ .words = words }
    else if (!ranked and !masked and (known_count == 0 or job.same_query))
        scanCandidates(scan, job, chunk, known_count, count, blocks)
    else
        null;

    const sample = if (job.cache) |cache| cache.sampleChunk(job.io, c, count, job.reuse) else null;
    var block: ?*ScoreCache.Block = null;
    var reused: usize = 0;
    if (sample != null) _ = w.matcher.takeScoringPassCount();
    var matched: u64 = 0;
    for (&job.out.bits[c], 0..) |*out_word, word| {
        const first = word * 64;
        const n = @min(64, count -| first);
        // Lines the base set covers are candidates only if they are in it.
        // When it is the set of this same query, they are matches already,
        // and their hits are in.
        const n_known = @min(n, known_count -| first);
        var candidates = firstBits(n) & ~firstBits(n_known);
        if (!ranked and (blocks >> @intCast(word)) & 1 == 0) candidates = 0;
        var columns: [64]u32 = undefined;
        var saved: usize = 0;
        var found: u64 = 0;
        if (known_words) |known| {
            const known_bits = known[word] & firstBits(n_known);
            if (job.same_query) found = known_bits else candidates |= known_bits;
        }
        if (job.query.content) {
            if (job.canceled.load(.monotonic)) return;
            candidates &= ~chunk.retired[word];
        }
        if (selected) |*set| {
            candidates &= set.words[word];
            if (!ranked and set.exact) {
                found |= candidates;
                candidates = 0;
            }
        } else if (masked and candidates != 0 and (!narrow or @popCount(candidates) > 4)) {
            // One comparison per line rejects those that lack a query
            // character.
            const masks: @Vector(64, u64) = chunk.masks.?[first..][0..64].*;
            candidates &= @bitCast((masks & wanted) == wanted);
        }

        if (word == ScoreCache.sample_words and sample != null) {
            block = sample.?.activate(job.io, w.matcher.takeScoringPassCount());
        }
        const previous = if (block) |b| b.reusableBits(word) else 0;
        var cached: u64 = 0;
        const floor = job.floor.load(.monotonic);
        while (candidates != 0) : (candidates &= candidates - 1) {
            const bit: u6 = @intCast(@ctz(candidates));
            const pos = first + bit;
            const line = chunk.line(pos);
            const index: Store.LineIndex = .{ .chunk = @intCast(c), .pos = @intCast(pos) };
            if (!ranked) {
                if (scan.regex) |m| {
                    if (!m.matches(line)) continue;
                } else if (job.query.findRange(line) == null) continue;
                found |= @as(u64, 1) << bit;
                continue;
            }
            if (!w.matcher.locate(job.query, line)) continue;
            const len = if (job.query.history) 0 else line.len;
            const bonus = if (job.query.history) recencyBonus(job.chunk_starts[c] + pos) else 0;
            found |= @as(u64, 1) << bit;
            var bounded = false;
            if (floor != 0) {
                // Without its mask, a line is taken to have every character.
                const mask = if (job.use_masks) chunk.masks.?[pos] else ~@as(u64, 0);
                const bound = match.upperBound(job.query, line, mask) + bonus;
                if (Hit.better(job.store, @bitCast(floor), Hit.init(bound, len, index))) continue;
                // That bound is the same for most lines, so it rules a line
                // out only when the floor is a perfect score. This one knows
                // where the characters can be.
                if (w.bound.resting > 0) {
                    w.bound.resting -= 1;
                } else {
                    bounded = true;
                    const tighter = w.matcher.boundLocated(job.query, line, mask) + bonus;
                    const ruled_out = Hit.better(job.store, @bitCast(floor), Hit.init(tighter, len, index));
                    w.bound.tried += 1;
                    w.bound.ruled_out += @intFromBool(ruled_out);
                    if (w.bound.tried == Worker.bound_window) {
                        if (w.bound.ruled_out * 3 < w.bound.tried) w.bound.resting = Worker.bound_rest;
                        w.bound.tried = 0;
                        w.bound.ruled_out = 0;
                    }
                    if (ruled_out) continue;
                }
            }
            const score = if (job.columns != null) score: {
                const value = w.matcher.scoreAndColumn(job.query, line, &columns[saved]);
                saved += 1;
                break :score value;
            } else if (block) |b| score: {
                const row = b.row(pos);
                const flag = @as(u64, 1) << bit;
                const reuse = previous & flag != 0;
                reused += @intFromBool(reuse);
                const value = w.matcher.scoreCached(job.query, line, bounded, row, reuse);
                if (row.usable()) cached |= flag;
                break :score value;
            } else if (sample != null and word < ScoreCache.sample_words)
                w.matcher.scoreCached(job.query, line, bounded, null, false)
            else
                w.matcher.scoreLocated(job.query, line, bounded);
            const hit: Hit = .init(score + bonus, len, index);
            if (floor != 0 and Hit.better(job.store, @bitCast(floor), hit)) continue;
            if (job.ordered) w.range.add(hit);
            batch[w.batch_len] = hit;
            w.batch_len += 1;
        }
        if (block) |b| b.valid[word] = cached;
        if (saved != 0) job.columns.?.save(c, word, columns[0..saved]);
        out_word.* = found;
        matched += @popCount(found);
        // Hits that can raise the floor go in at once, since a higher floor
        // spares every worker the scoring of more lines: enough hits to
        // fill the heap, or any hit once it is full.
        if (ranked and !job.ordered and w.batch_len != 0 and (floor != 0 or w.batch_len >= job.limit)) {
            flush(job, w);
        }
    }
    if (block) |b| b.finish(w.matcher.takeScoringPassCount(), reused);
    job.out.matched[c] = @intCast(matched);
    job.out.covered[c] = count;
    w.count += matched;
    if (!ranked) return;
    if (job.ordered) {
        assert(w.batch_len == matched);
        w.batch_len = 0;
    } else {
        flush(job, w);
    }
}

comptime {
    assert(@bitSizeOf(@FieldType(Hit, "score")) == 16);
    assert(@bitSizeOf(@FieldType(Hit, "brevity")) == 16);
}

/// Turns the number of hits with each value into where the hits with that
/// value start, the largest value first.
fn startsFromCounts(counts: []u32) void {
    var start: u32 = 0;
    var value = counts.len;
    while (value > 0) {
        value -= 1;
        const n = counts[value];
        counts[value] = start;
        start += n;
    }
}

fn ensureCounts(s: *Searcher, needed: usize) Allocator.Error![]u32 {
    if (s.counts.len < needed) {
        s.gpa.free(s.counts);
        s.counts = &.{};
        s.counts = try s.gpa.alloc(u32, needed);
    }
    return s.counts[0..needed];
}

fn sortOrdered(s: *Searcher, workers: []const Worker, matched: []const u32, total: usize, history: bool) Allocator.Error!void {
    try s.result.resize(s.gpa, total);
    const first_pass = s.result.items;
    if (total <= 1024) {
        var next: usize = 0;
        for (matched, 0..) |n, c| {
            @memcpy(first_pass[next..][0..n], s.best.items.ptr[s.chunk_starts.items[c]..][0..n]);
            next += n;
        }
        assert(next == total);
        std.mem.sortUnstable(Hit, first_pass, s.store, Hit.better);
        return;
    }
    var range: HitRange = .{};
    for (workers) |*w| range.merge(w.range);
    const score_span = @as(usize, range.max_score) - range.min_score + 1;
    const brev_span = @as(usize, range.max_brev) - range.min_brev + 1;
    const combined_limit = 16384;
    if (!history and range.min_brev > 0 and score_span * brev_span <= combined_limit) {
        const counts = try s.ensureCounts(score_span * brev_span);
        @memset(counts, 0);
        for (matched, 0..) |n, c| {
            const place = s.best.items.ptr[s.chunk_starts.items[c]..];
            for (place[0..n]) |hit| {
                counts[@as(usize, hit.score - range.min_score) * brev_span + (hit.brevity - range.min_brev)] += 1;
            }
        }
        startsFromCounts(counts);
        for (matched, 0..) |n, c| {
            const place = s.best.items.ptr[s.chunk_starts.items[c]..];
            for (place[0..n]) |hit| {
                const at = &counts[@as(usize, hit.score - range.min_score) * brev_span + (hit.brevity - range.min_brev)];
                first_pass[at.*] = hit;
                at.* += 1;
            }
        }
        return;
    }

    const needed = if (history) score_span else score_span + brev_span;
    const buf = try s.ensureCounts(needed);
    const by_score = s.best.allocatedSlice()[0..total];
    const scores = buf[0..score_span];
    const brevities = if (history) buf[0..0] else buf[score_span..needed];
    @memset(scores, 0);
    if (!history) @memset(brevities, 0);

    for (matched, 0..) |n, c| {
        const place = s.best.items.ptr[s.chunk_starts.items[c]..];
        for (place[0..n]) |hit| {
            scores[hit.score - range.min_score] += 1;
            if (!history) brevities[hit.brevity - range.min_brev] += 1;
        }
    }
    startsFromCounts(scores);
    if (!history) startsFromCounts(brevities);
    const first_long = if (history or range.min_brev > 0) total else brevities[0];
    for (matched, 0..) |n, c| {
        const place = s.best.items.ptr[s.chunk_starts.items[c]..];
        for (place[0..n]) |hit| {
            const at = if (history) &scores[hit.score - range.min_score] else &brevities[hit.brevity - range.min_brev];
            first_pass[at.*] = hit;
            at.* += 1;
        }
    }
    if (history) return;
    if (first_long < total) std.mem.sortUnstable(Hit, first_pass[first_long..], s.store, Hit.better);
    for (first_pass) |hit| {
        by_score[scores[hit.score - range.min_score]] = hit;
        scores[hit.score - range.min_score] += 1;
    }
    s.best.items.len = total;
    std.mem.swap(std.ArrayList(Hit), &s.best, &s.result);
}

/// Moves the worker's hits to the job's best hits.
fn flush(job: *Job, w: *Worker) void {
    var batch: []const Hit = w.batch[0..w.batch_len];
    if (batch.len == 0) return;
    w.batch_len = 0;
    job.mutex.lockUncancelable(job.io);
    defer job.mutex.unlock(job.io);

    const best = job.best;
    const room = job.limit - best.items.len;
    if (room > 0) {
        // Not full yet: hits are only collected.
        const fitting = batch[0..@min(room, batch.len)];
        best.appendSliceAssumeCapacity(fitting);
        batch = batch[fitting.len..];
        if (fitting.len < room) return;
        heapify(job);
    }
    const heap = best.items;
    for (batch) |hit| {
        if (!Hit.better(job.store, hit, heap[0])) continue;
        heap[0] = hit;
        siftDown(job.store, heap, 0);
    }
    job.floor.store(heap[0].rank(), .monotonic);
}

/// Makes a heap of the job's best hits, which have just come to `limit`, and
/// sets the floor. Assumes that no other thread uses them meanwhile.
fn heapify(job: *Job) void {
    const heap = job.best.items;
    var i = heap.len / 2;
    while (i > 0) {
        i -= 1;
        siftDown(job.store, heap, i);
    }
    job.floor.store(heap[0].rank(), .monotonic);
}

fn siftDown(store: *const Store, heap: []Hit, start: usize) void {
    var i = start;
    const hit = heap[i];
    while (true) {
        var child = 2 * i + 1;
        if (child >= heap.len) break;
        if (child + 1 < heap.len and Hit.better(store, heap[child], heap[child + 1])) child += 1;
        if (!Hit.better(store, hit, heap[child])) break;
        heap[i] = heap[child];
        i = child;
    }
    heap[i] = hit;
}

const testing = std.testing;

const TestBed = struct {
    store: Store,
    searcher: Searcher,
    canceled: std.atomic.Value(bool),

    fn init(bed: *TestBed, count: usize) !void {
        bed.store = try .init(testing.allocator);
        bed.searcher = try .init(testing.allocator, testing.io, &bed.store, count);
        bed.canceled = .init(false);
    }

    fn deinit(bed: *TestBed) void {
        bed.searcher.deinit();
        bed.store.deinit();
    }

    fn run(
        bed: *TestBed,
        text: []const u8,
        base: ?*const MatchSet,
        out: *MatchSet,
        limit: usize,
    ) ![]const Hit {
        const query: match.Query = .parse(text);
        return (try bed.searcher.search(&query, base, out, limit, false, &bed.canceled)).?;
    }

    fn lineOf(bed: *const TestBed, hit: Hit) []const u8 {
        return bed.store.line(hit.line());
    }
};

test "hits come back best first" {
    var bed: TestBed = undefined;
    try bed.init(2);
    defer bed.deinit();
    try bed.store.append("src/domain.zig\nsrc/main.zig\nREADME.md\nsrc/main/other.zig\nmain.zig\n");
    var set: MatchSet = .{};
    defer set.deinit(testing.allocator);

    const hits = try bed.run("main", null, &set, 10);
    try testing.expectEqual(4, hits.len);
    try testing.expectEqual(4, set.count);
    try testing.expectEqualStrings("main.zig", bed.lineOf(hits[0]));
    try testing.expectEqualStrings("src/main.zig", bed.lineOf(hits[1]));
    try testing.expect(!set.contains(.{ .chunk = 0, .pos = 2 }));
    try testing.expect(set.contains(.{ .chunk = 0, .pos = 4 }));

    const top = try bed.run("main", null, &set, 2);
    try testing.expectEqual(2, top.len);
    try testing.expectEqual(4, set.count);
    try testing.expectEqualStrings("main.zig", bed.lineOf(top[0]));
}

test "ties go to the shorter line, then the earlier one" {
    var bed: TestBed = undefined;
    try bed.init(1);
    defer bed.deinit();
    try bed.store.append("ab cd ef\nab cd\nab cx\n");
    var set: MatchSet = .{};
    defer set.deinit(testing.allocator);
    const hits = try bed.run("ab", null, &set, 10);
    try testing.expectEqual(3, hits.len);
    try testing.expectEqual(1, hits[0].line().pos);
    try testing.expectEqual(2, hits[1].line().pos);
    try testing.expectEqual(0, hits[2].line().pos);
}

test "grep narrows an indexed search and excludes replaced lines across chunks" {
    var bed: TestBed = undefined;
    try bed.init(2);
    defer bed.deinit();
    var original: MatchSet = .{};
    defer original.deinit(testing.allocator);
    var updated: MatchSet = .{};
    defer updated.deinit(testing.allocator);
    const data = try testing.allocator.alloc(u8, 2 * Chunk.max_lines * 2);
    defer testing.allocator.free(data);
    @memset(data, '\n');
    for (0..2 * Chunk.max_lines) |n| data[n * 2] = if (n % 11 == 0) 'a' else 'b';
    _ = try bed.store.appendFile(data);
    _ = try bed.store.appendFile("  abc/abc\nxyz\n");
    var q: match.Query = .parse("a");
    q.content = true;
    _ = (try bed.searcher.search(&q, null, &original, 3, false, &bed.canceled)).?;
    for (0..2 * Chunk.max_lines) |n| {
        try testing.expectEqual(n % 11 == 0, original.contains(bed.store.nth(n).?));
    }
    var longer: match.Query = .parse("ac");
    longer.content = true;
    const narrowed = (try bed.searcher.search(&longer, &original, &updated, 3, false, &bed.canceled)).?;
    try testing.expectEqual(1, narrowed.len);
    try testing.expectEqualStrings("  abc/abc", bed.lineOf(narrowed[0]));
    bed.store.retire(61, Chunk.max_lines + 120);
    _ = try bed.store.appendFile("another\n");
    _ = (try bed.searcher.search(&q, null, &updated, 3, false, &bed.canceled)).?;
    for (0..2 * Chunk.max_lines) |n| {
        const kept = n < 61 or n >= 61 + Chunk.max_lines + 120;
        try testing.expectEqual(kept and n % 11 == 0, updated.contains(bed.store.nth(n).?));
    }
    try testing.expect(updated.contains(bed.store.nth(2 * Chunk.max_lines + 2).?));
}

test "history ties go to the earlier line, whatever its length" {
    var bed: TestBed = undefined;
    try bed.init(1);
    defer bed.deinit();
    try bed.store.append("ab cd ef\nab cd\nab x\n");
    var set: MatchSet = .{};
    defer set.deinit(testing.allocator);
    var query: match.Query = .parse("ab");
    query.history = true;
    for ([_]usize{ 2, 3 }) |limit| {
        const hits = (try bed.searcher.search(&query, null, &set, limit, false, &bed.canceled)).?;
        try testing.expectEqual(limit, hits.len);
        for (hits, 0..) |hit, i| try testing.expectEqual(i, hit.line().pos);
    }
}

test "limited and full history searches rank recent commands the same across chunks" {
    var bed: TestBed = undefined;
    try bed.init(1);
    defer bed.deinit();
    try bed.store.append("my-git log\n");
    for (1..64) |_| try bed.store.append("ls\n");
    try bed.store.append("git status\n");
    for (65..Chunk.max_lines) |_| try bed.store.append("ls\n");
    try bed.store.append("./git fetch\ngit branch\n");

    var query = match.Query.parse("git");
    query.history = true;
    var set: MatchSet = .{};
    defer set.deinit(testing.allocator);
    const expected = [_][]const u8{ "git status", "my-git log", "git branch", "./git fetch" };
    for ([_]usize{ 1, 2, std.math.maxInt(usize) }) |limit| {
        const hits = (try bed.searcher.search(&query, null, &set, limit, false, &bed.canceled)).?;
        try testing.expectEqual(expected.len, set.count);
        try testing.expectEqual(@min(limit, expected.len), hits.len);
        for (hits, 0..) |hit, i| try testing.expectEqualStrings(expected[i], bed.lineOf(hit));
    }
}

test "a canceled search returns null" {
    var bed: TestBed = undefined;
    try bed.init(2);
    defer bed.deinit();
    try bed.store.append("one\ntwo\n");
    var set: MatchSet = .{};
    defer set.deinit(testing.allocator);
    bed.canceled.store(true, .monotonic);
    const query: match.Query = .parse("o");
    const found = try bed.searcher.search(&query, null, &set, 10, false, &bed.canceled);
    try testing.expectEqual(null, found);
}

test "cached scoring agrees with fresh searches as input and queries change" {
    var bed: TestBed = undefined;
    try bed.init(3);
    defer bed.deinit();
    bed.searcher.cache = .{};
    var reference: Searcher = try .init(testing.allocator, testing.io, &bed.store, 1);
    defer reference.deinit();
    var full: MatchSet = .{};
    defer full.deinit(testing.allocator);
    var sets: [2]MatchSet = @splat(.{});
    defer for (&sets) |*set| set.deinit(testing.allocator);

    for (0..Chunk.max_lines * 2 + 600) |i| {
        try bed.store.append(if (i % 3 == 0) "project/src/packages/module/lib/subdirectory/main.zig\n" else "module/src/packages/module/lib/subdirectory/domain.rs\n");
    }

    var base: ?*const MatchSet = null;
    const queries = [_][]const u8{ "zig", "srcm", "srcma", "srcmai", "srcmain", "srcm", "srcma", "srcmaI", "srcma", "srcma i", "srcmaé" };
    for (queries, 0..) |text, step| {
        if (step != 0 and !std.mem.startsWith(u8, text, queries[step - 1])) base = null;
        if (step == 2) try bed.store.append("src/main\nsrcma\n");
        if (step == 3) {
            bed.canceled.store(true, .monotonic);
            const canceled = try bed.searcher.search(&.parse("srcmax"), base, &sets[step % 2], 128, false, &bed.canceled);
            try testing.expect(canceled == null);
            try testing.expect(bed.searcher.cache.?.term == null);
            bed.canceled.store(false, .monotonic);
        }
        const out = &sets[step % 2];
        const hits = try bed.run(text, base, out, 128);
        const expected = (try reference.search(&.parse(text), null, &full, 128, false, &bed.canceled)).?;
        try testing.expectEqualSlices(Hit, expected, hits);
        try testing.expectEqual(full.count, out.count);
        try testing.expectEqualSlices(Words, full.bits[0..full.chunk_count], out.bits[0..out.chunk_count]);
        if (step == 0) try testing.expect(bed.searcher.cache.?.blocks[0] == null);
        if (step == 1 or step == 2) {
            const block = bed.searcher.cache.?.blocks[0] orelse return error.MissingCache;
            try testing.expect(block.reusableBits(ScoreCache.sample_words) != 0);
        }
        if (step >= queries.len - 2) try testing.expect(bed.searcher.cache.?.term == null);
        base = out;
    }
}

test "the same query again searches only the lines that arrived" {
    var bed: TestBed = undefined;
    try bed.init(4);
    defer bed.deinit();
    // The reference searches every line each time, and without line masks.
    var reference: Searcher = try .init(testing.allocator, testing.io, &bed.store, 2);
    defer reference.deinit();
    reference.use_masks = false;
    var full: MatchSet = .{};
    defer full.deinit(testing.allocator);
    var sets: [2]MatchSet = .{ .{}, .{} };
    defer for (&sets) |*set| set.deinit(testing.allocator);

    var prng: std.Random.DefaultPrng = .init(7);
    const rand = prng.random();
    var buffer: [64]u8 = undefined;
    const query: match.Query = .parse("a1");
    // A limit that the hits exceed at once, and one that they never reach.
    for ([_]usize{ 5, 1_000_000 }) |limit| {
        var done: ?usize = null;
        for (0..6) |_| {
            for (0..rand.intRangeAtMost(usize, 1, 3000)) |_| {
                const dir = if (rand.boolean()) "ab" else "xy";
                const number = rand.uintLessThan(u32, 500);
                try bed.store.append(try std.fmt.bufPrint(&buffer, "{s}/a{d}\n", .{ dir, number }));
            }
            const out = if (done) |d| 1 - d else 0;
            const base: ?*const MatchSet = if (done) |d| &sets[d] else null;
            const same = done != null;
            const canceled = &bed.canceled;
            const found = try bed.searcher.search(&query, base, &sets[out], limit, same, canceled);
            const expected = try reference.search(&query, null, &full, limit, false, canceled);
            try testing.expect(expected.?.len > 0);
            try testing.expectEqualSlices(Hit, expected.?, found.?);
            try testing.expectEqual(full.count, sets[out].count);
            try testing.expectEqualSlices(
                u8,
                std.mem.sliceAsBytes(full.bits[0..full.chunk_count]),
                std.mem.sliceAsBytes(sets[out].bits[0..sets[out].chunk_count]),
            );
            done = out;
        }
    }
}

test "narrowing and the top hits agree with a full search" {
    var bed: TestBed = undefined;
    try bed.init(4);
    defer bed.deinit();
    var prng: std.Random.DefaultPrng = .init(42);
    const rand = prng.random();
    const parts = [_][]const u8{
        "src", "lib", "main", "test", "util", "io", "Zig", "core", "x", "README",
    };
    var buffer: [128]u8 = undefined;
    const line_count = Chunk.max_lines * 3 + 123;
    for (0..line_count) |i| {
        var w: Io.Writer = .fixed(&buffer);
        const depth = rand.intRangeAtMost(usize, 1, 5);
        for (0..depth) |d| {
            if (d > 0) try w.writeByte('/');
            try w.writeAll(parts[rand.uintLessThan(usize, parts.len)]);
        }
        try w.print("{d}\n", .{i % 97});
        // The second half arrives after the first search.
        if (i == line_count / 2) {
            var early: MatchSet = .{};
            defer early.deinit(testing.allocator);
            _ = try bed.run("m", null, &early, 5);
            try testing.expect(early.count > 0);
        }
        try bed.store.append(w.buffered());
    }

    var full: MatchSet = .{};
    defer full.deinit(testing.allocator);
    var prev: MatchSet = .{};
    defer prev.deinit(testing.allocator);
    var next: MatchSet = .{};
    defer next.deinit(testing.allocator);
    var saved: std.ArrayList(Hit) = .empty;
    defer saved.deinit(testing.allocator);

    const text = "main sr9";
    for (1..text.len + 1) |len| {
        const typed = text[0..len];
        if (match.Query.parse(typed).isEmpty()) continue;
        saved.clearRetainingCapacity();
        try saved.appendSlice(testing.allocator, try bed.run(typed, null, &full, 50));
        const base: ?*const MatchSet = if (len > 1) &prev else null;
        const hits = try bed.run(typed, base, &next, 50);
        try testing.expectEqual(full.count, next.count);
        try testing.expectEqualSlices(Hit, saved.items, hits);
        try testing.expectEqualSlices(
            u8,
            std.mem.sliceAsBytes(full.bits[0..full.chunk_count]),
            std.mem.sliceAsBytes(next.bits[0..next.chunk_count]),
        );
        std.mem.swap(MatchSet, &prev, &next);

        // An unlimited search returns the same hits in the same order.
        const all = try bed.run(typed, null, &full, std.math.maxInt(usize));
        try testing.expectEqual(full.count, all.len);
        try testing.expectEqualSlices(Hit, saved.items, all[0..saved.items.len]);
    }
    try testing.expect(prev.count > 0);
}

test "ranking sealed chunks matches a full search across partial slabs and an unfinished last line" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const rows: [1200][26]u8 = @splat("xxab ab\n--ab -x\nabsent\nab\n".*);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "stream", .data = std.mem.asBytes(&rows) ++ "ab" });
    for ([_]bool{ false, true }) |history| {
        var bed: TestBed = undefined;
        try bed.init(3);
        defer bed.deinit();
        bed.store.slab_len = 2048;
        bed.searcher.use_masks = false;
        const file = try tmp.dir.openFile(testing.io, "stream", .{});
        defer file.close(testing.io);
        try testing.expect(!try bed.store.readInitial(testing.io, file, 2));
        var q = match.Query.parse("ab");
        q.history = history;
        const hits = try bed.searcher.rankPipe(&bed.store, file, &q);
        try testing.expectEqual(4801, hits.len);
        const saved = try testing.allocator.dupe(Hit, hits);
        defer testing.allocator.free(saved);
        var set: MatchSet = .{};
        defer set.deinit(testing.allocator);
        const full = (try bed.searcher.search(&q, null, &set, std.math.maxInt(usize), false, &bed.canceled)).?;
        try testing.expectEqualSlices(Hit, saved, full);
    }
}

test "columns follow sorted matches across sparse and full words" {
    var bed: TestBed = undefined;
    try bed.init(3);
    defer bed.deinit();
    bed.searcher.use_masks = false;
    const gap: [320]u8 = @splat('x');
    for (0..2 * Chunk.max_lines + 65) |i| {
        const line = switch (i % 256) {
            0, 63, 64 => "xx needle\n",
            128...191 => &gap ++ "needle\n",
            255 => "needle\n",
            else => "skip\n",
        };
        try bed.store.append(line);
    }
    var set: MatchSet = .{};
    defer set.deinit(testing.allocator);
    try set.keepColumns(testing.allocator, &bed.store);
    var q = match.Query.parse("ndl");
    q.content = true;
    const hits = (try bed.searcher.search(&q, null, &set, std.math.maxInt(usize), false, &bed.canceled)).?;
    try testing.expectEqual(32 * 68 + 3, hits.len);
    try testing.expectEqual(hits.len, set.columns.?.used.load(.monotonic));
    for (hits) |hit| {
        try testing.expectEqual(std.mem.findScalar(u8, bed.lineOf(hit), 'n').?, set.column(hit.line()));
    }
}

test "an ordered search with a full chunk and exact limit preserves input order" {
    var bed: TestBed = undefined;
    try bed.init(2);
    defer bed.deinit();
    for (0..Chunk.max_lines) |_| try bed.store.append("aa\n");
    var set: MatchSet = .{};
    defer set.deinit(testing.allocator);

    const hits = try bed.run("a", null, &set, Chunk.max_lines);
    try testing.expectEqual(Chunk.max_lines, hits.len);
    for (hits, 0..) |hit, i| {
        try testing.expectEqual(@as(Chunk.Pos, @intCast(i)), hit.line().pos);
    }
}

test "a published empty chunk cannot carry stale matches into the first search" {
    var bed: TestBed = undefined;
    try bed.init(1);
    defer bed.deinit();
    const buf = try bed.store.writable();
    const c = try testing.allocator.create(Chunk);
    c.* = .{ .slab = buf.ptr, .offsets = undefined };
    c.offsets[0] = 0;
    bed.store.chunks[0] = c;
    bed.store.open = c;
    bed.store.chunk_count.store(1, .release);
    var sets: [2]MatchSet = .{ .{}, .{} };
    defer for (&sets) |*set| set.deinit(testing.allocator);
    try sets[0].reserve(testing.allocator, 1);
    sets[0].bits[0] = @splat(0);
    sets[0].covered[0] = 1;
    const q = match.Query.parse("a");
    const first = try bed.run("a", null, &sets[0], 128);
    try testing.expectEqual(0, first.len);
    try testing.expectEqual(0, sets[0].chunk_count);
    try bed.store.append("ab\n");
    const next = (try bed.searcher.search(&q, &sets[0], &sets[1], 128, true, &bed.canceled)).?;
    try testing.expectEqual(1, next.len);
    try testing.expectEqual(1, sets[1].examined);
    const extended = try bed.run("ab", &sets[0], &sets[1], 128);
    try testing.expectEqual(1, extended.len);
}

test "equal scores compare full line lengths in the heap and both full sorts" {
    var bed: TestBed = undefined;
    try bed.init(1);
    defer bed.deinit();
    var line: [70004]u8 = @splat('x');
    @memcpy(line[0..3], "ab ");
    for ([_]usize{ 70003, 66003, 65536, 65535, 65534, 65536 }) |size| {
        try bed.store.append(line[0..size]);
        try bed.store.append("\n");
        for (0..64) |_| try bed.store.append("-\n");
    }
    var set: MatchSet = .{};
    defer set.deinit(testing.allocator);
    const positions = [_]usize{ 260, 195, 130, 325, 65, 0 };
    for ([_]usize{ 1, 3, 6, 1000 }) |limit| {
        const hits = try bed.run("ab", null, &set, limit);
        try testing.expectEqual(@min(limit, positions.len), hits.len);
        for (hits, 0..) |hit, i| try testing.expectEqual(positions[i], hit.line().pos);
    }
    try testing.expectEqual(0, bed.searcher.counts.len);
    for (0..1200) |_| try bed.store.append("ab\n");
    const hits = try bed.run("ab", null, &set, std.math.maxInt(usize));
    try testing.expectEqual(1200 + positions.len, hits.len);
    for (hits[1200..], 0..) |hit, i| try testing.expectEqual(positions[i], hit.line().pos);
}

test "history sorting keeps equal scores in input order across chunks" {
    var bed: TestBed = undefined;
    try bed.init(3);
    defer bed.deinit();
    for (0..Chunk.max_lines + 15) |i| try bed.store.append(if (i % 2 == 0) "abc long command\n" else "abc\n");
    try bed.store.append("unrelated\n");
    var q = match.Query.parse("abc");
    q.history = true;
    var set: MatchSet = .{};
    defer set.deinit(testing.allocator);
    const hits = (try bed.searcher.search(&q, null, &set, 10000, false, &bed.canceled)).?;
    try testing.expectEqual(Chunk.max_lines + 15, hits.len);
    for (hits, 0..) |hit, i| try testing.expectEqual(bed.store.nth(i).?, hit.line());
    const base = hits[hits.len - 1].score;
    try testing.expectEqual(base + 8, hits[0].score);
    try testing.expectEqual(base + 7, hits[1].score);
    try testing.expectEqual(base + 1, hits[254].score);
    try testing.expectEqual(base, hits[255].score);
    try testing.expectEqual(0, (try bed.run("missing", null, &set, 10000)).len);
    const plain = try bed.run("abc", null, &set, 10000);
    try testing.expectEqual(1, plain[0].line().pos);
}

test "a structural index learns candidate blocks before exact verification" {
    var bed: TestBed = undefined;
    try bed.init(2);
    defer bed.deinit();
    var set: MatchSet = .{};
    defer set.deinit(testing.allocator);
    for (0..Chunk.max_lines + 2) |i| try bed.store.append(switch (i) {
        63, 4095 => "2026-01-03\n",
        64, 4096 => "X-12-34\n",
        else => "field-value\n",
    });
    const options: match.Options = .{ .content = true, .kind = .regex };
    var program: match.Regex = undefined;
    const date = try options.parse("\\d{2}-\\d{2}-\\d{2}", &program);
    const run = program.filter.short_run.?;
    _ = try bed.searcher.search(&date, null, &set, 20, false, &bed.canceled);
    try testing.expectEqual(2, set.count);
    const chunks = bed.store.chunkSlice();
    try testing.expectEqual(3 | (@as(u64, 1) << 63), chunks[0].structures.select(&program.filter));
    try testing.expectEqual(Grams.all, chunks[1].structures.select(&program.filter));
    bed.store.retire(63, 1);
    try bed.store.append("2025-12-31\n");
    const suffix = try options.parse("-\\d{2}-\\d{2}", &program);
    try testing.expectEqualDeep(run, program.filter.short_run.?);
    _ = try bed.searcher.search(&suffix, null, &set, 20, false, &bed.canceled);
    try testing.expectEqual(4, set.count);
    const time = try options.parse(":\\d{2}:", &program);
    _ = try bed.searcher.search(&time, null, &set, 20, false, &bed.canceled);
    try testing.expectEqual(0, set.count);
    try testing.expectEqual(Grams.all, chunks[1].structures.select(&program.filter));
}

test "spaced probes learn only from complete scans and keep folding and distance separate" {
    var bed: TestBed = undefined;
    try bed.init(2);
    defer bed.deinit();
    var set: MatchSet = .{};
    defer set.deinit(testing.allocator);
    for (0..Chunk.max_lines) |i| try bed.store.append(switch (i) {
        0 => "a12b marker\n",
        1...63 => "a----b marker\n",
        64 => "A12B\n",
        128 => "a123b\n",
        192 => "aXXb\n",
        else => "a----b\n",
    });
    const chunk = bed.store.chunkSlice()[0];
    chunk.reserveGrams(testing.allocator, Chunk.max_lines);
    var program: match.Regex = undefined;
    const options: match.Options = .{ .content = true, .kind = .regex };
    const narrow = try options.parse("a[0-9]{2}b.*marker", &program);
    try testing.expectEqual(1, chunk.ensureGrams().?.select(&narrow));
    _ = try bed.searcher.search(&narrow, null, &set, 20, false, &bed.canceled);
    try testing.expectEqual(1, set.count);
    try testing.expectEqual(Grams.all, chunk.structures.select(&program.filter));

    const digits = try options.parse("a[0-9]{2}b", &program);
    _ = try bed.searcher.search(&digits, null, &set, 20, false, &bed.canceled);
    try testing.expectEqual(1, set.count);
    try testing.expectEqual(0b1001, chunk.structures.select(&program.filter));
    const letters = try options.parse("a[A-Z]{2}b", &program);
    try testing.expectEqual(0b1001, chunk.structures.select(&program.filter));
    _ = try bed.searcher.search(&letters, null, &set, 20, false, &bed.canceled);
    try testing.expectEqual(1, set.count);

    const folded = try options.parse("(?i)a[0-9]{2}b", &program);
    try testing.expectEqual(Grams.all, chunk.structures.select(&program.filter));
    _ = try bed.searcher.search(&folded, null, &set, 20, false, &bed.canceled);
    try testing.expectEqual(2, set.count);
    const wider = try options.parse("a[0-9]{3}b", &program);
    try testing.expectEqual(Grams.all, chunk.structures.select(&program.filter));
    _ = try bed.searcher.search(&wider, null, &set, 20, false, &bed.canceled);
    try testing.expectEqual(1, set.count);
}

test "cached fragments match individual lines across alternatives, case changes, appends and retired rows" {
    var bed: TestBed = undefined;
    try bed.init(2);
    defer bed.deinit();
    var set: MatchSet = .{};
    defer set.deinit(testing.allocator);
    for (0..Chunk.max_lines + 350) |n| {
        try bed.store.append(switch (n % 607) {
            0 => "needle B\n",
            1 => "NEEDLE A\n",
            2 => "other\n",
            63 => "2005-09 foo qZ\n",
            64 => "2006-10 bar Qz\n",
            else => "common line\n",
        });
    }
    bed.store.retire(607, 2);
    var program: match.Regex = undefined;
    for ([_]match.Kind{ .literal, .regex }) |kind| {
        for ([_]bool{ true, false }) |fold| {
            const options: match.Options = .{ .content = true, .kind = kind, .ignore_case = fold };
            for ([_][]const u8{
                "needle A",         "needle B", "other",   "needle A|other", "(needle|other).*",
                "common",           "line",     "missing", "no",             "NEEDLE [ABC]",
                "QZ",               "qZ",       "(?i)Qz",  "\\d{4}-\\d{2}",  "(?i)foo.*qz|bAr.*qz",
                "\\w{3}\\s+\\w{3}",
            }) |text| {
                const query = try options.parse(text, &program);
                const hits = (try bed.searcher.search(&query, null, &set, 7, false, &bed.canceled)).?;
                var expected: usize = 0;
                for (bed.store.chunkSlice(), 0..) |chunk, c| {
                    for (0..chunk.count.raw) |i| {
                        const index: Store.LineIndex = .{ .chunk = @intCast(c), .pos = @intCast(i) };
                        const retired = (chunk.retired[i / 64] >> @intCast(i % 64)) & 1 != 0;
                        const found = !retired and query.findRange(chunk.line(i)) != null;
                        try testing.expectEqual(found, set.contains(index));
                        if (!found) continue;
                        if (expected < 7) try testing.expectEqual(index, hits[expected].line());
                        expected += 1;
                    }
                }
                try testing.expectEqual(expected, set.count);
                try testing.expectEqual(@min(7, expected), hits.len);
                try bed.store.append("needle A\nNEEDLE C\n");
            }
        }
    }
    try testing.expect(bed.store.chunks[0].grams_ready);
    try testing.expect(bed.store.chunks[1].gram_index == null);
    try bed.store.append("trailing needle");
    try bed.store.finish();
    const query = try (match.Options{ .kind = .literal }).parse("trailing needle", &program);
    const hits = (try bed.searcher.search(&query, null, &set, 7, false, &bed.canceled)).?;
    try testing.expectEqual(1, hits.len);
    try testing.expectEqualStrings("trailing needle", bed.lineOf(hits[0]));
}
