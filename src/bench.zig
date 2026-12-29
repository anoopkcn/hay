//! Times searches over a file of lines: zig build bench -- <file> [query...]

const std = @import("std");
const Io = std.Io;
const match = @import("match.zig");
const Store = @import("Store.zig");
const Searcher = @import("Searcher.zig");
const MatchSet = Searcher.MatchSet;

const default_queries = [_][]const u8{
    "m", "ma", "main", "srcmain", "README", "zig std mem", "conf json", "qzxjkv",
};
const runs = 7;
/// What the interface asks for: enough hits to fill a screen.
const top = @import("Interface.zig").min_limit;
const everything = std.math.maxInt(usize);

const print = std.debug.print;

fn now(io: Io) i96 {
    return Io.Timestamp.now(io, .awake).nanoseconds;
}

fn ms(nanoseconds: i96) f64 {
    return @as(f64, @floatFromInt(nanoseconds)) / std.time.ns_per_ms;
}

/// The fastest of several runs of one search, in nanoseconds.
fn fastest(
    io: Io,
    searcher: *Searcher,
    query: *const match.Query,
    base: ?*const MatchSet,
    out: *MatchSet,
    limit: usize,
) !i96 {
    var canceled: std.atomic.Value(bool) = .init(false);
    var best: i96 = std.math.maxInt(i96);
    for (0..runs) |_| {
        const start = now(io);
        _ = try searcher.search(query, base, out, limit, false, &canceled);
        best = @min(best, now(io) - start);
    }
    return best;
}

/// What a plain implementation does: a byte loop to reject lines, then the
/// scalar scoring pass, on one thread, with no line masks. Returns the time
/// in nanoseconds and the number of matching lines.
fn plain(
    io: Io,
    store: *const Store,
    query: *const match.Query,
    matcher: *match.Matcher,
) struct { i96, u64 } {
    const start = now(io);
    var count: u64 = 0;
    for (store.chunkSlice()) |chunk| {
        lines: for (0..chunk.count.raw) |i| {
            const line = chunk.line(i);
            for (query.slice()) |*term| {
                var matched: usize = 0;
                for (line) |c| {
                    if (!term.eql(matched, c)) continue;
                    matched += 1;
                    if (matched == term.len) break;
                } else continue :lines;
            }
            if (matcher.scoreReference(query, line) != null) count += 1;
        }
    }
    return .{ now(io) - start, count };
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        print("usage: hay-bench <file> [query...]\n", .{});
        std.process.exit(2);
    }
    const queries: []const []const u8 = if (args.len > 2) @ptrCast(args[2..]) else &default_queries;

    var store: Store = try .init(gpa);
    const file = try Io.Dir.cwd().openFile(io, args[1], .{});
    const read_start = now(io);
    try store.readAll(io, file);
    const read_time = now(io) - read_start;
    file.close(io);

    var bytes: u64 = 0;
    for (store.chunkSlice()) |chunk| bytes += chunk.byteCount(chunk.count.raw);
    print("{d} lines, {d:.1} MB, read in {d:.1} ms, {d} CPUs\n\n", .{
        store.lineCount(),
        @as(f64, @floatFromInt(bytes)) / 1e6,
        ms(read_time),
        std.Thread.getCpuCount() catch 1,
    });

    var one: Searcher = try .init(gpa, io, &store, 1);
    var all: Searcher = try .init(gpa, io, &store, 0);
    var set: MatchSet = .{};
    var prev: MatchSet = .{};
    const matcher = try gpa.create(match.Matcher);
    matcher.* = .{};

    print(
        \\Full search in ms. "plain" runs once. Other times are the fastest of {d} runs.
        \\"top" keeps the best {d} hits. "sorted" ranks every match.
        \\{s:<14} {s:>9} {s:>10} {s:>10} {s:>10} {s:>11}
        \\
    , .{ runs, top, "query", "matches", "plain", "1 thread", "all, top", "all, sorted" });
    for (queries) |text| {
        const query = try match.Query.parseChecked(text);
        if (query.isEmpty()) continue;
        const plain_time, const plain_count = plain(io, &store, &query, matcher);
        const one_time = try fastest(io, &one, &query, null, &set, top);
        const top_time = try fastest(io, &all, &query, null, &set, top);
        if (set.count != plain_count) print("  mismatch: plain found {d}\n", .{plain_count});
        const sorted_time = try fastest(io, &all, &query, null, &set, everything);
        print("{s:<14} {d:>9} {d:>10.2} {d:>10.2} {d:>10.2} {d:>11.2}\n", .{
            text,
            set.count,
            ms(plain_time),
            ms(one_time),
            ms(top_time),
            ms(sorted_time),
        });
    }

    print(
        \\
        \\Typing a query one character at a time, in ms. "narrowed" searches only
        \\the previous step's matches. "adaptive" also reuses scoring work.
        \\{s:<14} {s:>9} {s:>10} {s:>10} {s:>10}
        \\
    , .{ "typed", "matches", "adaptive", "narrowed", "full" });
    var interactive: Searcher = try .init(gpa, io, &store, 0);
    defer interactive.deinit();
    interactive.cache = .{};
    var canceled = std.atomic.Value(bool).init(false);
    const Step = struct {
        count: u64 = 0,
        adaptive: i96 = std.math.maxInt(i96),
        narrowed: i96 = std.math.maxInt(i96),
        full: i96 = std.math.maxInt(i96),
    };
    for (queries) |text| {
        if (text.len < 2) continue;
        const steps = try gpa.alloc(Step, text.len);
        defer gpa.free(steps);
        @memset(steps, .{});
        for (0..runs) |run| {
            var base: ?*const MatchSet = null;
            for (steps, 1..) |*step, len| {
                if (len < text.len and text[len] & 0xc0 == 0x80) continue;
                const query: match.Query = .parse(text[0..len]);
                if (query.isEmpty() or text[len - 1] == ' ') continue;
                if (run == 0) {
                    step.full = try fastest(io, &all, &query, null, &set, top);
                    step.count = set.count;
                    step.narrowed = try fastest(io, &all, &query, base, &set, top);
                }
                const start = now(io);
                _ = try interactive.search(&query, base, &set, top, false, &canceled);
                step.adaptive = @min(step.adaptive, now(io) - start);
                if (set.count != step.count) return error.MatchCountMismatch;
                std.mem.swap(MatchSet, &prev, &set);
                base = &prev;
            }
        }
        for (steps, 1..) |step, len| {
            if (step.full == std.math.maxInt(i96)) continue;
            print("{s:<14} {d:>9} {d:>10.2} {d:>10.2} {d:>10.2}\n", .{
                text[0..len], step.count, ms(step.adaptive), ms(step.narrowed), ms(step.full),
            });
        }
        print("\n", .{});
    }
}
