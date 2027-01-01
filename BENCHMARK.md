# Hay benchmarks

Hay had the lowest median elapsed time in all 62 paired tests on each machine. The size of the difference depended on the search. On Linux, Hay searched a 50 MB log in 5.14 ms and `rg` took 41.18 ms. For a literal search across the kernel tree, the same tools took 52.12 ms and 58.27 ms. The two were within 0.2 ms on long JSON lines. In a [separate trial](#large-files-in-folders), `rg` was faster for a rare literal across twelve large files.

We built Hay 0.15.1 from the search code in [`25afea0`](https://github.com/anoopkcn/hay/commit/25afea0e028a51296c3d7062db2bf01bbe12bd16) with Zig 0.17.1 and `zig build --release` on each machine. Times are **median elapsed milliseconds** unless stated otherwise. Lower is faster. Compare tools on the same machine.

| Machine | CPU | System | `rg` | `fd` | `fzf` |
|---|---|---|---:|---:|---:|
| Mac | Apple M6, 12 cores | macOS 27.3, arm64, APFS | 16.0.0 | 10.5.2 | 0.77.0 |
| idli | Intel Core 5 210H, 12 logical CPUs | Linux, x86_64, Btrfs | 16.0.0 | 10.5.2 | 0.75.0 |

Each of the 67 command-line tests started a fresh process with warm filesystem caches. After an output check and a warmup, each command ran nine times. The tools took turns running first. We timed each command from launch through delivery of all output to a pipe. Five tests measured Hay alone. Small differences can be noise.

Separate trials measured [large files in folders](#large-files-in-folders) with Hay 0.16.0, [time to the first match](#time-to-the-first-kernel-match), [directory walks after mounting a volume](#first-walk-on-a-fresh-volume), [changes across releases](#short-pipes-and-fuzzy-file-searches), [editor sessions](#hay-editor-sessions) and [repeated searches in memory](#repeated-searches-in-memory).

## Text search with ripgrep

### Logs

The [Blood regex workload](https://github.com/anomalyco/blood-benchmarks/blob/510e46f8465c8fdc10e6c19ef990510a5fadd637/results/v0.0.17/cli-suite.json#L3628-L3684) searches 500,000 log lines for services 00 through 15 with a latency of 800 to 999 milliseconds. The pattern is `svc-(0[0-9]|1[0-5]).*ms=[89][0-9]{2}`.

| 50 MB input | Lines | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| One file, one thread | 28,166 | 11.32 | 28.75 | 12.24 | 39.22 |
| One file, defaults | 28,166 | 5.96 | 28.64 | 5.14 | 41.18 |
| 72 files, defaults | 28,166 | 6.54 | 11.94 | 7.20 | 12.64 |

The single log was a regular file redirected to stdin. Both tools used their default parallelism except in the first row. The directory test split the same lines across 72 files and printed the file, line and column with each match.

### Linux kernel and OpenSSL

These searches cover 79,290 Linux source files (953 MB) and 4,619 OpenSSL 3.1.2 files (45 MB). The counts are matching lines. The last kernel regex has no fixed text that can rule out a file.

| Tree and query | Lines | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| Kernel, literal `PM_RESUME` | 39 | 331.94 | 406.34 | 52.12 | 58.27 |
| Kernel, `[A-Z]+_RESUME` | 2,132 | 340.77 | 404.09 | 54.91 | 60.10 |
| Kernel, `\bPM_RESUME\b` | 9 | 348.50 | 405.19 | 52.93 | 59.08 |
| Kernel, four alternatives | 92 | 363.49 | 410.27 | 60.91 | 68.40 |
| Kernel, five groups of five word characters | 719 | 401.06 | 454.80 | 146.97 | 209.05 |
| OpenSSL, `FIXME\|TODO` | 73 | 19.21 | 26.48 | 5.71 | 8.51 |
| OpenSSL, `char\|int\|long\|size_t\|void` | 101,445 | 24.12 | 30.02 | 12.91 | 18.42 |
| OpenSSL, `ssl-?3(\.[0-9]+)?` | 660 | 19.50 | 27.22 | 5.50 | 8.95 |

The four alternatives were `ERR_SYS|PME_TURN_OFF|LINK_REQ_RST|CFG_BME_EVT`. The five-group regex was `\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}`.

### Time to the first kernel match

Hay 0.15.1 sends the first batch of directory matches to the caller while it continues searching. For `PM_RESUME`, this cut the wait for the first line from 391.61 ms to 11.53 ms on the Mac and from 51.80 ms to 4.27 ms on idli. The time to finish changed little.

| Machine | Command | First line | All 39 lines and exit | CPU ms |
|---|---|---:|---:|---:|
| Mac | Hay 0.15.0 | 391.61 | 391.98 | 2280.32 |
| Mac | Hay 0.15.1 | 11.53 | 385.88 | 2239.49 |
| Mac | `rg` | 22.83 | 418.81 | 4145.25 |
| idli | Hay 0.15.0 | 51.80 | 52.22 | 393.63 |
| idli | Hay 0.15.1 | 4.27 | 51.69 | 389.20 |
| idli | `rg` | 5.90 | 57.52 | 615.90 |
| idli | Hay 0.15.1 `--threads 12` | 3.90 | 46.31 | 490.99 |

For this separate test, we ran the [kernel commands](#commands-and-checks) in random order for one warmup and nine timed rounds with warm filesystem caches. We timed from launch until the reader received a complete line through a pipe and again until the process exited. We checked all 39 lines after sorting each run. File order can vary between runs.

On idli, raising the limit from the default of eight workers to twelve cut elapsed time by 10% and raised CPU time by 26%.

### Large files

The subtitle sample contains 4,640,140 lines in 134 MB. The long JSON lines occupy 103 MB and enwik8 occupies 100 MB. The first ten rows use redirected stdin. The last two select a file by name and print locations.

| Input and query | Lines | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| Subtitles, literal `Sherlock Holmes` | 20 | 4.39 | 13.18 | 5.23 | 14.83 |
| Subtitles, `Sherlock Holmes` ignoring case | 20 | 4.67 | 20.92 | 5.75 | 22.15 |
| Subtitles, five names | 20 | 4.80 | 20.82 | 5.64 | 22.69 |
| Subtitles, `\w+\s+Holmes\s+\w+` | 29 | 4.44 | 13.44 | 5.29 | 15.90 |
| Subtitles, seven groups of five word characters | 0 | 9.85 | 159.17 | 26.00 | 182.88 |
| JSON, `abc[a-z0-9]+` | 840 | 24.52 | 29.99 | 47.25 | 47.44 |
| enwik8, literal `rol` | 13,543 | 8.01 | 16.49 | 7.11 | 18.34 |
| enwik8, `cycles\|semigroups` | 347 | 5.68 | 17.25 | 5.20 | 18.32 |
| enwik8, `[A-Z][a-z]{11}ny` | 5 | 7.27 | 13.41 | 7.63 | 15.26 |
| enwik8, year/month or month/year | 1,020 | 10.86 | 24.22 | 12.98 | 31.83 |
| enwik8 by name, literal `cycles` | 346 | 8.20 | 14.96 | 7.40 | 13.32 |
| 10,169-byte Zig file by name, literal `int` | 15 | 2.73 | 3.45 | 0.575 | 1.79 |

These regexes select the five names, the seven groups of word characters and the two date formats, respectively.

```text
Sherlock Holmes|John Watson|Irene Adler|Inspector Lestrade|Professor Moriarty
\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}
(19|20)[0-9]{2}/(0[1-9]|1[012])|(0[1-9]|1[012])/(19|20)[0-9]{2}
```

### Large files in folders

Since 0.16.0, Hay splits files of at least 16 MiB across threads when you search a folder and raise the size limit with `-S`. Earlier versions read each file whole on one thread. For a regex in one 604 MB file, this cut the time from 137.59 ms to 56.36 ms on the Mac and from 306.63 ms to 71.48 ms on idli. Peak memory fell from more than 580 MiB to less than 12 MiB.

| Machine | Files and search | Lines | 0.15.1 ms | 0.16.0 ms | `rg` ms | 0.15.1 MiB | 0.16.0 MiB | `rg` MiB |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| Mac | One 50 MB file, literal | 1 | 7.94 | 3.48 | 10.48 | 50.3 | 9.8 | 6.4 |
| Mac | One 50 MB file, log regex | 28,166 | 12.91 | 6.20 | 37.32 | 56.2 | 11.0 | 12.2 |
| Mac | Twelve 50 MB files, literal | 12 | 33.01 | 17.20 | 16.95 | 292.4 | 13.2 | 6.5 |
| Mac | Twelve 50 MB files, log regex | 337,992 | 45.97 | 53.30 | 68.52 | 333.1 | 17.9 | 47.0 |
| Mac | One 604 MB file, literal | 12 | 88.70 | 17.98 | 59.75 | 578.5 | 9.8 | 6.4 |
| Mac | One 604 MB file, log regex | 337,992 | 137.59 | 56.36 | 387.31 | 584.9 | 11.0 | 51.1 |
| idli | One 50 MB file, literal | 1 | 23.71 | 4.84 | 11.56 | 49.4 | 10.3 | 7.1 |
| idli | One 50 MB file, log regex | 28,166 | 29.05 | 8.20 | 58.23 | 53.4 | 11.8 | 10.7 |
| idli | Twelve 50 MB files, literal | 12 | 91.07 | 50.38 | 24.18 | 389.4 | 10.9 | 7.1 |
| idli | Twelve 50 MB files, log regex | 337,992 | 105.85 | 78.69 | 112.22 | 418.9 | 12.7 | 50.1 |
| idli | One 604 MB file, literal | 12 | 244.89 | 25.47 | 80.88 | 577.7 | 10.7 | 7.1 |
| idli | One 604 MB file, log regex | 337,992 | 306.63 | 71.48 | 637.59 | 582.2 | 11.8 | 50.6 |

Splitting does not help every search. On the Mac, the regex across twelve files took longer than in 0.15.1. In 40 more runs of each version, the median rose from 42.8 ms to 51.0 ms with output to a pipe and fell from 39.9 ms to 37.7 ms with output to `/dev/null`. For the literal across twelve files, `rg` took half as long as Hay on idli and about the same time on the Mac. Hay splits one file at a time, while `rg` searches several files at once.

CPU time was at most about twice that of 0.15.1. The largest rise was from 11 ms to 23 ms, for the regex in one 50 MB file on the Mac. For the literal across twelve files it fell, from 169 ms to 114 ms on the Mac and from 528 ms to 224 ms on idli.

The 50 MB file and the regex come from the [log test](#logs). The twelve files are copies of it, and the 604 MB file holds the same twelve copies joined together. We used the method described at the top of this report and built both versions from the source of their releases. After sorting, all three commands gave identical output. Peak memory is the median maximum resident set size of three separate runs.

```sh
hay -S 1000000000 -g folder req=0499999
rg --no-config --no-heading --column -Hn -F req=0499999 folder
```

### Literal matches in a list of paths

These searches use the same million paths as the fuzzy tests. They match contiguous text and preserve input order.

| Query | Paths | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| `main` | 125,000 | 8.78 | 17.00 | 7.62 | 19.78 |
| `main` ignoring case | 375,000 | 16.27 | 34.22 | 16.99 | 46.98 |
| `module-987654` | 1 | 5.64 | 11.31 | 4.01 | 12.30 |

## Finding files with fd

The photo tree contains 32,768 empty files in 512 leaf directories. The kernel tests use the same source tree as the text searches. Both commands included hidden files, disabled ignore rules and listed regular files only.

| Tree and filter | Paths | Mac Hay | Mac `fd` | idli Hay | idli `fd` |
|---|---:|---:|---:|---:|---:|
| Photos, all files | 32,768 | 10.89 | 16.03 | 3.11 | 7.99 |
| Photos, `\.jpg$` | 16,384 | 10.88 | 17.04 | 4.58 | 9.25 |
| Photos, `[0-9]\.jpg$` | 8,192 | 11.24 | 17.11 | 5.26 | 8.87 |
| Kernel, all files | 79,290 | 33.95 | 42.37 | 10.67 | 14.68 |
| Kernel, `\.h$` | 23,532 | 32.43 | 41.92 | 10.73 | 14.26 |

### First walk on a fresh volume

On the Mac, each tool got a separate read-only APFS mount for each of seven trials. The tools took turns going first. Each walk found the same 8,192 names matching `[0-9]\.jpg$`. The clock excluded mounting and detaching the image.

| Mac walk | Hay | `fd` |
|---|---:|---:|
| First | 88.49 | 177.43 |
| Second | 9.98 | 16.07 |
| Third | 9.62 | 15.94 |

This tests the first directory walk after a mount. The backing image may have been cached. No system caches were flushed. The idli tests used warm caches only.

## Fuzzy filtering with fzf

Each command read the same list of paths from stdin and ranked the matches. All six queries returned identical sets of paths. The rankings can differ. These timings include printing the results and exclude interactive picker rendering.

| Input and query | Matches | Mac Hay | Mac `fzf` | idli Hay | idli `fzf` |
|---|---:|---:|---:|---:|---:|
| 20,000 paths, `main` | 7,500 | 3.19 | 8.45 | 2.94 | 9.26 |
| 1,000,000 paths, `main` | 375,000 | 22.54 | 295.73 | 29.28 | 298.36 |
| 1,000,000 paths, `cmpnt9zig` | 18,518 | 9.25 | 53.85 | 9.86 | 120.23 |
| 1,000,000 paths, `srcmain` | 375,000 | 25.34 | 317.34 | 36.11 | 348.90 |
| 1,000,000 paths, `main zig` | 125,000 | 12.73 | 134.03 | 14.52 | 193.47 |
| 1,000,000 paths, `987654` | 57 | 7.58 | 34.10 | 7.23 | 92.34 |

The generated list contains 1,000,000 paths (81 MB). The smaller input contains its first 20,000 paths. On the full list, fuzzy `main` and case-insensitive literal `main` both matched 375,000 paths. The case-sensitive literal matched 125,000.

## Searches with no matches

Splitting the same text across 16,384 files instead of 256 raised the time for a literal miss in Hay from 8.03 ms to 68.99 ms on the Mac and from 6.64 ms to 12.05 ms on idli. The first three inputs contain the same 166,540,010 bytes of Zig 0.17.1 library text split at line boundaries. The last two inputs are the source trees above. Every command returned zero matches.

### File names

The path query was `nonexistent_hay_zzzzz`. Hay checked each path and `fd` checked the file name.

| Tree | Mac Hay | Mac `fd` | idli Hay | idli `fd` |
|---|---:|---:|---:|---:|
| Zig, 256 files | 2.77 | 6.22 | 0.540 | 4.08 |
| Zig, 2,048 files | 3.29 | 6.56 | 0.772 | 4.34 |
| Zig, 16,384 files | 6.31 | 12.02 | 2.15 | 8.14 |
| OpenSSL | 4.44 | 8.13 | 2.28 | 6.72 |
| Kernel | 30.72 | 42.34 | 6.00 | 12.38 |

### File contents

The literal was `nonexistent_hay_zzzzz`. The regex was `\bNONEXISTENT_HAY_[0-9]{3}ZZZZZ\b`. The size tests use the same literal and byte limit in both tools. A limit of one byte excludes almost every file.

| Tree | Query or limit | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---|---:|---:|---:|---:|
| Zig, 256 files | Literal | 8.03 | 11.89 | 6.64 | 8.67 |
| Zig, 256 files | Regex | 8.08 | 12.28 | 7.30 | 8.94 |
| Zig, 256 files | 1 byte | 3.03 | 6.47 | 1.77 | 3.24 |
| Zig, 256 files | 8,192 bytes | 2.71 | 5.81 | 1.80 | 3.32 |
| Zig, 2,048 files | Literal | 12.37 | 18.61 | 6.58 | 10.72 |
| Zig, 2,048 files | Regex | 12.22 | 18.67 | 6.92 | 11.22 |
| Zig, 2,048 files | 1 byte | 3.71 | 8.79 | 2.18 | 4.64 |
| Zig, 2,048 files | 8,192 bytes | 3.94 | 8.82 | 1.86 | 5.25 |
| Zig, 16,384 files | Literal | 68.99 | 78.19 | 12.05 | 20.15 |
| Zig, 16,384 files | Regex | 68.25 | 76.88 | 12.59 | 20.61 |
| Zig, 16,384 files | 1 byte | 16.00 | 33.19 | 4.97 | 14.16 |
| Zig, 16,384 files | 8,192 bytes | 15.64 | 33.91 | 4.70 | 15.01 |
| OpenSSL | Literal | 20.76 | 29.75 | 5.28 | 8.86 |
| OpenSSL | Regex | 20.68 | 29.08 | 5.60 | 8.85 |
| OpenSSL | 1 byte | 5.71 | 11.19 | 2.53 | 4.39 |
| OpenSSL | 8,192 bytes | 17.27 | 25.65 | 4.02 | 6.76 |
| Kernel | Literal | 409.22 | 410.54 | 51.25 | 58.05 |
| Kernel | Regex | 383.11 | 411.68 | 52.63 | 57.15 |
| Kernel | 1 byte | 37.46 | 72.09 | 13.42 | 16.01 |
| Kernel | 8,192 bytes | 260.48 | 324.80 | 36.61 | 39.11 |

### Fuzzy file contents

Hay also ran a fuzzy search for `candidate~^~^~^~^~^~^` across file contents. This includes walking directories and reading files. The `fzf` test above starts from an existing list of paths.

| Tree | Mac Hay | idli Hay |
|---|---:|---:|
| Zig, 256 files | 8.11 | 7.16 |
| Zig, 2,048 files | 11.83 | 5.65 |
| Zig, 16,384 files | 66.44 | 10.86 |
| OpenSSL | 20.67 | 4.99 |
| Kernel | 372.09 | 51.81 |

## Short pipes and fuzzy file searches

On idli, Hay 0.15.1 halved the time for a 1 MiB regex pipe compared with 0.15.0, but took 19% longer for the 4 MiB digit search. Both pipe timings changed by less than 2% on the Mac. Both machines spent less time on the fuzzy search that found no matches in the 50 MB log.

| Machine | Search | 0.14.0 | 0.15.0 | 0.15.1 |
|---|---|---:|---:|---:|
| Mac | 1 MiB pipe, log regex | 3.127 | 3.190 | 3.220 |
| Mac | 4 MiB pipe, digit regex | 6.419 | 6.062 | 5.985 |
| Mac | 50 MB file, fuzzy `NEEDLE_A` (502 matches) | 11.946 | 8.787 | 8.762 |
| Mac | 50 MB file, fuzzy `NEEDLE_B` (no matches) | 8.872 | 9.404 | 9.003 |
| idli | 1 MiB pipe, log regex | 1.073 | 2.163 | 1.074 |
| idli | 4 MiB pipe, digit regex | 5.300 | 4.524 | 5.364 |
| idli | 50 MB file, fuzzy `NEEDLE_A` (502 matches) | 17.385 | 12.364 | 12.502 |
| idli | 50 MB file, fuzzy `NEEDLE_B` (no matches) | 10.991 | 12.744 | 11.010 |

Hay now processes 2 MiB of piped input before starting regex workers. This avoids starting threads for short streams but leaves less work to share on longer streams.

For a one-time fuzzy search, Hay now checks whether the file contains a match before building the index. The search for `NEEDLE_B` skips indexing the file entirely.

These are medians of 61 warm runs per build. We alternated the order of the three builds and checked their output and exit status. We built 0.14.0 and 0.15.0 from their release tags with the same Zig version and build options as 0.15.1.

We piped the first 1 MiB or 4 MiB of `log.txt` through `cat` and included its time. The 1 MiB test used the [log regex](#logs) and the 4 MiB test used `[a-z]+=[0-9]{7}`. The fuzzy searches used `hay -z -g log.txt -S 50347177 NEEDLE_A` and the same command with `NEEDLE_B`.

## Hay editor sessions

A session keeps one process open across queries. These tests ran `hay -HI -g DIR -sj -m MIB` with literal grep requests. Times include pipe traffic and JSON decoding. The first request includes startup and discovery.

### Cache budget

Each row shows the median of five sessions. The first three requests used different absent literals. The fourth repeated the third. The limit was 32 results. Peak memory is the maximum resident set size in MiB for the process, which includes more than the cache.

| Host | Tree | Cache MiB | First | Second | Third | Repeat | Peak MiB |
|---|---|---:|---:|---:|---:|---:|---:|
| Mac | Zig, 256 files | 0 | 5.76 | 2.97 | 3.09 | 3.01 | 26.7 |
| Mac | Zig, 256 files | 64 | 10.27 | 4.72 | 2.84 | 2.79 | 82.9 |
| Mac | Zig, 256 files | 256 | 21.32 | 1.80 | 1.19 | 0.180 | 210.4 |
| Mac | Zig, 16,384 files | 0 | 68.96 | 61.93 | 61.98 | 62.29 | 16.1 |
| Mac | Zig, 16,384 files | 64 | 71.51 | 45.79 | 45.84 | 45.70 | 71.0 |
| Mac | Zig, 16,384 files | 256 | 81.33 | 2.82 | 1.53 | 0.214 | 213.5 |
| Mac | Kernel | 0 | 413.64 | 375.60 | 377.96 | 375.91 | 41.1 |
| Mac | Kernel | 256 | 425.73 | 312.42 | 309.78 | 309.42 | 262.4 |
| idli | Zig, 256 files | 0 | 9.64 | 5.69 | 5.43 | 5.34 | 20.3 |
| idli | Zig, 256 files | 64 | 19.80 | 5.89 | 5.82 | 4.89 | 73.8 |
| idli | Zig, 256 files | 256 | 46.54 | 3.41 | 3.10 | 0.587 | 201.5 |
| idli | Zig, 16,384 files | 0 | 15.98 | 10.70 | 10.88 | 11.14 | 17.4 |
| idli | Zig, 16,384 files | 64 | 32.70 | 8.70 | 8.79 | 8.22 | 71.1 |
| idli | Zig, 16,384 files | 256 | 66.40 | 3.44 | 3.14 | 0.445 | 202.5 |
| idli | Kernel | 0 | 61.47 | 53.04 | 53.84 | 53.86 | 27.1 |
| idli | Kernel | 256 | 134.75 | 46.80 | 47.76 | 44.50 | 223.0 |

On idli, Linux inotify counted 256 opens on the first request for 256 files at each budget. With 0, 64 and 256 MiB, each later request opened 256, 186 and 0 files respectively. Hay rereads uncached files so edits can appear on the next query.

### Typing and refreshing

These are medians of three sessions with a limit of 64 results. The first two rows time the same request from launch to its first nonempty reply and to its final reply. Later rows time each request separately. A refresh checks the file list and cached contents. The input files stayed unchanged.

**Kernel search**

| Request | Query | Mac 256 MiB | Mac 0 MiB | idli 256 MiB | idli 0 MiB |
|---|---|---:|---:|---:|---:|
| First visible reply | `PM_RESUME` | 50.74 | 410.08 | 26.15 | 62.24 |
| First complete reply | `PM_RESUME` | 422.43 | 410.08 | 137.98 | 62.24 |
| Shorten | `PM` | 2.61 | 0.368 | 3.09 | 1.80 |
| Type | `PM_` | 2.16 | 5.12 | 1.07 | 1.44 |
| Extend | `PM_RESUM` | 308.44 | 375.96 | 44.70 | 53.43 |
| Complete | `PM_RESUME` | 310.23 | 378.77 | 45.03 | 54.54 |
| Backspace | `PM_RESUM` | 307.71 | 377.02 | 45.43 | 54.77 |
| Complete again | `PM_RESUME` | 310.41 | 376.19 | 45.91 | 55.08 |
| Refresh | `PM_RESUME` | 383.22 | 409.28 | 78.81 | 58.51 |
| Repeat | `PM_RESUME` | 308.63 | 377.48 | 44.71 | 53.98 |

With the default 256 MiB budget, Hay can fill the page from cached matches for `PM` and `PM_`. The full `PM_RESUME` query returns only 39 lines, so Hay also searches uncached files.

**OpenSSL search with a 256 MiB cache**

| Request | Query | Mac | idli |
|---|---|---:|---:|
| First visible reply | `TODO` | 12.79 | 5.71 |
| First complete reply | `TODO` | 26.16 | 22.64 |
| Shorten | `TO` | 0.586 | 1.29 |
| Type | `TOD` | 0.298 | 0.529 |
| Repeat | `TOD` | 0.222 | 0.364 |
| Complete | `TODO` | 0.135 | 0.390 |
| Backspace | `TOD` | 0.136 | 0.308 |
| Complete again | `TODO` | 0.115 | 0.279 |
| Refresh | `TODO` | 4.29 | 2.50 |
| Repeat | `TODO` | 1.93 | 0.283 |

## Repeated searches in memory

The block index helps most when a query requires a rare sequence of bytes. For `PM_RESUME`, the index reduced the kernel text Hay had to search from 953 MB to about 0.3 MB. The five-group regex has no required literal, so Hay still searched all 953 MB.

The [snapshot benchmark](tests/bench_snapshot.py) loads the entire tree and builds an index in memory. It then searches the same text on one thread with and without the index. The table shows medians of nine runs including output. These times exclude setup. A fresh `hay` command reads files as it searches and has no saved index to reuse.

| Tree and query | Mac scan | Mac indexed | idli scan | idli indexed |
|---|---:|---:|---:|---:|
| Kernel, literal `PM_RESUME` | 19.16 | 0.280 | 40.82 | 0.569 |
| Kernel, `[A-Z]+_RESUME` | 29.55 | 2.10 | 54.25 | 2.62 |
| Kernel, `\bPM_RESUME\b` | 22.66 | 0.318 | 51.65 | 0.682 |
| Kernel, four alternatives | 60.02 | 1.54 | 69.65 | 2.59 |
| Kernel, five groups of five word characters | 196.41 | 193.17 | 478.94 | 478.05 |
| OpenSSL, `FIXME\|TODO` | 1.84 | 0.126 | 2.89 | 0.169 |
| OpenSSL, `char\|int\|long\|size_t\|void` | 16.36 | 16.20 | 18.82 | 17.97 |
| OpenSSL, `ssl-?3(\.[0-9]+)?` | 1.64 | 0.989 | 2.53 | 1.19 |

The setup cost matters for short sessions. The table below includes the time from launch through the first complete reply for `PM_RESUME` on the kernel and `FIXME|TODO` on OpenSSL. Each column gives its own median. The index size excludes the text itself.

| Machine | Tree | Load | Build index | First reply | Index MiB |
|---|---|---:|---:|---:|---:|
| Mac | Kernel | 483.25 | 96.11 | 577.50 | 246.72 |
| Mac | OpenSSL | 21.57 | 3.35 | 27.18 | 9.88 |
| idli | Kernel | 338.88 | 128.96 | 469.15 | 246.72 |
| idli | OpenSSL | 18.20 | 6.45 | 25.47 | 9.91 |

To reproduce these measurements, run `python3 -I tests/bench_snapshot.py zig-out/bin/hay kernel ssl --runs 9` from the repository with the [prepared trees](#inputs) named `kernel` and `ssl`. The [editor session](#hay-editor-sessions) uses a cache budget and can answer queries before indexing finishes.

## CPU time

CPU time adds the time spent by all threads in a process. It can exceed elapsed time when several cores work in parallel. On the Mac, Hay used 14.68 ms of CPU for the single log with default settings and `rg` used 26.00 ms. On the subtitle search for `Sherlock Holmes`, Hay finished sooner but used more CPU time (20.95 ms against 11.94 ms).

<details>
<summary>Median CPU milliseconds for all 67 warm command-line tests</summary>

| Search | Tool | Hay (Mac) | Tool (Mac) | Hay (idli) | Tool (idli) |
|---|---|---:|---:|---:|---:|
| Log, one file, one thread | `rg` | 8.55 | 26.27 | 11.78 | 38.74 |
| Log, one file, defaults | `rg` | 14.68 | 26.00 | 25.33 | 40.64 |
| Log, 72 files, defaults | `rg` | 15.81 | 50.68 | 30.78 | 79.66 |
| Kernel, literal `PM_RESUME` | `rg` | 1951.43 | 3946.86 | 391.93 | 621.94 |
| Kernel, `[A-Z]+_RESUME` | `rg` | 2013.52 | 4172.28 | 412.30 | 613.33 |
| Kernel, `\bPM_RESUME\b` | `rg` | 2052.23 | 4198.86 | 397.56 | 617.23 |
| Kernel, four alternatives | `rg` | 2146.30 | 4188.14 | 458.42 | 729.71 |
| Kernel, five groups of five word characters | `rg` | 4199.80 | 4750.68 | 1146.29 | 2263.89 |
| OpenSSL, `FIXME\|TODO` | `rg` | 99.80 | 212.02 | 29.20 | 43.57 |
| OpenSSL, `char\|int\|long\|size_t\|void` | `rg` | 109.04 | 234.90 | 57.95 | 97.72 |
| OpenSSL, `ssl-?3(\.[0-9]+)?` | `rg` | 98.48 | 215.63 | 28.12 | 39.54 |
| Subtitles, literal `Sherlock Holmes` | `rg` | 20.95 | 11.94 | 34.09 | 14.63 |
| Subtitles, `Sherlock Holmes` ignoring case | `rg` | 23.67 | 19.65 | 38.86 | 21.89 |
| Subtitles, five names | `rg` | 25.05 | 19.63 | 40.45 | 22.37 |
| Subtitles, `\w+\s+Holmes\s+\w+` | `rg` | 20.22 | 12.24 | 34.87 | 15.67 |
| Subtitles, seven groups of five word characters | `rg` | 79.54 | 157.60 | 275.09 | 182.41 |
| JSON, `abc[a-z0-9]+` | `rg` | 20.94 | 15.03 | 52.19 | 22.68 |
| enwik8, literal `rol` | `rg` | 21.43 | 13.45 | 33.26 | 17.45 |
| enwik8, `cycles\|semigroups` | `rg` | 21.71 | 15.23 | 35.13 | 17.92 |
| enwik8, `[A-Z][a-z]{11}ny` | `rg` | 42.27 | 11.03 | 64.14 | 15.04 |
| enwik8, year/month or month/year | `rg` | 76.49 | 21.72 | 121.29 | 31.51 |
| enwik8 by name, literal `cycles` | `rg` | 25.24 | 11.62 | 43.23 | 12.96 |
| 10,169-byte Zig file by name, literal `int` | `rg` | 0.959 | 1.74 | 0.466 | 1.63 |
| Literal path, `main` | `rg` | 16.77 | 12.92 | 30.58 | 18.59 |
| Literal path, `main` ignoring case | `rg` | 20.83 | 27.14 | 50.66 | 44.13 |
| Literal path, `module-987654` | `rg` | 14.14 | 8.33 | 24.15 | 12.10 |
| Photos, all files | `fd` | 46.28 | 102.52 | 11.06 | 33.52 |
| Photos, `\.jpg$` | `fd` | 46.73 | 101.84 | 11.07 | 36.89 |
| Photos, `[0-9]\.jpg$` | `fd` | 47.26 | 102.21 | 11.38 | 35.49 |
| Kernel, all files | `fd` | 170.05 | 360.66 | 57.32 | 99.18 |
| Kernel, `\.h$` | `fd` | 165.12 | 353.25 | 58.12 | 103.78 |
| 20,000 paths, `main` | `fzf` | 1.76 | 9.45 | 3.48 | 21.30 |
| 1,000,000 paths, `main` | `fzf` | 53.53 | 412.73 | 109.27 | 763.10 |
| 1,000,000 paths, `cmpnt9zig` | `fzf` | 34.41 | 129.37 | 59.75 | 382.33 |
| 1,000,000 paths, `srcmain` | `fzf` | 87.97 | 637.34 | 183.32 | 1358.33 |
| 1,000,000 paths, `main zig` | `fzf` | 36.73 | 297.28 | 68.28 | 752.55 |
| 1,000,000 paths, `987654` | `fzf` | 27.63 | 68.15 | 46.47 | 171.25 |
| Zig, 256 files, path miss | `fd` | 1.00 | 2.82 | 0.432 | 4.65 |
| Zig, 256 files, literal miss | `rg` | 26.22 | 34.07 | 35.63 | 47.79 |
| Zig, 256 files, regex miss | `rg` | 26.20 | 32.89 | 36.51 | 48.67 |
| Zig, 256 files, miss with a limit of 1 byte | `rg` | 1.08 | 2.71 | 3.05 | 3.16 |
| Zig, 256 files, miss with a limit of 8,192 bytes | `rg` | 1.02 | 2.71 | 3.04 | 3.09 |
| Zig, 256 files, fuzzy miss | - | 26.09 | - | 36.51 | - |
| Zig, 2,048 files, path miss | `fd` | 1.55 | 3.56 | 0.672 | 5.63 |
| Zig, 2,048 files, literal miss | `rg` | 44.40 | 102.83 | 35.08 | 56.71 |
| Zig, 2,048 files, regex miss | `rg` | 44.43 | 99.63 | 36.92 | 55.35 |
| Zig, 2,048 files, miss with a limit of 1 byte | `rg` | 1.87 | 5.66 | 5.00 | 4.75 |
| Zig, 2,048 files, miss with a limit of 8,192 bytes | `rg` | 1.86 | 5.43 | 4.46 | 5.03 |
| Zig, 2,048 files, fuzzy miss | - | 43.33 | - | 34.06 | - |
| Zig, 16,384 files, path miss | `fd` | 4.41 | 9.31 | 2.11 | 12.15 |
| Zig, 16,384 files, literal miss | `rg` | 370.93 | 702.09 | 75.19 | 111.77 |
| Zig, 16,384 files, regex miss | `rg` | 368.31 | 694.48 | 77.27 | 112.41 |
| Zig, 16,384 files, miss with a limit of 1 byte | `rg` | 12.70 | 30.61 | 18.72 | 15.19 |
| Zig, 16,384 files, miss with a limit of 8,192 bytes | `rg` | 12.66 | 30.75 | 18.44 | 15.28 |
| Zig, 16,384 files, fuzzy miss | - | 356.95 | - | 71.28 | - |
| OpenSSL, path miss | `fd` | 8.18 | 12.12 | 5.39 | 11.37 |
| OpenSSL, literal miss | `rg` | 96.10 | 213.07 | 26.51 | 38.52 |
| OpenSSL, regex miss | `rg` | 95.81 | 209.20 | 27.75 | 37.50 |
| OpenSSL, miss with a limit of 1 byte | `rg` | 10.75 | 31.81 | 8.75 | 10.22 |
| OpenSSL, miss with a limit of 8,192 bytes | `rg` | 74.57 | 188.73 | 19.34 | 27.85 |
| OpenSSL, fuzzy miss | - | 96.25 | - | 25.98 | - |
| Kernel, path miss | `fd` | 155.27 | 359.30 | 45.35 | 84.81 |
| Kernel, literal miss | `rg` | 2381.26 | 4206.42 | 386.08 | 610.94 |
| Kernel, regex miss | `rg` | 2227.95 | 4198.24 | 398.58 | 616.58 |
| Kernel, miss with a limit of 1 byte | `rg` | 193.57 | 648.60 | 92.90 | 137.95 |
| Kernel, miss with a limit of 8,192 bytes | `rg` | 1512.55 | 3135.47 | 272.19 | 390.71 |
| Kernel, fuzzy miss | - | 2185.75 | - | 391.38 | - |

</details>

## Reproducing the searches

### Inputs

- The [log and path generators](https://github.com/anoopkcn/hay/blob/cde933506c1417bb3a6b6f310974752b7eb24444/README.md?plain=1#L54-L79) produce `log.txt` and `paths.txt`. For the 72-file case, file `i` contains lines from zero-based index `floor(i * 500000 / 72)` up to, but excluding, `floor((i + 1) * 500000 / 72)`.
- The [ripgrep benchsuite](https://github.com/BurntSushi/ripgrep/blob/496a9db8afade4e21334133af92fabff15f7cf4e/benchsuite/benchsuite) inspired the searches on the [kernel snapshot](https://github.com/BurntSushi/linux/tree/84e57d292203a45c96dbcb2e6be9dd80961d981a) and the [English subtitle input](https://object.pouta.csc.fi/OPUS-OpenSubtitles/v2016/mono/en.txt.gz). The sample ends at the first newline after 128 MiB of decompressed text.
- The [ugrep benchmark inputs](https://github.com/Genivia/ugrep-benchmarks/tree/d24625d20a360c160b3bc68bcffa32f663905494/corpi) supplied `openssl-3.1.2.zip`, `large.json` and `enwik8`.
- Both source trees kept regular UTF-8 files up to 1 MiB without NUL bytes. Names that collide on a case-insensitive filesystem were disambiguated identically on both machines. The prepared input hashes matched across hosts.
- The [fd benchmarks](https://github.com/sharkdp/fd-benchmarks/tree/57389548465bbc580fbc5322690b1e5d81462ac4) inspired the photo tree. Each of 32 directories contains 16 leaf directories. Each leaf holds 64 files named `photo0.jpg`, `photo1x.jpg`, `photo2.jpeg`, `photo3.png` and so on. The four suffixes repeat through `photo63.png`.
- The Zig library input concatenates regular UTF-8 files of at most 1 MiB from the Mac installation in sorted path order. It excludes files with NUL bytes and adds a final newline to files missing one. Each split ends at the first newline at or after its target byte position. The explicit Zig file was part 50 of the 16,384-file split, numbered from zero.

### Commands and checks

The examples assume the release binary is on `PATH` as `hay`. They use `-g`, which replaced `--in` in Hay 0.16.0. Use `--in` to run them with 0.15.1. The timed comparisons used `LC_ALL=C`, disabled color and cleared user search options. The tests used default worker counts unless a row specifies a thread limit.

```sh
pattern='svc-(0[0-9]|1[0-5]).*ms=[89][0-9]{2}'
hay -e "$pattern" < log.txt
rg --no-config "$pattern" < log.txt

hay -g logs -e "$pattern"
rg --no-config --no-heading --column -Hn "$pattern" logs

hay -HI -g kernel PM_RESUME
rg --no-config --no-unicode --encoding=none --color=never -uuu --no-heading --column -Hn -F PM_RESUME kernel

hay -fHI -g kernel -e '\.h$'
fd -t f -HI -s --color=never '\.h$' kernel

hay -z main < paths.txt
fzf --filter=main < paths.txt
```

For the single-thread log test, add `--threads 1` to Hay and `-j1` to `rg`. The kernel, OpenSSL and large stdin searches used `rg --no-unicode --encoding=none` to align regex character classes with Hay. Use `-e` in Hay and omit `-F` in `rg` for regexes. Use `-i` for case-insensitive matches. For a byte limit, use `-S` in Hay and `--max-filesize` in `rg`.

All 62 head-to-head cases passed the output checks on both machines. Redirected literal and regex output matched byte for byte. After sorting, directory results agreed on path, line number, column and text. The file listings and fuzzy results also agreed after sorting. The checks allowed for different exit conventions when no files matched. In that case `fd` returned 0 and Hay returned 1.
