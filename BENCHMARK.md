# Hay benchmarks

On both machines, Hay was faster than `rg` on the 50 MB log, `fd` on all five file listings and `fzf` on all six fuzzy filters. The kernel text searches depended on the machine. Hay found the 39 lines containing `PM_RESUME` in 335 ms on the Mac, ahead of `rg` at 374 ms. On idli, `rg` finished in 59 ms and Hay took 68 ms.

These results use Hay commit `a87b0a6`, built with Zig 0.17.1 and `zig build --release` on each machine. Times are **median elapsed milliseconds**. Lower is faster. Compare tools on the same machine.

| Machine | CPU | System | `rg` | `fd` | `fzf` |
|---|---|---|---:|---:|---:|
| Mac | Apple M6, 12 cores | macOS 27.3, arm64, APFS | 16.0.0 | 10.5.2 | 0.77.0 |
| idli | Intel Core 5 210H, 12 logical CPUs | Linux, x86_64, Btrfs | 16.0.0 | 10.5.2 | 0.75.0 |

Each command ran nine times after an output check and a warmup. The tools took turns running first. Timing started at process launch and included delivering all output to a pipe. The filesystem caches were warm except in the [fresh volume test](#first-walk-on-a-fresh-volume). Small differences can be noise.

## Text search with ripgrep

### Logs

The [Blood regex workload](https://github.com/anomalyco/blood-benchmarks/blob/510e46f8465c8fdc10e6c19ef990510a5fadd637/results/v0.0.17/cli-suite.json#L3628-L3684) searches 500,000 log lines for services 00 through 15 with a latency of 800 to 999 milliseconds. The pattern is `svc-(0[0-9]|1[0-5]).*ms=[89][0-9]{2}`.

| 50 MB input | Lines | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| One file, one thread | 28,166 | 9.52 | 30.76 | 12.16 | 39.41 |
| One file, defaults | 28,166 | 4.80 | 30.83 | 5.07 | 42.62 |
| 72 files, defaults | 28,166 | 6.02 | 11.05 | 7.63 | 12.68 |

The single log was a regular file redirected to stdin. Both tools used their default parallelism except in the first row. The directory test split the same lines across 72 files and printed the file, line and column with each match.

### Linux kernel and OpenSSL

These searches cover 79,290 Linux source files (953 MB) and 4,619 OpenSSL 3.1.2 files (45 MB). The counts are matching lines. The last kernel regex has no fixed text that can rule out a file.

| Tree and query | Lines | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| Kernel, literal `PM_RESUME` | 39 | 335.43 | 374.32 | 68.38 | 58.95 |
| Kernel, `[A-Z]+_RESUME` | 2,132 | 337.29 | 373.73 | 70.74 | 60.98 |
| Kernel, `\bPM_RESUME\b` | 9 | 337.05 | 373.36 | 69.90 | 58.47 |
| Kernel, four alternatives | 92 | 362.40 | 377.78 | 88.39 | 67.73 |
| Kernel, five groups of five word characters | 719 | 390.65 | 418.14 | 148.84 | 210.30 |
| OpenSSL, `FIXME\|TODO` | 73 | 17.90 | 25.16 | 6.41 | 8.20 |
| OpenSSL, `char\|int\|long\|size_t\|void` | 101,445 | 23.95 | 28.29 | 16.73 | 15.79 |
| OpenSSL, `ssl-?3(\.[0-9]+)?` | 660 | 18.42 | 24.77 | 7.53 | 8.20 |

The four alternatives were `ERR_SYS|PME_TURN_OFF|LINK_REQ_RST|CFG_BME_EVT`. The five-group regex was `\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}`.

### Large files

The subtitle sample contains 4,640,140 lines in 134 MB. The long JSON lines occupy 103 MB and enwik8 occupies 100 MB. The first ten rows use redirected stdin. The last two select a file by name and print locations.

| Input and query | Lines | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| Subtitles, literal `Sherlock Holmes` | 20 | 3.80 | 11.38 | 5.00 | 14.81 |
| Subtitles, `Sherlock Holmes` ignoring case | 20 | 4.04 | 18.96 | 5.35 | 23.06 |
| Subtitles, five names | 20 | 5.19 | 18.92 | 7.37 | 22.70 |
| Subtitles, `\w+\s+Holmes\s+\w+` | 29 | 3.90 | 11.50 | 5.20 | 15.31 |
| Subtitles, seven groups of five word characters | 0 | 8.06 | 156.79 | 14.62 | 183.37 |
| JSON, `abc[a-z0-9]+` | 840 | 20.40 | 24.40 | 44.08 | 44.19 |
| enwik8, literal `rol` | 13,543 | 7.00 | 14.46 | 7.16 | 19.44 |
| enwik8, `cycles\|semigroups` | 347 | 4.58 | 16.05 | 5.09 | 19.77 |
| enwik8, `[A-Z][a-z]{11}ny` | 5 | 6.45 | 11.58 | 7.92 | 15.96 |
| enwik8, year/month or month/year | 1,020 | 9.50 | 21.95 | 13.31 | 29.85 |
| enwik8 by name, literal `cycles` | 346 | 7.23 | 13.15 | 7.71 | 15.82 |
| 10,169-byte Zig file by name, literal `int` | 15 | 2.42 | 2.99 | 0.565 | 1.66 |

These regexes select the five names, the seven groups of word characters and the two date formats, respectively.

```text
Sherlock Holmes|John Watson|Irene Adler|Inspector Lestrade|Professor Moriarty
\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}
(19|20)[0-9]{2}/(0[1-9]|1[012])|(0[1-9]|1[012])/(19|20)[0-9]{2}
```

### Literal matches in a list of paths

These searches use the same million paths as the fuzzy tests. They match contiguous text and preserve input order.

| Query | Paths | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| `main` | 125,000 | 7.23 | 14.79 | 7.92 | 21.24 |
| `main` ignoring case | 375,000 | 13.04 | 31.52 | 15.94 | 43.35 |
| `module-987654` | 1 | 4.33 | 9.51 | 4.04 | 12.26 |

## Finding files with fd

The photo tree contains 32,768 empty files in 512 leaf directories. The kernel tests use the same source tree as the text searches. Both commands included hidden files, disabled ignore rules and listed regular files only.

| Tree and filter | Paths | Mac Hay | Mac `fd` | idli Hay | idli `fd` |
|---|---:|---:|---:|---:|---:|
| Photos, all files | 32,768 | 10.53 | 15.33 | 3.27 | 8.33 |
| Photos, `\.jpg$` | 16,384 | 10.33 | 16.20 | 4.56 | 8.41 |
| Photos, `[0-9]\.jpg$` | 8,192 | 10.25 | 16.24 | 5.02 | 8.83 |
| Kernel, all files | 79,290 | 34.61 | 41.48 | 10.90 | 15.11 |
| Kernel, `\.h$` | 23,532 | 32.01 | 41.45 | 11.05 | 14.75 |

### First walk on a fresh volume

On the Mac, each tool got a separate read-only APFS mount for each of seven trials. The tools took turns going first. Each walk found the same 8,192 names matching `[0-9]\.jpg$`. The clock excluded mounting and detaching the image.

| Mac walk | Hay | `fd` |
|---|---:|---:|
| First | 104.45 | 236.96 |
| Second | 9.75 | 16.33 |
| Third | 9.55 | 15.65 |

This tests the first directory walk after a mount. The backing image may have been cached. No system caches were flushed. The idli tests used warm caches only.

## Fuzzy filtering with fzf

Each command read the same list of paths from stdin and ranked the matches. All six queries returned identical sets of paths. The rankings can differ. These timings include printing the results and exclude interactive picker rendering.

| Input and query | Matches | Mac Hay | Mac `fzf` | idli Hay | idli `fzf` |
|---|---:|---:|---:|---:|---:|
| 20,000 paths, `main` | 7,500 | 2.92 | 8.13 | 3.00 | 8.94 |
| 1,000,000 paths, `main` | 375,000 | 22.81 | 287.24 | 31.30 | 299.54 |
| 1,000,000 paths, `cmpnt9zig` | 18,518 | 8.14 | 48.95 | 10.27 | 116.84 |
| 1,000,000 paths, `srcmain` | 375,000 | 26.31 | 310.06 | 40.43 | 348.97 |
| 1,000,000 paths, `main zig` | 125,000 | 12.43 | 128.71 | 15.87 | 214.99 |
| 1,000,000 paths, `987654` | 57 | 6.66 | 31.64 | 7.02 | 90.41 |

The generated list contains 1,000,000 paths (81 MB). The smaller input contains its first 20,000 paths. On the full list, fuzzy `main` and case-insensitive literal `main` both matched 375,000 paths. The case-sensitive literal matched 125,000.

## Searches with no matches

Splitting the same text across more files raised the time for a literal miss on the Mac from 6.96 ms to 55.35 ms. On idli it rose from 7.33 ms to 13.98 ms. The first three inputs contain the same 166,540,010 bytes of Zig 0.17.1 library text split at line boundaries. The last two inputs are the source trees above. Every command returned zero matches.

### File names

The path query was `nonexistent_hay_zzzzz`. Hay checked each path and `fd` checked the file name.

| Tree | Mac Hay | Mac `fd` | idli Hay | idli `fd` |
|---|---:|---:|---:|---:|
| Zig, 256 files | 2.52 | 6.14 | 0.566 | 4.02 |
| Zig, 2,048 files | 2.94 | 6.14 | 0.751 | 4.23 |
| Zig, 16,384 files | 5.92 | 11.30 | 2.17 | 8.95 |
| OpenSSL | 3.96 | 7.60 | 2.40 | 5.73 |
| Kernel | 30.77 | 41.30 | 6.38 | 12.73 |

### File contents

The literal was `nonexistent_hay_zzzzz`. The regex was `\bNONEXISTENT_HAY_[0-9]{3}ZZZZZ\b`. The size tests use the same literal and byte limit in both tools. A limit of one byte excludes almost every file.

| Tree | Query or limit | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---|---:|---:|---:|---:|
| Zig, 256 files | Literal | 6.96 | 10.60 | 7.33 | 8.45 |
| Zig, 256 files | Regex | 7.09 | 10.54 | 7.65 | 9.08 |
| Zig, 256 files | 1 byte | 2.54 | 5.71 | 1.60 | 3.22 |
| Zig, 256 files | 8,192 bytes | 2.52 | 5.58 | 1.60 | 3.73 |
| Zig, 2,048 files | Literal | 11.76 | 16.67 | 7.24 | 10.32 |
| Zig, 2,048 files | Regex | 11.75 | 16.79 | 7.50 | 10.85 |
| Zig, 2,048 files | 1 byte | 3.28 | 7.19 | 1.98 | 4.07 |
| Zig, 2,048 files | 8,192 bytes | 3.42 | 6.91 | 1.99 | 4.73 |
| Zig, 16,384 files | Literal | 55.35 | 73.74 | 13.98 | 19.50 |
| Zig, 16,384 files | Regex | 56.11 | 72.84 | 14.44 | 20.26 |
| Zig, 16,384 files | 1 byte | 12.98 | 30.76 | 3.91 | 15.97 |
| Zig, 16,384 files | 8,192 bytes | 12.69 | 30.22 | 4.34 | 14.10 |
| OpenSSL | Literal | 18.62 | 25.91 | 6.08 | 8.37 |
| OpenSSL | Regex | 18.80 | 26.73 | 6.30 | 9.04 |
| OpenSSL | 1 byte | 6.73 | 9.19 | 3.36 | 4.85 |
| OpenSSL | 8,192 bytes | 14.48 | 22.92 | 4.14 | 7.63 |
| Kernel | Literal | 357.56 | 375.56 | 66.70 | 57.73 |
| Kernel | Regex | 364.62 | 377.62 | 69.33 | 58.05 |
| Kernel | 1 byte | 94.66 | 66.69 | 26.75 | 16.07 |
| Kernel | 8,192 bytes | 237.24 | 294.60 | 40.46 | 39.73 |

### Fuzzy file contents

Hay also ran a fuzzy search for `candidate~^~^~^~^~^~^` across file contents. This includes walking directories and reading files. The `fzf` test above starts from an existing list of paths.

| Tree | Mac Hay | idli Hay |
|---|---:|---:|
| Zig, 256 files | 29.84 | 54.83 |
| Zig, 2,048 files | 39.71 | 54.81 |
| Zig, 16,384 files | 84.82 | 69.73 |
| OpenSSL | 27.97 | 23.75 |
| Kernel | 545.53 | 417.30 |

## Hay editor sessions

A session keeps one process open across queries. These tests ran `hay -HI --in DIR -sj -m MIB` with literal grep requests. Times include pipe traffic and JSON decoding. The first request includes startup and discovery.

### Cache budget

Each row shows the median of five sessions. The first three requests used different absent literals. The fourth repeated the third. The limit was 32 results. Peak memory is the maximum resident set size in MiB for the process, which includes more than the cache.

| Host | Tree | Cache MiB | First | Second | Third | Repeat | Peak MiB |
|---|---|---:|---:|---:|---:|---:|---:|
| Mac | Zig, 256 files | 0 | 5.44 | 3.04 | 3.00 | 3.00 | 26.9 |
| Mac | Zig, 256 files | 64 | 9.90 | 2.84 | 2.50 | 2.30 | 86.4 |
| Mac | Zig, 256 files | 256 | 20.33 | 1.17 | 1.08 | 0.015 | 232.6 |
| Mac | Zig, 16,384 files | 0 | 66.46 | 59.24 | 58.96 | 58.78 | 15.9 |
| Mac | Zig, 16,384 files | 64 | 68.67 | 43.72 | 43.74 | 43.23 | 76.7 |
| Mac | Zig, 16,384 files | 256 | 79.23 | 1.50 | 1.08 | 0.015 | 230.5 |
| Mac | Kernel | 0 | 398.74 | 352.30 | 352.45 | 350.83 | 42.4 |
| Mac | Kernel | 256 | 414.99 | 304.96 | 304.56 | 303.37 | 280.8 |
| idli | Zig, 256 files | 0 | 9.65 | 5.96 | 5.90 | 5.82 | 19.5 |
| idli | Zig, 256 files | 64 | 19.96 | 5.58 | 5.57 | 4.77 | 73.9 |
| idli | Zig, 256 files | 256 | 46.57 | 2.88 | 2.68 | 0.033 | 205.3 |
| idli | Zig, 16,384 files | 0 | 15.63 | 10.92 | 11.07 | 11.36 | 18.3 |
| idli | Zig, 16,384 files | 64 | 32.73 | 8.48 | 8.45 | 8.51 | 70.9 |
| idli | Zig, 16,384 files | 256 | 64.97 | 2.94 | 2.72 | 0.065 | 206.2 |
| idli | Kernel | 0 | 63.66 | 55.29 | 55.39 | 55.61 | 26.6 |
| idli | Kernel | 256 | 137.12 | 49.00 | 49.90 | 47.19 | 225.9 |

On idli, Linux inotify counted 256 opens on the first request for 256 files at each budget. With 0, 64 and 256 MiB, each later request opened 256, 186 and 0 files respectively. Hay rereads uncached files so edits can appear on the next query.

### Typing and refreshing

These are medians of three sessions with a limit of 64 results. The first two rows time the same request from launch to its first nonempty reply and to its final reply. Later rows time each request separately. A refresh checks the file list and cached contents. The input files stayed unchanged.

**Kernel search**

| Request | Query | Mac 256 MiB | Mac 0 MiB | idli 256 MiB | idli 0 MiB |
|---|---|---:|---:|---:|---:|
| First visible reply | `PM_RESUME` | 63.99 | 404.15 | 26.79 | 64.87 |
| First complete reply | `PM_RESUME` | 416.08 | 404.15 | 137.69 | 64.87 |
| Shorten | `PM` | 1.73 | 0.295 | 2.94 | 2.06 |
| Type | `PM_` | 0.279 | 4.95 | 0.696 | 1.96 |
| Extend | `PM_RESUM` | 307.11 | 356.46 | 47.98 | 55.47 |
| Complete | `PM_RESUME` | 308.97 | 352.95 | 49.34 | 57.20 |
| Backspace | `PM_RESUM` | 303.70 | 353.86 | 49.43 | 56.67 |
| Complete again | `PM_RESUME` | 303.00 | 354.43 | 49.11 | 57.88 |
| Refresh | `PM_RESUME` | 377.06 | 386.36 | 85.37 | 62.00 |
| Repeat | `PM_RESUME` | 305.34 | 353.23 | 48.24 | 56.87 |

With the default 256 MiB budget, Hay can fill the page from cached matches for `PM` and `PM_`. The full `PM_RESUME` query returns only 39 lines, so Hay also searches uncached files.

**OpenSSL search with a 256 MiB cache**

| Request | Query | Mac | idli |
|---|---|---:|---:|
| First visible reply | `TODO` | 12.03 | 14.37 |
| First complete reply | `TODO` | 26.04 | 24.00 |
| Shorten | `TO` | 0.505 | 1.20 |
| Type | `TOD` | 0.169 | 0.447 |
| Repeat | `TOD` | 0.036 | 0.128 |
| Complete | `TODO` | 0.040 | 0.085 |
| Backspace | `TOD` | 0.036 | 0.095 |
| Complete again | `TODO` | 0.032 | 0.084 |
| Refresh | `TODO` | 4.09 | 2.37 |
| Repeat | `TODO` | 0.032 | 0.114 |

## CPU time

CPU time adds the time spent by all threads in a process. It can exceed elapsed time when several cores work in parallel. On the Mac, Hay used 13.42 ms of CPU for the single log with default settings and `rg` used 28.95 ms. On the subtitle search for `Sherlock Holmes`, Hay finished sooner but used more CPU time (18.84 ms against 10.45 ms).

<details>
<summary>Median CPU milliseconds for all 67 warm command-line tests</summary>

| Search | Tool | Hay (Mac) | Tool (Mac) | Hay (idli) | Tool (idli) |
|---|---|---:|---:|---:|---:|
| Log, one file, one thread | `rg` | 7.71 | 29.00 | 11.70 | 38.93 |
| Log, one file, defaults | `rg` | 13.42 | 28.95 | 25.18 | 42.09 |
| Log, 72 files, defaults | `rg` | 17.15 | 50.43 | 30.37 | 79.13 |
| Kernel, literal `PM_RESUME` | `rg` | 1862.14 | 4062.58 | 462.40 | 625.87 |
| Kernel, `[A-Z]+_RESUME` | `rg` | 1870.11 | 4055.02 | 475.25 | 622.86 |
| Kernel, `\bPM_RESUME\b` | `rg` | 1873.98 | 4119.53 | 465.61 | 617.33 |
| Kernel, four alternatives | `rg` | 2004.91 | 4091.95 | 583.30 | 731.64 |
| Kernel, five groups of five word characters | `rg` | 3797.51 | 4618.81 | 949.97 | 2261.19 |
| OpenSSL, `FIXME\|TODO` | `rg` | 87.39 | 207.13 | 32.00 | 42.21 |
| OpenSSL, `char\|int\|long\|size_t\|void` | `rg` | 105.84 | 226.67 | 78.93 | 97.69 |
| OpenSSL, `ssl-?3(\.[0-9]+)?` | `rg` | 89.08 | 210.79 | 38.41 | 39.98 |
| Subtitles, literal `Sherlock Holmes` | `rg` | 18.84 | 10.45 | 35.54 | 14.57 |
| Subtitles, `Sherlock Holmes` ignoring case | `rg` | 20.28 | 17.91 | 37.64 | 22.58 |
| Subtitles, five names | `rg` | 35.17 | 17.85 | 59.57 | 22.46 |
| Subtitles, `\w+\s+Holmes\s+\w+` | `rg` | 19.35 | 10.49 | 35.65 | 15.05 |
| Subtitles, seven groups of five word characters | `rg` | 67.22 | 155.64 | 139.25 | 182.81 |
| JSON, `abc[a-z0-9]+` | `rg` | 19.70 | 13.38 | 54.09 | 22.41 |
| enwik8, literal `rol` | `rg` | 18.44 | 12.30 | 35.35 | 18.55 |
| enwik8, `cycles\|semigroups` | `rg` | 19.57 | 14.25 | 36.53 | 19.49 |
| enwik8, `[A-Z][a-z]{11}ny` | `rg` | 40.99 | 9.90 | 66.25 | 15.66 |
| enwik8, year/month or month/year | `rg` | 75.98 | 20.28 | 123.18 | 29.50 |
| enwik8 by name, literal `cycles` | `rg` | 26.62 | 10.66 | 45.78 | 15.47 |
| 10,169-byte Zig file by name, literal `int` | `rg` | 0.883 | 1.44 | 0.455 | 1.53 |
| Literal path, `main` | `rg` | 14.82 | 12.08 | 31.94 | 20.11 |
| Literal path, `main` ignoring case | `rg` | 19.77 | 26.92 | 49.36 | 40.38 |
| Literal path, `module-987654` | `rg` | 12.64 | 7.28 | 25.33 | 12.03 |
| Photos, all files | `fd` | 45.92 | 107.00 | 11.81 | 33.02 |
| Photos, `\.jpg$` | `fd` | 45.96 | 110.73 | 11.90 | 37.43 |
| Photos, `[0-9]\.jpg$` | `fd` | 45.53 | 110.77 | 11.68 | 36.73 |
| Kernel, all files | `fd` | 175.80 | 386.87 | 60.51 | 98.03 |
| Kernel, `\.h$` | `fd` | 165.49 | 388.68 | 60.43 | 105.27 |
| 20,000 paths, `main` | `fzf` | 1.68 | 8.77 | 3.54 | 21.13 |
| 1,000,000 paths, `main` | `fzf` | 53.52 | 407.08 | 94.04 | 746.17 |
| 1,000,000 paths, `cmpnt9zig` | `fzf` | 36.61 | 127.99 | 59.43 | 377.72 |
| 1,000,000 paths, `srcmain` | `fzf` | 89.71 | 635.24 | 166.15 | 1362.79 |
| 1,000,000 paths, `main zig` | `fzf` | 38.07 | 295.52 | 62.83 | 873.32 |
| 1,000,000 paths, `987654` | `fzf` | 29.91 | 65.54 | 44.69 | 170.94 |
| Zig, 256 files, path miss | `fd` | 0.939 | 2.81 | 0.454 | 4.99 |
| Zig, 256 files, literal miss | `rg` | 30.38 | 32.33 | 42.42 | 49.30 |
| Zig, 256 files, regex miss | `rg` | 30.87 | 32.23 | 44.20 | 48.23 |
| Zig, 256 files, miss with a limit of 1 byte | `rg` | 1.00 | 2.48 | 3.11 | 3.33 |
| Zig, 256 files, miss with a limit of 8,192 bytes | `rg` | 0.976 | 2.47 | 3.25 | 3.30 |
| Zig, 256 files, fuzzy miss | - | 140.49 | - | 223.48 | - |
| Zig, 2,048 files, path miss | `fd` | 1.33 | 3.27 | 0.649 | 5.53 |
| Zig, 2,048 files, literal miss | `rg` | 43.79 | 98.11 | 40.09 | 56.23 |
| Zig, 2,048 files, regex miss | `rg` | 44.25 | 101.78 | 42.19 | 57.10 |
| Zig, 2,048 files, miss with a limit of 1 byte | `rg` | 1.69 | 4.38 | 4.71 | 4.32 |
| Zig, 2,048 files, miss with a limit of 8,192 bytes | `rg` | 1.81 | 4.37 | 4.72 | 4.88 |
| Zig, 2,048 files, fuzzy miss | - | 163.97 | - | 231.73 | - |
| Zig, 16,384 files, path miss | `fd` | 4.26 | 8.81 | 2.06 | 12.48 |
| Zig, 16,384 files, literal miss | `rg` | 266.08 | 701.17 | 78.86 | 113.59 |
| Zig, 16,384 files, regex miss | `rg` | 270.01 | 693.78 | 82.39 | 112.91 |
| Zig, 16,384 files, miss with a limit of 1 byte | `rg` | 10.59 | 26.63 | 18.07 | 15.66 |
| Zig, 16,384 files, miss with a limit of 8,192 bytes | `rg` | 10.40 | 26.58 | 18.20 | 14.82 |
| Zig, 16,384 files, fuzzy miss | - | 541.97 | - | 298.97 | - |
| OpenSSL, path miss | `fd` | 8.66 | 13.43 | 5.73 | 10.50 |
| OpenSSL, literal miss | `rg` | 85.46 | 204.50 | 29.49 | 37.28 |
| OpenSSL, regex miss | `rg` | 84.89 | 205.59 | 30.99 | 38.24 |
| OpenSSL, miss with a limit of 1 byte | `rg` | 4.97 | 28.74 | 12.03 | 10.40 |
| OpenSSL, miss with a limit of 8,192 bytes | `rg` | 66.07 | 169.06 | 19.98 | 28.21 |
| OpenSSL, fuzzy miss | - | 195.35 | - | 94.39 | - |
| Kernel, path miss | `fd` | 160.32 | 374.75 | 51.59 | 84.16 |
| Kernel, literal miss | `rg` | 1981.37 | 3997.53 | 448.55 | 603.42 |
| Kernel, regex miss | `rg` | 2007.97 | 4034.05 | 463.65 | 612.73 |
| Kernel, miss with a limit of 1 byte | `rg` | 95.96 | 643.11 | 149.40 | 138.72 |
| Kernel, miss with a limit of 8,192 bytes | `rg` | 1355.82 | 3115.73 | 286.95 | 385.75 |
| Kernel, fuzzy miss | - | 4060.01 | - | 1897.63 | - |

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

The examples assume the release binary is on `PATH` as `hay`. The timed comparisons used `LC_ALL=C`, disabled color and cleared user search options. The tests used default worker counts unless a row specifies a thread limit.

```sh
pattern='svc-(0[0-9]|1[0-5]).*ms=[89][0-9]{2}'
hay -e "$pattern" < log.txt
rg --no-config "$pattern" < log.txt

hay --in logs -e "$pattern"
rg --no-config --no-heading --column -Hn "$pattern" logs

hay -HI --in kernel PM_RESUME
rg --no-config --no-unicode --encoding=none --color=never -uuu --no-heading --column -Hn -F PM_RESUME kernel

hay -fHI --in kernel -e '\.h$'
fd -t f -HI -s --color=never '\.h$' kernel

hay -z main < paths.txt
fzf --filter=main < paths.txt
```

For the single-thread log test, add `--threads 1` to Hay and `-j1` to `rg`. The kernel, OpenSSL and large stdin searches used `rg --no-unicode --encoding=none` to align regex character classes with Hay. Use `-e` in Hay and omit `-F` in `rg` for regexes. Use `-i` for case-insensitive matches. For a byte limit, use `-S` in Hay and `--max-filesize` in `rg`.

All 62 head-to-head cases passed the output checks on both machines. Redirected literal and regex output matched byte for byte. After sorting, directory results agreed on path, line number, column and text. The file listings and fuzzy results also agreed after sorting. The checks allowed for different exit conventions when no files matched. In that case `fd` returned 0 and Hay returned 1.
