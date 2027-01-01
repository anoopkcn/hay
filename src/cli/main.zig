const std = @import("std");
const hay = @import("hay");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const Allocator = std.mem.Allocator;
const match = hay.match;
const literal = hay.literal;
const Output = @import("Output.zig");
const Highlight = @import("Highlight.zig");
const Store = hay.Store;
const Searcher = hay.Searcher;
const Discovery = hay.Discovery;
const Grep = hay.Grep;
const EditorSession = @import("EditorSession.zig");
const Session = hay.Session;
const Interface = @import("Interface.zig");
const Prompt = @import("Prompt.zig");
const Terminal = @import("Terminal.zig");
const runtime = @import("runtime.zig");
const git_config = @import("git_config.zig");
const threads = hay.threads;
const version = @import("build_options").version;

pub const std_options = runtime.std_options;
pub const std_options_debug_io = runtime.debug_io;

/// A panic must not leave the terminal in raw mode on the alternate screen.
pub const panic = std.debug.FullPanic(struct {
    fn panic(message: []const u8, first_trace_address: ?usize) noreturn {
        Terminal.restore();
        std.debug.defaultPanic(message, first_trace_address);
    }
}.panic);

const usage =
    \\Usage: hay [options] [query]
    \\
    \\Hay searches file contents under the current directory or reads piped
    \\lines. Matching is literal and case-sensitive by default.
    \\
    \\Search
    \\  -f, --files               Search file paths or list all files
    \\  -g, --glob <path>         Search a file, a folder or a glob ('*.zig')
    \\  -H, --hidden              Include hidden files and directories
    \\  -I, --no-ignore           Ignore exclusion rules
    \\
    \\Matching
    \\  -i, --ignore-case         Ignore ASCII case
    \\  -z, --fuzzy               Rank fuzzy matches
    \\  -e, --regex               Match a regular expression
    \\
    \\Picker
    \\  -p, --picker              Pick matches and print the selection
    \\  -r, --height <size>       Set height in rows or percent (40%)
    \\
    \\Performance
    \\  -S, --max-file-size <n>   Skip files larger than n bytes
    \\      --threads <n>         Limit search threads
    \\
    \\Sessions
    \\  -s, --session             Read repeated queries from stdin
    \\  -j, --json                Use JSON lines with --session
    \\  -m, --grep-memory <MiB>   Cache text and indexes (default: summaries only, 0: off)
    \\
    \\General
    \\  -h, --help                Show this help
    \\  -V, --version             Print the version
    \\
    \\Use -- before a query beginning with a dash.
    \\Fuzzy matching and regular expressions cannot be combined.
    \\
;

const exit_no_match = 1;
const exit_error = 2;
const exit_canceled = 130;

const Options = struct {
    command: Command = .print,
    query: ?[]const u8 = null,
    targets: []const []const u8 = &.{},
    files: Discovery.Options = .{},
    paths_only: bool = false,
    height: Terminal.Height = .default,
    matching: match.Options = .{ .kind = .literal },
    json: bool = false,
    max_file_size: ?u32 = null,
    grep_memory: ?u32 = null,
    threads: ?usize = null,

    const Command = enum { print, picker, session, version, help };

    const Flag = enum { glob, files, query, picker, fuzzy, regex, ignore_case, max_file_size, grep_memory, threads, session, json, height, history, hidden, no_ignore, help, version };

    const flags: std.StaticStringMap(Flag) = .initComptime(.{
        .{ "g", .glob },
        .{ "--glob", .glob },
        .{ "f", .files },
        .{ "--files", .files },
        .{ "p", .picker },
        .{ "--picker", .picker },
        .{ "z", .fuzzy },
        .{ "--fuzzy", .fuzzy },
        .{ "e", .regex },
        .{ "--regex", .regex },
        .{ "i", .ignore_case },
        .{ "--ignore-case", .ignore_case },
        .{ "S", .max_file_size },
        .{ "--max-file-size", .max_file_size },
        .{ "m", .grep_memory },
        .{ "--grep-memory", .grep_memory },
        .{ "--threads", .threads },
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
        if (options.command != .print) fail("use only one of --picker and --session", .{});
        options.command = command;
    }

    fn setQuery(options: *Options, text: []const u8) void {
        if (options.query != null) fail("expected one query. Quote queries with spaces and globs such as -g '*.zig'.", .{});
        if (std.mem.findScalar(u8, text, '\n') != null) fail("search text cannot contain a newline", .{});
        options.query = text;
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
                .files, .fuzzy, .regex, .ignore_case, .picker => accepts_query = true,
                else => {},
            }
            switch (flag) {
                .query => unreachable,
                .help, .version => info = flag,
                .history => options.matching.history = true,
                .ignore_case => options.matching.ignore_case = true,
                .files => options.paths_only = true,
                .fuzzy, .regex => {
                    const kind: match.Kind = if (flag == .fuzzy) .fuzzy else .regex;
                    if (options.matching.kind != .literal and options.matching.kind != kind)
                        fail("use only one of --fuzzy and --regex", .{});
                    options.matching.kind = kind;
                },
                .picker => options.setMode(.picker),
                .json => options.json = true,
                .hidden => options.files.hidden = true,
                .no_ignore => options.files.no_ignore = true,
                .session => options.setMode(.session),
                .glob, .height, .max_file_size, .grep_memory, .threads => {
                    if (parameter != null) fail("only one option in '{s}' can take a value", .{name});
                    parameter = flag;
                },
            }
        }
        return info orelse parameter orelse if (attached and accepts_query) .query else null;
    }

    /// Parses the command line, where a value follows its option or is
    /// joined to it with "=". Exits on an error.
    fn parse(arena: Allocator, args: []const []const u8) Options {
        var options: Options = .{};
        var targets: std.ArrayList([]const u8) = .empty;
        var positional = false;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (!positional and std.mem.eql(u8, arg, "--")) {
                positional = true;
                if (i + 1 == args.len) fail("-- needs a query", .{});
                continue;
            }
            if (positional or !std.mem.startsWith(u8, arg, "-")) {
                options.setQuery(arg);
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
                .threads => {
                    options.threads = std.fmt.parseInt(usize, value, 10) catch 0;
                    if (options.threads == 0) fail("--threads needs a positive integer", .{});
                },
                .height => options.height = Terminal.Height.parse(value) orelse
                    fail("--height takes rows or a share of the window, as in 15 or 40%", .{}),
                .glob => {
                    if (value.len == 0 or std.mem.findScalar(u8, value, '\n') != null) fail("invalid path for --glob", .{});
                    targets.append(arena, value) catch fail("out of memory", .{});
                },
                .query => options.setQuery(value),
                else => unreachable,
            }
        }
        options.targets = targets.items;
        if (options.json and options.command != .session) fail("--json requires --session", .{});
        if (options.command == .session and options.query != null)
            fail("--session reads queries from stdin. Use -g to select a file or directory.", .{});
        return options;
    }

    fn selectInput(options: *Options, io: Io, bare: bool) !void {
        if (options.command == .help or options.command == .version or options.targets.len != 0) return;
        if (!options.paths_only and options.command != .session and
            (try Io.File.stdin().stat(io)).kind != .character_device) return;
        if (bare) {
            options.command = .help;
        } else {
            options.targets = &.{"."};
        }
    }

    fn openFailed(path: []const u8, err: anyerror) noreturn {
        const reason = switch (err) {
            error.FileNotFound => "no such file or directory",
            error.NotDir => "a parent path is not a directory",
            error.NotFile => "expected a regular file or directory",
            error.AccessDenied, error.PermissionDenied => "permission denied",
            error.SymLinkLoop => "too many symbolic links",
            error.NameTooLong => "path too long",
            error.UnexpectedEndOfFile => "file was cut short while it was read",
            else => @errorName(err),
        };
        fail("cannot open '{s}': {s}", .{ path, reason });
    }

    fn isGlob(io: Io, value: []const u8) bool {
        if (std.mem.findAny(u8, value, "*?[") == null) return false;
        Io.Dir.cwd().access(io, value, .{}) catch return true;
        return false;
    }

    fn checkPath(io: Io, path: []const u8, start: usize, folder: bool) void {
        var end = start;
        while (end < path.len) {
            end = std.mem.findScalarPos(u8, path, end + 1, '/') orelse path.len;
            const stat = Io.Dir.cwd().statFile(io, path[0..end], .{ .follow_symlinks = false }) catch |err| openFailed(path, err);
            switch (stat.kind) {
                .directory => {},
                .file => if (folder) openFailed(path, error.NotDir),
                .sym_link => fail("'{s}' is a symbolic link. Search '{s}' without another -g.", .{ path[0..end], path }),
                else => openFailed(path, error.NotFile),
            }
        }
    }

    fn openTargets(options: *Options, arena: Allocator, io: Io) !Discovery {
        const first = options.targets[0];
        if (options.targets.len == 1 and !isGlob(io, first))
            return Discovery.open(io, first, options.files) catch |err| openFailed(first, err);
        const targets = try arena.alloc(Discovery.Target, options.targets.len);
        var folder: ?[]const u8 = null;
        for (targets, options.targets) |*target, value| {
            target.* = .{ .path = value };
            if (isGlob(io, value)) {
                const wild = std.mem.findAny(u8, value, "*?[\\").?;
                var start = if (std.mem.findScalarLast(u8, value[0..wild], '/')) |slash| slash + 1 else 0;
                while (std.mem.findScalarPos(u8, value, start, '/')) |slash| : (start = slash + 1) {
                    Io.Dir.cwd().access(io, value[0..slash], .{}) catch break;
                }
                if (std.mem.findAny(u8, value[start..], "*?[") != null)
                    target.* = .{ .path = if (start == 0) "." else value[0..start], .pattern = value[start..] };
                if (std.mem.findScalar(u8, value[start..], '{') != null)
                    fail("globs do not support braces. Repeat -g for each pattern instead of '{s}'.", .{value});
            }
            target.path = try std.fs.path.resolve(arena, &.{target.path});
            if (std.mem.eql(u8, target.path, ".")) target.path = "";
            if (folder == null) folder = target.path;
            while (Discovery.below(target.path, folder.?) == null) folder = std.fs.path.dirname(folder.?) orelse "";
        }
        const root = folder.?;
        for (targets, options.targets) |*target, value| {
            const rest = Discovery.below(target.path, root).?;
            if (std.fs.path.isAbsolute(rest) or Discovery.below(rest, "..") != null)
                fail("'{s}' is not in the same folder tree as the other -g paths. Search it separately.", .{value});
            checkPath(io, target.path, target.path.len - rest.len, target.pattern != null);
            target.path = rest;
        }
        options.files.targets = targets;
        const path = if (root.len == 0) "." else root;
        const files = Discovery.open(io, path, options.files) catch |err| openFailed(path, err);
        if (files.dir == null and targets[0].pattern != null) openFailed(first, error.NotDir);
        return files;
    }

    fn openFiles(options: *Options, arena: Allocator, io: Io) !?Discovery {
        var source: ?Discovery = null;
        if (options.targets.len != 0) {
            const path = options.targets[0];
            const files = try options.openTargets(arena, io);
            if (files.dir == null and options.paths_only)
                fail("--files needs a directory. Omit --files to search inside '{s}'.", .{path});
            options.matching.content = !options.paths_only and (options.command != .session or files.dir == null);
            if (options.command == .print and options.matching.content and options.query == null) {
                if (files.dir == null) fail("provide a search query or use -p to pick a line from '{s}'", .{path});
                fail("provide a search query, use -p to open the picker or use -f to list paths", .{});
            }
            source = files;
        }
        if (options.command == .session and options.matching.content) options.json = true;
        if (options.matching.kind == .literal and (options.matching.history or options.json)) options.matching.kind = .fuzzy;
        if (options.matching.content and options.matching.history) fail("--history cannot be used with file contents", .{});
        const can_grep = options.matching.content or options.json;
        if (options.max_file_size != null and !can_grep)
            fail("--max-file-size requires a file content search or a JSON session", .{});
        if (options.grep_memory != null and !options.json)
            fail("--grep-memory requires a JSON session", .{});
        return source;
    }
};

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print("hay: " ++ format ++ "\n", args);
    std.process.exit(exit_error);
}

/// The reader of the output going away, as in "hay x | head", is not an
/// error. Anything else that stops the output is.
fn writeFailed(stdout: *const Io.File.Writer) noreturn {
    const err = stdout.err orelse error.WriteFailed;
    if (err == error.BrokenPipe) std.process.exit(0);
    fail("cannot write the output: {t}", .{err});
}

pub fn main(init: runtime.Init) void {
    var threaded: Io.Threaded = undefined;
    const process: runtime.Process = .init(init, &threaded);
    // Every error ends the program here, with the status for errors. A
    // returned error would end it with status 1, which means "no match",
    // and only once the runtime had waited for the interface's threads,
    // which never end.
    run(process) catch |err| fail("{t}", .{err});
}

fn run(process: runtime.Process) !void {
    const io = process.io;
    const gpa = process.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const args = try process.args.toSlice(arena.allocator());
    var options: Options = .parse(arena.allocator(), @ptrCast(args));
    options.files.thread_limit = options.threads;
    if (options.command == .print) if (options.threads) |count| process.limitThreads(count);
    var skipped: Skipped = .{};
    options.files.unreadable = &skipped.unreadable;
    try options.selectInput(io, args.len == 1);
    if (options.targets.len != 0 and !options.files.no_ignore)
        options.files.global_ignore = try git_config.globalIgnorePath(arena.allocator(), io, process.environ);
    const files = try options.openFiles(arena.allocator(), io);
    search(process, options, files, &skipped) catch |err| {
        const source = files orelse return err;
        if (source.dir != null) return err;
        switch (err) {
            error.AccessDenied, error.PermissionDenied, error.FileNotFound, error.InputOutput, error.UnexpectedEndOfFile => Options.openFailed(source.prefix, err),
            else => return err,
        }
    };
}

const Skipped = struct {
    oversized: std.atomic.Value(usize) = .init(0),
    unreadable: std.atomic.Value(usize) = .init(0),

    fn exit(s: *const Skipped, matched: bool) noreturn {
        const oversized = s.oversized.raw;
        const unreadable = s.unreadable.raw;
        if (oversized != 0) std.debug.print("hay: skipped {d} file{s} larger than {d} MiB. Use -S to raise the limit.\n", .{
            oversized, if (oversized == 1) "" else "s", (Grep.Options{}).max_file_size >> 20,
        });
        if (unreadable != 0) std.debug.print("hay: could not read {d} {s}.\n", .{
            unreadable, if (unreadable == 1) "file or folder" else "files or folders",
        });
        std.process.exit(if (matched) 0 else if (unreadable != 0) exit_error else exit_no_match);
    }
};

fn search(process: runtime.Process, options: Options, files: ?Discovery, skipped: *Skipped) !void {
    const io = process.io;
    const gpa = process.gpa;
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

    const engine = hay.Engine.init(gpa, io, .{ .threads = options.threads });
    var config: Grep.Options = .{ .thread_limit = engine.threads };
    config.setLimits(options.max_file_size, options.grep_memory);
    if (options.command == .session) {
        if (options.json) {
            if (options.grep_memory == null) {
                config.summaries_only = true;
                config.memory = 32 << 20;
            }
            return EditorSession.serve(gpa, io, files.?, config, options.matching, out) catch |err| switch (err) {
                error.WriteFailed => writeFailed(&stdout),
                else => |e| return e,
            };
        }
        var store = try engine.createStore();
        defer store.deinit();
        try files.?.walk(gpa, io, &store);
        var session: Session = try .init(gpa, io, &store);
        defer session.deinit();
        var input_buffer: [8192]u8 = undefined;
        var stdin = Io.File.stdin().readerStreaming(io, &input_buffer);
        @import("LineSession.zig").serve(&session, &stdin.interface, out, options.matching) catch |err| switch (err) {
            error.WriteFailed => writeFailed(&stdout),
            error.ReadFailed => return stdin.err.?,
            else => |e| return e,
        };
        return;
    }
    const allow_color = process.environ.getPosix("NO_COLOR") == null and
        !std.mem.eql(u8, process.environ.getPosix("TERM") orelse "", "dumb");
    const color_stdout = allow_color and try Io.File.stdout().isTty(io);
    const text = options.query orelse "";
    var program: match.Regex = undefined;
    const query = options.matching.parse(text, &program) catch |err| fail("{s}", .{match.Query.errorMessage(err)});
    config.any_encoding = true;
    if (options.command == .print and !query.isRanked()) {
        if (!options.matching.content) return streamFilter(gpa, io, options.threads, files, &query, &stdout, color_stdout, skipped);
        if (options.max_file_size == null) config.max_file_size = std.math.maxInt(usize);
        config.destination = .stdout();
        var sink: Grep.Filter(Output) = .{ .io = io, .output = .{ .out = out, .color = color_stdout }, .query = &query, .full_span = color_stdout };
        Grep.scan(gpa, io, .{ .tree = files.? }, config, &sink, null) catch |err| switch (err) {
            error.WriteFailed => writeFailed(&stdout),
            else => |e| return e,
        };
        out.flush() catch writeFailed(&stdout);
        skipped.exit(sink.printed);
    }
    if (options.command == .print and options.max_file_size == null) config.oversized = &skipped.oversized;
    var store = try engine.createStore();
    config.memory = std.math.maxInt(usize);
    var corpus: Grep = .{ .store = &store, .io = io, .options = config };
    const grep = if (options.matching.content) &corpus else null;
    if (options.command == .picker) {
        const finder = Interface.run(gpa, io, &store, files, grep, text, &query, options.height, options.matching, allow_color);
        const outcome = finder catch |err| switch (err) {
            error.PromptTooLong => fail("The prompt can contain at most {d} bytes.", .{Prompt.max_len}),
            error.InvalidUtf8 => fail("the picker query must be valid UTF-8", .{}),
            error.NoTerminal => fail("the picker needs a terminal. Omit -p to print matches.", .{}),
            else => |e| return e,
        };
        switch (outcome) {
            .accepted => |selections| {
                for (selections) |item| {
                    if (grep) |g| Output.writeLocation(out, g.location(item.line), item.column, false) catch writeFailed(&stdout);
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
    var more_input = false;
    if (grep) |g| {
        g.print_query = &query;
        try g.load(.{ .tree = files.? });
    } else if (files) |source| {
        try source.walk(gpa, io, &store);
    } else {
        // The store maps a regular file, and loses pages of it when another
        // process cuts the file short. Reading one of those raises this signal.
        watchMappedInput();
        more_input = !try store.readInitial(io, .stdin(), if (options.threads == 1) std.math.maxInt(usize) else Searcher.pipe_workers);
    }

    const printed = filter(gpa, io, &store, grep, &query, out, color_stdout, more_input) catch |err| switch (err) {
        error.WriteFailed => writeFailed(&stdout),
        else => |e| return e,
    };
    out.flush() catch writeFailed(&stdout);
    skipped.exit(printed > 0);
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
    const file_read_size = 256 * 1024;

    thread_limit: ?usize = null,

    out: *Io.Writer,
    query: *const match.Query,
    color: bool,
    regex: ?*match.Regex.Locator = null,
    selector: match.Regex.Filter.Selector = .{},
    printed: bool = false,

    fn initRegex(self: *LineFilter, locator: *match.Regex.Locator) void {
        locator.init(self.query.regex orelse return);
        locator.matcher.progress.locating = self.color;
        locator.matcher.progress.batch_matches = !self.color;
        self.regex = locator;
    }

    const Pieces = struct {
        filter: *const LineFilter,
        io: Io,
        file: Io.File,
        len: usize,
        size: usize,
        slots: []Slot,
        vacant: Io.Semaphore,
        next: std.atomic.Value(usize) = .init(0),

        const Slot = struct {
            filled: Io.Event align(std.atomic.cache_line) = .unset,
            read: usize,
            head: usize,
            tail: ?usize,
            output: union(enum) { fixed: Io.Writer, color: Io.Writer.Allocating },

            fn writer(slot: *Slot) *Io.Writer {
                return switch (slot.output) {
                    .fixed => |*out| out,
                    .color => |*out| &out.writer,
                };
            }
        };

        fn work(p: *Pieces) void {
            var locator: match.Regex.Locator = undefined;
            var lines = p.filter.*;
            lines.initRegex(&locator);
            var buffer: [threads.large_piece_size]u8 = undefined;
            while (true) {
                p.vacant.waitUncancelable(p.io);
                const piece = p.next.fetchAdd(1, .monotonic);
                const start = piece * p.size;
                if (start >= p.len) return;
                const slot = &p.slots[piece % p.slots.len];
                slot.read = p.file.readPositionalAll(p.io, buffer[0..@min(p.size, p.len - start)], start) catch 0;
                lines.out = slot.writer();
                lines.out.end = 0;
                lines.fill(slot, buffer[0..slot.read]) catch {
                    slot.read = 0;
                };
                slot.filled.set(p.io);
            }
        }

        fn stop(p: *Pieces, group: *Io.Group, workers: usize) void {
            p.next.store(p.len / p.size + 1, .monotonic);
            for (0..workers) |_| p.vacant.post(p.io);
            group.await(p.io) catch {};
        }
    };

    fn fill(self: *LineFilter, slot: *Pieces.Slot, data: []const u8) !void {
        const first = std.mem.findScalar(u8, data, '\n') orelse {
            try self.out.writeAll(data);
            slot.head = data.len;
            slot.tail = null;
            return;
        };
        slot.head = first + 1;
        try self.out.writeAll(data[0..slot.head]);
        const end = literal.afterLastNewline(data);
        try self.append(data[slot.head..end]);
        slot.tail = self.out.end;
        try self.out.writeAll(data[end..]);
    }

    fn filterFile(self: *LineFilter, gpa: Allocator, io: Io, len: usize) !void {
        const file = Io.File.stdin();
        const plan = threads.planFile(self.thread_limit, io, file, len, self.query, .stdin);
        if (plan.workers == 0) return;
        const buffers = if (self.color) null else std.heap.page_allocator.alloc(u8, threads.buffer_per_worker * plan.workers) catch return;
        defer if (buffers) |buf| std.heap.page_allocator.free(buf);
        var storage: [threads.max_slots]Pieces.Slot = undefined;
        const slots = storage[0..if (buffers) |buf| buf.len / plan.piece_bytes else plan.workers + 1];
        for (slots, 0..) |*slot, i| {
            slot.filled = .unset;
            slot.output = if (buffers) |buf|
                .{ .fixed = .fixed(buf[i * plan.piece_bytes ..][0..plan.piece_bytes]) }
            else
                .{ .color = .init(gpa) };
        }
        defer if (self.color) {
            for (slots) |*slot| slot.output.color.deinit();
        };
        const initial = self.*;
        var pieces: Pieces = .{
            .filter = &initial,
            .io = io,
            .file = file,
            .len = len,
            .size = plan.piece_bytes,
            .slots = slots,
            .vacant = .{ .permits = slots.len },
        };
        var group: Io.Group = .init;
        var workers: usize = 0;
        while (workers < plan.workers) : (workers += 1) group.concurrent(io, Pieces.work, .{&pieces}) catch break;
        if (workers == 0) return;
        defer pieces.stop(&group, workers);

        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(gpa);
        var offset: usize = 0;
        while (offset < len) {
            const slot = &slots[offset / plan.piece_bytes % slots.len];
            if (!slot.filled.isSet()) {
                try self.out.flush();
                slot.filled.waitUncancelable(io);
            }
            if (slot.read < @min(plan.piece_bytes, len - offset)) break;
            offset += slot.read;
            const output = slot.writer().buffered();
            try line.appendSlice(gpa, output[0..slot.head]);
            if (slot.tail) |tail| {
                try self.append(line.items);
                if (tail != slot.head) {
                    try self.out.writeAll(output[slot.head..tail]);
                    self.printed = true;
                }
                line.clearRetainingCapacity();
                try line.appendSlice(gpa, output[tail..]);
            }
            slot.filled.reset();
            pieces.vacant.post(io);
        }
        if (Store.seek(file, offset - line.items.len, .start) == null) return error.Unseekable;
    }

    const Stream = struct {
        const max_workers = 8;
        const max_bytes = 2 * read_size;
        const sample_bytes = 512 << 10;
        const min_input_bytes = 2 << 20;
        const min_sample_ns = 112_500;
        const min_batch_ns = 4_000;
        const Slot = struct {
            input: std.ArrayList(u8) = .empty,
            ready: Io.Event = .unset,
            vacant: Io.Event = .unset,
            turn: Io.Event = .unset,
        };

        io: Io,
        filter: *LineFilter,
        output: *Io.File.Writer,
        slots: [max_workers]Slot = @splat(.{}),
        group: Io.Group = .init,
        count: usize = 0,
        next: usize = 0,
        printed: bool = false,

        fn start(p: *Stream) void {
            const count = threads.count(p.filter.thread_limit, max_workers + 1);
            p.slots[0].turn.set(p.io);
            for (1..count) |_| {
                p.slots[p.count].vacant.set(p.io);
                p.group.concurrent(p.io, work, .{ p, p.count }) catch break;
                p.count += 1;
            }
        }

        fn send(p: *Stream, gpa: Allocator, input: *std.ArrayList(u8), end: usize) !void {
            const slot = &p.slots[p.next];
            slot.vacant.waitUncancelable(p.io);
            slot.input.clearRetainingCapacity();
            try slot.input.appendSlice(gpa, input.items[end..]);
            slot.vacant.reset();
            input.items.len = end;
            std.mem.swap(std.ArrayList(u8), input, &slot.input);
            slot.ready.set(p.io);
            p.next = (p.next + 1) % p.count;
        }

        fn work(p: *Stream, i: usize) void {
            var locator: match.Regex.Locator = undefined;
            var lines = p.filter.*;
            lines.initRegex(&locator);
            if (p.filter.regex) |warm| locator.matcher = warm.matcher;
            lines.selector = p.filter.selector;
            var buffer: [max_bytes]u8 = undefined;
            var out: Io.Writer = .fixed(&buffer);
            lines.out = &out;
            const slot = &p.slots[i];
            while (true) {
                slot.ready.waitUncancelable(p.io);
                slot.ready.reset();
                if (slot.input.items.len == 0) return;
                out.end = 0;
                lines.append(slot.input.items) catch unreachable;
                slot.turn.waitUncancelable(p.io);
                slot.turn.reset();
                if (out.end != 0) {
                    p.output.interface.writeAll(out.buffered()) catch writeFailed(p.output);
                    p.output.interface.flush() catch writeFailed(p.output);
                    p.printed = true;
                }
                p.slots[(i + 1) % p.count].turn.set(p.io);
                slot.vacant.set(p.io);
            }
        }

        fn stop(p: *Stream, gpa: Allocator) void {
            if (p.count == 0) return;
            for (p.slots[0..p.count]) |*slot| {
                slot.vacant.waitUncancelable(p.io);
                slot.input.clearRetainingCapacity();
                slot.ready.set(p.io);
            }
            p.group.await(p.io) catch {};
            for (p.slots[0..p.count]) |*slot| slot.input.deinit(gpa);
            p.filter.printed = p.filter.printed or p.printed;
            p.count = 0;
        }
    };

    fn readInput(self: *LineFilter, gpa: Allocator, io: Io, stdout: *Io.File.Writer) !void {
        if (self.query.isEmpty()) {
            self.printed = try copyInput(io, self.out);
            return;
        }
        const size = Store.mappableSize(io, .stdin());
        if (size) |len| try self.filterFile(gpa, io, len);
        var stream: Stream = .{ .io = io, .filter = self, .output = stdout };
        defer stream.stop(gpa);
        var can_split = size == null and !self.color and self.thread_limit != 1 and self.regex != null and self.query.regex.?.fixed == .no;
        var processed: usize = 0;
        var elapsed: i96 = 0;
        var batches: usize = 0;
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(gpa);
        while (true) {
            const wanted: usize = if (size != null) file_read_size else read_size;
            try input.ensureUnusedCapacity(gpa, wanted);
            const buffer = input.unusedCapacitySlice()[0..wanted];
            const n = Io.File.stdin().readStreaming(io, &.{buffer}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => |e| return e,
            };
            const carried = input.items.len;
            input.items.len += n;
            const complete = literal.afterLastNewline(buffer[0..n]);
            if (complete == 0) continue;
            const end = carried + complete;
            if (can_split and processed >= Stream.min_input_bytes) {
                can_split = false;
                if (end <= Stream.max_bytes) stream.start();
            }
            if (stream.count != 0) {
                if (end <= Stream.max_bytes) {
                    try stream.send(gpa, &input, end);
                    continue;
                }
                stream.stop(gpa);
            }
            const data = input.items[0..end];
            if (can_split and processed < Stream.sample_bytes) {
                const start = Io.Timestamp.now(io, .awake).nanoseconds;
                try self.append(data);
                elapsed += Io.Timestamp.now(io, .awake).nanoseconds - start;
                batches += 1;
                if (processed + end >= Stream.sample_bytes)
                    can_split = elapsed >= Stream.min_sample_ns and elapsed >= batches * Stream.min_batch_ns;
            } else try self.append(data);
            if (can_split) processed += end;
            input.replaceRangeAssumeCapacity(0, end, &.{});
        }
        stream.stop(gpa);
        if (input.items.len != 0) {
            input.appendAssumeCapacity('\n');
            try self.append(input.items);
        }
    }

    pub fn filterPaths(self: *const LineFilter, gpa: Allocator, paths: []const u8, matches: *std.ArrayList(u8)) !bool {
        if (paths.len < 2048 or self.query.isEmpty() or (!self.color and self.query.regex == null)) return false;
        matches.clearRetainingCapacity();
        var output: Io.Writer.Allocating = .fromArrayList(gpa, matches);
        defer matches.* = output.toArrayList();
        var local: LineFilter = .{ .out = &output.writer, .query = self.query, .color = self.color };
        var locator: match.Regex.Locator = undefined;
        local.initRegex(&locator);
        local.append(paths) catch return error.OutOfMemory;
        return true;
    }

    pub fn writeBatch(self: *LineFilter, matches: []const u8) !void {
        try self.out.writeAll(matches);
        self.printed = true;
        try self.out.flush();
    }

    pub fn append(self: *LineFilter, data: []const u8) !void {
        if (self.query.isEmpty()) return self.writeBatch(data);
        if (self.regex) |locator| {
            const matcher = &locator.matcher;
            var lines = match.Regex.candidateLines(matcher, &self.selector, data);
            var found = false;
            var begin: usize = 0;
            var end: usize = 0;
            while (lines.next()) |line| {
                if (self.color) {
                    const span = lines.exactSpan() orelse locator.find(line) orelse continue;
                    try Output.writeLine(self.query, line, span, self.out, true);
                } else {
                    if (!lines.accepts(matcher, line)) continue;
                    if (lines.start != end) {
                        if (begin != end) try self.out.writeAll(data[begin..end]);
                        begin = lines.start;
                    }
                    end = lines.end;
                }
                found = true;
            }
            if (!self.color and begin != end) try self.out.writeAll(data[begin..end]);
            if (!found) return;
        } else if (!try Output.printLines(&self.selector.fixed, data, self.query.literal_text.?, self.out, .{
            .color = self.color,
            .ignore_case = self.query.ignore_case,
        })) return;
        self.printed = true;
        try self.out.flush();
    }
};

fn streamFilter(gpa: Allocator, io: Io, thread_limit: ?usize, files: ?Discovery, query: *const match.Query, stdout: *Io.File.Writer, color: bool, skipped: *const Skipped) !void {
    var locator: match.Regex.Locator = undefined;
    var output: LineFilter = .{
        .thread_limit = thread_limit,
        .out = &stdout.interface,
        .query = query,
        .color = color,
    };
    output.initRegex(&locator);
    const result = if (files) |source| source.walk(gpa, io, &output) else output.readInput(gpa, io, stdout);
    result catch |err| switch (err) {
        error.WriteFailed => writeFailed(stdout),
        else => |e| return e,
    };
    output.out.flush() catch writeFailed(stdout);
    skipped.exit(output.printed);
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
    store: *Store,
    grep: ?*Grep,
    query: *const match.Query,
    out: *Io.Writer,
    color: bool,
    more_input: bool,
) !u64 {
    if (store.lineCount() == 0) return 0;
    const workers = threads.count(store.thread_limit, if (more_input) Searcher.pipe_workers else store.chunkSlice().len);
    var searcher: Searcher = try .init(gpa, io, store, workers);
    defer searcher.deinit();
    // One search does not repay the cost of the line masks.
    searcher.use_masks = false;
    var set: Searcher.MatchSet = .{};
    if (grep != null and !color) try set.keepColumns(gpa, store);
    defer set.deinit(gpa);
    var canceled: std.atomic.Value(bool) = .init(false);
    const everything = std.math.maxInt(usize);
    const min_workers: usize = if (builtin.os.tag == .linux) 3 else 2;
    const hits = if (more_input and workers >= min_workers)
        try searcher.rankPipe(store, .stdin(), query)
    else blk: {
        if (more_input) _ = try store.readUntil(io, .stdin(), std.math.maxInt(usize));
        break :blk (try searcher.search(query, null, &set, everything, false, &canceled)).?;
    };
    if (grep != null or color or (hits.len >= 32768 and searcher.workers.len >= 2)) {
        const printer: RankedPrinter = .{ .store = store, .grep = grep, .query = query, .color = color, .matches = &set };
        try printer.write(&searcher, hits, out);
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

const RankedPrinter = struct {
    store: *const Store,
    grep: ?*const Grep,
    query: *const match.Query,
    color: bool,
    matches: *const Searcher.MatchSet,

    const batch_size = 2048;
    const Batch = struct {
        data: [threads.large_piece_size]u8 = undefined,
        written: usize = 0,
        remaining: []const Searcher.Hit,
    };

    fn write(p: *const RankedPrinter, searcher: *Searcher, hits: []const Searcher.Hit, out: *Io.Writer) !void {
        const plain = p.grep == null and !p.color;
        const per_batch: usize = if (plain) 4096 else batch_size;
        const max_batches: usize = if (plain) 8 else 12;
        const workers = searcher.workers[0..@min(searcher.workers.len, max_batches, std.math.divCeil(usize, hits.len, per_batch) catch unreachable)];
        const matcher = &searcher.workers[0].matcher;
        if (workers.len < 2) {
            for (hits) |hit| try p.writeHit(hit, matcher, out);
            return;
        }
        const batches = try searcher.gpa.alloc(Batch, workers.len);
        defer searcher.gpa.free(batches);
        var remaining = hits;
        while (remaining.len > 0) {
            const n = @min(batches.len, std.math.divCeil(usize, remaining.len, per_batch) catch unreachable);
            var group: Io.Group = .init;
            for (batches[0..n], workers[0..n], 0..) |*batch, *worker, i| {
                const count = @min(remaining.len, per_batch);
                batch.remaining = remaining[0..count];
                remaining = remaining[count..];
                if (i + 1 == n) {
                    p.render(batch, &worker.matcher);
                } else {
                    group.concurrent(searcher.io, render, .{ p, batch, &worker.matcher }) catch p.render(batch, &worker.matcher);
                }
            }
            try group.await(searcher.io);
            for (batches[0..n]) |*batch| {
                try out.writeAll(batch.data[0..batch.written]);
                for (batch.remaining) |hit| try p.writeHit(hit, matcher, out);
            }
        }
    }

    fn render(p: *const RankedPrinter, batch: *Batch, matcher: *match.Matcher) void {
        var out: Io.Writer = .fixed(&batch.data);
        batch.written = 0;
        if (p.grep == null and !p.color) {
            const ahead = 16;
            const hits = batch.remaining;
            var i: usize = 0;
            while (i < hits.len) : (i += 1) {
                if (i + ahead < hits.len) {
                    const later = p.store.line(hits[i + ahead].line());
                    @prefetch(later.ptr, .{});
                    if (later.len > 64) @prefetch(later.ptr + 64, .{});
                }
                const line = p.store.line(hits[i].line());
                const space = out.unusedCapacitySlice();
                if (space.len <= line.len) break;
                @memcpy(space[0..line.len], line);
                space[line.len] = '\n';
                out.advance(line.len + 1);
            }
            batch.written = out.end;
            batch.remaining = hits[i..];
            return;
        }
        while (batch.remaining.len != 0) {
            p.writeHit(batch.remaining[0], matcher, &out) catch break;
            batch.written = out.end;
            batch.remaining = batch.remaining[1..];
        }
    }

    fn writeHit(p: *const RankedPrinter, hit: Searcher.Hit, matcher: *match.Matcher, out: *Io.Writer) Io.Writer.Error!void {
        const index = hit.line();
        const line = p.store.line(index);
        var buffer: [match.max_terms * match.max_term_len]u32 = undefined;
        const positions = if (p.color) matcher.sortedPositions(p.query, line, &buffer) else &.{};
        if (p.grep) |g| {
            const first = if (p.color) positions[0] else p.matches.column(index);
            try Output.writeLocation(out, g.loadedLocation(index), first + 1, p.color);
        }
        if (p.color) {
            var highlight: Highlight = .{ .out = out, .line = line };
            for (positions) |pos| try highlight.add(pos, 1);
            try highlight.finish();
        } else try out.writeAll(line);
        try out.writeByte('\n');
    }
};

test "parallel ranked output retries whole rows that outgrow a batch" {
    const testing = std.testing;
    var store: Store = try .init(testing.allocator);
    defer store.deinit();
    for (0..RankedPrinter.batch_size) |_| try store.append("aXb\n");
    const large = try testing.allocator.alloc(u8, threads.large_piece_size + 1);
    defer testing.allocator.free(large);
    @memset(large, 'x');
    try store.append("ab\nab");
    try store.append(large);
    try store.append("\n");
    const query = match.Query.parse("ab");
    var searcher: Searcher = try .init(testing.allocator, testing.io, &store, 2);
    defer searcher.deinit();
    var set: Searcher.MatchSet = .{};
    defer set.deinit(testing.allocator);
    var canceled: std.atomic.Value(bool) = .init(false);
    const hits = (try searcher.search(&query, null, &set, std.math.maxInt(usize), false, &canceled)).?;
    try testing.expectEqual(RankedPrinter.batch_size + 2, hits.len);
    try testing.expect(store.line(hits[1].line()).len > threads.large_piece_size);
    const printer: RankedPrinter = .{ .store = &store, .grep = null, .query = &query, .color = true, .matches = &set };
    var expected: Io.Writer.Allocating = .init(testing.allocator);
    defer expected.deinit();
    for (hits) |hit| try printer.writeHit(hit, &searcher.workers[0].matcher, &expected.writer);
    var actual: Io.Writer.Allocating = .init(testing.allocator);
    defer actual.deinit();
    try printer.write(&searcher, hits, &actual.writer);
    try testing.expectEqualSlices(u8, expected.written(), actual.written());
}

test "the positional argument is always a query in a search" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const query: Options = .parse(arena.allocator(), &.{ "hay", "main" });
    try std.testing.expectEqualStrings("main", query.query.?);
    try std.testing.expect(query.targets.len == 0);
    try std.testing.expectEqual(.literal, query.matching.kind);
    try std.testing.expectEqual(.print, query.command);
    try std.testing.expectEqual(Terminal.Height.default, query.height);
    try std.testing.expect(!query.matching.history);
    const dir: Options = .parse(arena.allocator(), &.{ "hay", "a b", "--glob=src", "--hidden" });
    try std.testing.expectEqualStrings("a b", dir.query.?);
    try std.testing.expectEqualStrings("src", dir.targets[0]);
    try std.testing.expect(dir.files.hidden);
    const file: Options = .parse(arena.allocator(), &.{ "hay", "-g", "src/main.zig" });
    try std.testing.expectEqualStrings("src/main.zig", file.targets[0]);
    try std.testing.expect(file.query == null);
    try std.testing.expectEqualStrings("x=y", Options.parse(arena.allocator(), &.{ "hay", "-p=x=y" }).query.?);
    try std.testing.expectEqualStrings("-test", Options.parse(arena.allocator(), &.{ "hay", "-p", "--", "-test" }).query.?);
    try std.testing.expectEqual(.version, Options.parse(arena.allocator(), &.{ "hay", "--version" }).command);
    try std.testing.expectEqual(.help, Options.parse(arena.allocator(), &.{ "hay", "x", "--help" }).command);
    const tall: Options = .parse(arena.allocator(), &.{ "hay", "--picker", "--height=100%" });
    try std.testing.expectEqual(Terminal.Height{ .percent = 100 }, tall.height);
}

test "file search, matching and picker flags combine in any order" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "-fzp", "-fpz", "-zfp", "-zpf", "-pfz", "-pzf" }) |group| {
        const options: Options = .parse(arena.allocator(), &.{ "hay", group, "test", "-g", "src" });
        try std.testing.expect(options.paths_only);
        try std.testing.expectEqual(.fuzzy, options.matching.kind);
        try std.testing.expectEqual(.picker, options.command);
        try std.testing.expectEqualStrings("test", options.query.?);
        try std.testing.expectEqualStrings("src", options.targets[0]);
    }
    const printed: Options = .parse(arena.allocator(), &.{ "hay", "--files", "--glob=-project", "-HIiz=x=y" });
    try std.testing.expect(printed.files.hidden and printed.files.no_ignore);
    try std.testing.expect(printed.paths_only and printed.matching.kind == .fuzzy and printed.matching.ignore_case);
    try std.testing.expectEqual(.print, printed.command);
    try std.testing.expectEqualStrings("x=y", printed.query.?);
    try std.testing.expectEqualStrings("-project", printed.targets[0]);
}

test "short flags combine in any order around one value" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const session: Options = .parse(arena.allocator(), &.{ "hay", "-jsm", "512", "-S", "2048" });
    try std.testing.expect(session.json);
    try std.testing.expectEqual(.session, session.command);
    try std.testing.expectEqual(512, session.grep_memory.?);
    try std.testing.expectEqual(2048, session.max_file_size.?);

    const picker: Options = .parse(arena.allocator(), &.{ "hay", "-pRr", "60%", "--", "git" });
    try std.testing.expect(picker.matching.history);
    try std.testing.expectEqual(Terminal.Height{ .percent = 60 }, picker.height);
    try std.testing.expectEqualStrings("git", picker.query.?);
    try std.testing.expectEqual(.version, Options.parse(arena.allocator(), &.{ "hay", "-V" }).command);
    try std.testing.expectEqual(.help, Options.parse(arena.allocator(), &.{ "hay", "-fh" }).command);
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
    _ = threads;
    _ = git_config;
    _ = @import("input.zig");
    _ = @import("Prompt.zig");
    _ = @import("width.zig");
}

test "directory search flushes the first matching batch before the final stdout flush" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "one", .data = "skip\nhit\n" });
    var buffer: [256]u8 = undefined;
    var out: Io.Writer.Discarding = .init(&buffer);
    const query: match.Query = .{ .literal_text = "hit", .content = true };
    var sink: Grep.Filter(Output) = .{ .io = io, .output = .{ .out = &out.writer, .color = false }, .query = &query, .full_span = false };
    const tree: Discovery = .{
        .dir = try tmp.dir.openDir(io, ".", .{ .iterate = true }),
        .prefix = "",
        .options = .{ .no_ignore = true },
    };
    try Grep.scan(std.testing.allocator, io, .{ .tree = tree }, .{ .thread_limit = 1 }, &sink, null);
    try std.testing.expectEqual("one:2:1:hit\n".len, out.count);
}

test "directory search flushes waiting results before it reads another file" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "one", .data = "hit\n" });
    try tmp.dir.createDir(io, "other", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "other/two", .data = "miss\n" });
    var buffer: [256]u8 = undefined;
    var out: Io.Writer.Discarding = .init(&buffer);
    const query: match.Query = .{ .literal_text = "hit", .content = true };
    var sink: Grep.Filter(Output) = .{
        .io = io,
        .output = .{ .out = &out.writer, .color = false },
        .query = &query,
        .full_span = false,
        .next_flush = std.math.maxInt(i64) - 1,
    };
    const options: Discovery.Options = .{ .no_ignore = true };
    for ([_][]const u8{ ".", "other" }, [_]usize{ 0, "one:1:1:hit\n".len }) |path, expected| {
        const tree: Discovery = .{ .dir = try tmp.dir.openDir(io, path, .{ .iterate = true }), .prefix = "", .options = options };
        try Grep.scan(gpa, io, .{ .tree = tree }, .{ .thread_limit = 1 }, &sink, null);
        try std.testing.expectEqual(expected, out.count);
        sink.overdue_at.store(0, .monotonic);
    }
}

test "pipe workers flush before EOF and preserve order across slot reuse" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "output", .{ .read = true });
    defer file.close(io);
    var buffer: [256]u8 = undefined;
    var out = file.writerStreaming(io, &buffer);
    var re: match.Regex = undefined;
    const options: match.Options = .{ .kind = .regex };
    const query = try options.parse("^hit[0-9]+$", &re);
    var lines: LineFilter = .{ .out = &out.interface, .query = &query, .color = false };
    var stream: LineFilter.Stream = .{ .io = io, .filter = &lines, .output = &out };
    stream.start();
    if (stream.count == 0) return error.SkipZigTest;
    defer stream.stop(gpa);
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(gpa);
    var expected: Io.Writer.Allocating = .init(gpa);
    defer expected.deinit();
    for (0..63) |i| {
        try input.print(gpa, "skip\nhit{d}\ncarry", .{i});
        try stream.send(gpa, &input, input.items.len - 5);
        try std.testing.expectEqualStrings("carry", input.items);
        try expected.writer.print("hit{d}\n", .{i});
        if (i == 0) {
            stream.slots[0].vacant.waitUncancelable(io);
            try std.testing.expectEqual(expected.written().len, try file.length(io));
        }
    }
    stream.stop(gpa);
    try std.testing.expect(lines.printed);
    var actual: [512]u8 = undefined;
    const n = try file.readPositionalAll(io, &actual, 0);
    try std.testing.expectEqualStrings(expected.written(), actual[0..n]);
}
