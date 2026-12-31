const std = @import("std");
const hay = @import("hay");
const Io = std.Io;
const Chunk = hay.Store.Chunk;
const Regex = hay.match.Regex;
const Query = hay.match.Query;

const Table = hay.Store.Grams;

const Builder = struct {
    chunks: []const *Chunk,
    tables: []Table,
    next: std.atomic.Value(usize) = .init(0),

    fn run(b: *Builder) void {
        while (true) {
            const i = b.next.fetchAdd(1, .monotonic);
            if (i >= b.tables.len) break;
            b.tables[i].build(b.chunks[i], b.chunks[i].count.raw);
        }
    }

    fn build(b: *Builder, io: Io) !void {
        var group: Io.Group = .init;
        for (1..hay.threads.count(null, 12)) |_| group.concurrent(io, run, .{b}) catch break;
        b.run();
        try group.await(io);
    }
};

const Scan = struct {
    grep: *const hay.Grep,
    query: *const Query,
    locator: Regex.Locator = undefined,
    selector: Regex.Filter.Selector = .{},
    out: *Io.Writer,
    visited: usize = 0,

    fn block(s: *Scan, c: usize, first: usize, end: usize) !void {
        const chunk = s.grep.store.chunks[c];
        const data = chunk.slab[chunk.offsets[first]..chunk.offsets[end]];
        s.visited += data.len;
        var lines: Regex.Filter.Lines = if (s.query.literal_text) |text|
            .{ .data = data, .fixed = s.selector.fixed.lines(data, text, s.query.ignore_case) }
        else
            Regex.candidateLines(&s.locator.matcher, &s.selector, data);
        while (lines.nextNumbered()) |line| {
            const column = if (lines.exactSpan()) |span| span.start else s.locator.start(line) orelse continue;
            const loc = s.grep.loadedLocation(.{ .chunk = @intCast(c), .pos = @intCast(first + lines.number - 1) });
            try s.out.print("{s}:{d}:{d}:{s}\n", .{ loc.path, loc.line, column + 1, line });
        }
    }

    fn run(s: *Scan, tables: []const Table, indexed: bool) !void {
        if (s.query.regex) |re| s.locator.init(re);
        for (tables, 0..) |*table, c| {
            var remaining = if (indexed) table.select(s.query) else Table.all;
            const count = s.grep.store.chunks[c].count.raw;
            while (Table.nextRun(&remaining, count)) |run_lines| {
                try s.block(c, run_lines[0], run_lines[1]);
            }
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedDirectory;
    var store: hay.Store = try .init(gpa);
    defer store.deinit();
    var grep: hay.Grep = .{ .store = &store, .io = io, .options = .{ .memory = 2048 << 20 } };
    defer grep.deinit();
    const start = Io.Timestamp.now(io, .awake);
    try grep.load(.{ .tree = try hay.Discovery.open(io, args[1], .{ .hidden = true, .no_ignore = true }) });
    if (grep.overflow.count() != 0) return error.IncompleteSnapshot;
    const loaded = Io.Timestamp.now(io, .awake);
    const chunks = store.chunkSlice();
    const tables = try gpa.alloc(Table, chunks.len);
    defer gpa.free(tables);
    var builder: Builder = .{ .chunks = chunks, .tables = tables };
    try builder.build(io);
    const ready = Io.Timestamp.now(io, .awake);

    var read_buf: [4096]u8 = undefined;
    var write_buf: [65536]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &read_buf);
    var output = Io.File.stdout().writerStreaming(io, &write_buf);
    const out = &output.interface;
    try out.print("{d} {d} {d}\n", .{ loaded.nanoseconds - start.nanoseconds, ready.nanoseconds - loaded.nanoseconds, tables.len * @sizeOf(Table) });
    try out.flush();
    var re: Regex = undefined;
    while (try input.interface.takeDelimiter('\n')) |line| {
        if (line.len < 3) return error.InvalidRequest;
        const options: hay.match.Options = .{ .kind = if (line[1] == 'F') .literal else .regex, .content = true };
        const query = try options.parse(line[2..], &re);
        var scan: Scan = .{ .grep = &grep, .query = &query, .out = out };
        try scan.run(tables, line[0] == 'i');
        try out.print("\x00{d}\n", .{scan.visited});
        try out.flush();
    }
}
