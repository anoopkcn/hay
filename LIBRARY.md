# Embed Hay in an application

Use the Zig module or [C interface](#c-interface) to search files, lines and application records. Hay runs in your process and returns structured matches. The CLI uses the same discovery, matching, ranking and incremental search code. Your application controls input, rendering and cancellation.

This API is experimental. Use Zig 0.17.1 and pin the source revision you test. The [Zig example](examples/search.zig) runs with `zig build example` in this repository.

The [Zig module](src/libhay/root.zig) exports the [application API](src/libhay/api.zig). The [C bindings](src/libhay/c.zig) implement [hay.h](include/hay.h).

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

Both methods accept a directory or a single file. Paths are relative to the process working directory unless absolute. The default root is the current directory. `findFiles` matches the returned path. `grep` returns one hit per matching line and strips CR from CRLF. The library checks the whole file before returning any hits. A NUL byte or invalid UTF-8 anywhere in the file disqualifies it, even past the CLI's 16 KiB check.

Both methods skip hidden and ignored entries by default. Set `hidden` or `no_ignore` to include them. Ignore rules come from `.gitignore`, `.git/info/exclude` and `.ignore` files. The library does not read the user's global Git ignore file. Unreadable entries in a tree are skipped. Opening a missing root fails.

Fuzzy searches of file contents skip files larger than 1 MiB by default. Literal and regex searches have no default size limit. Set `max_file_size` in bytes to choose a limit for either. Literal and regex searches deliver lines in file order. Discovery order across files can vary. Fuzzy searches rank by score. Ties across files can vary.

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

Repeated literal and regex searches with text ranking can build a block index for each full group of 4096 records up to 1 MiB. The table uses 32 KiB per group and stays with the index until you destroy it. Hay skips this optimization if the table cannot be allocated or the group already has a fuzzy search index.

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

The library still defaults to a 256 MiB grep cache. Set `Grep.Options.summaries_only` to reserve the cache budget for file summaries and read source text on demand. Passing a memory budget in MiB to `setLimits` turns off this option. A budget of zero disables both caches.

To page through a directory with a partial cache, attach an empty `Page.Matches` to `Page.matches`, scan the uncached files with `Grep.scan` and call `Grep.scoreCached` on the same page. This counts every matching line even after the page fills. After both scans finish, pass the value from `Page.count()` to `Matches.finish` and detach the matches from the page. A scan without this collection still returns a null count for literal and regex searches.

`Matches` borrows paths from the snapshot and cache. Keep both alive and unchanged while paging. Clear the page before reading another offset. For fuzzy searches, repeat both scans on a cleared page whenever `Matches.advance` requests another window. If `Matches.read` returns false, check for cancellation or restart the search because the files may have changed. Call `Matches.reset` before changing the query or refreshing the snapshot and `Matches.deinit` when done.

For a directory snapshot, `Grep.refreshWithStamps` accepts one optional `Discovery.Stamp` per path in snapshot order. Use metadata from the same directory walk and keep it alive until the call returns. Hay checks missing entries individually and ignores the entire list if the counts differ. Like `Grep.refresh`, the call updates the cache and returns whether it changed. If the refresh fails, propagate the error. Set `Page.checked_contents` only when searching uncached files in the same request as a successful refresh. Later requests need fresh checks.

When `Grep.scan` uses a `Page`, it can remember confirmed literal misses for files with summaries. It reuses a miss only if the file metadata still matches and the new literal contains the previous one with the same case setting. The `Grep` instance keeps up to eight literals of 3 to 64 bytes in memory.

If you already have the start of a file in memory, `hay.threads.planPathFromSample` uses the file size in bytes, query and optional thread limit to choose a search plan without reading the file again. It uses the first KiB to estimate match density and skips that estimate for shorter samples. Zero workers means to search the file as a whole. When `collect` is true, the library can save sparse matches during validation.

For direct access to a `Store.Chunk`, `reserveGrams` and `ensureGrams` use the original 32 KiB table. To choose a size, pass the store allocator, the published line count and either `.full` or `.compact` (16 KiB) to `reserveBlockIndex`. Changing sizes frees the previous table and invalidates borrowed pointers. Reserve or build a table only while you have exclusive access to the chunk. A full chunk of up to 1 MiB is eligible unless it already has a fuzzy index.

`ensureBlockIndex` builds the reserved table and returns whether one is available. `selectBlocks` does this on demand and returns a mask of 64-line blocks that may match the query. Check the candidate lines with the matcher. If no table is available, including after allocation failure, `selectBlocks` returns `null` and the caller should scan the chunk.

## Scan byte buffers

Use one `hay.literal.Plan` per active scan and initialize it with `.{}`. For a single lookup, `plan.find` returns the first matching byte offset or `null`. For line iteration, `plan.lines` borrows the plan, buffer and search string. Keep all three alive until iteration ends and include a final newline in the buffer.

For strings of 3 to 64 bytes in a buffer of at least 4 KiB, the plan starts by testing the first and last bytes. If too many candidates fail the full comparison, it can change which bytes it tests. For strings of at least 6 bytes, the plan can sample the next KiB to find a rare byte and a second byte that seldom occurs at the required distance. Every candidate still has to match the full string.

To reuse these choices across successive slices, call `plan.begin` once per buffer. It resets the plan and returns a pointer to it when the input qualifies. If it returns `null`, use `hay.literal.first`. Otherwise, call `plan.scan` on each remaining slice using the same string and ASCII case setting. It returns the first match's zero-based byte offset within that slice or `null` if there is no match.

For regex scans, use one `hay.match.Regex.Filter.Selector` per pattern and worker. Call `selector.choose` for each buffer. It returns a borrowed probe or `null` when a full scan is preferable. The next call to `choose` can replace the probe.

Use `selector.find(probe, remaining, fold)` with the regex's ASCII case setting. It returns the first candidate's byte offset within the remaining slice or `null` if there are no more candidates. Check each candidate line with the full regex. When the probe targets a single required string, the selector can adapt its byte checks across successive calls within the buffer. You can still call `probe.find(remaining, fold)` to search without updating the selector.

## C interface

Run `zig build lib --release` to install `zig-out/include/hay.h`, `zig-out/lib/libhay.a` and the shared library (`libhay.dylib` on macOS or `libhay.so` on Linux). Run `zig build test-lib --release` to exercise both link modes and the Zig and C examples. The CLI build stays independent of these artifacts.

Build the [C example](examples/search.c) with your system compiler from the repository root.

```sh
cc -std=c11 -Izig-out/include examples/search.c zig-out/lib/libhay.a -pthread -lm -o search
./search
```

Include [hay.h](include/hay.h) and initialize `hay_options` to zero before setting fields. All searches default to literal mode in C. Set `mode` to `HAY_REGEX` or `HAY_FUZZY` as needed. For index queries, `ranking` selects `HAY_TEXT`, `HAY_PATH` or `HAY_HISTORY`. Zero selects automatic worker counts, unlimited results and the default file size policy in the corresponding fields.

- Create an engine with `hay_engine_create`. Call `hay_find_files` or `hay_grep` with a root path and a visitor. Search calls are synchronous. A nonzero callback result continues. Zero stops successfully.
- For application records, call `hay_index_create`, then `hay_index_add`. Use `hay_index_search` for one search or `hay_session_create` and `hay_session_search` for repeated queries. Destroy the session, index and engine in that order. Destroying an index with an active session or an engine with live indexes returns `HAY_BUSY` and leaves the handle alive.
- Each `hay_bytes` is a pointer and a byte count. Strings need no trailing NUL. Keep the inputs alive for the call. Copy any output you need before the callback returns. `start` and `end` describe the first literal or regex match. Fuzzy matches use `positions` and `positions_len`. Only index hits have a meaningful `id`.
- Serialize calls on each engine and its handles. Use separate engines for parallel application requests. A callback may run on a worker thread. Do not reenter the engine or destroy handles from a callback. You may call `hay_engine_cancel` from any thread while the engine is alive. After the search returns, call `hay_engine_reset` before the next search.
- `HAY_OK` includes no matches and successful early stops. Other statuses report invalid arguments, malformed queries, allocation failure, cancellation, I/O errors or busy handles. A failed search may already have delivered matches.

The C ABI is experimental. Use the header and library from the same revision.
