# Hay benchmarks

On both machines, Hay was faster than `rg` on the 50 MB log, all five Linux kernel searches with matches and all three OpenSSL searches, faster than `fd` on all five file listings and faster than `fzf` on all six fuzzy filters. Hay finished ahead in all 62 paired cases on the Mac and in 61 of 62 on idli, where the single exception was the regex search on long JSON lines (46.82 ms against 46.02 ms for `rg`). Hay found the 39 kernel lines containing `PM_RESUME` in 318 ms on the Mac and 53 ms on idli, compared with 397 ms and 58 ms for `rg`.

These results use Hay commit `62ec1bf`, built with Zig 0.17.1 and `zig build --release` on each machine. Times are **median elapsed milliseconds**. Lower is faster. Compare tools on the same machine.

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
| One file, one thread | 28,166 | 9.75 | 26.71 | 12.81 | 39.23 |
| One file, defaults | 28,166 | 5.03 | 27.11 | 4.98 | 41.95 |
| 72 files, defaults | 28,166 | 5.86 | 11.44 | 7.00 | 12.76 |

The single log was a regular file redirected to stdin. Both tools used their default parallelism except in the first row. The directory test split the same lines across 72 files and printed the file, line and column with each match.

### Linux kernel and OpenSSL

These searches cover 79,290 Linux source files (953 MB) and 4,619 OpenSSL 3.1.2 files (45 MB). The counts are matching lines. The last kernel regex has no fixed text that can rule out a file.

| Tree and query | Lines | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| Kernel, literal `PM_RESUME` | 39 | 318.42 | 396.52 | 52.52 | 58.37 |
| Kernel, `[A-Z]+_RESUME` | 2,132 | 315.54 | 396.11 | 54.20 | 60.70 |
| Kernel, `\bPM_RESUME\b` | 9 | 317.55 | 394.98 | 52.37 | 58.43 |
| Kernel, four alternatives | 92 | 321.68 | 399.46 | 59.89 | 67.38 |
| Kernel, five groups of five word characters | 719 | 399.00 | 447.62 | 119.77 | 208.00 |
| OpenSSL, `FIXME\|TODO` | 73 | 17.30 | 25.99 | 5.58 | 8.18 |
| OpenSSL, `char\|int\|long\|size_t\|void` | 101,445 | 21.97 | 29.07 | 12.63 | 16.24 |
| OpenSSL, `ssl-?3(\.[0-9]+)?` | 660 | 18.13 | 26.75 | 6.77 | 9.78 |

The four alternatives were `ERR_SYS|PME_TURN_OFF|LINK_REQ_RST|CFG_BME_EVT`. The five-group regex was `\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}`.

### Large files

The subtitle sample contains 4,640,140 lines in 134 MB. The long JSON lines occupy 103 MB and enwik8 occupies 100 MB. The first ten rows use redirected stdin. The last two select a file by name and print locations.

| Input and query | Lines | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| Subtitles, literal `Sherlock Holmes` | 20 | 4.41 | 13.13 | 5.22 | 15.33 |
| Subtitles, `Sherlock Holmes` ignoring case | 20 | 4.76 | 21.11 | 5.09 | 22.83 |
| Subtitles, five names | 20 | 4.54 | 20.52 | 5.70 | 22.17 |
| Subtitles, `\w+\s+Holmes\s+\w+` | 29 | 4.28 | 12.62 | 5.09 | 15.71 |
| Subtitles, seven groups of five word characters | 0 | 8.49 | 158.99 | 15.12 | 183.20 |
| JSON, `abc[a-z0-9]+` | 840 | 20.48 | 25.26 | 46.82 | 46.02 |
| enwik8, literal `rol` | 13,543 | 7.01 | 14.92 | 7.04 | 18.37 |
| enwik8, `cycles\|semigroups` | 347 | 4.78 | 16.38 | 5.35 | 18.61 |
| enwik8, `[A-Z][a-z]{11}ny` | 5 | 6.42 | 12.30 | 7.93 | 16.31 |
| enwik8, year/month or month/year | 1,020 | 9.84 | 22.88 | 13.66 | 30.79 |
| enwik8 by name, literal `cycles` | 346 | 6.81 | 13.40 | 7.37 | 13.99 |
| 10,169-byte Zig file by name, literal `int` | 15 | 2.48 | 3.41 | 0.542 | 1.67 |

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
| `main` | 125,000 | 7.46 | 15.21 | 8.26 | 21.09 |
| `main` ignoring case | 375,000 | 13.68 | 32.12 | 17.39 | 44.05 |
| `module-987654` | 1 | 4.39 | 9.89 | 4.16 | 11.99 |

## Finding files with fd

The photo tree contains 32,768 empty files in 512 leaf directories. The kernel tests use the same source tree as the text searches. Both commands included hidden files, disabled ignore rules and listed regular files only.

| Tree and filter | Paths | Mac Hay | Mac `fd` | idli Hay | idli `fd` |
|---|---:|---:|---:|---:|---:|
| Photos, all files | 32,768 | 10.53 | 15.89 | 3.06 | 8.89 |
| Photos, `\.jpg$` | 16,384 | 10.46 | 16.41 | 4.51 | 8.97 |
| Photos, `[0-9]\.jpg$` | 8,192 | 10.55 | 16.62 | 5.04 | 8.89 |
| Kernel, all files | 79,290 | 33.06 | 42.63 | 10.34 | 15.23 |
| Kernel, `\.h$` | 23,532 | 31.19 | 42.22 | 10.62 | 14.54 |

### First walk on a fresh volume

On the Mac, each tool got a separate read-only APFS mount for each of seven trials. The tools took turns going first. Each walk found the same 8,192 names matching `[0-9]\.jpg$`. The clock excluded mounting and detaching the image.

| Mac walk | Hay | `fd` |
|---|---:|---:|
| First | 86.08 | 218.65 |
| Second | 9.76 | 15.88 |
| Third | 9.50 | 15.63 |

This tests the first directory walk after a mount. The backing image may have been cached. No system caches were flushed. The idli tests used warm caches only.

## Fuzzy filtering with fzf

Each command read the same list of paths from stdin and ranked the matches. All six queries returned identical sets of paths. The rankings can differ. These timings include printing the results and exclude interactive picker rendering.

| Input and query | Matches | Mac Hay | Mac `fzf` | idli Hay | idli `fzf` |
|---|---:|---:|---:|---:|---:|
| 20,000 paths, `main` | 7,500 | 2.97 | 8.33 | 2.71 | 9.67 |
| 1,000,000 paths, `main` | 375,000 | 18.34 | 292.74 | 29.33 | 299.07 |
| 1,000,000 paths, `cmpnt9zig` | 18,518 | 8.12 | 49.65 | 9.89 | 115.81 |
| 1,000,000 paths, `srcmain` | 375,000 | 21.80 | 316.21 | 35.47 | 358.91 |
| 1,000,000 paths, `main zig` | 125,000 | 10.84 | 129.12 | 14.47 | 189.92 |
| 1,000,000 paths, `987654` | 57 | 6.91 | 31.58 | 7.50 | 88.48 |

The generated list contains 1,000,000 paths (81 MB). The smaller input contains its first 20,000 paths. On the full list, fuzzy `main` and case-insensitive literal `main` both matched 375,000 paths. The case-sensitive literal matched 125,000.

## Searches with no matches

Splitting the same text across more files raised the time for a literal miss on the Mac from 6.73 ms to 53.36 ms. On idli it rose from 6.89 ms to 12.54 ms. The first three inputs contain the same 166,540,010 bytes of Zig 0.17.1 library text split at line boundaries. The last two inputs are the source trees above. Every command returned zero matches.

### File names

The path query was `nonexistent_hay_zzzzz`. Hay checked each path and `fd` checked the file name.

| Tree | Mac Hay | Mac `fd` | idli Hay | idli `fd` |
|---|---:|---:|---:|---:|
| Zig, 256 files | 2.48 | 6.21 | 0.604 | 4.05 |
| Zig, 2,048 files | 3.16 | 6.41 | 0.763 | 3.93 |
| Zig, 16,384 files | 6.00 | 11.43 | 2.08 | 7.80 |
| OpenSSL | 4.02 | 7.73 | 2.33 | 6.17 |
| Kernel | 29.62 | 42.90 | 6.01 | 13.23 |

### File contents

The literal was `nonexistent_hay_zzzzz`. The regex was `\bNONEXISTENT_HAY_[0-9]{3}ZZZZZ\b`. The size tests use the same literal and byte limit in both tools. A limit of one byte excludes almost every file.

| Tree | Query or limit | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---|---:|---:|---:|---:|
| Zig, 256 files | Literal | 6.73 | 10.79 | 6.89 | 8.75 |
| Zig, 256 files | Regex | 6.76 | 11.09 | 7.40 | 8.95 |
| Zig, 256 files | 1 byte | 2.52 | 5.88 | 1.81 | 3.33 |
| Zig, 256 files | 8,192 bytes | 2.53 | 5.85 | 1.72 | 3.37 |
| Zig, 2,048 files | Literal | 10.82 | 17.57 | 6.59 | 10.92 |
| Zig, 2,048 files | Regex | 10.69 | 17.74 | 6.98 | 10.81 |
| Zig, 2,048 files | 1 byte | 3.29 | 8.41 | 2.16 | 4.00 |
| Zig, 2,048 files | 8,192 bytes | 3.24 | 8.43 | 1.91 | 4.90 |
| Zig, 16,384 files | Literal | 53.36 | 77.39 | 12.54 | 20.27 |
| Zig, 16,384 files | Regex | 52.99 | 76.39 | 12.14 | 20.10 |
| Zig, 16,384 files | 1 byte | 13.33 | 32.52 | 4.76 | 14.81 |
| Zig, 16,384 files | 8,192 bytes | 13.28 | 32.70 | 4.82 | 15.07 |
| OpenSSL | Literal | 19.10 | 27.18 | 5.25 | 8.21 |
| OpenSSL | Regex | 18.92 | 27.87 | 5.36 | 8.10 |
| OpenSSL | 1 byte | 4.09 | 8.54 | 2.40 | 4.79 |
| OpenSSL | 8,192 bytes | 15.17 | 24.23 | 4.04 | 7.59 |
| Kernel | Literal | 326.87 | 395.19 | 51.20 | 57.65 |
| Kernel | Regex | 334.11 | 396.43 | 52.67 | 57.79 |
| Kernel | 1 byte | 32.58 | 69.55 | 13.25 | 16.64 |
| Kernel | 8,192 bytes | 234.32 | 307.78 | 36.82 | 38.23 |

### Fuzzy file contents

Hay also ran a fuzzy search for `candidate~^~^~^~^~^~^` across file contents. This includes walking directories and reading files. The `fzf` test above starts from an existing list of paths.

| Tree | Mac Hay | idli Hay |
|---|---:|---:|
| Zig, 256 files | 6.56 | 6.25 |
| Zig, 2,048 files | 10.67 | 6.01 |
| Zig, 16,384 files | 52.78 | 10.87 |
| OpenSSL | 18.78 | 4.93 |
| Kernel | 350.56 | 51.68 |

## Hay editor sessions

A session keeps one process open across queries. These tests ran `hay -HI --in DIR -sj -m MIB` with literal grep requests. Times include pipe traffic and JSON decoding. The first request includes startup and discovery.

### Cache budget

Each row shows the median of five sessions. The first three requests used different absent literals. The fourth repeated the third. The limit was 32 results. Peak memory is the maximum resident set size in MiB for the process, which includes more than the cache.

| Host | Tree | Cache MiB | First | Second | Third | Repeat | Peak MiB |
|---|---|---:|---:|---:|---:|---:|---:|
| Mac | Zig, 256 files | 0 | 5.34 | 2.58 | 2.56 | 2.51 | 26.8 |
| Mac | Zig, 256 files | 64 | 9.20 | 2.16 | 2.08 | 1.76 | 78.5 |
| Mac | Zig, 256 files | 256 | 19.46 | 1.19 | 1.10 | 0.016 | 206.9 |
| Mac | Zig, 16,384 files | 0 | 66.65 | 60.56 | 60.59 | 60.54 | 16.1 |
| Mac | Zig, 16,384 files | 64 | 69.06 | 44.73 | 44.39 | 44.08 | 69.8 |
| Mac | Zig, 16,384 files | 256 | 78.40 | 1.23 | 1.12 | 0.017 | 204.8 |
| Mac | Kernel | 0 | 397.80 | 364.25 | 363.49 | 365.05 | 41.8 |
| Mac | Kernel | 256 | 403.00 | 297.09 | 296.68 | 295.88 | 244.8 |
| idli | Zig, 256 files | 0 | 8.86 | 5.64 | 5.59 | 5.58 | 20.4 |
| idli | Zig, 256 files | 64 | 20.19 | 5.49 | 5.62 | 4.76 | 73.3 |
| idli | Zig, 256 files | 256 | 45.78 | 2.84 | 2.66 | 0.031 | 201.7 |
| idli | Zig, 16,384 files | 0 | 15.71 | 10.79 | 10.86 | 11.06 | 17.4 |
| idli | Zig, 16,384 files | 64 | 32.15 | 8.17 | 8.27 | 7.87 | 70.7 |
| idli | Zig, 16,384 files | 256 | 65.63 | 2.87 | 2.64 | 0.036 | 202.4 |
| idli | Kernel | 0 | 60.95 | 53.14 | 53.27 | 53.13 | 26.9 |
| idli | Kernel | 256 | 134.06 | 44.88 | 46.40 | 42.93 | 221.9 |

On idli, Linux inotify counted 256 opens on the first request for 256 files at each budget. With 0, 64 and 256 MiB, each later request opened 256, 186 and 0 files respectively. Hay rereads uncached files so edits can appear on the next query.

### Typing and refreshing

These are medians of three sessions with a limit of 64 results. The first two rows time the same request from launch to its first nonempty reply and to its final reply. Later rows time each request separately. A refresh checks the file list and cached contents. The input files stayed unchanged.

**Kernel search**

| Request | Query | Mac 256 MiB | Mac 0 MiB | idli 256 MiB | idli 0 MiB |
|---|---|---:|---:|---:|---:|
| First visible reply | `PM_RESUME` | 47.39 | 392.31 | 34.69 | 61.94 |
| First complete reply | `PM_RESUME` | 403.39 | 392.31 | 136.08 | 61.94 |
| Shorten | `PM` | 1.29 | 0.260 | 2.96 | 1.22 |
| Type | `PM_` | 0.300 | 4.46 | 0.781 | 1.83 |
| Extend | `PM_RESUM` | 297.49 | 361.05 | 44.06 | 53.16 |
| Complete | `PM_RESUME` | 295.93 | 359.77 | 45.56 | 53.86 |
| Backspace | `PM_RESUM` | 295.58 | 360.60 | 44.92 | 54.07 |
| Complete again | `PM_RESUME` | 296.11 | 361.58 | 44.94 | 54.71 |
| Refresh | `PM_RESUME` | 365.78 | 390.95 | 79.59 | 58.65 |
| Repeat | `PM_RESUME` | 297.37 | 360.42 | 45.05 | 53.74 |

With the default 256 MiB budget, Hay can fill the page from cached matches for `PM` and `PM_`. The full `PM_RESUME` query returns only 39 lines, so Hay also searches uncached files.

**OpenSSL search with a 256 MiB cache**

| Request | Query | Mac | idli |
|---|---|---:|---:|
| First visible reply | `TODO` | 12.30 | 14.15 |
| First complete reply | `TODO` | 26.36 | 21.99 |
| Shorten | `TO` | 0.486 | 1.15 |
| Type | `TOD` | 0.214 | 0.359 |
| Repeat | `TOD` | 0.040 | 0.076 |
| Complete | `TODO` | 0.035 | 0.066 |
| Backspace | `TOD` | 0.034 | 0.058 |
| Complete again | `TODO` | 0.030 | 0.060 |
| Refresh | `TODO` | 3.88 | 2.27 |
| Repeat | `TODO` | 0.033 | 0.067 |

## CPU time

CPU time adds the time spent by all threads in a process. It can exceed elapsed time when several cores work in parallel. On the Mac, Hay used 13.17 ms of CPU for the single log with default settings and `rg` used 25.19 ms. On the subtitle search for `Sherlock Holmes`, Hay finished sooner but used more CPU time (21.65 ms against 12.06 ms).

<details>
<summary>Median CPU milliseconds for all 67 warm command-line tests</summary>

| Search | Tool | Hay (Mac) | Tool (Mac) | Hay (idli) | Tool (idli) |
|---|---|---:|---:|---:|---:|
| Log, one file, one thread | `rg` | 7.68 | 24.64 | 12.39 | 38.75 |
| Log, one file, defaults | `rg` | 13.17 | 25.19 | 25.20 | 41.30 |
| Log, 72 files, defaults | `rg` | 14.22 | 50.34 | 30.42 | 79.20 |
| Kernel, literal `PM_RESUME` | `rg` | 1884.04 | 3818.43 | 396.59 | 622.83 |
| Kernel, `[A-Z]+_RESUME` | `rg` | 1875.85 | 3828.50 | 406.64 | 607.02 |
| Kernel, `\bPM_RESUME\b` | `rg` | 1881.11 | 3827.56 | 394.12 | 609.02 |
| Kernel, four alternatives | `rg` | 1903.97 | 3926.77 | 452.54 | 729.12 |
| Kernel, five groups of five word characters | `rg` | 3946.85 | 4541.33 | 928.88 | 2256.09 |
| OpenSSL, `FIXME\|TODO` | `rg` | 90.76 | 207.63 | 29.05 | 42.88 |
| OpenSSL, `char\|int\|long\|size_t\|void` | `rg` | 100.44 | 231.91 | 57.91 | 97.89 |
| OpenSSL, `ssl-?3(\.[0-9]+)?` | `rg` | 93.11 | 210.88 | 37.98 | 40.48 |
| Subtitles, literal `Sherlock Holmes` | `rg` | 21.65 | 12.06 | 34.80 | 15.08 |
| Subtitles, `Sherlock Holmes` ignoring case | `rg` | 23.23 | 19.95 | 37.74 | 22.59 |
| Subtitles, five names | `rg` | 25.53 | 19.38 | 42.07 | 21.83 |
| Subtitles, `\w+\s+Holmes\s+\w+` | `rg` | 21.52 | 11.58 | 35.95 | 15.42 |
| Subtitles, seven groups of five word characters | `rg` | 66.53 | 157.80 | 147.91 | 182.41 |
| JSON, `abc[a-z0-9]+` | `rg` | 18.87 | 13.55 | 52.59 | 22.38 |
| enwik8, literal `rol` | `rg` | 18.12 | 12.49 | 34.29 | 17.52 |
| enwik8, `cycles\|semigroups` | `rg` | 19.50 | 14.43 | 36.31 | 18.33 |
| enwik8, `[A-Z][a-z]{11}ny` | `rg` | 40.56 | 10.21 | 65.53 | 16.08 |
| enwik8, year/month or month/year | `rg` | 75.53 | 20.96 | 123.16 | 30.48 |
| enwik8 by name, literal `cycles` | `rg` | 23.42 | 10.83 | 41.49 | 13.69 |
| 10,169-byte Zig file by name, literal `int` | `rg` | 0.885 | 1.80 | 0.432 | 1.54 |
| Literal path, `main` | `rg` | 14.65 | 12.21 | 31.30 | 19.84 |
| Literal path, `main` ignoring case | `rg` | 19.48 | 26.60 | 50.00 | 41.10 |
| Literal path, `module-987654` | `rg` | 12.37 | 7.73 | 24.59 | 11.82 |
| Photos, all files | `fd` | 46.58 | 106.96 | 10.89 | 33.16 |
| Photos, `\.jpg$` | `fd` | 46.65 | 109.61 | 11.18 | 37.25 |
| Photos, `[0-9]\.jpg$` | `fd` | 46.72 | 106.42 | 11.55 | 36.05 |
| Kernel, all files | `fd` | 168.02 | 390.94 | 57.32 | 98.45 |
| Kernel, `\.h$` | `fd` | 160.31 | 386.23 | 57.71 | 102.93 |
| 20,000 paths, `main` | `fzf` | 1.67 | 9.41 | 3.31 | 21.31 |
| 1,000,000 paths, `main` | `fzf` | 53.44 | 409.26 | 108.62 | 751.93 |
| 1,000,000 paths, `cmpnt9zig` | `fzf` | 33.81 | 128.62 | 59.62 | 374.79 |
| 1,000,000 paths, `srcmain` | `fzf` | 88.47 | 640.10 | 183.40 | 1382.84 |
| 1,000,000 paths, `main zig` | `fzf` | 36.41 | 295.55 | 68.47 | 758.99 |
| 1,000,000 paths, `987654` | `fzf` | 28.21 | 66.40 | 45.85 | 167.43 |
| Zig, 256 files, path miss | `fd` | 0.944 | 2.86 | 0.467 | 4.68 |
| Zig, 256 files, literal miss | `rg` | 21.42 | 31.25 | 35.55 | 47.84 |
| Zig, 256 files, regex miss | `rg` | 22.35 | 32.16 | 37.83 | 48.74 |
| Zig, 256 files, miss with a limit of 1 byte | `rg` | 0.957 | 2.69 | 3.01 | 3.16 |
| Zig, 256 files, miss with a limit of 8,192 bytes | `rg` | 0.956 | 2.44 | 3.00 | 3.94 |
| Zig, 256 files, fuzzy miss | - | 22.20 | - | 34.39 | - |
| Zig, 2,048 files, path miss | `fd` | 1.38 | 3.73 | 0.661 | 5.30 |
| Zig, 2,048 files, literal miss | `rg` | 41.00 | 103.94 | 35.43 | 55.27 |
| Zig, 2,048 files, regex miss | `rg` | 41.29 | 96.52 | 37.41 | 56.71 |
| Zig, 2,048 files, miss with a limit of 1 byte | `rg` | 1.69 | 5.15 | 4.89 | 4.74 |
| Zig, 2,048 files, miss with a limit of 8,192 bytes | `rg` | 1.66 | 5.17 | 4.54 | 4.98 |
| Zig, 2,048 files, fuzzy miss | - | 41.43 | - | 34.59 | - |
| Zig, 16,384 files, path miss | `fd` | 4.24 | 8.91 | 1.99 | 11.65 |
| Zig, 16,384 files, literal miss | `rg` | 292.68 | 680.55 | 76.19 | 112.94 |
| Zig, 16,384 files, regex miss | `rg` | 289.06 | 686.80 | 77.73 | 112.95 |
| Zig, 16,384 files, miss with a limit of 1 byte | `rg` | 10.49 | 28.53 | 18.50 | 14.99 |
| Zig, 16,384 files, miss with a limit of 8,192 bytes | `rg` | 10.75 | 28.73 | 18.52 | 15.15 |
| Zig, 16,384 files, fuzzy miss | - | 288.17 | - | 72.19 | - |
| OpenSSL, path miss | `fd` | 8.36 | 13.83 | 5.62 | 11.00 |
| OpenSSL, literal miss | `rg` | 90.09 | 209.03 | 27.20 | 37.98 |
| OpenSSL, regex miss | `rg` | 89.83 | 192.38 | 27.68 | 38.01 |
| OpenSSL, miss with a limit of 1 byte | `rg` | 8.20 | 29.03 | 8.46 | 10.04 |
| OpenSSL, miss with a limit of 8,192 bytes | `rg` | 68.56 | 168.47 | 19.88 | 28.01 |
| OpenSSL, fuzzy miss | - | 89.47 | - | 25.78 | - |
| Kernel, path miss | `fd` | 153.15 | 375.71 | 45.42 | 84.87 |
| Kernel, literal miss | `rg` | 1930.07 | 3991.00 | 384.06 | 606.02 |
| Kernel, regex miss | `rg` | 1973.92 | 4001.84 | 394.29 | 608.81 |
| Kernel, miss with a limit of 1 byte | `rg` | 167.49 | 640.87 | 92.49 | 136.06 |
| Kernel, miss with a limit of 8,192 bytes | `rg` | 1366.14 | 2993.68 | 275.06 | 388.15 |
| Kernel, fuzzy miss | - | 2045.08 | - | 389.65 | - |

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
