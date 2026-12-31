//! The interface: a prompt on its first row and the matching lines below it,
//! best first. It takes the whole window or a few rows below the cursor.
//!
//! Several threads take part. The one that calls `run` owns the screen and all
//! the state in this struct that is not marked as shared. The others read
//! input, read the keyboard, and run the searches, and they report to the
//! first through a queue of events.

const Interface = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const posix = std.posix;
const input = @import("input.zig");
const match = @import("match.zig");
const Highlight = @import("Highlight.zig");
const Prompt = @import("Prompt.zig");
const Searcher = @import("Searcher.zig");
const Session = @import("Session.zig");
const Discovery = @import("Discovery.zig");
const Grep = @import("Grep.zig");
const Store = @import("Store.zig");
const Terminal = @import("Terminal.zig");
const width = @import("width.zig");
const Hit = Searcher.Hit;
const LineIndex = Store.LineIndex;

gpa: Allocator,
io: Io,
store: *Store,
grep: ?*Grep = null,
terminal: Terminal,
/// The size of the window, and how many of its rows hay draws on.
size: Terminal.Size,
height: Terminal.Height,
matching: match.Options,
color: bool,
rows: u16,
/// The next frame redraws everything: it is the first one, the window
/// changed size, or the user asked for it.
redraw_all: bool = true,
/// A hash of what each row of the list shows, or null for a row that the
/// next frame must draw. A row that would show the same is not drawn again.
drawn: std.ArrayList(Drawn) = .empty,
out: Io.File.Writer,
out_buffer: [32 * 1024]u8 = undefined,
event_buffer: [64]Event = undefined,

/// Shared: the other threads put events, this one takes them.
events: Io.Queue(Event),
/// Shared: set while a `lines_arrived` event is queued, so that the reader
/// queues one at a time.
lines_announced: std.atomic.Value(bool) = .init(false),
next_file_update: i96 = 0,
/// Shared: set when the interface is leaving, so `readKeys` stops reading
/// `/dev/tty` before the terminal returns to cooked mode.
closing: std.atomic.Value(bool) = .init(false),
search: Search = .{},

prompt: Prompt,
paths_only: bool = false,
query: match.Query = .{},
program: match.Regex = undefined,
query_error: ?[]const u8 = null,
/// The hits on display, best first. They are those of the last search that
/// finished, which may be for an older query than the one in the prompt.
hits: std.ArrayList(Hit) = .empty,
match_count: u64 = 0,
/// Counts the searches asked for. Results of an older one are dropped.
generation: u64 = 0,
/// How many hits the next search keeps. It grows when the user moves down
/// to the end of the hits on display.
limit: usize = min_limit,
/// The search for the current query has not reported yet.
searching: bool = false,
examined: u64 = 0,
deferred: std.ArrayList(Pending) = .empty,
deferred_start: usize = 0,
input_done: bool = false,

/// The row of the list the cursor is on, and the first row on screen.
selected: usize = 0,
top: usize = 0,
label_width: usize = 0,
/// The line the user moved the cursor to, for this query. New lines can rank
/// above it, so the cursor follows it rather than staying on its row.
chosen: ?LineIndex = null,
/// The lines marked with Tab, in the order they were marked. There are few
/// enough that a list searched from the front does.
marks: std.ArrayList(Selection) = .empty,
/// Finds the characters to highlight in the lines on screen.
matcher: *match.Matcher,

const Selection = struct {
    line: LineIndex,
    column: u32 = 1,

    fn earlier(_: void, a: Selection, b: Selection) bool {
        return @as(u32, @bitCast(a.line)) < @as(u32, @bitCast(b.line));
    }
};

pub const Outcome = union(enum) {
    /// The marked lines, or the line under the cursor when none is marked,
    /// in the order of the input.
    accepted: []const Selection,
    /// Enter was pressed with no line to select.
    nothing,
    canceled,
};

const Pending = struct {
    key: input.Key,
    through: u64,
};

const Event = union(enum) {
    key: input.Key,
    resized,
    /// A signal asked hay to end, or the terminal went away.
    terminated,
    search_done,
    lines_arrived,
    input_done,
    failed: anyerror,
};

/// What the interface and the search thread share, guarded by `mutex`.
const Search = struct {
    mutex: Io.Mutex = .init,
    wanted: Io.Condition = .init,
    /// Stops the search in progress. Set with a new request, and cleared
    /// when the search thread takes it.
    canceled: std.atomic.Value(bool) = .init(false),

    /// The request: the newest query, which replaces any not yet started.
    pending: bool = false,
    text: [Prompt.max_len]u8 = undefined,
    text_len: usize = 0,
    query: match.Query = .{},
    program: match.Regex = undefined,
    generation: u64 = 0,
    limit: usize = 0,

    /// The result of the last search that finished. The interface takes it
    /// by swapping `hits` with its own list, and clears `fresh` so that it
    /// takes it once.
    fresh: bool = false,
    hits: std.ArrayList(Hit) = .empty,
    match_count: u64 = 0,
    examined: u64 = 0,
    hits_generation: u64 = 0,
};

pub const min_limit = Session.page_size;
/// How long a lone escape byte may wait for the rest of a sequence before it
/// counts as the Escape key.
const escape_timeout_ms = 25;
const part_gap = 3;

const style = struct {
    const reset = "\x1b[0m";
    const bold = "\x1b[1m";
    const dim = "\x1b[2m";
    const prompt = "\x1b[36m";
    const marked = "\x1b[33m";
    const clear_to_end = "\x1b[K";
    const clear_below = "\x1b[J";
    const begin_frame = "\x1b[?2026h\x1b[?25l";
    const end_frame = "\x1b[?25h\x1b[?2026l";
};

/// Opens the interface and returns when the user accepts a line or cancels.
/// The terminal is restored before it returns. `store` must be empty: the
/// interface reads input into it.
pub fn run(
    gpa: Allocator,
    io: Io,
    store: *Store,
    files: ?Discovery,
    grep: ?*Grep,
    text: []const u8,
    initial: *const match.Query,
    height: Terminal.Height,
    matching: match.Options,
    color: bool,
) !Outcome {
    const prompt = try Prompt.init(text);
    const terminal: Terminal = try .open(io, height);
    defer Terminal.restore();
    const size = terminal.size();

    // Never freed: the other threads use it until the process exits, which
    // is after this function returns.
    const ui = try gpa.create(Interface);
    ui.* = .{
        .gpa = gpa,
        .io = io,
        .store = store,
        .grep = grep,
        .terminal = terminal,
        .size = size,
        .height = height,
        .matching = matching,
        .color = color,
        .rows = height.resolve(size.rows),
        .out = undefined,
        .events = undefined,
        .prompt = prompt,
        .paths_only = files != null and grep == null,
        .matcher = try gpa.create(match.Matcher),
    };
    ui.out = terminal.tty.writerStreaming(io, &ui.out_buffer);
    ui.events = .init(&ui.event_buffer);
    ui.matcher.* = .{};

    _ = try io.concurrent(readLines, .{ ui, files });
    _ = try io.concurrent(readKeys, .{ui});
    _ = try io.concurrent(runSearches, .{ui});
    defer ui.closing.store(true, .release);

    ui.setQuery(initial.*);
    try ui.draw();
    var batch: [16]Event = undefined;
    while (true) {
        const n = try ui.events.get(io, &batch, 1);
        for (batch[0..n]) |event| {
            if (try ui.handle(event)) |outcome| return outcome;
        }
        try ui.draw();
    }
}

fn post(ui: *Interface, event: Event) void {
    ui.events.putOneUncancelable(ui.io, event) catch {};
}

// The reader thread.

fn readLines(ui: *Interface, files: ?Discovery) void {
    if (files) |source| {
        if (ui.grep) |grep| {
            grep.progress = .{ .ctx = ui, .notify = grepProgress };
            grep.load(.{ .tree = source }) catch |err| return ui.post(.{ .failed = err });
        } else {
            source.walk(ui.gpa, ui.io, ui) catch |err| return ui.post(.{ .failed = err });
        }
        return ui.post(.input_done);
    }
    const stdin: Io.File = .stdin();
    while (true) {
        const buffer = ui.store.writable() catch |err| return ui.post(.{ .failed = err });
        const n = stdin.readStreaming(ui.io, &.{buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return ui.post(.{ .failed = err }),
        };
        ui.store.commit(n) catch |err| return ui.post(.{ .failed = err });
        ui.announce();
    }
    ui.store.finish() catch |err| return ui.post(.{ .failed = err });
    ui.post(.input_done);
}

fn grepProgress(ctx: *anyopaque) void {
    const ui: *Interface = @ptrCast(@alignCast(ctx));
    ui.announce();
}

pub fn append(ui: *Interface, paths: []const u8) !void {
    try ui.store.append(paths);
    const now = Io.Timestamp.now(ui.io, .awake).nanoseconds;
    if (now < ui.next_file_update) return;
    ui.next_file_update = now + std.time.ns_per_ms / 2;
    ui.announce();
}

fn announce(ui: *Interface) void {
    if (!ui.lines_announced.swap(true, .acq_rel)) ui.post(.lines_arrived);
}

// The keyboard thread.

fn readKeys(ui: *Interface) void {
    var buffer: [256]u8 = undefined;
    var len: usize = 0;
    while (true) {
        var taken: usize = 0;
        while (taken < len) switch (input.parse(buffer[taken..len])) {
            .key => |key| {
                ui.post(.{ .key = key[0] });
                taken += key[1];
            },
            .ignored => |n| taken += n,
            .incomplete => break,
        };
        @memmove(buffer[0 .. len - taken], buffer[taken..len]);
        len -= taken;

        // With part of a sequence in hand, the rest must follow at once.
        const ready = ui.terminal.wait(if (len > 0) escape_timeout_ms else null);
        if (ui.closing.load(.acquire)) return;
        if (ready.wake) {
            var signals: [16]u8 = undefined;
            const n = posix.read(ui.terminal.wake, &signals) catch 0;
            for (signals[0..n]) |byte| {
                ui.post(if (byte == Terminal.resized) .resized else .terminated);
            }
        }
        if (ready.keys) {
            const n = posix.read(ui.terminal.tty.handle, buffer[len..]) catch 0;
            if (n == 0) return ui.post(.terminated);
            len += n;
        } else if (!ready.wake) {
            // Time ran out: nothing follows the bytes in hand.
            if (len == 1 and buffer[0] == 0x1b) ui.post(.{ .key = .escape });
            len = 0;
        }
    }
}

// The search thread.

fn runSearches(ui: *Interface) void {
    ui.searchLoop() catch |err| ui.post(.{ .failed = err });
}

fn searchLoop(ui: *Interface) !void {
    const io = ui.io;
    const s = &ui.search;
    var session: Session = try .init(ui.gpa, io, ui.store);
    defer session.deinit();
    var text_buffer: [Prompt.max_len]u8 = undefined;
    var program: match.Regex = undefined;

    while (true) {
        s.mutex.lockUncancelable(io);
        while (!s.pending) s.wanted.waitUncancelable(io, &s.mutex);
        s.pending = false;
        s.canceled.store(false, .monotonic);
        const text = text_buffer[0..s.text_len];
        @memcpy(text, s.text[0..s.text_len]);
        const generation = s.generation;
        const limit = s.limit;
        var query = s.query;
        if (query.literal_text != null) query.literal_text = text;
        if (query.regex != null) {
            program = s.program;
            program.canceled = &s.canceled;
            query.regex = &program;
        }
        s.mutex.unlock(io);

        if (query.isEmpty()) {
            session.reset();
            continue;
        }
        const found = try session.search(text, &query, limit, &s.canceled) orelse continue;

        s.mutex.lockUncancelable(io);
        s.hits.clearRetainingCapacity();
        const copied = s.hits.appendSlice(ui.gpa, found.hits);
        s.match_count = found.count;
        s.examined = found.examined;
        s.hits_generation = generation;
        s.fresh = true;
        s.mutex.unlock(io);
        try copied;
        ui.post(.search_done);
    }
}

// The interface thread.

fn handle(ui: *Interface, event: Event) !?Outcome {
    switch (event) {
        .key => |key| return ui.handleKey(key),
        .resized => {
            ui.size = ui.terminal.size();
            ui.rows = ui.height.resolve(ui.size.rows);
            ui.redraw_all = true;
            ui.label_width = 0;
            ui.scrollToSelected();
        },
        .terminated => return .canceled,
        .failed => |err| return err,
        .search_done => {
            const s = &ui.search;
            s.mutex.lockUncancelable(ui.io);
            const current = s.fresh and s.hits_generation == ui.generation;
            if (current) {
                std.mem.swap(std.ArrayList(Hit), &ui.hits, &s.hits);
                ui.match_count = s.match_count;
                ui.examined = s.examined;
                s.fresh = false;
            }
            s.mutex.unlock(ui.io);
            if (!current) return null;

            ui.searching = false;
            ui.followChosen();
            ui.selected = @min(ui.selected, ui.listLen() -| 1);
            ui.scrollToSelected();
        },
        .lines_arrived, .input_done => {
            if (event == .input_done) ui.input_done = true;
            ui.lines_announced.store(false, .release);
        },
    }
    if (try ui.replayDeferred()) |outcome| return outcome;
    if (!ui.searching and !ui.query.isEmpty() and ui.examined < ui.store.lineCount()) {
        ui.startSearch();
    }
    return null;
}

fn handleKey(ui: *Interface, key: input.Key) !?Outcome {
    if (key == .escape or key == .cancel) return .canceled;
    if (ui.deferred.getLastOrNull()) |last| {
        if (last.key == .enter) return null;
    }
    try ui.deferred.append(ui.gpa, .{ .key = key, .through = ui.store.lineCount() });
    return ui.replayDeferred();
}

fn replayDeferred(ui: *Interface) !?Outcome {
    while (ui.deferred_start < ui.deferred.items.len) : (ui.deferred_start += 1) {
        const pending = ui.deferred.items[ui.deferred_start];
        const key = pending.key;
        switch (key) {
            .text => |text| {
                if (ui.prompt.insert(text.slice())) {
                    ui.queryChanged();
                } else {
                    ui.invalidQuery(std.fmt.comptimePrint("The prompt can contain at most {d} bytes.", .{Prompt.max_len}));
                }
            },
            .backspace => if (ui.prompt.backspace()) ui.queryChanged(),
            .delete => if (ui.prompt.delete()) ui.queryChanged(),
            .kill_line => if (ui.prompt.killLine()) ui.queryChanged(),
            .kill_word => if (ui.prompt.killWord()) ui.queryChanged(),
            .left => ui.prompt.left(),
            .right => ui.prompt.right(),
            .home => ui.prompt.home(),
            .end => ui.prompt.end(),
            .redraw => ui.redraw_all = true,
            .up, .down, .page_up, .page_down, .tab, .back_tab, .enter => {
                if (ui.query_error != null) continue;
                if (ui.searching or (!ui.input_done and ui.store.lineCount() == 0)) return null;
                const needed = if (ui.input_done) ui.store.lineCount() else @max(1, pending.through);
                if (!ui.query.isEmpty() and ui.examined < needed) {
                    ui.startSearch();
                    return null;
                }
                if (key == .enter) return try ui.accept();
                if (!try ui.move(key)) return null;
            },
            .escape, .cancel => unreachable,
        }
    }
    ui.deferred.clearRetainingCapacity();
    ui.deferred_start = 0;
    return null;
}

fn move(ui: *Interface, key: input.Key) !bool {
    std.debug.assert(!ui.searching);
    const page = ui.listRows();
    const target = switch (key) {
        .up, .back_tab => ui.selected -| 1,
        .down, .tab => ui.selected + 1,
        .page_up => ui.selected -| page,
        .page_down => ui.selected + page,
        else => unreachable,
    };
    const more_exist = !ui.showsAllLines() and ui.hits.items.len < ui.match_count;
    if (more_exist and target >= ui.hits.items.len) {
        ui.fetchMore();
        return false;
    }
    if (key == .tab or key == .back_tab) {
        if (ui.lineAt(ui.selected)) |line| try ui.toggleMark(line);
    }
    ui.selected = @min(target, ui.listLen() -| 1);
    ui.chosen = ui.lineAt(ui.selected);
    ui.scrollToSelected();
    if (more_exist and ui.selected + page >= ui.hits.items.len) ui.fetchMore();
    return true;
}

fn accept(ui: *Interface) !Outcome {
    if (ui.marks.items.len == 0) {
        const line = ui.lineAt(ui.selected) orelse return .nothing;
        try ui.toggleMark(line);
    }
    std.mem.sortUnstable(Selection, ui.marks.items, {}, Selection.earlier);
    return .{ .accepted = ui.marks.items };
}

fn followChosen(ui: *Interface) void {
    const line = ui.chosen orelse return;
    if (ui.showsAllLines()) return;
    for (ui.hits.items, 0..) |hit, row| {
        if (hit.line() == line) {
            ui.selected = row;
            return;
        }
    }
    if (ui.hits.items.len < ui.match_count) ui.fetchMore();
}

fn markIndex(ui: *const Interface, line: LineIndex) ?usize {
    for (ui.marks.items, 0..) |mark, i| {
        if (mark.line == line) return i;
    }
    return null;
}

fn toggleMark(ui: *Interface, line: LineIndex) !void {
    if (ui.markIndex(line)) |i| {
        _ = ui.marks.swapRemove(i);
        return;
    }
    var mark: Selection = .{ .line = line };
    if (ui.grep != null) {
        const text = ui.store.line(line);
        mark.column = if (ui.query.isRanked())
            ui.matcher.firstPosition(&ui.query, text) + 1
        else
            @intCast(ui.query.findRange(text).?.start + 1);
    }
    try ui.marks.append(ui.gpa, mark);
}

fn fetchMore(ui: *Interface) void {
    ui.limit *|= 4;
    ui.startSearch();
}

fn showsAllLines(ui: *const Interface) bool {
    return ui.query.isEmpty() and ui.query_error == null;
}

fn invalidQuery(ui: *Interface, message: []const u8) void {
    ui.query = .{};
    ui.query_error = message;
    ui.hits.clearRetainingCapacity();
    ui.match_count = 0;
    ui.startSearch();
}

fn queryChanged(ui: *Interface) void {
    const query = ui.matching.parse(ui.prompt.text(), &ui.program) catch |err| return ui.invalidQuery(match.Query.errorMessage(err));
    ui.setQuery(query);
}

fn setQuery(ui: *Interface, query: match.Query) void {
    ui.selected = 0;
    ui.top = 0;
    ui.label_width = 0;
    ui.chosen = null;
    ui.limit = @max(min_limit, 2 * ui.listRows());
    ui.query = query;
    ui.query_error = null;
    ui.startSearch();
}

/// Asks the search thread for the query in the prompt, in place of whatever
/// it is doing. An empty query only stops it.
fn startSearch(ui: *Interface) void {
    const s = &ui.search;
    const text = if (ui.query_error == null) ui.prompt.text() else "";
    ui.generation += 1;
    ui.searching = !ui.query.isEmpty();

    s.mutex.lockUncancelable(ui.io);
    s.canceled.store(true, .monotonic);
    @memcpy(s.text[0..text.len], text);
    s.text_len = text.len;
    s.query = ui.query;
    if (ui.query.regex) |re| s.program = re.*;
    s.generation = ui.generation;
    s.limit = ui.limit;
    s.pending = true;
    s.mutex.unlock(ui.io);
    s.wanted.signal(ui.io);
}

fn listRows(ui: *const Interface) usize {
    return ui.rows -| 1;
}

/// How many lines the list holds: every line for an empty query, and the
/// hits on display otherwise.
fn listLen(ui: *const Interface) usize {
    if (!ui.showsAllLines()) return ui.hits.items.len;
    return std.math.cast(usize, ui.store.lineCount()) orelse std.math.maxInt(usize);
}

fn lineAt(ui: *const Interface, row: usize) ?LineIndex {
    if (ui.showsAllLines()) return ui.store.nth(row);
    return if (row < ui.hits.items.len) ui.hits.items[row].line() else null;
}

fn scrollToSelected(ui: *Interface) void {
    const rows = @max(1, ui.listRows());
    if (ui.selected < ui.top) ui.top = ui.selected;
    if (ui.selected >= ui.top + rows) ui.top = ui.selected + 1 - rows;
}

fn modeFlags(ui: *const Interface, buffer: *[6]u8) []const u8 {
    const matching = ui.matching;
    const flags = [_]struct { bool, u8 }{
        .{ ui.paths_only, 'f' },
        .{ matching.history, 'R' },
        .{ matching.kind == .fuzzy and !matching.history, 'z' },
        .{ matching.kind == .regex, 'e' },
        .{ matching.ignore_case, 'i' },
    };
    buffer[0] = '-';
    var len: usize = 1;
    for (flags) |flag| {
        if (!flag[0]) continue;
        buffer[len] = flag[1];
        len += 1;
    }
    return if (len > 1) buffer[0..len] else "";
}

fn drawPrompt(ui: *const Interface, w: *Io.Writer) !usize {
    const cols: usize = ui.size.cols;
    const prefix = if (cols >= 3) "❯ " else "";
    const lead = columns(prefix);
    const total = ui.store.lineCount();
    var marks_buffer: [32]u8 = undefined;
    var counts_buffer: [64]u8 = undefined;
    var flags_buffer: [6]u8 = undefined;
    const Part = struct { text: []const u8, style: []const u8 };
    const parts = [_]Part{
        .{
            .text = if (ui.marks.items.len > 0) try std.fmt.bufPrint(&marks_buffer, "{d} marked", .{ui.marks.items.len}) else "",
            .style = if (ui.color) style.marked else "",
        },
        .{
            .text = if (ui.searching) "..." else try std.fmt.bufPrint(&counts_buffer, "{d}/{d}{s}", .{
                if (ui.showsAllLines()) total else ui.match_count,
                total,
                if (ui.input_done) "" else " ...",
            }),
            .style = style.dim,
        },
        .{ .text = ui.modeFlags(&flags_buffer), .style = if (ui.color) style.prompt else "" },
    };

    const available = cols -| (lead + 4);
    const query_width = columns(ui.prompt.text());
    var shown: usize = 0;
    var info_width: usize = 0;
    for (parts, 1..) |part, n| {
        if (part.text.len == 0) continue;
        const wanted = info_width + part.text.len + @as(usize, if (info_width > 0) part_gap else 0);
        if (wanted + (if (n == 1) 0 else query_width) > available) break;
        info_width = wanted;
        shown = n;
    }

    // The prompt, cut on the left when it is too long to keep the cursor in view.
    const cursor_col = columns(ui.prompt.beforeCursor());
    const room = if (info_width > 0) cols - (lead + info_width + 4) else cols -| (lead + 1);
    const skipped = cursor_col -| room;
    // Each row is cleared before it is written. After a row that reaches the
    // right edge the cursor is still on the last column, and clearing from
    // there would erase the character just written.
    try w.writeAll(style.clear_to_end);
    if (ui.color) try w.writeAll(style.bold ++ style.prompt);
    try w.writeAll(prefix);
    if (ui.color) try w.writeAll(style.reset);
    _ = try writeClipped(w, ui.prompt.text(), .{}, Highlight.unmatched, skipped, room + 1);
    if (info_width > 0) try w.print("\x1b[{d}G", .{cols - info_width});
    var gap: usize = 0;
    for (parts[0..shown]) |part| {
        if (part.text.len == 0) continue;
        try w.splatByteAll(' ', gap);
        try w.print("{s}{s}" ++ style.reset, .{ part.style, part.text });
        gap = part_gap;
    }
    return lead + 1 + cursor_col - skipped;
}

const Drawn = struct {
    hash: ?u64 = null,
    index: ?LineIndex = null,
    generation: ?u64 = null,
    label_columns: usize = 0,
    row: Row = .{},
};

fn draw(ui: *Interface) !void {
    const w = &ui.out.interface;
    const cols: usize = ui.size.cols;
    const empty = ui.showsAllLines();
    // Between frames the cursor rests on the prompt's row. Every move within
    // a frame is relative to it, since the rows may be anywhere in the window.
    try w.writeAll(style.begin_frame);
    try w.writeAll(if (ui.terminal.full_screen) "\x1b[H" else "\r");
    // While a search is pending, the list is about to be replaced, and no
    // key can change it, so only the prompt's row is drawn. Drawing the list
    // would show the hits of the old query for a moment, or none at all.
    const list_rows = if (ui.searching) 0 else ui.listRows();
    if (ui.redraw_all) {
        try ui.terminal.reserve(w, ui.rows);
        try w.writeAll(style.clear_below);
        try ui.drawn.resize(ui.gpa, ui.listRows());
        @memset(ui.drawn.items, .{});
        ui.redraw_all = false;
    }

    const cursor = try ui.drawPrompt(w);
    var positions: [Prompt.max_len]u32 = undefined;
    // Finding a line by its place in the input walks the chunks, so only the
    // first one is found that way.
    var next_in_input = if (empty) ui.store.nth(ui.top) else null;
    const visible = ui.drawn.items[0..list_rows];
    for (visible, 0..) |*cached, row| {
        const found = if (empty) next_in_input else ui.lineAt(ui.top + row);
        if (empty and found != null) next_in_input = ui.store.after(found.?);
        if (cached.index != found) {
            cached.* = .{ .index = found, .hash = cached.hash };
            if (found) |index| {
                const line = ui.store.line(index);
                cached.row = .{
                    .line = line,
                    .location = if (ui.grep) |grep| grep.location(index) else null,
                    .number = if (ui.matching.history) .parse(line) else null,
                };
                if (ui.grep != null or ui.matching.history) cached.label_columns = cached.row.labelColumns(cols);
            }
        }
        ui.label_width = @max(ui.label_width, cached.label_columns);
    }
    // How far the cursor is below the prompt's row.
    var down: usize = 0;
    var buffer: [2048]u8 = undefined;
    for (visible, 0..) |*cached, row| {
        var shown: Row = .{};
        if (ui.query_error) |message| {
            if (row == 0) shown.line = message;
        } else if (cached.index) |index| {
            const selected = ui.top + row == ui.selected;
            const marked = ui.markIndex(index) != null;
            if (cached.generation == ui.generation and cached.row.label_width == ui.label_width and
                cached.row.selected == selected and cached.row.marked == marked) continue;
            cached.generation = ui.generation;
            cached.row.label_width = ui.label_width;
            cached.row.selected = selected;
            cached.row.marked = marked;
            shown = cached.row;
            if (!empty and (ui.color or ui.grep != null)) {
                if (!ui.color and ui.query.isRanked()) {
                    positions[0] = ui.matcher.firstPosition(&ui.query, shown.line.?);
                    shown.highlights = .{ .positions = positions[0..1] };
                } else {
                    shown.highlights = ui.matcher.highlights(&ui.query, shown.line.?, &positions);
                }
            }
        } else if (row == 0 and ui.input_done) {
            shown.line = if (ui.marks.items.len > 0) "No matches. Enter prints the marked selection." else "No matches.";
        }
        var hashing: Io.Writer.Hashing(std.hash.Wyhash) = .initHasher(.init(0), &buffer);
        shown.write(&hashing.writer, cols, ui.color) catch unreachable;
        const buffered = hashing.hasher.total_len == 0;
        hashing.hasher.update(hashing.writer.buffered());
        const hash = hashing.hasher.final();
        if (cached.hash == hash) continue;
        cached.hash = hash;
        // Unchanged rows are skipped with one move down. The rows exist, so
        // neither move needs to scroll.
        const next = row + 1;
        if (next == down + 1) {
            try w.writeAll("\r\n");
        } else {
            try w.print("\r\x1b[{d}B", .{next - down});
        }
        try w.writeAll(style.clear_to_end);
        down = next;
        if (buffered) try w.writeAll(hashing.writer.buffered()) else try shown.write(w, cols, ui.color);
    }

    if (down > 0) try w.print("\x1b[{d}A", .{down});
    try w.print("\x1b[{d}G" ++ style.end_frame, .{cursor});
    try w.flush();
}

const HistoryNumber = struct {
    start: usize,
    end: usize,
    text_start: usize,

    fn parse(line: []const u8) ?HistoryNumber {
        const start = std.mem.findNone(u8, line, " ") orelse return null;
        const digits_end = std.mem.findNonePos(u8, line, start, "0123456789") orelse return null;
        if (digits_end == start or digits_end + 2 > line.len or line[digits_end + 1] != ' ') return null;
        return switch (line[digits_end]) {
            ' ' => .{ .start = start, .end = digits_end, .text_start = digits_end + 2 },
            '*' => .{ .start = start, .end = digits_end + 1, .text_start = digits_end + 2 },
            else => null,
        };
    }
};

/// What one row of the list shows. A row past the end of the list is empty.
const Row = struct {
    line: ?[]const u8 = null,
    location: ?Grep.Location = null,
    number: ?HistoryNumber = null,
    label_width: usize = 0,
    highlights: match.Highlights = .{},
    selected: bool = false,
    marked: bool = false,

    fn textColumns(cols: usize) usize {
        return cols -| 3;
    }

    fn labelColumns(row: *const Row, cols: usize) usize {
        var discarding: Io.Writer.Discarding = .init(&.{});
        return row.writeLabel(&discarding.writer, textColumns(cols), .{}) catch unreachable;
    }

    fn writeLabel(row: *const Row, w: *Io.Writer, space: usize, highlights: match.Highlights) Io.Writer.Error!usize {
        const base = if (row.marked) style.marked else Highlight.unmatched;
        if (row.location) |loc| {
            var buf: [32]u8 = undefined;
            const number = std.fmt.bufPrint(&buf, ":{d}", .{loc.line}) catch unreachable;
            const path_width = space / 2 -| number.len;
            const skip = columns(loc.path) -| path_width;
            const path_columns = try writeClipped(w, loc.path, .{}, base, skip, path_width);
            return path_columns + try writeClipped(w, number, .{}, base, 0, space - path_columns);
        }
        const number = row.number orelse return 0;
        return writeClipped(w, row.line.?[0..number.end], highlights, base, number.start, space / 2);
    }

    fn write(row: *const Row, w: *Io.Writer, cols: usize, color: bool) Io.Writer.Error!void {
        const line = row.line orelse return;
        // Two columns before the line: a pointer on the current line, and a
        // mark on the marked ones.
        if (row.selected or row.marked) try w.writeAll(style.bold);
        if (color) try w.writeAll(if (row.marked) style.marked else if (row.selected) style.prompt else "");
        try w.writeAll(if (row.selected) "❯" else if (row.marked) "+" else " ");
        try w.writeByte(if (!color and row.selected and row.marked) '+' else ' ');
        if (row.selected or row.marked) try w.writeAll(style.reset);

        const highlights: match.Highlights = if (color) row.highlights else .{};
        const labeled = row.location != null or row.number != null;
        var space = textColumns(cols);
        if (labeled) {
            if (color) try w.writeAll(if (row.marked) style.marked else if (row.selected) "" else style.dim);
            const label_columns = try row.writeLabel(w, space, highlights);
            const padding = @min(@max(row.label_width, label_columns) + 2, space) - label_columns;
            try w.splatByteAll(' ', padding);
            if (color) try w.writeAll(style.reset);
            space -= label_columns + padding;
        }

        const text_start = if (row.location != null)
            @min(std.mem.findNone(u8, line, " \t") orelse line.len, row.highlights.first())
        else if (row.number) |number| number.text_start else 0;
        var skip = columns(line[0..text_start]);
        if (row.location != null and space > 1 and overflows(line, skip, space)) {
            const first = columns(line[0..row.highlights.first()]);
            if (first + 1 >= skip + space) {
                skip = first - space / 2 + 1;
                try writeEllipsis(w, color);
                space -= 1;
            }
        }
        const cut = overflows(line, skip, space);
        const base = if (color and row.marked and !labeled) style.marked else Highlight.unmatched;
        if (row.selected) try w.writeAll(style.bold);
        if (color) try w.writeAll(base);
        _ = try writeClipped(w, line, highlights, base, skip, if (cut) space -| 1 else space);
        try w.writeAll(style.reset);
        if (cut and space > 0) try writeEllipsis(w, color);
    }

    fn writeEllipsis(w: *Io.Writer, color: bool) Io.Writer.Error!void {
        try w.writeAll(if (color) style.dim ++ "…" ++ style.reset else "…");
    }
};

fn overflows(text: []const u8, skip: usize, max_cols: usize) bool {
    var discarding: Io.Writer.Discarding = .init(&.{});
    const seen = writeClipped(&discarding.writer, text, .{}, "", skip, max_cols +| 2) catch unreachable;
    return seen > max_cols;
}

/// How many columns `text` takes on screen.
fn columns(text: []const u8) usize {
    var null_writer: Io.Writer.Discarding = .init(&.{});
    const no_limit = std.math.maxInt(usize);
    return writeClipped(&null_writer.writer, text, .{}, "", 0, no_limit) catch unreachable;
}

/// One character of a line as the screen shows it.
const Glyph = struct {
    /// The bytes it takes in the line.
    len: usize,
    /// The columns it takes on screen.
    cols: usize,
    kind: enum {
        /// Written as it is.
        plain,
        /// A control character, shown as a caret and a letter.
        control,
        /// Bytes that are not UTF-8, or a control character above ASCII,
        /// shown as the replacement character.
        replaced,
    },

    const replacement = "\u{fffd}";

    /// Reads the glyph at the start of `text`. Asserts that there is a byte.
    fn at(text: []const u8) Glyph {
        const c = text[0];
        if (c < 0x80) {
            if (std.ascii.isControl(c)) return .{ .len = 1, .cols = 2, .kind = .control };
            return .{ .len = 1, .cols = 1, .kind = .plain };
        }
        const bad: Glyph = .{ .len = 1, .cols = 1, .kind = .replaced };
        const len = std.unicode.utf8ByteSequenceLength(c) catch return bad;
        if (len > text.len) return bad;
        const character = std.unicode.utf8Decode(text[0..len]) catch return bad;
        // U+0080 to U+009F are control characters too, and some terminals
        // obey them.
        if (character < 0xa0) return .{ .len = len, .cols = 1, .kind = .replaced };
        return .{ .len = len, .cols = width.of(character), .kind = .plain };
    }
};

/// Writes `text` without its first `skip` columns, and stops before column
/// `skip + max_cols`. Control characters and bytes that are not UTF-8 are shown in a
/// harmless form, so that no input can send commands to the terminal.
/// Returns the columns written.
fn writeClipped(
    w: *Io.Writer,
    text: []const u8,
    highlights: match.Highlights,
    unmatched: []const u8,
    skip: usize,
    max_cols: usize,
) Io.Writer.Error!usize {
    const positions = highlights.positions;
    var col: usize = 0;
    var next_position: usize = 0;
    var matched = false;
    var i: usize = 0;
    while (i < text.len) {
        const glyph: Glyph = .at(text[i..]);
        const end = i + glyph.len;
        if (col + glyph.cols > skip +| max_cols) break;

        while (next_position < positions.len and positions[next_position] < i) next_position += 1;
        const is_match = if (highlights.range) |r|
            r.start < end and r.end > i
        else
            next_position < positions.len and positions[next_position] < end;
        // Skip zero-width marks at the left edge so they do not attach to
        // whatever precedes this slice.
        if (col >= skip and (glyph.cols > 0 or col > skip)) {
            if (is_match != matched) {
                try w.writeAll(if (is_match) Highlight.matched else unmatched);
                matched = is_match;
            }
            switch (glyph.kind) {
                .plain => try w.writeAll(text[i..end]),
                .control => try w.writeAll(&.{ '^', text[i] ^ 0x40 }),
                .replaced => try w.writeAll(Glyph.replacement),
            }
        } else if (col + glyph.cols > skip) {
            // The cut goes through a wide character: its right half is blank.
            try w.splatByteAll(' ', col + glyph.cols - skip);
        }
        col += glyph.cols;
        i = end;
    }
    if (matched) try w.writeAll(unmatched);
    return col -| skip;
}

const testing = std.testing;

fn expectClipped(
    expected: []const u8,
    text: []const u8,
    positions: []const u32,
    skip: usize,
    max_cols: usize,
) !void {
    var buffer: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    _ = try writeClipped(&w, text, .{ .positions = positions }, Highlight.unmatched, skip, max_cols);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "lines are cut at the right edge" {
    try expectClipped("src/main.zig", "src/main.zig", &.{}, 0, 80);
    try expectClipped("src/", "src/main.zig", &.{}, 0, 4);
    try expectClipped("main", "src/main.zig", &.{}, 4, 4);
    try expectClipped("", "src/main.zig", &.{}, 0, 0);
    // A character is never cut in half.
    try expectClipped("a\xc3\xa9", "a\xc3\xa9\xe2\x82\xacb", &.{}, 0, 2);
    try testing.expectEqual(4, columns("a\xc3\xa9\xe2\x82\xacb"));
}

test "control characters are shown, not sent" {
    try expectClipped("a^[[2J^Ib^?", "a\x1b[2J\tb\x7f", &.{}, 0, 80);
    // One that does not fit whole is left out.
    try expectClipped("a", "a\x1b", &.{}, 0, 2);
    try testing.expectEqual(3, columns("a\x1b"));
}

test "matched characters are marked" {
    const on = Highlight.matched;
    const off = Highlight.unmatched;
    const marked = "s" ++ on ++ "rc" ++ off ++ "/" ++ on ++ "m" ++ off;
    try expectClipped(marked, "src/m", &.{ 1, 2, 4 }, 0, 80);
    // Every byte of a matched character is marked together.
    try expectClipped(on ++ "\xc3\xa9" ++ off ++ "x", "\xc3\xa9x", &.{ 0, 1 }, 0, 80);
    try expectClipped("ab" ++ on ++ "c" ++ off, "abcd", &.{2}, 0, 3);
}

test "wide and combining characters take their columns" {
    // Each ideograph is two columns.
    try testing.expectEqual(6, columns("\u{65e5}\u{672c}\u{8a9e}"));
    try expectClipped("a\u{65e5}", "a\u{65e5}\u{672c}", &.{}, 0, 3);
    try expectClipped("a\u{65e5}", "a\u{65e5}\u{672c}", &.{}, 0, 4);
    try expectClipped("a\u{65e5}\u{672c}", "a\u{65e5}\u{672c}", &.{}, 0, 5);
    // A combining accent takes none, and stays with its letter, but is dropped
    // if its base character was clipped on the left or when max_cols is 0.
    try testing.expectEqual(2, columns("e\u{301}x"));
    try expectClipped("e\u{301}", "e\u{301}x", &.{}, 0, 1);
    try expectClipped("x", "e\u{301}x", &.{}, 1, 5);
    try expectClipped("", "\u{301}a", &.{}, 0, 0);
    // A cut through a wide character leaves a blank.
    try expectClipped(" b", "\u{65e5}b", &.{}, 1, 5);
    try testing.expectEqual(2, columns("\u{1f600}"));
}

test "bytes that are not text are replaced" {
    const r = Glyph.replacement;
    try expectClipped("a" ++ r ++ "b", "a\xffb", &.{}, 0, 80);
    // A character cut short at the end of the line.
    try expectClipped("a" ++ r ++ r, "a\xe6\x97", &.{}, 0, 80);
    // U+009B, which some terminals take as the start of a command.
    try expectClipped("a" ++ r ++ "2J", "a\xc2\x9b2J", &.{}, 0, 80);
    try testing.expectEqual(3, columns("a\xffb"));
}

fn expectRow(expected: []const u8, row: Row, cols: usize) !void {
    var buffer: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try row.write(&w, cols, false);
    var plain: [512]u8 = undefined;
    var len: usize = 0;
    var rest = w.buffered();
    while (rest.len > 0) {
        if (rest[0] == 0x1b) {
            rest = rest[std.mem.findScalar(u8, rest, 'm').? + 1 ..];
            continue;
        }
        plain[len] = rest[0];
        len += 1;
        rest = rest[1..];
    }
    try testing.expectEqualStrings(expected, plain[0..len]);
    try testing.expect(columns(plain[0..len]) <= cols);
}

test "text rows align the code after the location and leave out its indentation" {
    const location: Grep.Location = .{ .path = "src/a.zig", .line = 7 };
    const row: Row = .{
        .line = "    const x = 1;",
        .location = location,
        .label_width = 14,
        .highlights = .{ .positions = &.{ 10, 11 } },
    };
    try expectRow("  src/a.zig:7     const x = 1;", row, 80);
    var selected = row;
    selected.selected = true;
    try expectRow("❯ src/a.zig:7     const x = 1;", selected, 80);
    selected.marked = true;
    try expectRow("❯+src/a.zig:7     const x = 1;", selected, 80);
    selected.selected = false;
    try expectRow("+ src/a.zig:7     const x = 1;", selected, 80);
    var indented = row;
    indented.highlights = .{};
    try expectRow("  src/a.zig:7         const x = 1;", indented, 80);
    indented.highlights = .{ .positions = &.{2} };
    try expectRow("  src/a.zig:7       const x = 1;", indented, 80);
}

test "a cut line ends in an ellipsis and keeps its first match in view" {
    var row: Row = .{ .line = "abcdefghij" };
    try expectRow("  abcdefghij", row, 13);
    try expectRow("  abcdefgh…", row, 12);
    row = .{
        .line = "0123456789abcdefghijklmnopqrstuvwxyz",
        .location = .{ .path = "a", .line = 1 },
        .highlights = .{ .positions = &.{9} },
    };
    try expectRow("  a:1  0123456789…", row, 19);
    row.highlights = .{ .positions = &.{10} };
    try expectRow("  a:1  …6789abcde…", row, 19);
    row.highlights = .{ .positions = &.{20} };
    try expectRow("  a:1  …ghijklmno…", row, 19);
    row.highlights = .{ .positions = &.{35} };
    try expectRow("  a:1  …vwxyz", row, 19);
    for (0..20) |cols| {
        var buffer: [256]u8 = undefined;
        var w: Io.Writer = .fixed(&buffer);
        try row.write(&w, cols, true);
        try testing.expect(std.unicode.utf8ValidateSlice(w.buffered()));
    }
}

test "history rows show the number apart from the command" {
    for ([_]struct { []const u8, []const u8 }{
        .{ "  184  hay main", "  184   hay main" },
        .{ " 1184* hay main", "  1184*  hay main" },
        .{ "  184   secret", "  184    secret" },
        .{ "7z x file", "  7z x file" },
        .{ "git status", "  git status" },
        .{ "184", "  184" },
        .{ "", "  " },
    }) |case| {
        const number: ?HistoryNumber = .parse(case[0]);
        try expectRow(case[1], .{ .line = case[0], .number = number, .label_width = if (number != null) 4 else 0 }, 80);
    }
}

test "the prompt shows marks, counts and the flags that set the mode" {
    const Case = struct { []const u8, bool, match.Options };
    for ([_]Case{
        .{ "", false, .{ .kind = .literal } },
        .{ "-i", false, .{ .kind = .literal, .ignore_case = true } },
        .{ "-z", false, .{ .kind = .fuzzy } },
        .{ "-zi", false, .{ .kind = .fuzzy, .ignore_case = true } },
        .{ "-ei", false, .{ .kind = .regex, .ignore_case = true } },
        .{ "-R", false, .{ .kind = .fuzzy, .history = true } },
        .{ "-Ri", false, .{ .kind = .fuzzy, .history = true, .ignore_case = true } },
        .{ "-f", true, .{ .kind = .literal } },
        .{ "-fz", true, .{ .kind = .fuzzy } },
    }) |case| {
        var t: TestInterface = undefined;
        try t.init("");
        defer t.deinit();
        t.ui.paths_only = case[1];
        t.ui.matching = case[2];
        var flags: [6]u8 = undefined;
        try testing.expectEqualStrings(case[0], t.ui.modeFlags(&flags));
    }

    var t: TestInterface = undefined;
    try t.init("");
    defer t.deinit();
    try t.store.append("one\ntwo\n");
    _ = try t.ui.handle(.input_done);
    try t.ui.toggleMark(t.store.nth(0).?);
    t.ui.color = false;
    var buffer: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    _ = try t.ui.drawPrompt(&w);
    const reset = style.reset;
    try testing.expectEqualStrings(
        style.clear_to_end ++ "❯ \x1b[61G1 marked" ++ reset ++ "   " ++ style.dim ++ "2/2" ++ reset ++ "   -z" ++ reset,
        w.buffered(),
    );
}

const TestInterface = struct {
    store: Store,
    ui: Interface,

    fn init(t: *TestInterface, text: []const u8) !void {
        t.store = try .init(testing.allocator);
        t.ui = .{
            .gpa = testing.allocator,
            .io = testing.io,
            .store = &t.store,
            .size = .{ .cols = 80, .rows = 30 },
            .height = .default,
            .rows = 12,
            .matching = .{},
            .color = true,
            .terminal = undefined,
            .out = undefined,
            .events = undefined,
            .prompt = try .init(text),
            .matcher = undefined,
        };
        t.ui.queryChanged();
    }

    fn deinit(t: *TestInterface) void {
        const ui = &t.ui;
        ui.drawn.deinit(ui.gpa);
        ui.deferred.deinit(ui.gpa);
        ui.hits.deinit(ui.gpa);
        ui.marks.deinit(ui.gpa);
        ui.search.hits.deinit(ui.gpa);
        t.store.deinit();
    }

    fn searchNow(t: *TestInterface) !void {
        const ui = &t.ui;
        const s = &ui.search;
        try testing.expect(s.pending);
        s.pending = false;
        s.canceled.store(false, .monotonic);
        var finder: Searcher = try .init(ui.gpa, ui.io, &t.store, 1);
        defer finder.deinit();
        var set: Searcher.MatchSet = .{};
        defer set.deinit(ui.gpa);
        const found = (try finder.search(&ui.query, null, &set, s.limit, false, &s.canceled)).?;
        s.hits.clearRetainingCapacity();
        try s.hits.appendSlice(ui.gpa, found);
        s.fresh = true;
        s.hits_generation = s.generation;
        s.match_count = set.count;
        s.examined = set.examined;
    }

    fn selected(t: *TestInterface, event: Event, expected: []const u8) !void {
        const result = (try t.ui.handle(event)).?;
        try testing.expectEqual(1, result.accepted.len);
        try testing.expectEqualStrings(expected, t.store.line(result.accepted[0].line));
    }
};

test "a long prompt keeps the cursor and mark count visible as the window shrinks" {
    var t: TestInterface = undefined;
    try t.init("日本語のファイル名-abcdefghijklmnopqrstuv");
    defer t.deinit();
    try t.store.append("selected\n");
    try t.ui.toggleMark(t.store.nth(0).?);
    for (1..81) |cols| {
        t.ui.size.cols = @intCast(cols);
        var buffer: [256]u8 = undefined;
        var w: Io.Writer = .fixed(&buffer);
        const cursor = try t.ui.drawPrompt(&w);
        try testing.expect(cursor >= 1 and cursor <= cols);
        try testing.expect(std.unicode.utf8ValidateSlice(w.buffered()));
        if (cols >= 24) try testing.expect(std.mem.find(u8, w.buffered(), "1 marked") != null);
    }
}

test "Enter waits for input already received when a previous search finishes" {
    for ([_]bool{ true, false }) |finished| {
        var t: TestInterface = undefined;
        try t.init("new");
        defer t.deinit();
        try t.store.append("old\n");
        try t.searchNow();
        try t.store.append("new\n");
        _ = try t.ui.handle(.lines_arrived);
        if (finished) _ = try t.ui.handle(.input_done);
        try testing.expect(try t.ui.handleKey(.enter) == null);
        try testing.expect(try t.ui.handle(.search_done) == null);
        try testing.expect(t.ui.searching);
        try t.searchNow();
        if (!finished) {
            try t.store.append("newer\n");
            _ = try t.ui.handle(.lines_arrived);
        }
        try t.selected(.search_done, "new");
    }
}

test "a mark waits for its own query before later edits and Enter" {
    var t: TestInterface = undefined;
    try t.init("a");
    defer t.deinit();
    try t.store.append("a\nab\n");
    _ = try t.ui.handle(.input_done);
    try t.searchNow();
    for ([_]input.Key{ .tab, input.parse("b").key[0], .enter }) |key| {
        try testing.expect(try t.ui.handleKey(key) == null);
    }
    try testing.expectEqualStrings("a", t.ui.prompt.text());
    try testing.expect(try t.ui.handle(.search_done) == null);
    try testing.expectEqualStrings("ab", t.ui.prompt.text());
    try t.searchNow();
    try t.selected(.search_done, "a");
}

test "navigation waits for first input without dropping keys or cancellation" {
    for ([_]bool{ true, false }) |cancel| {
        var t: TestInterface = undefined;
        try t.init("");
        defer t.deinit();
        for (0..50) |_| _ = try t.ui.handleKey(.down);
        _ = try t.ui.handleKey(.enter);
        if (cancel) {
            try testing.expect((try t.ui.handleKey(.cancel)).? == .canceled);
        } else {
            for (0..50) |_| try t.store.append("old\n");
            try t.store.append("chosen\nlater\n");
            try t.selected(.lines_arrived, "chosen");
        }
    }
}

test "the chosen line survives a batch larger than the result limit" {
    var t: TestInterface = undefined;
    try t.init("a");
    defer t.deinit();
    try t.store.append("ba\nca\n");
    try t.searchNow();
    _ = try t.ui.handle(.search_done);
    _ = try t.ui.handleKey(.down);
    for (0..min_limit + 2) |_| try t.store.append("a\n");
    _ = try t.ui.handle(.lines_arrived);
    try t.searchNow();
    _ = try t.ui.handleKey(.enter);
    try testing.expect(try t.ui.handle(.search_done) == null);
    try testing.expect(t.ui.limit > min_limit);
    try t.searchNow();
    try t.selected(.search_done, "ca");
}

test "an oversized interactive query cannot accept a partial result" {
    var t: TestInterface = undefined;
    try t.init("a b c d e f g h ");
    defer t.deinit();
    try t.store.append("abcdefgh\n");
    _ = try t.ui.handleKey(input.parse("i").key[0]);
    try testing.expect(t.ui.query_error != null);
    try testing.expect(try t.ui.handleKey(.enter) == null);
    _ = try t.ui.handleKey(.backspace);
    try testing.expect(t.ui.query_error == null);
    try t.searchNow();
    _ = try t.ui.handle(.search_done);
    try t.selected(.{ .key = .enter }, "abcdefgh");
}

test "redrawing a cached row preserves long combining sequences and skips unchanged rows" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(testing.io, "output", .{ .read = true });
    defer file.close(testing.io);
    var t: TestInterface = undefined;
    try t.init("");
    defer t.deinit();
    const marks: [1100][2]u8 = @splat("\u{301}".*);
    const text = "first" ++ std.mem.asBytes(&marks) ++ "end";
    try t.store.append(text ++ "\nsecond\nthird\n");
    t.ui.terminal = .{ .tty = file, .wake = -1, .full_screen = true };
    t.ui.out = file.writerStreaming(testing.io, &t.ui.out_buffer);
    try t.ui.draw();
    try t.ui.draw();
    t.ui.selected = 1;
    try t.ui.draw();
    var buffer: [8192]u8 = undefined;
    const out = buffer[0..try file.readPositionalAll(testing.io, &buffer, 0)];
    try testing.expectEqual(2, std.mem.count(u8, out, text));
    try testing.expectEqual(2, std.mem.count(u8, out, "second"));
    try testing.expectEqual(1, std.mem.count(u8, out, "third"));
}
