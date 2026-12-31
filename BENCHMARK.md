# Hay benchmarks

Hay had the lowest median time in all 62 paired comparisons on both machines. For the 50 MB log, Hay took 4.82 ms on the Mac and 5.34 ms on idli, compared with 30.66 ms and 42.95 ms for `rg`. Some results were close. On idli, the regex search on long JSON lines took 46.56 ms with Hay and 47.71 ms with `rg`.

We built Hay 0.15.1 from the search code in [`3c417d7`](https://github.com/anoopkcn/hay/commit/3c417d7547f1d29c240d9cc883a6ccf3d7329069) with Zig 0.17.1 and `zig build --release` on each machine. Times are **median elapsed milliseconds** unless stated otherwise. Lower is faster. Compare tools on the same machine.

| Machine | CPU | System | `rg` | `fd` | `fzf` |
|---|---|---|---:|---:|---:|
| Mac | Apple M6, 12 cores | macOS 27.3, arm64, APFS | 16.0.0 | 10.5.2 | 0.77.0 |
| idli | Intel Core 5 210H, 12 logical CPUs | Linux, x86_64, Btrfs | 16.0.0 | 10.5.2 | 0.75.0 |

In the 67 warm command-line tests, each command ran nine times after an output check and a warmup. The tools took turns running first. Timing started at process launch and included delivering all output to a pipe. The [fresh volume test](#first-walk-on-a-fresh-volume), [version comparison](#short-pipes-and-fuzzy-file-searches) and [editor sessions](#hay-editor-sessions) used separate trials. Small differences can be noise.

## Text search with ripgrep

### Logs

The [Blood regex workload](https://github.com/anomalyco/blood-benchmarks/blob/510e46f8465c8fdc10e6c19ef990510a5fadd637/results/v0.0.17/cli-suite.json#L3628-L3684) searches 500,000 log lines for services 00 through 15 with a latency of 800 to 999 milliseconds. The pattern is `svc-(0[0-9]|1[0-5]).*ms=[89][0-9]{2}`.

| 50 MB input | Lines | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| One file, one thread | 28,166 | 9.43 | 31.09 | 11.50 | 39.52 |
| One file, defaults | 28,166 | 4.82 | 30.66 | 5.34 | 42.95 |
| 72 files, defaults | 28,166 | 5.74 | 11.59 | 6.99 | 12.93 |

The single log was a regular file redirected to stdin. Both tools used their default parallelism except in the first row. The directory test split the same lines across 72 files and printed the file, line and column with each match.

### Linux kernel and OpenSSL

These searches cover 79,290 Linux source files (953 MB) and 4,619 OpenSSL 3.1.2 files (45 MB). The counts are matching lines. The last kernel regex has no fixed text that can rule out a file.

| Tree and query | Lines | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| Kernel, literal `PM_RESUME` | 39 | 308.04 | 375.38 | 52.30 | 57.52 |
| Kernel, `[A-Z]+_RESUME` | 2,132 | 309.46 | 378.57 | 54.26 | 60.76 |
| Kernel, `\bPM_RESUME\b` | 9 | 310.79 | 378.61 | 52.73 | 58.95 |
| Kernel, four alternatives | 92 | 318.74 | 379.90 | 60.51 | 67.08 |
| Kernel, five groups of five word characters | 719 | 375.80 | 422.78 | 119.66 | 207.38 |
| OpenSSL, `FIXME\|TODO` | 73 | 16.91 | 24.22 | 5.77 | 8.33 |
| OpenSSL, `char\|int\|long\|size_t\|void` | 101,445 | 21.15 | 28.04 | 12.73 | 15.50 |
| OpenSSL, `ssl-?3(\.[0-9]+)?` | 660 | 17.65 | 25.12 | 6.71 | 8.24 |

The four alternatives were `ERR_SYS|PME_TURN_OFF|LINK_REQ_RST|CFG_BME_EVT`. The five-group regex was `\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}`.

### Large files

The subtitle sample contains 4,640,140 lines in 134 MB. The long JSON lines occupy 103 MB and enwik8 occupies 100 MB. The first ten rows use redirected stdin. The last two select a file by name and print locations.

| Input and query | Lines | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| Subtitles, literal `Sherlock Holmes` | 20 | 3.64 | 10.88 | 5.15 | 14.83 |
| Subtitles, `Sherlock Holmes` ignoring case | 20 | 3.93 | 18.57 | 5.41 | 22.16 |
| Subtitles, five names | 20 | 4.10 | 18.61 | 5.64 | 22.88 |
| Subtitles, `\w+\s+Holmes\s+\w+` | 29 | 3.79 | 11.03 | 5.25 | 14.97 |
| Subtitles, seven groups of five word characters | 0 | 7.81 | 156.38 | 14.69 | 184.32 |
| JSON, `abc[a-z0-9]+` | 840 | 20.49 | 24.64 | 46.56 | 47.71 |
| enwik8, literal `rol` | 13,543 | 7.06 | 14.95 | 7.28 | 20.06 |
| enwik8, `cycles\|semigroups` | 347 | 4.74 | 16.13 | 5.50 | 20.26 |
| enwik8, `[A-Z][a-z]{11}ny` | 5 | 6.49 | 11.82 | 8.12 | 16.98 |
| enwik8, year/month or month/year | 1,020 | 10.01 | 22.14 | 13.74 | 31.51 |
| enwik8 by name, literal `cycles` | 346 | 6.93 | 13.16 | 7.51 | 16.48 |
| 10,169-byte Zig file by name, literal `int` | 15 | 2.41 | 3.06 | 0.537 | 1.72 |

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
| `main` | 125,000 | 7.49 | 15.21 | 8.06 | 21.10 |
| `main` ignoring case | 375,000 | 13.29 | 32.17 | 17.00 | 47.30 |
| `module-987654` | 1 | 4.47 | 9.85 | 4.10 | 10.99 |

## Finding files with fd

The photo tree contains 32,768 empty files in 512 leaf directories. The kernel tests use the same source tree as the text searches. Both commands included hidden files, disabled ignore rules and listed regular files only.

| Tree and filter | Paths | Mac Hay | Mac `fd` | idli Hay | idli `fd` |
|---|---:|---:|---:|---:|---:|
| Photos, all files | 32,768 | 10.40 | 16.10 | 3.19 | 8.58 |
| Photos, `\.jpg$` | 16,384 | 10.33 | 16.06 | 4.51 | 9.28 |
| Photos, `[0-9]\.jpg$` | 8,192 | 10.29 | 16.39 | 5.10 | 7.95 |
| Kernel, all files | 79,290 | 32.48 | 42.06 | 10.38 | 14.43 |
| Kernel, `\.h$` | 23,532 | 30.61 | 41.59 | 10.65 | 14.53 |

### First walk on a fresh volume

On the Mac, each tool got a separate read-only APFS mount for each of seven trials. The tools took turns going first. Each walk found the same 8,192 names matching `[0-9]\.jpg$`. The clock excluded mounting and detaching the image.

| Mac walk | Hay | `fd` |
|---|---:|---:|
| First | 97.04 | 206.85 |
| Second | 9.85 | 15.86 |
| Third | 9.50 | 15.79 |

This tests the first directory walk after a mount. The backing image may have been cached. No system caches were flushed. The idli tests used warm caches only.

## Fuzzy filtering with fzf

Each command read the same list of paths from stdin and ranked the matches. All six queries returned identical sets of paths. The rankings can differ. These timings include printing the results and exclude interactive picker rendering.

| Input and query | Matches | Mac Hay | Mac `fzf` | idli Hay | idli `fzf` |
|---|---:|---:|---:|---:|---:|
| 20,000 paths, `main` | 7,500 | 2.87 | 8.22 | 2.50 | 9.14 |
| 1,000,000 paths, `main` | 375,000 | 18.40 | 296.27 | 29.24 | 300.98 |
| 1,000,000 paths, `cmpnt9zig` | 18,518 | 8.15 | 49.81 | 10.10 | 114.18 |
| 1,000,000 paths, `srcmain` | 375,000 | 21.51 | 315.72 | 36.63 | 351.28 |
| 1,000,000 paths, `main zig` | 125,000 | 10.81 | 130.65 | 14.66 | 191.74 |
| 1,000,000 paths, `987654` | 57 | 6.58 | 31.84 | 6.94 | 88.99 |

The generated list contains 1,000,000 paths (81 MB). The smaller input contains its first 20,000 paths. On the full list, fuzzy `main` and case-insensitive literal `main` both matched 375,000 paths. The case-sensitive literal matched 125,000.

## Searches with no matches

Splitting the same text across 16,384 files instead of 256 raised the time for a literal miss on the Mac from 7.05 ms to 51.63 ms. On idli it rose from 7.50 ms to 11.78 ms. The first three inputs contain the same 166,540,010 bytes of Zig 0.17.1 library text split at line boundaries. The last two inputs are the source trees above. Every command returned zero matches.

### File names

The path query was `nonexistent_hay_zzzzz`. Hay checked each path and `fd` checked the file name.

| Tree | Mac Hay | Mac `fd` | idli Hay | idli `fd` |
|---|---:|---:|---:|---:|
| Zig, 256 files | 2.54 | 6.17 | 0.627 | 4.35 |
| Zig, 2,048 files | 2.99 | 6.23 | 0.798 | 4.07 |
| Zig, 16,384 files | 6.07 | 11.36 | 2.14 | 8.41 |
| OpenSSL | 3.93 | 8.21 | 2.24 | 5.92 |
| Kernel | 29.35 | 42.40 | 5.81 | 14.07 |

### File contents

The literal was `nonexistent_hay_zzzzz`. The regex was `\bNONEXISTENT_HAY_[0-9]{3}ZZZZZ\b`. The size tests use the same literal and byte limit in both tools. A limit of one byte excludes almost every file.

| Tree | Query or limit | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---|---:|---:|---:|---:|
| Zig, 256 files | Literal | 7.05 | 10.83 | 7.50 | 8.52 |
| Zig, 256 files | Regex | 7.09 | 11.02 | 7.46 | 8.98 |
| Zig, 256 files | 1 byte | 2.48 | 5.51 | 1.82 | 3.90 |
| Zig, 256 files | 8,192 bytes | 2.48 | 5.53 | 1.69 | 3.95 |
| Zig, 2,048 files | Literal | 10.34 | 17.00 | 6.44 | 10.51 |
| Zig, 2,048 files | Regex | 10.30 | 16.97 | 6.76 | 11.51 |
| Zig, 2,048 files | 1 byte | 3.37 | 6.95 | 2.20 | 4.95 |
| Zig, 2,048 files | 8,192 bytes | 3.30 | 6.87 | 2.18 | 5.32 |
| Zig, 16,384 files | Literal | 51.63 | 74.13 | 11.78 | 20.33 |
| Zig, 16,384 files | Regex | 51.72 | 74.68 | 13.45 | 20.81 |
| Zig, 16,384 files | 1 byte | 13.08 | 29.60 | 4.97 | 15.13 |
| Zig, 16,384 files | 8,192 bytes | 13.11 | 30.30 | 5.30 | 14.92 |
| OpenSSL | Literal | 18.52 | 26.75 | 5.24 | 7.82 |
| OpenSSL | Regex | 18.16 | 25.54 | 5.42 | 8.98 |
| OpenSSL | 1 byte | 3.97 | 8.45 | 2.50 | 5.07 |
| OpenSSL | 8,192 bytes | 14.67 | 23.06 | 4.09 | 7.83 |
| Kernel | Literal | 323.39 | 379.85 | 51.20 | 58.59 |
| Kernel | Regex | 331.78 | 381.71 | 52.51 | 58.55 |
| Kernel | 1 byte | 32.83 | 67.83 | 13.22 | 16.87 |
| Kernel | 8,192 bytes | 229.96 | 297.36 | 37.24 | 39.13 |

### Fuzzy file contents

Hay also ran a fuzzy search for `candidate~^~^~^~^~^~^` across file contents. This includes walking directories and reading files. The `fzf` test above starts from an existing list of paths.

| Tree | Mac Hay | idli Hay |
|---|---:|---:|
| Zig, 256 files | 6.98 | 5.96 |
| Zig, 2,048 files | 10.11 | 5.95 |
| Zig, 16,384 files | 51.60 | 11.10 |
| OpenSSL | 17.98 | 5.01 |
| Kernel | 333.63 | 52.07 |

## Short pipes and fuzzy file searches

On idli, Hay 0.15.1 halved the time for a 1 MiB regex pipe compared with 0.15.0. The same search on the Mac changed little. Both machines spent less time on a fuzzy search that found no matches in the 50 MB log.

| Machine | Search | 0.14.0 | 0.15.0 | 0.15.1 |
|---|---|---:|---:|---:|
| Mac | 1 MiB pipe, log regex | 2.625 | 2.670 | 2.675 |
| Mac | 4 MiB pipe, digit regex | 4.977 | 4.457 | 4.646 |
| Mac | 50 MB file, fuzzy `NEEDLE_A` (502 matches) | 10.120 | 7.136 | 7.147 |
| Mac | 50 MB file, fuzzy `NEEDLE_B` (no matches) | 7.041 | 7.458 | 6.994 |
| idli | 1 MiB pipe, log regex | 1.057 | 2.138 | 1.069 |
| idli | 4 MiB pipe, digit regex | 5.066 | 4.536 | 5.266 |
| idli | 50 MB file, fuzzy `NEEDLE_A` (502 matches) | 17.234 | 12.384 | 12.457 |
| idli | 50 MB file, fuzzy `NEEDLE_B` (no matches) | 10.880 | 12.897 | 10.903 |

Hay now waits until it has processed 2 MiB of piped input before starting regex workers. This avoids starting threads for short streams but leaves less work to share on longer streams. The 4 MiB digit search took 16% longer on idli and 4% longer on the Mac than in 0.15.0.

For a one-time fuzzy search, Hay now checks whether the file contains a match before building the index. The search for `NEEDLE_B` skips indexing the file entirely.

These are medians of 61 warm runs per build. We alternated the order of the three builds and checked their output and exit status. The 0.15.1 column uses the search code in `3c417d7` before the version bump.

We piped the first 1 MiB or 4 MiB of `log.txt` through `cat` and included its time. The 1 MiB test used the [log regex](#logs) and the 4 MiB test used `[a-z]+=[0-9]{7}`. The fuzzy searches used `hay -z --in log.txt -S 50347177 NEEDLE_A` and the same command with `NEEDLE_B`.

## Hay editor sessions

A session keeps one process open across queries. These tests ran `hay -HI --in DIR -sj -m MIB` with literal grep requests. Times include pipe traffic and JSON decoding. The first request includes startup and discovery.

### Cache budget

Each row shows the median of five sessions. The first three requests used different absent literals. The fourth repeated the third. The limit was 32 results. Peak memory is the maximum resident set size in MiB for the process, which includes more than the cache.

| Host | Tree | Cache MiB | First | Second | Third | Repeat | Peak MiB |
|---|---|---:|---:|---:|---:|---:|---:|
| Mac | Zig, 256 files | 0 | 5.33 | 2.64 | 2.49 | 2.47 | 25.8 |
| Mac | Zig, 256 files | 64 | 9.12 | 2.28 | 2.24 | 1.85 | 77.8 |
| Mac | Zig, 256 files | 256 | 19.51 | 1.15 | 1.07 | 0.015 | 206.8 |
| Mac | Zig, 16,384 files | 0 | 65.50 | 58.87 | 58.69 | 58.67 | 16.2 |
| Mac | Zig, 16,384 files | 64 | 67.51 | 43.45 | 43.44 | 43.08 | 70.3 |
| Mac | Zig, 16,384 files | 256 | 76.03 | 1.20 | 1.09 | 0.015 | 204.8 |
| Mac | Kernel | 0 | 382.49 | 348.40 | 349.47 | 348.06 | 41.9 |
| Mac | Kernel | 256 | 391.18 | 284.80 | 282.60 | 281.30 | 246.0 |
| idli | Zig, 256 files | 0 | 9.71 | 5.87 | 5.52 | 5.47 | 20.3 |
| idli | Zig, 256 files | 64 | 20.87 | 5.41 | 5.48 | 4.81 | 73.4 |
| idli | Zig, 256 files | 256 | 46.14 | 2.84 | 2.65 | 0.037 | 201.7 |
| idli | Zig, 16,384 files | 0 | 15.22 | 11.17 | 11.20 | 11.32 | 17.6 |
| idli | Zig, 16,384 files | 64 | 32.60 | 8.60 | 8.39 | 7.94 | 70.6 |
| idli | Zig, 16,384 files | 256 | 65.69 | 2.87 | 2.63 | 0.029 | 202.4 |
| idli | Kernel | 0 | 61.32 | 53.20 | 54.24 | 53.67 | 26.9 |
| idli | Kernel | 256 | 135.91 | 46.55 | 46.63 | 44.57 | 224.3 |

On idli, Linux inotify counted 256 opens on the first request for 256 files at each budget. With 0, 64 and 256 MiB, each later request opened 256, 186 and 0 files respectively. Hay rereads uncached files so edits can appear on the next query.

### Typing and refreshing

These are medians of three sessions with a limit of 64 results. The first two rows time the same request from launch to its first nonempty reply and to its final reply. Later rows time each request separately. A refresh checks the file list and cached contents. The input files stayed unchanged.

**Kernel search**

| Request | Query | Mac 256 MiB | Mac 0 MiB | idli 256 MiB | idli 0 MiB |
|---|---|---:|---:|---:|---:|
| First visible reply | `PM_RESUME` | 47.87 | 383.04 | 33.71 | 62.75 |
| First complete reply | `PM_RESUME` | 395.79 | 383.04 | 136.06 | 62.75 |
| Shorten | `PM` | 1.29 | 0.262 | 2.88 | 2.05 |
| Type | `PM_` | 0.296 | 4.63 | 0.686 | 2.12 |
| Extend | `PM_RESUM` | 291.61 | 350.15 | 45.11 | 53.85 |
| Complete | `PM_RESUME` | 291.91 | 352.77 | 46.17 | 54.34 |
| Backspace | `PM_RESUM` | 289.51 | 357.04 | 45.99 | 54.84 |
| Complete again | `PM_RESUME` | 290.31 | 347.44 | 45.98 | 55.19 |
| Refresh | `PM_RESUME` | 358.50 | 375.08 | 79.34 | 58.72 |
| Repeat | `PM_RESUME` | 287.95 | 348.82 | 45.11 | 54.53 |

With the default 256 MiB budget, Hay can fill the page from cached matches for `PM` and `PM_`. The full `PM_RESUME` query returns only 39 lines, so Hay also searches uncached files.

**OpenSSL search with a 256 MiB cache**

| Request | Query | Mac | idli |
|---|---|---:|---:|
| First visible reply | `TODO` | 12.50 | 14.97 |
| First complete reply | `TODO` | 25.42 | 22.55 |
| Shorten | `TO` | 0.457 | 1.17 |
| Type | `TOD` | 0.193 | 0.413 |
| Repeat | `TOD` | 0.038 | 0.090 |
| Complete | `TODO` | 0.032 | 0.064 |
| Backspace | `TOD` | 0.034 | 0.055 |
| Complete again | `TODO` | 0.031 | 0.054 |
| Refresh | `TODO` | 3.77 | 2.20 |
| Repeat | `TODO` | 0.044 | 0.066 |

## CPU time

CPU time adds the time spent by all threads in a process. It can exceed elapsed time when several cores work in parallel. On the Mac, Hay used 13.09 ms of CPU for the single log with default settings and `rg` used 28.63 ms. On the subtitle search for `Sherlock Holmes`, Hay finished sooner but used more CPU time (17.69 ms against 9.90 ms).

<details>
<summary>Median CPU milliseconds for all 67 warm command-line tests</summary>

| Search | Tool | Hay (Mac) | Tool (Mac) | Hay (idli) | Tool (idli) |
|---|---|---:|---:|---:|---:|
| Log, one file, one thread | `rg` | 7.61 | 29.10 | 11.00 | 39.04 |
| Log, one file, defaults | `rg` | 13.09 | 28.63 | 25.53 | 42.28 |
| Log, 72 files, defaults | `rg` | 14.07 | 50.35 | 30.18 | 79.54 |
| Kernel, literal `PM_RESUME` | `rg` | 1829.02 | 4001.21 | 392.69 | 611.99 |
| Kernel, `[A-Z]+_RESUME` | `rg` | 1831.65 | 4028.03 | 410.66 | 606.13 |
| Kernel, `\bPM_RESUME\b` | `rg` | 1838.51 | 4046.92 | 395.38 | 616.33 |
| Kernel, four alternatives | `rg` | 1893.44 | 4091.05 | 455.54 | 726.80 |
| Kernel, five groups of five word characters | `rg` | 4079.21 | 4673.84 | 928.62 | 2264.04 |
| OpenSSL, `FIXME\|TODO` | `rg` | 86.91 | 209.11 | 29.34 | 43.53 |
| OpenSSL, `char\|int\|long\|size_t\|void` | `rg` | 97.32 | 224.56 | 58.79 | 97.71 |
| OpenSSL, `ssl-?3(\.[0-9]+)?` | `rg` | 91.17 | 207.05 | 37.08 | 40.34 |
| Subtitles, literal `Sherlock Holmes` | `rg` | 17.69 | 9.90 | 35.17 | 14.60 |
| Subtitles, `Sherlock Holmes` ignoring case | `rg` | 19.31 | 17.55 | 37.64 | 21.61 |
| Subtitles, five names | `rg` | 22.03 | 17.62 | 40.76 | 22.48 |
| Subtitles, `\w+\s+Holmes\s+\w+` | `rg` | 18.15 | 10.02 | 36.12 | 14.78 |
| Subtitles, seven groups of five word characters | `rg` | 64.74 | 155.32 | 141.59 | 183.55 |
| JSON, `abc[a-z0-9]+` | `rg` | 19.95 | 13.62 | 54.66 | 23.71 |
| enwik8, literal `rol` | `rg` | 18.99 | 12.46 | 36.70 | 19.19 |
| enwik8, `cycles\|semigroups` | `rg` | 20.31 | 14.37 | 38.65 | 19.90 |
| enwik8, `[A-Z][a-z]{11}ny` | `rg` | 41.22 | 9.98 | 67.47 | 16.72 |
| enwik8, year/month or month/year | `rg` | 76.29 | 20.41 | 124.43 | 31.19 |
| enwik8 by name, literal `cycles` | `rg` | 24.01 | 10.66 | 43.13 | 16.06 |
| 10,169-byte Zig file by name, literal `int` | `rg` | 0.853 | 1.44 | 0.428 | 1.57 |
| Literal path, `main` | `rg` | 15.31 | 12.42 | 31.16 | 19.88 |
| Literal path, `main` ignoring case | `rg` | 19.89 | 27.10 | 49.28 | 40.63 |
| Literal path, `module-987654` | `rg` | 12.74 | 7.52 | 24.65 | 10.77 |
| Photos, all files | `fd` | 46.08 | 108.99 | 11.16 | 33.35 |
| Photos, `\.jpg$` | `fd` | 46.05 | 109.73 | 11.18 | 37.32 |
| Photos, `[0-9]\.jpg$` | `fd` | 45.63 | 109.76 | 11.43 | 35.91 |
| Kernel, all files | `fd` | 165.98 | 386.28 | 57.33 | 97.85 |
| Kernel, `\.h$` | `fd` | 157.83 | 386.25 | 57.59 | 102.40 |
| 20,000 paths, `main` | `fzf` | 1.63 | 10.31 | 3.07 | 18.97 |
| 1,000,000 paths, `main` | `fzf` | 53.76 | 413.92 | 110.76 | 746.34 |
| 1,000,000 paths, `cmpnt9zig` | `fzf` | 34.23 | 127.97 | 59.41 | 375.83 |
| 1,000,000 paths, `srcmain` | `fzf` | 89.49 | 639.64 | 183.98 | 1361.72 |
| 1,000,000 paths, `main zig` | `fzf` | 36.54 | 296.19 | 67.57 | 756.37 |
| 1,000,000 paths, `987654` | `fzf` | 28.04 | 65.70 | 46.16 | 169.38 |
| Zig, 256 files, path miss | `fd` | 0.946 | 2.89 | 0.488 | 4.83 |
| Zig, 256 files, literal miss | `rg` | 23.90 | 32.07 | 36.92 | 46.96 |
| Zig, 256 files, regex miss | `rg` | 23.42 | 32.79 | 38.31 | 48.79 |
| Zig, 256 files, miss with a limit of 1 byte | `rg` | 0.912 | 2.47 | 3.20 | 3.37 |
| Zig, 256 files, miss with a limit of 8,192 bytes | `rg` | 0.906 | 2.34 | 3.05 | 3.66 |
| Zig, 256 files, fuzzy miss | - | 23.86 | - | 33.95 | - |
| Zig, 2,048 files, path miss | `fd` | 1.39 | 3.19 | 0.668 | 5.57 |
| Zig, 2,048 files, literal miss | `rg` | 39.17 | 96.15 | 35.67 | 57.14 |
| Zig, 2,048 files, regex miss | `rg` | 40.04 | 98.40 | 37.69 | 56.09 |
| Zig, 2,048 files, miss with a limit of 1 byte | `rg` | 1.76 | 4.44 | 4.70 | 4.84 |
| Zig, 2,048 files, miss with a limit of 8,192 bytes | `rg` | 1.72 | 4.33 | 4.98 | 4.88 |
| Zig, 2,048 files, fuzzy miss | - | 39.48 | - | 34.93 | - |
| Zig, 16,384 files, path miss | `fd` | 4.39 | 9.37 | 2.04 | 12.68 |
| Zig, 16,384 files, literal miss | `rg` | 278.80 | 687.73 | 76.13 | 113.58 |
| Zig, 16,384 files, regex miss | `rg` | 280.49 | 687.66 | 79.92 | 114.64 |
| Zig, 16,384 files, miss with a limit of 1 byte | `rg` | 10.87 | 25.67 | 18.85 | 15.54 |
| Zig, 16,384 files, miss with a limit of 8,192 bytes | `rg` | 10.78 | 26.28 | 19.78 | 14.65 |
| Zig, 16,384 files, fuzzy miss | - | 280.40 | - | 73.39 | - |
| OpenSSL, path miss | `fd` | 8.17 | 14.34 | 5.81 | 10.33 |
| OpenSSL, literal miss | `rg` | 87.94 | 206.57 | 27.24 | 38.25 |
| OpenSSL, regex miss | `rg` | 86.57 | 208.70 | 27.82 | 38.75 |
| OpenSSL, miss with a limit of 1 byte | `rg` | 8.27 | 26.79 | 8.52 | 10.64 |
| OpenSSL, miss with a limit of 8,192 bytes | `rg` | 68.34 | 172.37 | 19.96 | 28.85 |
| OpenSSL, fuzzy miss | - | 86.23 | - | 26.41 | - |
| Kernel, path miss | `fd` | 150.77 | 370.51 | 45.11 | 86.15 |
| Kernel, literal miss | `rg` | 1910.89 | 3994.08 | 383.26 | 607.18 |
| Kernel, regex miss | `rg` | 1955.12 | 4073.90 | 396.24 | 616.43 |
| Kernel, miss with a limit of 1 byte | `rg` | 170.54 | 629.69 | 92.51 | 138.07 |
| Kernel, miss with a limit of 8,192 bytes | `rg` | 1349.26 | 3130.14 | 275.69 | 391.97 |
| Kernel, fuzzy miss | - | 1969.86 | - | 392.71 | - |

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
