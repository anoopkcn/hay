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
    \\Usage: hay [path] [options] [-q text]
    \\       hay [path] -g [text]
    \\       hay [path] -p [text]
    \\       hay [path] --session [options]
    \\       hay (-V | --version)
    \\
    \\Hay is a terminal fuzzy finder. Search file paths, file contents (-g)
    \\or lines from stdin as you type. Press Enter to print your selection.
    \\
    \\Pass a directory to list files or a file to search its lines.
    \\With no path, hay reads piped input or lists the current directory.
    \\Put the path first. You can omit -q after -g, -l, -e, -i or -p.
    \\Combine flags as in -glp to print literal matches in files.
    \\
    \\  -g, --grep           Search file contents. Defaults to the current
    \\                       directory. Results use path:line:column:text.
    \\  -q, --query <text>   Set the query. The default is an empty prompt.
    \\  -l, --literal        Match a case-sensitive substring in input order.
    \\  -e, --regex          Match a regular expression in input order.
    \\                       Use either --regex or --literal.
    \\  -i, --ignore-case    Ignore ASCII case, including uppercase queries.
    \\  -p, --print          Print all matches without opening the picker.
    \\  -s, --session        Read queries from stdin. By default, print up
    \\                       to 128 paths per query and a blank line.
    \\  -j, --json           Use JSON lines with --session. Each request
    \\                       can select mode "files" or "grep".
    \\  -S, --max-file-size <bytes>  Skip larger files in grep (default 1048576).
    \\  -m, --grep-memory <MiB>      Grep session cache budget (default 256).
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
    \\  hay src -g main           Search inside files under src.
    \\  hay src/main.zig -q main  Search only src/main.zig.
    \\  hay src -ge '^pub fn '    Pick public functions in src.
    \\  hay -gilp main            Print literal matches, ignoring ASCII case.
    \\
    \\Use -q for a query starting with - and ./ for a path starting with -.
    \\Terminal matches appear in green. Set NO_COLOR or TERM=dumb to
    \\disable color.
    \\
    \\Fuzzy queries accept up to eight terms of 64 bytes each. The interactive
    \\prompt and regex patterns hold up to 1024 bytes including spaces.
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
    query: ?[]const u8 = null,
    path: ?[]const u8 = null,
    files: Discovery.Options = .{},
    height: Terminal.Height = .default,
    matching: match.Options = .{},
    json: bool = false,
    max_file_size: ?u32 = null,
    grep_memory: ?u32 = null,

    const Command = enum { interactive, print, session, version, help };

    const Flag = enum { query, print, literal, regex, ignore_case, grep, max_file_size, grep_memory, session, json, height, history, hidden, no_ignore, help, version };

    const flags: std.StaticStringMap(Flag) = .initComptime(.{
        .{ "q", .query },
        .{ "--query", .query },
        .{ "p", .print },
        .{ "--print", .print },
        .{ "l", .literal },
        .{ "--literal", .literal },
        .{ "e", .regex },
        .{ "--regex", .regex },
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
        if (options.command != .interactive) fail("use only one of --print and --session", .{});
        options.command = command;
    }

    fn setQuery(options: *Options, text: []const u8) void {
        if (options.query != null) fail("expected one query", .{});
        if (std.mem.findScalar(u8, text, '\n') != null) fail("search text cannot contain a newline", .{});
        options.query = text;
    }

    fn expectsQuery(options: Options) bool {
        return options.command != .session and (options.command == .print or options.matching.content or
            options.matching.kind != .fuzzy or options.matching.ignore_case or options.query != null);
    }

    fn parseGroup(options: *Options, name: []const u8, attached: bool) ?Flag {
        if (name.len < 2) fail("unknown option '{s}'. Try --help.", .{name});
        const long = name[1] == '-';
        var rest = if (long) name else name[1..];
        var parameter: ?Flag = null;
        var info: ?Flag = null;
        var accepts_query = false;
        while (rest.len != 0) {
            const key = if (long) rest else rest[0..1];
            rest = rest[key.len..];
            const flag = flags.get(key) orelse fail("unknown option '{s}'. Try --help.", .{name});
            switch (flag) {
                .grep, .literal, .regex, .ignore_case, .print => accepts_query = true,
                else => {},
            }
            switch (flag) {
                .help, .version => info = flag,
                .history => options.matching.history = true,
                .ignore_case => options.matching.ignore_case = true,
                .grep => options.matching.content = true,
                .literal, .regex => {
                    const kind: match.Kind = if (flag == .literal) .literal else .regex;
                    if (options.matching.kind != .fuzzy and options.matching.kind != kind)
                        fail("use only one of --literal and --regex", .{});
                    options.matching.kind = kind;
                },
                .print => options.setMode(.print),
                .json => options.json = true,
                .hidden => options.files.hidden = true,
                .no_ignore => options.files.no_ignore = true,
                .session => options.setMode(.session),
                .query, .height, .max_file_size, .grep_memory => {
                    if (parameter != null) fail("only one option in '{s}' can take a value", .{name});
                    parameter = flag;
                },
            }
        }
        return info orelse parameter orelse if (attached and accepts_query) .query else null;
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
                if (i + 1 == args.len) fail("-- needs a path or query", .{});
                continue;
            }
            if (positional or !std.mem.startsWith(u8, arg, "-")) {
                if (options.expectsQuery()) {
                    options.setQuery(arg);
                } else {
                    if (options.path != null) fail("expected one path. Use -q to specify a query", .{});
                    if (arg.len == 0 or std.mem.findScalar(u8, arg, '\n') != null) fail("invalid path", .{});
                    options.path = arg;
                }
                continue;
            }
            const eq = std.mem.findScalar(u8, arg, '=');
            const name = arg[0 .. eq orelse arg.len];
            const flag = options.parseGroup(name, eq != null) orelse {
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
                .query => options.setQuery(value),
                else => unreachable,
            }
        }
        if (options.command == .session and options.query != null) fail("--session reads queries from stdin", .{});
        if (options.json and options.command != .session) fail("--json requires --session", .{});
        return options;
    }

    fn openFiles(options: *Options, io: Io) !?Discovery {
        const path: ?[]const u8 = options.path orelse
            if (options.matching.content or options.command == .session or try Io.File.stdin().isTty(io)) "." else null;
        const source = if (path) |name| Discovery.open(io, name, options.files) catch |err|
            fail("cannot open '{s}': {t}", .{ name, err }) else null;
        if (source != null and source.?.dir == null) options.matching.content = true;
        if (options.matching.content and options.matching.history) fail("--history cannot be used with file contents", .{});
        const can_grep = options.matching.content or options.json;
        if (options.max_file_size != null and !can_grep)
            fail("--max-file-size requires a file, --grep or a JSON session", .{});
        if (options.grep_memory != null and (options.command != .session or !can_grep))
            fail("--grep-memory requires a JSON session", .{});
        return source;
    }
};

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print("hay: " ++ format ++ "\n", args);
    std.process.exit(exit_error);
}

/// The reader of the output going away, as in "hay -p x | head", is not an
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
    var options: Options = .parse(@ptrCast(args));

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
    config.setLimits(options.max_file_size, options.grep_memory);
    if (options.command == .session) {
        if (options.matching.content or options.json) {
            return EditorSession.serve(gpa, io, files.?, config, options.matching, out) catch |err| switch (err) {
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
        session.serve(&stdin.interface, out, options.matching) catch |err| switch (err) {
            error.WriteFailed => writeFailed(&stdout),
            error.ReadFailed => return stdin.err.?,
            else => |e| return e,
        };
        return;
    }
    const allow_color = !init.environ_map.contains("NO_COLOR") and
        !std.mem.eql(u8, init.environ_map.get("TERM") orelse "", "dumb");
    const color_stdout = allow_color and try Io.File.stdout().isTty(io);
    const text = options.query orelse "";
    var program: match.Regex = undefined;
    const query = options.matching.parse(text, &program) catch |err| fail("{s}", .{match.Query.errorMessage(err)});
    if (options.command == .print and !query.isRanked()) {
        if (!options.matching.content) return streamFilter(gpa, io, files, &query, &stdout, color_stdout);
        var sink: Grep.Filter = .{ .io = io, .out = out, .query = &query, .color = color_stdout };
        Grep.scan(gpa, io, .{ .tree = files.? }, config.max_file_size, &sink, null) catch |err| switch (err) {
            error.WriteFailed => writeFailed(&stdout),
            else => |e| return e,
        };
        out.flush() catch writeFailed(&stdout);
        std.process.exit(if (sink.printed) 0 else exit_no_match);
    }
    var store: Store = try .init(gpa);
    config.memory = std.math.maxInt(usize);
    var corpus: Grep = .{ .store = &store, .io = io, .options = config };
    const grep = if (options.matching.content) &corpus else null;
    if (options.command == .interactive) {
        if (text.len > Prompt.max_len) fail("The prompt can contain at most {d} bytes.", .{Prompt.max_len});
        const finder = Interface.run(gpa, io, &store, files, grep, text, &query, options.height, options.matching, allow_color);
        const outcome = finder catch |err| switch (err) {
            error.NoTerminal => fail("no terminal to draw on. Use --print without one.", .{}),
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
        try g.load(.{ .tree = files.? });
    } else if (files) |source| {
        try source.walk(gpa, io, &store);
    } else {
        // The store maps a regular file, and loses pages of it when another
        // process cuts the file short. Reading one of those raises this signal.
        watchMappedInput();
        try store.readAll(io, .stdin());
    }

    const printed = filter(gpa, io, &store, grep, &query, out, color_stdout) catch |err| switch (err) {
        error.WriteFailed => writeFailed(&stdout),
        else => |e| return e,
    };
    out.flush() catch writeFailed(&stdout);
    std.process.exit(if (printed > 0) 0 else exit_no_match);
}

fn watchMappedInput() void {
    const action: posix.Sigaction = .{
        .handler = .{ .handler = onLostInput },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.BUS, &action, null);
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

const LineFilter = struct {
    const read_size = 64 * 1024;

    out: *Io.Writer,
    query: *const match.Query,
    color: bool,
    regex: ?match.Regex.Matcher,
    selector: match.Regex.Filter.Selector = .{},
    printed: bool = false,

    const Job = struct {
        const capacity = 2 << 20;

        filter: LineFilter,
        output: Io.Writer,
        buffer: [capacity]u8,

        fn run(job: *Job, data: []const u8) void {
            std.debug.assert(!job.filter.color and data.len <= job.buffer.len);
            job.output = .fixed(&job.buffer);
            job.filter.out = &job.output;
            job.filter.append(data) catch unreachable;
        }
    };

    fn filterMapped(self: *LineFilter, io: Io) !void {
        const file = Io.File.stdin();
        const len = Store.mappableSize(io, file) orelse return;
        if (len < 8 << 20) return;
        const count: usize = @min(12, std.Thread.getCpuCount() catch return, len / (1 << 20));
        if (count < 2) return;
        const input = posix.mmap(null, len, .{ .READ = true }, .{ .TYPE = .PRIVATE }, file.handle, 0) catch return;
        defer posix.munmap(input);
        watchMappedInput();
        const jobs = std.heap.page_allocator.alloc(Job, count) catch return;
        defer std.heap.page_allocator.free(jobs);
        for (jobs) |*job| job.filter = self.*;

        var offset: usize = 0;
        while (len - offset >= read_size) {
            const size = @min(Job.capacity, std.math.divCeil(usize, len - offset, count) catch unreachable);
            var group: Io.Group = .init;
            var used: usize = 0;
            for (jobs) |*job| {
                const rest = input[offset..];
                const end = literal.afterLastNewline(rest[0..@min(size, rest.len)]);
                if (end == 0) break;
                const data = rest[0..end];
                offset += end;
                used += 1;
                if (used == jobs.len) {
                    job.run(data);
                } else {
                    group.concurrent(io, Job.run, .{ job, data }) catch job.run(data);
                }
            }
            try group.await(io);
            if (used == 0 or (file.length(io) catch return) < len) return;
            if (Store.seek(file, offset, .start) == null) return;
            for (jobs[0..used]) |*job| {
                if (job.output.end == 0) continue;
                try self.out.writeAll(job.output.buffered());
                self.printed = true;
            }
            try self.out.flush();
        }
    }

    fn readInput(self: *LineFilter, gpa: Allocator, io: Io) !void {
        if (self.query.isEmpty()) {
            self.printed = try copyInput(io, self.out);
            return;
        }
        if (!self.color) try self.filterMapped(io);
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(gpa);
        while (true) {
            try input.ensureUnusedCapacity(gpa, read_size);
            const buffer = input.unusedCapacitySlice()[0..read_size];
            const n = Io.File.stdin().readStreaming(io, &.{buffer}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => |e| return e,
            };
            const carried = input.items.len;
            input.items.len += n;
            const complete = literal.afterLastNewline(buffer[0..n]);
            if (complete == 0) continue;
            const end = carried + complete;
            try self.append(input.items[0..end]);
            input.replaceRangeAssumeCapacity(0, end, &.{});
        }
        if (input.items.len != 0) {
            input.appendAssumeCapacity('\n');
            try self.append(input.items);
        }
    }

    pub fn append(self: *LineFilter, data: []const u8) !void {
        if (self.query.isEmpty()) {
            try self.out.writeAll(data);
        } else if (self.regex) |*matcher| {
            const re = matcher.re;
            var lines = re.candidateLines(&self.selector, data);
            var found = false;
            while (lines.next()) |line| {
                if (self.color) {
                    const span = re.find(line) orelse continue;
                    try self.query.writeLine(line, span, self.out, true);
                } else {
                    if (!matcher.matches(line)) continue;
                    try self.out.writeAll(data[lines.start..lines.end]);
                }
                found = true;
            }
            if (!found) return;
        } else if (!try literal.printMatches(data, self.query.literal_text.?, self.out, .{
            .color = self.color,
            .ignore_case = self.query.ignore_case,
        })) return;
        self.printed = true;
        try self.out.flush();
    }
};

fn streamFilter(gpa: Allocator, io: Io, files: ?Discovery, query: *const match.Query, stdout: *Io.File.Writer, color: bool) !void {
    var output: LineFilter = .{
        .out = &stdout.interface,
        .query = query,
        .color = color,
        .regex = query.regexMatcher(),
    };
    const result = if (files) |source| source.walk(gpa, io, &output) else output.readInput(gpa, io);
    result catch |err| switch (err) {
        error.WriteFailed => writeFailed(stdout),
        else => |e| return e,
    };
    output.out.flush() catch writeFailed(stdout);
    std.process.exit(if (output.printed) 0 else exit_no_match);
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
        const line = store.line(hit.line());
        const space = out.unusedCapacitySlice();
        if (space.len > line.len) {
            @memcpy(space[0..line.len], line);
            space[line.len] = '\n';
            out.advance(line.len + 1);
        } else {
            try out.writeAll(line);
            try out.writeByte('\n');
        }
    }
    return hits.len;
}

test "the path precedes the search options and the query follows them" {
    const options: Options = .parse(&.{ "hay", "src", "--query", "a b", "--hidden" });
    try std.testing.expectEqualStrings("a b", options.query.?);
    try std.testing.expectEqualStrings("src", options.path.?);
    try std.testing.expect(options.files.hidden);
    const dir: Options = .parse(&.{ "hay", "src", "-g" });
    try std.testing.expect(dir.matching.content and dir.query == null);
    try std.testing.expectEqualStrings("src", dir.path.?);
    const query: Options = .parse(&.{ "hay", "-g", "src" });
    try std.testing.expect(query.matching.content and query.path == null);
    try std.testing.expectEqualStrings("src", query.query.?);
    try std.testing.expectEqualStrings("x=y", Options.parse(&.{ "hay", "-p=x=y" }).query.?);
    try std.testing.expectEqualStrings("-test", Options.parse(&.{ "hay", "-p", "-q", "-test" }).query.?);
    try std.testing.expectEqualStrings("-project", Options.parse(&.{ "hay", "--", "-project" }).path.?);
    try std.testing.expectEqual(.interactive, Options.parse(&.{"hay"}).command);
    try std.testing.expectEqual(.version, Options.parse(&.{ "hay", "--version" }).command);
    try std.testing.expectEqual(.help, Options.parse(&.{ "hay", "-q", "x", "--help" }).command);
    try std.testing.expectEqual(Terminal.Height.default, Options.parse(&.{"hay"}).height);
    const tall: Options = .parse(&.{ "hay", "--height=100%" });
    try std.testing.expectEqual(Terminal.Height{ .percent = 100 }, tall.height);
    try std.testing.expect(!Options.parse(&.{"hay"}).matching.history);
    try std.testing.expect(Options.parse(&.{ "hay", "--history", "-q", "x" }).matching.history);
}

test "short flags combine in any order around one value" {
    for ([_][]const u8{ "-gil", "-gli", "-igl", "-ilg", "-lgi", "-lig" }) |group| {
        const options: Options = .parse(&.{ "hay", "src", group, "test" });
        try std.testing.expect(options.matching.content and options.matching.ignore_case);
        try std.testing.expect(options.matching.kind == .literal);
        try std.testing.expectEqual(.interactive, options.command);
        try std.testing.expectEqualStrings("test", options.query.?);
        try std.testing.expectEqualStrings("src", options.path.?);
    }
    const printed: Options = .parse(&.{ "hay", "./-project", "-HIgilp=x=y" });
    try std.testing.expect(printed.files.hidden and printed.files.no_ignore);
    try std.testing.expect(printed.matching.content and printed.matching.kind == .literal and printed.matching.ignore_case);
    try std.testing.expectEqual(.print, printed.command);
    try std.testing.expectEqualStrings("x=y", printed.query.?);
    try std.testing.expectEqualStrings("./-project", printed.path.?);

    const session: Options = .parse(&.{ "hay", "-gsm=512", "-S", "2048" });
    try std.testing.expect(session.matching.content);
    try std.testing.expectEqual(.session, session.command);
    try std.testing.expectEqual(512, session.grep_memory.?);
    try std.testing.expectEqual(2048, session.max_file_size.?);

    const picker: Options = .parse(&.{ "hay", "-Rr", "60%", "-q=git" });
    try std.testing.expect(picker.matching.history);
    try std.testing.expectEqual(Terminal.Height{ .percent = 60 }, picker.height);
    try std.testing.expectEqualStrings("git", picker.query.?);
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
    _ = @import("Regex.zig");
    _ = @import("width.zig");
}
