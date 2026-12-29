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
const Discovery = @import("Discovery.zig");
const Grep = @import("Grep.zig");
const EditorSession = @import("EditorSession.zig");
const Session = @import("Session.zig");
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
    \\Usage: hay [options] [directory]
    \\       hay (-V | --version)
    \\
    \\Search file paths under the given directory. Without a directory,
    \\search piped or redirected lines. At a terminal or with -g or --session,
    \\the default directory is the current one.
    \\
    \\Choose one search mode. The default is the interactive fuzzy finder.
    \\  -q, --query <text>   Start the fuzzy finder with this query.
    \\  -f, --filter <text>  Print fuzzy matches, best first.
    \\  -l, --literal <text> Print lines containing this text in input order.
    \\                       Matching is case-sensitive by default.
    \\  -s, --session        Read fuzzy queries from stdin. By default, print
    \\                       up to 128 paths per query and a blank line.
    \\  -j, --json           Exchange JSON lines with --session. File searches
    \\                       can refresh in the background. Implied by -gs.
    \\  -g, --grep           Search text inside files. Print path:line:column:text.
    \\                       With --session, exchange JSON lines with the editor.
    \\  -S, --max-file-size <bytes>  Skip larger files in grep (default 1048576).
    \\  -m, --grep-memory <MiB>      Grep session cache budget (default 256).
    \\  -i, --ignore-case    Ignore ASCII case with --literal, as in -il main.
    \\  -H, --hidden         Include hidden files and directories.
    \\  -I, --no-ignore      Skip .gitignore and .git/info/exclude rules.
    \\  -r, --height <rows>  Draw on this many rows below the cursor, or on a
    \\                       share of the window such as 40%, the default.
    \\                       100% takes the whole window.
    \\  -R, --history        Rank the lines as shell history, newest first:
    \\                       ties go to the earlier line whatever its
    \\                       length, and paths earn no file name bonus.
    \\  -V, --version        Print the version.
    \\  -h, --help           Print this help.
    \\
    \\Combine short options as in -gl test or -gil=test. Only one option
    \\in a group can take a value. Use -- before a directory starting with -.
    \\Terminal matches appear in green. Set NO_COLOR or TERM=dumb to
    \\disable color.
    \\
    \\Fuzzy queries accept up to eight terms of 64 bytes each. The interactive
    \\prompt holds up to 1024 bytes including spaces.
    \\
    \\Enter prints the line under the cursor. Tab marks a line, and Enter then
    \\prints the marked lines instead.
    \\
    \\Exit status: 0 when a line was printed, 1 when none matched or none was
    \\selected, 2 on an error, 130 when cancelled. A session exits with 0
    \\at the end of stdin.
    \\
;

const exit_no_match = 1;
const exit_error = 2;
const exit_canceled = 130;

const Options = struct {
    command: Command = .interactive,
    query: []const u8 = "",
    directory: ?[]const u8 = null,
    files: Discovery.Options = .{},
    height: Terminal.Height = .default,
    history: bool = false,
    ignore_case: bool = false,
    grep: bool = false,
    json: bool = false,
    max_file_size: ?u32 = null,
    grep_memory: ?u32 = null,

    const Command = enum { interactive, query, filter, literal, session, version, help };

    const Flag = enum { query, filter, literal, ignore_case, grep, max_file_size, grep_memory, session, json, height, history, hidden, no_ignore, help, version };

    const flags: std.StaticStringMap(Flag) = .initComptime(.{
        .{ "q", .query },
        .{ "--query", .query },
        .{ "f", .filter },
        .{ "--filter", .filter },
        .{ "l", .literal },
        .{ "--literal", .literal },
        .{ "i", .ignore_case },
        .{ "--ignore-case", .ignore_case },
        .{ "g", .grep },
        .{ "--grep", .grep },
        .{ "S", .max_file_size },
        .{ "--max-file-size", .max_file_size },
        .{ "m", .grep_memory },
        .{ "--grep-memory", .grep_memory },
        .{ "s", .session },
        .{ "--session", .session },
        .{ "j", .json },
        .{ "--json", .json },
        .{ "H", .hidden },
        .{ "--hidden", .hidden },
        .{ "I", .no_ignore },
        .{ "--no-ignore", .no_ignore },
        .{ "r", .height },
        .{ "--height", .height },
        .{ "R", .history },
        .{ "--history", .history },
        .{ "V", .version },
        .{ "--version", .version },
        .{ "h", .help },
        .{ "--help", .help },
    });

    fn setMode(options: *Options, command: Command) void {
        if (options.command != .interactive) fail("use only one of -q, -f, -l and -s", .{});
        options.command = command;
    }

    fn parseGroup(options: *Options, name: []const u8) ?Flag {
        if (name.len < 2) fail("unknown option '{s}'. Try --help.", .{name});
        const long = name[1] == '-';
        var rest = if (long) name else name[1..];
        var parameter: ?Flag = null;
        var info: ?Flag = null;
        while (rest.len != 0) {
            const key = if (long) rest else rest[0..1];
            rest = rest[key.len..];
            const flag = flags.get(key) orelse fail("unknown option '{s}'. Try --help.", .{name});
            switch (flag) {
                .help, .version => info = flag,
                .history => options.history = true,
                .ignore_case => options.ignore_case = true,
                .grep => options.grep = true,
                .json => options.json = true,
                .hidden => options.files.hidden = true,
                .no_ignore => options.files.no_ignore = true,
                .session => options.setMode(.session),
                .query, .filter, .literal, .height, .max_file_size, .grep_memory => {
                    if (parameter != null) fail("only one option in '{s}' can take a value", .{name});
                    parameter = flag;
                },
            }
        }
        return info orelse parameter;
    }

    /// Parses the command line, where a value follows its option or is
    /// joined to it with "=". Exits on an error.
    fn parse(args: []const []const u8) Options {
        var options: Options = .{};
        var positional = false;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (!positional and std.mem.eql(u8, arg, "--")) {
                positional = true;
                if (i + 1 == args.len) fail("-- needs a directory", .{});
                continue;
            }
            if (positional or !std.mem.startsWith(u8, arg, "-")) {
                if (options.directory != null) fail("expected one directory", .{});
                if (arg.len == 0 or std.mem.findScalar(u8, arg, '\n') != null) fail("invalid directory name", .{});
                options.directory = arg;
                continue;
            }
            const eq = std.mem.findScalar(u8, arg, '=');
            const name = arg[0 .. eq orelse arg.len];
            const flag = options.parseGroup(name) orelse {
                if (eq != null) fail("{s} takes no value", .{name});
                continue;
            };
            if (flag == .help or flag == .version) {
                if (eq != null) fail("{s} takes no value", .{name});
                if (flag == .version and args.len > 2) fail("--version takes no arguments", .{});
                return .{ .command = if (flag == .help) .help else .version };
            }
            const value = if (eq) |at| arg[at + 1 ..] else value: {
                i += 1;
                if (i == args.len) fail("{s} needs a value", .{name});
                break :value args[i];
            };
            switch (flag) {
                inline .max_file_size, .grep_memory => |field| {
                    @field(options, @tagName(field)) = std.fmt.parseInt(u32, value, 10) catch
                        fail("{s} needs a nonnegative integer", .{name});
                },
                .height => options.height = Terminal.Height.parse(value) orelse
                    fail("--height takes rows or a share of the window, as in 15 or 40%", .{}),
                inline .query, .filter, .literal => |mode| {
                    options.setMode(@field(Command, @tagName(mode)));
                    if (mode == .literal and std.mem.findScalar(u8, value, '\n') != null)
                        fail("search text cannot contain a newline", .{});
                    options.query = value;
                },
                else => unreachable,
            }
        }
        if (options.ignore_case and options.command != .literal) fail("--ignore-case requires --literal", .{});
        if (options.grep and options.history) fail("--history cannot be used with --grep", .{});
        if (options.json and options.command != .session) fail("--json requires --session", .{});
        if (options.max_file_size != null and !options.grep) fail("--max-file-size requires --grep", .{});
        if (options.grep_memory != null and (!options.grep or options.command != .session))
            fail("--grep-memory requires --grep --session", .{});
        return options;
    }

    fn openFiles(options: Options, io: Io) !?Discovery {
        const path = options.directory orelse
            if (options.grep or options.command == .session or try Io.File.stdin().isTty(io)) "." else return null;
        return Discovery.open(io, path, options.files) catch |err|
            fail("cannot open directory '{s}': {t}", .{ path, err });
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

    const files = try options.openFiles(io);
    var config: Grep.Options = .{};
    if (options.max_file_size) |size| config.max_file_size = size;
    if (options.grep_memory) |mib| config.memory = @as(usize, mib) << 20;
    if (options.command == .session) {
        if (options.grep or options.json) {
            const grep_options = if (options.grep) config else null;
            return EditorSession.serve(gpa, io, files.?, grep_options, options.history, out) catch |err| switch (err) {
                error.WriteFailed => writeFailed(&stdout),
                else => |e| return e,
            };
        }
        var store: Store = try .init(gpa);
        defer store.deinit();
        try files.?.walk(gpa, io, &store);
        var session: Session = try .init(gpa, io, &store);
        defer session.deinit();
        var input_buffer: [8192]u8 = undefined;
        var stdin = Io.File.stdin().readerStreaming(io, &input_buffer);
        session.serve(&stdin.interface, out, options.history) catch |err| switch (err) {
            error.WriteFailed => writeFailed(&stdout),
            error.ReadFailed => return stdin.err.?,
            else => |e| return e,
        };
        return;
    }
    const allow_color = !init.environ_map.contains("NO_COLOR") and
        !std.mem.eql(u8, init.environ_map.get("TERM") orelse "", "dumb");
    const color_stdout = allow_color and try Io.File.stdout().isTty(io);
    var query: match.Query = if (options.command == .literal) .{} else match.Query.parseChecked(options.query) catch |err|
        fail("{s}", .{match.Query.errorMessage(err)});
    if (options.command == .literal or (options.command == .filter and query.isEmpty())) {
        const text = if (options.command == .literal) options.query else "";
        const style: literal.Options = .{ .color = color_stdout, .ignore_case = options.ignore_case };
        if (!options.grep) return streamFilter(gpa, io, files, text, &stdout, style);
        var sink: Grep.Literal = .{ .io = io, .out = out, .text = text, .options = style };
        Grep.scan(gpa, io, .{ .tree = files.? }, config.max_file_size, &sink, null) catch |err| switch (err) {
            error.WriteFailed => writeFailed(&stdout),
            else => |e| return e,
        };
        out.flush() catch writeFailed(&stdout);
        std.process.exit(if (sink.printed) 0 else exit_no_match);
    }
    query.history = options.history;
    query.content = options.grep;
    var store: Store = try .init(gpa);
    config.memory = std.math.maxInt(usize);
    var corpus: Grep = .{ .store = &store, .io = io, .options = config };
    const grep = if (options.grep) &corpus else null;
    if (options.command != .filter) {
        if (options.query.len > Prompt.max_len) fail("The prompt can contain at most {d} bytes.", .{Prompt.max_len});
        const finder = Interface.run(gpa, io, &store, files, grep, options.query, options.height, options.history, allow_color);
        const outcome = finder catch |err| switch (err) {
            error.NoTerminal => fail("no terminal to draw on. Use --filter without one.", .{}),
            else => |e| return e,
        };
        switch (outcome) {
            .accepted => |selections| {
                for (selections) |item| {
                    if (grep) |g| g.writeLocation(item.line, item.column, out) catch writeFailed(&stdout);
                    out.writeAll(store.line(item.line)) catch writeFailed(&stdout);
                    out.writeByte('\n') catch writeFailed(&stdout);
                }
                out.flush() catch writeFailed(&stdout);
                std.process.exit(0);
            },
            .nothing => std.process.exit(exit_no_match),
            .canceled => std.process.exit(exit_canceled),
        }
    }
    if (grep) |g| {
        try g.load(files.?);
    } else if (files) |source| {
        try source.walk(gpa, io, &store);
    } else {
        // The store maps a regular file, and loses pages of it when another
        // process cuts the file short. Reading one of those raises this signal.
        const action: posix.Sigaction = .{
            .handler = .{ .handler = onLostInput },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(.BUS, &action, null);
        try store.readAll(io, .stdin());
    }

    const printed = filter(gpa, io, &store, grep, &query, out, color_stdout) catch |err| switch (err) {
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

const FileOutput = struct {
    out: *Io.Writer,
    text: []const u8,
    options: literal.Options,
    printed: bool = false,

    fn print(self: *FileOutput, gpa: Allocator, io: Io, source: Discovery) !bool {
        try source.walk(gpa, io, self);
        return self.printed;
    }

    pub fn append(self: *FileOutput, paths: []const u8) !void {
        if (self.text.len == 0) {
            try self.out.writeAll(paths);
        } else if (!try literal.printMatches(paths, self.text, self.out, self.options)) {
            return;
        }
        self.printed = true;
        try self.out.flush();
    }
};

fn streamFilter(gpa: Allocator, io: Io, files: ?Discovery, text: []const u8, stdout: *Io.File.Writer, options: literal.Options) !void {
    const out = &stdout.interface;
    var output: FileOutput = .{ .out = out, .text = text, .options = options };
    const result = if (files) |source|
        output.print(gpa, io, source)
    else if (text.len == 0)
        copyInput(io, out)
    else
        literal.filter(gpa, io, text, out, options);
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
    grep: ?*Grep,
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
    if (grep) |g| {
        for (hits) |hit| try g.writeHit(hit.line(), query, &searcher.workers[0].matcher, out, color);
        return hits.len;
    }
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
    const options: Options = .parse(&.{ "hay", "--query", "a b", "src", "--hidden" });
    try std.testing.expectEqualStrings("a b", options.query);
    try std.testing.expectEqualStrings("src", options.directory.?);
    try std.testing.expect(options.files.hidden);
    try std.testing.expectEqualStrings("x=y", Options.parse(&.{ "hay", "-f=x=y" }).query);
    try std.testing.expectEqual(.interactive, Options.parse(&.{"hay"}).command);
    try std.testing.expectEqual(.version, Options.parse(&.{ "hay", "--version" }).command);
    try std.testing.expectEqual(.literal, Options.parse(&.{ "hay", "-l", "version" }).command);
    try std.testing.expectEqual(.help, Options.parse(&.{ "hay", "-q", "x", "--help" }).command);
    try std.testing.expectEqual(Terminal.Height.default, Options.parse(&.{"hay"}).height);
    const tall: Options = .parse(&.{ "hay", "--height=100%" });
    try std.testing.expectEqual(Terminal.Height{ .percent = 100 }, tall.height);
    try std.testing.expect(!Options.parse(&.{"hay"}).history);
    try std.testing.expect(Options.parse(&.{ "hay", "--history", "-q", "x" }).history);
}

test "short flags combine in any order around one value" {
    for ([_][]const u8{ "-gil", "-gli", "-igl", "-ilg", "-lgi", "-lig" }) |group| {
        const options: Options = .parse(&.{ "hay", group, "-test", "src" });
        try std.testing.expect(options.grep and options.ignore_case);
        try std.testing.expectEqual(.literal, options.command);
        try std.testing.expectEqualStrings("-test", options.query);
        try std.testing.expectEqualStrings("src", options.directory.?);
    }
    const filtered: Options = .parse(&.{ "hay", "-HIf=x=y", "--", "-project" });
    try std.testing.expect(filtered.files.hidden and filtered.files.no_ignore);
    try std.testing.expectEqual(.filter, filtered.command);
    try std.testing.expectEqualStrings("x=y", filtered.query);
    try std.testing.expectEqualStrings("-project", filtered.directory.?);

    const session: Options = .parse(&.{ "hay", "-gsm=512", "-S", "2048" });
    try std.testing.expect(session.grep);
    try std.testing.expectEqual(.session, session.command);
    try std.testing.expectEqual(512, session.grep_memory.?);
    try std.testing.expectEqual(2048, session.max_file_size.?);

    const picker: Options = .parse(&.{ "hay", "-Rr", "60%", "-q=git" });
    try std.testing.expect(picker.history);
    try std.testing.expectEqual(Terminal.Height{ .percent = 60 }, picker.height);
    try std.testing.expectEqualStrings("git", picker.query);
    try std.testing.expectEqual(.version, Options.parse(&.{ "hay", "-V" }).command);
    try std.testing.expectEqual(.help, Options.parse(&.{ "hay", "-gh" }).command);
}

test {
    _ = match;
    _ = literal;
    _ = Store;
    _ = Searcher;
    _ = Discovery;
    _ = EditorSession;
    _ = Interface;
    _ = Terminal;
    _ = @import("input.zig");
    _ = @import("Prompt.zig");
    _ = @import("width.zig");
}
