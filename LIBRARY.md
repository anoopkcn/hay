# Embed Hay in a Zig application

The `hay` module searches files, lines and application records. It runs in your process and returns structured matches. The CLI uses the same discovery, matching, ranking and incremental search code. Your application controls input, rendering and cancellation.

This API is experimental. Use Zig 0.17.1 and pin the source revision you test. The [Zig example](examples/search.zig) runs with `zig build example` in this repository.

## Add the module

With a checkout at `hay/` inside your project, add this entry under `.dependencies` in `build.zig.zon`.

```zig
.hay = .{ .path = "hay" },
```

In `build.zig`, use the same target and optimization mode as your executable.

```zig
const dep = b.dependency("hay", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("hay", dep.module("hay"));
```

## Search files

```zig
const hay = @import("hay");

const engine = hay.Engine.init(allocator, io, .{ .threads = 4 });
var files = try engine.findFiles(.{ .root = "src", .query = "main", .mode = .fuzzy, .limit = 20 });
defer files.deinit();

var lines = try engine.grep(.{ .root = "src", .query = "^pub fn ", .mode = .regex });
defer lines.deinit();
```

The engine borrows a thread-safe allocator and `std.Io`. It owns no resources. Omit `threads` for automatic worker selection or pass a positive cap per search. A cap of one runs serially. Separate searches can run at the same time. The engine does not read terminal settings or install signal handlers.

Both methods accept a directory or a single file. Paths are relative to the process working directory unless absolute. The default root is the current directory. `findFiles` matches the returned path. `grep` returns one hit per matching line, strips CR from CRLF and skips binary or invalid UTF-8 files. Both skip hidden and ignored entries by default. Set `hidden` or `no_ignore` to include them. Unreadable entries in a tree are skipped. Opening a missing root fails.

Grep skips files larger than 1 MiB by default, except for literal and regex searches of a single file. Set `max_file_size` in bytes to override the size limit. Literal and regex searches deliver lines in file order. Discovery order across files can vary. Fuzzy searches rank by score. Ties across files can vary.

## Search application records

```zig
const index = try engine.createIndex(.{ .ranking = .text });
defer index.deinit();
try index.add(21, "Open Settings");
try index.add(34, "Save File");

var session = try index.session();
defer session.deinit();
var results = try session.search("opst", .{ .limit = 10 });
defer results.deinit();
```

Keep your application data under a 64-bit ID. `add` copies the searchable label. It accepts a single UTF-8 line, including an empty one. IDs are returned unchanged and need not be consecutive. The index is append-only. Rebuild it to remove or reorder records.

Use `index.search` for one query. A session reuses previous matches as the user types, including after backspacing. Pass the whole query each time. You can append records between calls. Use one live session per index and serialize calls on it. A second session or a one-shot search on the same index returns `error.SessionActive` until the session closes. Destroy the session before the index. Independent indexes can run concurrently.

The default ranking is `.text`. Use `.path` for a file name bonus or `.history` for recency and shell word boundaries. Add history newest first. Search options can override the index ranking. An empty query returns records in insertion order. For an allocation-free literal lookup within one byte slice, use `hay.literal.first(text, needle, ignore_case)`, which returns an optional byte offset.

## Queries and results

- File searches default to `.literal`. Index searches default to `.fuzzy`. Both also support `.regex`. Set `ignore_case` to fold ASCII case. Fuzzy matching otherwise uses smart case. Queries accept at most 1024 UTF-8 bytes with no NUL or LF. A fuzzy query accepts up to eight space-separated terms of 64 bytes each. Invalid input or a malformed pattern returns an error.
- Omit `limit` for all hits. A positive limit selects the first matches or the best fuzzy matches. Zero returns `error.InvalidLimit`. Fuzzy grep keeps a bounded page for limits up to 128. Larger or unlimited ranked requests may retain all candidate files in memory. An owned result also stores a copy of every returned hit.
- `results.items` stays valid across searches and after the index closes. Call `results.deinit()` once. The allocator must outlive the results. For an index, `results.total` counts all matches before the limit. It is null for file searches. No matches gives an empty slice.
- `hit.text` contains the label, path or matching line. File hits include `path`. Index hits include `id`. Grep line numbers and `hit.column()` start at one. Other hits have line zero. Columns count bytes. `highlights.range` gives the first literal or regex match as a zero-based, half-open byte range. Fuzzy matches provide sorted byte offsets in `highlights.positions` and a score. Use scores only within the same query.

## Stream results and cancel work

Use `engine.visitFiles`, `engine.visitGrep`, `index.visit` or `session.visit` with the same arguments as the corresponding search and a final `hay.Visitor`. Its `context` is a pointer to your state. Its `visit` function receives that pointer and a `hay.Hit`. Return true to continue, false to stop successfully, or an error to abort. Hit slices are borrowed only during the call. Callbacks are serialized per search and may run on worker threads. Keep UI updates on your application's UI thread.

File visitors return the number delivered. Index visitors return the total matches before the limit or early stop. Fuzzy searches finish ranking before delivery. Pass a pointer to a `hay.CancelFlag` initialized with `.init(false)` in `.canceled` to cancel during search. Store true from another thread and keep the flag alive and set until the call returns. Cancellation is cooperative. It returns `error.Canceled` and preserves any callbacks already delivered.

The CLI and editor use lower-level types including `Discovery`, `Grep`, `Store`, `Searcher` and `Session`. Those types expose borrowed storage and mutable search state. Prefer the engine and index interfaces for application code.
