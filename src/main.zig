//! hay: a minimal fuzzy finder. Reads lines from stdin and prints the ones
//! the user selects.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const Allocator = std.mem.Allocator;
const match = @import("match.zig");
const literal = @import("literal.zig");
const Highlight = @import("Highlight.zig");
const Store = @import("Store.zig");
const Searcher = @import("Searcher.zig");
const Interface = @import("Interface.zig");
const Prompt = @import("Prompt.zig");
const Terminal = @import("Terminal.zig");
const version = @import("build_options").version;

/// A panic must not leave the terminal in raw mode on the alternate screen.
pub const panic = std.debug.FullPanic(struct {
    fn panic(message: []const u8, first_trace_address: ?usize) noreturn {
        Terminal.restore();
        std.debug.defaultPanic(message, first_trace_address);
    }
}.panic);

const usage =
    \\Usage: hay [options] < lines
    \\       hay [--] <text> < lines
    \\       hay --version
    \\
    \\Pipe lines to hay or redirect a file to stdin.
    \\hay <text> prints lines containing the literal text in input order.
    \\Matching is case-sensitive. Use -- before text that starts with a dash.
    \\Terminal matches appear in green. Set NO_COLOR or TERM=dumb to
    \\disable color.
    \\
    \\  -q, --query <text>   Start the fuzzy finder with this query.
    \\  -f, --filter <text>  Print fuzzy matches, best first, without
    \\                       opening the interface.
    \\      --height <rows>  Draw on this many rows below the cursor, or on a
    \\                       share of the window such as 40%, the default.
    \\                       100% takes the whole window.
    \\      --history        Rank the lines as shell history, newest first:
    \\                       ties go to the earlier line whatever its
    \\                       length, and paths earn no file name bonus.
    \\      --version        Print the version.
    \\  -h, --help           Print this help.
    \\
    \\Fuzzy queries accept up to eight terms of 64 bytes each. The interactive
    \\prompt holds up to 1024 bytes including spaces.
    \\
    \\Enter prints the line under the cursor. Tab marks a line, and Enter then
    \\prints the marked lines instead.
    \\
    \\Exit status: 0 when a line was printed, 1 when none matched or none was
    \\selected, 2 on an error, 130 when cancelled.
    \\
;

const exit_no_match = 1;
const exit_error = 2;
const exit_canceled = 130;

const Options = struct {
    command: Command = .fuzzy,
    query: []const u8 = "",
    filter: ?[]const u8 = null,
    height: Terminal.Height = .default,
    history: bool = false,

    const Command = enum { fuzzy, literal, version, help };

    const Flag = enum { query, filter, height, history, help };

    const flags: std.StaticStringMap(Flag) = .initComptime(.{
        .{ "-q", .query },
        .{ "--query", .query },
        .{ "-f", .filter },
        .{ "--filter", .filter },
        .{ "--height", .height },
        .{ "--history", .history },
        .{ "-h", .help },
        .{ "--help", .help },
    });

    /// Parses the command line, where a value follows its option or is
    /// joined to it with "=". Exits on an error.
    fn parse(args: []const []const u8) Options {
        if (args.len <= 1) return .{};
        const first = args[1];
        if (std.mem.eql(u8, first, "--version")) {
            if (args.len > 2) fail("--version takes no arguments", .{});
            return .{ .command = .version };
        }
        const escaped = std.mem.eql(u8, first, "--");
        if (escaped or !std.mem.startsWith(u8, first, "-")) {
            const values = if (escaped) args[2..] else args[1..];
            if (values.len != 1) fail("literal search takes one argument. Quote text containing spaces.", .{});
            const text = values[0];
            if (std.mem.findScalar(u8, text, '\n') != null) fail("search text cannot contain a newline", .{});
            return .{ .command = .literal, .query = text };
        }
        var options: Options = .{};
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            const eq = std.mem.findScalar(u8, arg, '=');
            const name = arg[0 .. eq orelse arg.len];
            const flag = flags.get(name) orelse fail("unknown option '{s}'. Try --help.", .{arg});
            if (flag == .help or flag == .history) {
                if (eq != null) fail("{s} takes no value", .{name});
                if (flag == .help) return .{ .command = .help };
                options.history = true;
                continue;
            }
            const value = if (eq) |at| arg[at + 1 ..] else value: {
                i += 1;
                if (i == args.len) fail("{s} needs a value", .{name});
                break :value args[i];
            };
            switch (flag) {
                .query => options.query = value,
                .filter => options.filter = value,
                .height => options.height = Terminal.Height.parse(value) orelse
                    fail("--height takes rows or a share of the window, as in 15 or 40%", .{}),
                .history, .help => unreachable,
            }
        }
        return options;
    }
};

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print("hay: " ++ format ++ "\n", args);
    std.process.exit(exit_error);
}

/// The reader of the output going away, as in "hay -f x | head", is not an
/// error. Anything else that stops the output is.
fn writeFailed(stdout: *const Io.File.Writer) noreturn {
    const err = stdout.err orelse error.WriteFailed;
    if (err == error.BrokenPipe) std.process.exit(0);
    fail("cannot write the output: {t}", .{err});
}

pub fn main(init: std.process.Init) void {
    // Every error ends the program here, with the status for errors. A
    // returned error would end it with status 1, which means "no match",
    // and only once the runtime had waited for the interface's threads,
    // which never end.
    run(init) catch |err| fail("{t}", .{err});
}

fn run(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options: Options = .parse(@ptrCast(args));

    var buffer: [64 * 1024]u8 = undefined;
    // Streaming, so that output goes where the file position is. A writer
    // that keeps its own position would start at 0 and overwrite what an
    // earlier command put in the same file.
    var stdout = Io.File.stdout().writerStreaming(io, &buffer);
    const out = &stdout.interface;
    if (options.command == .help or options.command == .version) {
        const printed = if (options.command == .version)
            out.print("hay {s}\n", .{version})
        else
            out.writeAll(usage);
        printed catch writeFailed(&stdout);
        out.flush() catch writeFailed(&stdout);
        return;
    }

    if (try Io.File.stdin().isTty(io)) fail("no input. See 'hay --help'.", .{});
    const allow_color = !init.environ_map.contains("NO_COLOR") and
        !std.mem.eql(u8, init.environ_map.get("TERM") orelse "", "dumb");
    const color_stdout = allow_color and try Io.File.stdout().isTty(io);
    if (options.command == .literal) return streamFilter(gpa, io, options.query, &stdout, color_stdout);
    var query = match.Query.parseChecked(options.filter orelse options.query) catch |err|
        fail("{s}", .{match.Query.errorMessage(err)});
    query.history = options.history;
    if (options.filter != null and query.isEmpty()) return streamFilter(gpa, io, "", &stdout, false);
    var store: Store = try .init(gpa);
    if (options.filter == null) {
        if (options.query.len > Prompt.max_len) fail("The prompt can contain at most {d} bytes.", .{Prompt.max_len});
        const finder = Interface.run(gpa, io, &store, options.query, options.height, options.history, allow_color);
        const outcome = finder catch |err| switch (err) {
            error.NoTerminal => fail("no terminal to draw on. Use --filter without one.", .{}),
            else => |e| return e,
        };
        switch (outcome) {
            .accepted => |lines| {
                for (lines) |line| {
                    out.writeAll(store.line(line)) catch writeFailed(&stdout);
                    out.writeByte('\n') catch writeFailed(&stdout);
                }
                out.flush() catch writeFailed(&stdout);
                std.process.exit(0);
            },
            .nothing => std.process.exit(exit_no_match),
            .canceled => std.process.exit(exit_canceled),
        }
    }
    // The store maps a regular file, and loses pages of it when another
    // process cuts the file short. Reading one of those raises this signal.
    const action: posix.Sigaction = .{
        .handler = .{ .handler = onLostInput },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.BUS, &action, null);
    try store.readAll(io, .stdin());

    const printed = filter(gpa, io, &store, &query, out, color_stdout) catch |err| switch (err) {
        error.WriteFailed => writeFailed(&stdout),
        else => |e| return e,
    };
    out.flush() catch writeFailed(&stdout);
    std.process.exit(if (printed > 0) 0 else exit_no_match);
}

fn onLostInput(_: posix.SIG) callconv(.c) void {
    const message = "hay: the input file was cut short while it was read\n";
    _ = posix.system.write(2, message.ptr, message.len);
    if (builtin.os.tag == .linux) {
        std.os.linux.exit_group(exit_error);
    } else {
        std.c._exit(exit_error);
    }
}

fn streamFilter(gpa: Allocator, io: Io, text: []const u8, stdout: *Io.File.Writer, color: bool) !void {
    const out = &stdout.interface;
    const result = if (text.len == 0) copyInput(io, out) else switch (color) {
        inline else => |enabled| literal.filter(gpa, io, text, out, enabled),
    };
    const printed = result catch |err| switch (err) {
        error.WriteFailed => writeFailed(stdout),
        else => |e| return e,
    };
    out.flush() catch writeFailed(stdout);
    std.process.exit(if (printed) 0 else exit_no_match);
}

fn copyInput(io: Io, out: *Io.Writer) !bool {
    var last: ?u8 = null;
    while (true) {
        const input = out.unusedCapacitySlice();
        const n = Io.File.stdin().readStreaming(io, &.{input}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
        if (n == 0) continue;
        last = input[n - 1];
        out.advance(n);
        try out.flush();
    }
    if (last == null) return false;
    if (last.? != '\n') try out.writeByte('\n');
    return true;
}

fn filter(
    gpa: Allocator,
    io: Io,
    store: *const Store,
    query: *const match.Query,
    out: *Io.Writer,
    color: bool,
) !u64 {
    if (store.lineCount() == 0) return 0;
    const workers = @min(store.chunkSlice().len, std.Thread.getCpuCount() catch 1);
    var searcher: Searcher = try .init(gpa, io, store, workers);
    defer searcher.deinit();
    // One search does not repay the cost of the line masks.
    searcher.use_masks = false;
    var set: Searcher.MatchSet = .{};
    defer set.deinit(gpa);
    var canceled: std.atomic.Value(bool) = .init(false);
    const everything = std.math.maxInt(usize);
    const hits = (try searcher.search(query, null, &set, everything, false, &canceled)).?;
    if (color) {
        var positions: [match.max_terms * match.max_term_len]u32 = undefined;
        const matcher = &searcher.workers[0].matcher;
        for (hits) |hit| {
            const line = store.line(hit.line());
            var highlight: Highlight = .{ .out = out, .line = line };
            for (matcher.sortedPositions(query, line, &positions)) |pos| try highlight.add(pos, 1);
            try highlight.finish();
            try out.writeByte('\n');
        }
        return hits.len;
    }
    // Ranked hits name lines all over the input, and each was a cache miss
    // that the copy had to wait for. Asking for a line this many hits ahead
    // lets the misses overlap, which nearly halved the time of the loop.
    const ahead = 16;
    for (hits, 0..) |hit, i| {
        if (i + ahead < hits.len) {
            const later = store.line(hits[i + ahead].line());
            @prefetch(later.ptr, .{});
            @prefetch(later.ptr + 64, .{});
        }
        try out.writeAll(store.line(hit.line()));
        try out.writeByte('\n');
    }
    return hits.len;
}

test "options take a value after a space or an equals sign" {
    const options: Options = .parse(&.{ "hay", "--query", "a b", "-f=x=y" });
    try std.testing.expectEqualStrings("a b", options.query);
    try std.testing.expectEqualStrings("x=y", options.filter.?);
    try std.testing.expectEqual(null, Options.parse(&.{"hay"}).filter);
    try std.testing.expectEqual(.fuzzy, Options.parse(&.{"hay"}).command);
    try std.testing.expectEqual(.version, Options.parse(&.{ "hay", "--version" }).command);
    try std.testing.expectEqual(.literal, Options.parse(&.{ "hay", "version" }).command);
    try std.testing.expectEqual(.help, Options.parse(&.{ "hay", "-q", "x", "--help" }).command);
    try std.testing.expectEqual(Terminal.Height.default, Options.parse(&.{"hay"}).height);
    const tall: Options = .parse(&.{ "hay", "--height=100%" });
    try std.testing.expectEqual(Terminal.Height{ .percent = 100 }, tall.height);
    try std.testing.expect(!Options.parse(&.{"hay"}).history);
    try std.testing.expect(Options.parse(&.{ "hay", "--history", "-q", "x" }).history);
}

test {
    _ = match;
    _ = literal;
    _ = Store;
    _ = Searcher;
    _ = Interface;
    _ = Terminal;
    _ = @import("input.zig");
    _ = @import("Prompt.zig");
    _ = @import("width.zig");
}
