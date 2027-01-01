# Hay benchmarks

Hay had the lowest median elapsed time in all 62 paired tests on the Mac and in 61 of 62 on idli, the Linux machine. The exception was the search of long JSON lines on idli, where the medians were 46.27 ms for `rg` and 46.39 ms for Hay. The size of the difference depended on the search. On idli, Hay searched a 50 MB log in 5.31 ms and `rg` took 41.50 ms. For a literal search across the kernel tree, the same tools took 53.61 ms and 59.42 ms. In a [separate trial](#large-files-in-folders), `rg` was faster on idli for a rare literal across twelve large files.

These measurements use Hay 0.16.1, compiled with Zig 0.17.1 and `zig build --release` on each machine. In 61 more runs of each version, its medians were within 3% of those for 0.16.0 on the three searches in the [README](README.md#performance). Times are **median elapsed milliseconds** unless stated otherwise. Lower is faster. Compare tools on the same machine.

| Machine | CPU | System | `rg` | `fd` | `fzf` |
|---|---|---|---:|---:|---:|
| Mac | Apple M6, 12 cores | macOS 27.3, arm64, APFS | 16.0.0 | 10.5.2 | 0.77.0 |
| idli | Intel Core 5 210H, 12 logical CPUs | Linux, x86_64, Btrfs | 16.0.0 | 10.5.2 | 0.75.0 |

Each of the 67 command-line tests started a fresh process with warm filesystem caches. After an output check and a warmup, each command ran nine times. The tools took turns running first. We timed each command from launch through delivery of all output to a pipe. Five tests measured Hay alone. Small differences can be noise.

Separate trials measured [large files in folders](#large-files-in-folders), [time to the first match](#time-to-the-first-kernel-match), [directory walks after mounting a volume](#first-walk-on-a-fresh-volume), [changes across releases](#short-pipes-and-fuzzy-file-searches), [editor sessions](#hay-editor-sessions) and [repeated searches in memory](#repeated-searches-in-memory).

## Text search with ripgrep

### Logs

The [Blood regex workload](https://github.com/anomalyco/blood-benchmarks/blob/510e46f8465c8fdc10e6c19ef990510a5fadd637/results/v0.0.17/cli-suite.json#L3628-L3684) searches 500,000 log lines for services 00 through 15 with a latency of 800 to 999 milliseconds. The pattern is `svc-(0[0-9]|1[0-5]).*ms=[89][0-9]{2}`.

| 50 MB input | Lines | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| One file, one thread | 28,166 | 9.21 | 27.58 | 12.29 | 39.05 |
| One file, defaults | 28,166 | 5.34 | 27.64 | 5.31 | 41.50 |
| 72 files, defaults | 28,166 | 5.69 | 11.42 | 7.03 | 13.25 |

The single log was a regular file redirected to stdin. Both tools used their default parallelism except in the first row. The directory test split the same lines across 72 files and printed the file, line and column with each match.

### Linux kernel and OpenSSL

These searches cover 79,290 Linux source files (953 MB) and 4,619 OpenSSL 3.1.2 files (45 MB). The counts are matching lines. The last kernel regex has no fixed text that can rule out a file.

| Tree and query | Lines | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| Kernel, literal `PM_RESUME` | 39 | 381.84 | 479.31 | 53.61 | 59.42 |
| Kernel, `[A-Z]+_RESUME` | 2,132 | 379.04 | 477.74 | 56.72 | 61.52 |
| Kernel, `\bPM_RESUME\b` | 9 | 387.33 | 477.84 | 54.06 | 59.73 |
| Kernel, four alternatives | 92 | 400.55 | 483.43 | 62.44 | 69.91 |
| Kernel, five groups of five word characters | 719 | 462.16 | 516.79 | 69.60 | 207.78 |
| OpenSSL, `FIXME\|TODO` | 73 | 21.66 | 29.85 | 5.77 | 8.83 |
| OpenSSL, `char\|int\|long\|size_t\|void` | 101,445 | 25.24 | 32.91 | 13.18 | 16.89 |
| OpenSSL, `ssl-?3(\.[0-9]+)?` | 660 | 21.86 | 30.83 | 5.66 | 9.25 |

The four alternatives were `ERR_SYS|PME_TURN_OFF|LINK_REQ_RST|CFG_BME_EVT`. The five-group regex was `\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}`.

### Time to the first kernel match

Since 0.15.1, Hay sends the first batch of directory matches to the caller while it continues searching. For `PM_RESUME`, the wait for the first line was 423.53 ms in 0.15.0 and is now 13.00 ms on the Mac. On idli it fell from 52.26 ms to 4.31 ms. The time to finish changed little.

| Machine | Command | First line | All 39 lines and exit | CPU ms |
|---|---|---:|---:|---:|
| Mac | Hay 0.15.0 | 423.53 | 423.93 | 2503.51 |
| Mac | Hay | 13.00 | 420.43 | 2488.86 |
| Mac | `rg` | 49.29 | 489.45 | 4921.84 |
| idli | Hay 0.15.0 | 52.26 | 52.67 | 395.12 |
| idli | Hay | 4.31 | 53.24 | 397.02 |
| idli | `rg` | 6.49 | 58.76 | 612.37 |
| idli | Hay `--threads 12` | 4.56 | 47.02 | 495.90 |

For this separate test, we ran the [kernel commands](#commands-and-checks) in random order for one warmup and nine timed rounds with warm filesystem caches. We timed from launch until the reader received a complete line through a pipe and again until the process exited. We checked all 39 lines after sorting each run. File order can vary between runs.

When we ran this test, Hay used up to eight workers by default on Linux. Raising the limit to twelve on idli cut elapsed time by 12% and raised CPU time by 25%.

### Large files

The subtitle sample contains 4,640,140 lines in 134 MB. The long JSON lines occupy 103 MB and enwik8 occupies 100 MB. The first ten rows use redirected stdin. The last two select a file by name and print locations.

| Input and query | Lines | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| Subtitles, literal `Sherlock Holmes` | 20 | 4.07 | 12.55 | 5.20 | 14.82 |
| Subtitles, `Sherlock Holmes` ignoring case | 20 | 4.26 | 20.13 | 5.55 | 22.30 |
| Subtitles, five names | 20 | 4.48 | 20.10 | 5.69 | 22.72 |
| Subtitles, `\w+\s+Holmes\s+\w+` | 29 | 4.10 | 12.52 | 5.03 | 15.18 |
| Subtitles, seven groups of five word characters | 0 | 5.22 | 158.64 | 7.14 | 183.08 |
| JSON, `abc[a-z0-9]+` | 840 | 20.90 | 25.54 | 46.39 | 46.27 |
| enwik8, literal `rol` | 13,543 | 6.97 | 15.25 | 7.09 | 18.36 |
| enwik8, `cycles\|semigroups` | 347 | 4.61 | 16.83 | 5.38 | 18.64 |
| enwik8, `[A-Z][a-z]{11}ny` | 5 | 6.66 | 12.16 | 7.99 | 15.55 |
| enwik8, year/month or month/year | 1,020 | 9.96 | 23.04 | 14.48 | 28.86 |
| enwik8 by name, literal `cycles` | 346 | 7.10 | 13.69 | 7.69 | 13.78 |
| 10,169-byte Zig file by name, literal `int` | 15 | 2.37 | 3.35 | 0.584 | 1.81 |

These regexes select the five names, the seven groups of word characters and the two date formats, respectively.

```text
Sherlock Holmes|John Watson|Irene Adler|Inspector Lestrade|Professor Moriarty
\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}
(19|20)[0-9]{2}/(0[1-9]|1[012])|(0[1-9]|1[012])/(19|20)[0-9]{2}
```

### Large files in folders

Since 0.16.0, Hay splits files of at least 16 MiB across threads when you search a folder. When we ran this test, folder searches needed `-S` to read files larger than 1 MiB. Earlier versions read each file whole on one thread. For a regex in one 604 MB file, the time fell from 144.87 ms in 0.15.1 to 57.68 ms on the Mac and from 304.19 ms to 67.99 ms on idli. Peak memory fell from more than 580 MiB to about 12 MiB or less.

| Machine | Files and search | Lines | 0.15.1 ms | Hay ms | `rg` ms | 0.15.1 MiB | Hay MiB | `rg` MiB |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| Mac | One 50 MB file, literal | 1 | 8.66 | 3.59 | 9.69 | 50.4 | 9.8 | 6.4 |
| Mac | One 50 MB file, log regex | 28,166 | 13.76 | 6.38 | 40.18 | 55.9 | 10.8 | 12.0 |
| Mac | Twelve 50 MB files, literal | 12 | 34.27 | 16.53 | 16.61 | 292.4 | 13.6 | 6.4 |
| Mac | Twelve 50 MB files, log regex | 337,992 | 47.57 | 56.31 | 70.30 | 329.6 | 14.7 | 77.0 |
| Mac | One 604 MB file, literal | 12 | 91.73 | 18.15 | 62.42 | 578.5 | 9.9 | 6.4 |
| Mac | One 604 MB file, log regex | 337,992 | 144.87 | 57.68 | 408.33 | 584.8 | 11.1 | 49.7 |
| idli | One 50 MB file, literal | 1 | 22.84 | 4.83 | 10.33 | 49.5 | 10.5 | 7.1 |
| idli | One 50 MB file, log regex | 28,166 | 30.01 | 8.14 | 59.05 | 53.2 | 11.9 | 10.5 |
| idli | Twelve 50 MB files, literal | 12 | 75.34 | 30.53 | 19.91 | 389.2 | 10.7 | 7.1 |
| idli | Twelve 50 MB files, log regex | 337,992 | 102.71 | 76.62 | 111.90 | 417.4 | 12.3 | 48.4 |
| idli | One 604 MB file, literal | 12 | 243.38 | 21.77 | 81.90 | 577.7 | 10.6 | 7.2 |
| idli | One 604 MB file, log regex | 337,992 | 304.19 | 67.99 | 639.55 | 582.0 | 12.0 | 48.2 |

Splitting does not help every search. On the Mac, the regex across twelve files took longer than in 0.15.1. In 40 more runs of each version, the median rose from 44.0 ms to 55.1 ms with output to a pipe and fell from 41.1 ms to 38.5 ms with output to `/dev/null`. For the literal across twelve files, `rg` took about two thirds as long as Hay on idli and about the same time on the Mac. Hay splits one file at a time, while `rg` searches several files at once.

CPU time was at most about twice that of 0.15.1. The largest rise was from 12 ms to 23 ms, for the regex in one 50 MB file on the Mac. For the literal across twelve files it fell, from 173 ms to 108 ms on the Mac and from 482 ms to 224 ms on idli.

The 50 MB file and the regex come from the [log test](#logs). The twelve files are copies of it, and the 604 MB file holds the same twelve copies joined together. We used the method described at the top of this report and built 0.15.1 from the source of its release. After sorting, all three commands gave identical output. Peak memory is the median maximum resident set size of three separate runs.

```sh
hay -S 1000000000 -g folder req=0499999
rg --no-config --no-heading --column -Hn -F req=0499999 folder
```

### Literal matches in a list of paths

These searches use the same million paths as the fuzzy tests. They match contiguous text and preserve input order.

| Query | Paths | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| `main` | 125,000 | 7.52 | 15.13 | 7.78 | 20.48 |
| `main` ignoring case | 375,000 | 13.57 | 32.27 | 15.66 | 42.64 |
| `module-987654` | 1 | 4.46 | 9.87 | 4.05 | 12.12 |

## Finding files with fd

The photo tree contains 32,768 empty files in 512 leaf directories. The kernel tests use the same source tree as the text searches. Both commands included hidden files, disabled ignore rules and listed regular files only.

| Tree and filter | Paths | Mac Hay | Mac `fd` | idli Hay | idli `fd` |
|---|---:|---:|---:|---:|---:|
| Photos, all files | 32,768 | 10.45 | 16.36 | 3.16 | 8.24 |
| Photos, `\.jpg$` | 16,384 | 10.25 | 16.32 | 4.82 | 9.16 |
| Photos, `[0-9]\.jpg$` | 8,192 | 10.28 | 16.37 | 5.51 | 8.94 |
| Kernel, all files | 79,290 | 35.09 | 43.91 | 10.55 | 14.46 |
| Kernel, `\.h$` | 23,532 | 33.34 | 43.85 | 10.99 | 15.29 |

### First walk on a fresh volume

On the Mac, each tool got a separate read-only APFS mount for each of seven trials. The tools took turns going first. Each walk found the same 8,192 names matching `[0-9]\.jpg$`. The clock excluded mounting and detaching the image.

| Mac walk | Hay | `fd` |
|---|---:|---:|
| First | 65.26 | 142.38 |
| Second | 9.96 | 16.16 |
| Third | 9.75 | 15.73 |

This tests the first directory walk after a mount. The backing image may have been cached. No system caches were flushed. The idli tests used warm caches only.

## Fuzzy filtering with fzf

Each command read the same list of paths from stdin and ranked the matches. All six queries returned identical sets of paths. The rankings can differ. These timings include printing the results and exclude interactive picker rendering.

| Input and query | Matches | Mac Hay | Mac `fzf` | idli Hay | idli `fzf` |
|---|---:|---:|---:|---:|---:|
| 20,000 paths, `main` | 7,500 | 2.97 | 8.11 | 2.83 | 9.63 |
| 1,000,000 paths, `main` | 375,000 | 18.57 | 292.69 | 29.26 | 309.59 |
| 1,000,000 paths, `cmpnt9zig` | 18,518 | 8.22 | 49.25 | 10.30 | 115.12 |
| 1,000,000 paths, `srcmain` | 375,000 | 20.91 | 313.37 | 40.61 | 349.03 |
| 1,000,000 paths, `main zig` | 125,000 | 10.97 | 128.44 | 15.56 | 191.85 |
| 1,000,000 paths, `987654` | 57 | 6.59 | 31.46 | 7.51 | 88.95 |

The generated list contains 1,000,000 paths (81 MB). The smaller input contains its first 20,000 paths. On the full list, fuzzy `main` and case-insensitive literal `main` both matched 375,000 paths. The case-sensitive literal matched 125,000.

## Searches with no matches

Splitting the same text across 16,384 files instead of 256 raised the time for a literal miss in Hay from 7.41 ms to 65.16 ms on the Mac and from 7.14 ms to 12.65 ms on idli. The first three inputs contain the same 166,540,010 bytes of Zig 0.17.1 library text split at line boundaries. The last two inputs are the source trees above. Every command returned zero matches.

### File names

The path query was `nonexistent_hay_zzzzz`. Hay checked each path and `fd` checked the file name.

| Tree | Mac Hay | Mac `fd` | idli Hay | idli `fd` |
|---|---:|---:|---:|---:|
| Zig, 256 files | 2.50 | 6.26 | 0.653 | 4.11 |
| Zig, 2,048 files | 2.89 | 6.05 | 0.785 | 4.20 |
| Zig, 16,384 files | 6.05 | 11.39 | 2.22 | 8.20 |
| OpenSSL | 4.02 | 8.45 | 2.46 | 6.02 |
| Kernel | 32.75 | 45.27 | 6.10 | 12.70 |

### File contents

The literal was `nonexistent_hay_zzzzz`. The regex was `\bNONEXISTENT_HAY_[0-9]{3}ZZZZZ\b`. The size tests use the same literal and byte limit in both tools. A limit of one byte excludes almost every file.

| Tree | Query or limit | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---|---:|---:|---:|---:|
| Zig, 256 files | Literal | 7.41 | 11.55 | 7.14 | 8.70 |
| Zig, 256 files | Regex | 7.41 | 11.60 | 6.64 | 8.66 |
| Zig, 256 files | 1 byte | 2.52 | 6.09 | 1.80 | 3.11 |
| Zig, 256 files | 8,192 bytes | 2.57 | 5.84 | 1.78 | 3.31 |
| Zig, 2,048 files | Literal | 12.44 | 18.84 | 6.69 | 10.46 |
| Zig, 2,048 files | Regex | 12.52 | 19.65 | 6.99 | 10.86 |
| Zig, 2,048 files | 1 byte | 3.29 | 8.42 | 2.26 | 5.03 |
| Zig, 2,048 files | 8,192 bytes | 3.28 | 7.25 | 2.04 | 4.43 |
| Zig, 16,384 files | Literal | 65.16 | 89.14 | 12.65 | 19.91 |
| Zig, 16,384 files | Regex | 65.55 | 89.65 | 12.69 | 19.93 |
| Zig, 16,384 files | 1 byte | 13.54 | 26.24 | 4.77 | 15.01 |
| Zig, 16,384 files | 8,192 bytes | 14.28 | 25.89 | 4.98 | 15.93 |
| OpenSSL | Literal | 23.74 | 31.52 | 5.31 | 8.17 |
| OpenSSL | Regex | 23.89 | 32.92 | 5.51 | 9.28 |
| OpenSSL | 1 byte | 4.50 | 8.76 | 2.39 | 4.85 |
| OpenSSL | 8,192 bytes | 19.13 | 28.09 | 4.03 | 7.88 |
| Kernel | Literal | 411.50 | 484.96 | 52.15 | 58.11 |
| Kernel | Regex | 413.29 | 484.71 | 52.87 | 58.48 |
| Kernel | 1 byte | 37.97 | 61.73 | 13.30 | 16.95 |
| Kernel | 8,192 bytes | 288.13 | 362.72 | 37.14 | 38.51 |

### Fuzzy file contents

Hay also ran a fuzzy search for `candidate~^~^~^~^~^~^` across file contents. This includes walking directories and reading files. The `fzf` test above starts from an existing list of paths.

| Tree | Mac Hay | idli Hay |
|---|---:|---:|
| Zig, 256 files | 7.50 | 6.22 |
| Zig, 2,048 files | 12.43 | 6.24 |
| Zig, 16,384 files | 65.08 | 11.04 |
| OpenSSL | 23.37 | 5.07 |
| Kernel | 415.85 | 52.17 |

## Short pipes and fuzzy file searches

On idli, Hay 0.15.1 nearly halved the time for a 1 MiB regex pipe compared with 0.15.0, but took 18% longer for the 4 MiB digit search. On the Mac, the two pipe timings changed by about 3% or less. Both machines spent less time on the fuzzy search that found no matches in the 50 MB log. Hay 0.16.1 was within about 3% of 0.15.1, except for the 1 MiB pipe on idli, where it took 6% less time.

| Machine | Search | 0.14.0 | 0.15.0 | 0.15.1 | Hay |
|---|---|---:|---:|---:|---:|
| Mac | 1 MiB pipe, log regex | 2.705 | 2.686 | 2.727 | 2.718 |
| Mac | 4 MiB pipe, digit regex | 4.868 | 4.429 | 4.563 | 4.585 |
| Mac | 50 MB file, fuzzy `NEEDLE_A` (502 matches) | 10.182 | 7.601 | 7.541 | 7.529 |
| Mac | 50 MB file, fuzzy `NEEDLE_B` (no matches) | 7.228 | 7.496 | 7.316 | 7.215 |
| idli | 1 MiB pipe, log regex | 1.050 | 2.175 | 1.148 | 1.082 |
| idli | 4 MiB pipe, digit regex | 5.380 | 4.461 | 5.280 | 5.281 |
| idli | 50 MB file, fuzzy `NEEDLE_A` (502 matches) | 17.243 | 12.222 | 12.337 | 12.364 |
| idli | 50 MB file, fuzzy `NEEDLE_B` (no matches) | 11.102 | 13.028 | 10.689 | 11.015 |

Since 0.15.1, Hay processes 2 MiB of piped input before starting regex workers. This avoids starting threads for short streams but leaves less work to share on longer streams.

For a one-time fuzzy search, Hay also checks whether the file contains a match before building the index. The search for `NEEDLE_B` skips indexing the file entirely.

These are medians of 61 warm runs per build. We rotated the order of the builds and checked their output and exit status. We built the three releases from their tags with the same Zig version and build options.

We piped the first 1 MiB or 4 MiB of `log.txt` through `cat` and included its time. The 1 MiB test used the [log regex](#logs) and the 4 MiB test used `[a-z]+=[0-9]{7}`. The fuzzy searches used `hay -z -g log.txt -S 50347177 NEEDLE_A` and the same command with `NEEDLE_B`.

## Hay editor sessions

A session keeps one process open across queries. These tests ran `hay -HI -g DIR -sj -m MIB` with literal grep requests. Times include pipe traffic and JSON decoding. The first request includes startup and discovery.

### Cache budget

Each row shows the median of five sessions. The first three requests used different absent literals. The fourth repeated the third. The limit was 32 results. Peak memory is the maximum resident set size in MiB for the process, which includes more than the cache.

| Host | Tree | Cache MiB | First | Second | Third | Repeat | Peak MiB |
|---|---|---:|---:|---:|---:|---:|---:|
| Mac | Zig, 256 files | 0 | 5.63 | 2.90 | 2.82 | 2.79 | 25.0 |
| Mac | Zig, 256 files | 64 | 9.97 | 2.09 | 1.98 | 1.57 | 81.0 |
| Mac | Zig, 256 files | 256 | 19.01 | 3.00 | 1.14 | 0.165 | 216.4 |
| Mac | Zig, 16,384 files | 0 | 79.42 | 72.97 | 73.35 | 73.02 | 16.4 |
| Mac | Zig, 16,384 files | 64 | 83.97 | 6.48 | 5.83 | 5.85 | 69.6 |
| Mac | Zig, 16,384 files | 256 | 87.74 | 3.98 | 3.38 | 0.164 | 229.4 |
| Mac | Kernel | 0 | 477.43 | 442.08 | 445.37 | 440.86 | 42.3 |
| Mac | Kernel | 256 | 486.78 | 34.03 | 32.27 | 32.44 | 262.4 |
| idli | Zig, 256 files | 0 | 9.65 | 5.59 | 5.49 | 5.66 | 20.3 |
| idli | Zig, 256 files | 64 | 24.25 | 5.33 | 5.18 | 4.23 | 74.1 |
| idli | Zig, 256 files | 256 | 46.72 | 3.43 | 3.32 | 0.423 | 201.6 |
| idli | Zig, 16,384 files | 0 | 16.27 | 10.87 | 10.99 | 11.27 | 17.3 |
| idli | Zig, 16,384 files | 64 | 51.32 | 3.76 | 3.79 | 2.71 | 67.8 |
| idli | Zig, 16,384 files | 256 | 66.35 | 3.34 | 3.12 | 0.477 | 202.3 |
| idli | Kernel | 0 | 61.32 | 53.54 | 54.39 | 53.49 | 27.2 |
| idli | Kernel | 256 | 221.73 | 13.48 | 13.12 | 10.44 | 211.7 |

Since 0.16.1, Hay keeps a summary of each uncached file in memory and opens only the files that may contain a match. Summaries share the cache budget, so a session with a budget of 0 MiB has none. Each later request still checks the size and timestamps of an unchanged file before skipping it, so edits appear on the next query. On idli, Linux inotify counted 256 opens on the first request for 256 files at each budget. With 0, 64 and 256 MiB, each later request opened 256, 115 and 0 files respectively.

The summaries help most when the cache cannot hold the whole tree. We alternated nine kernel sessions of 0.16.0 and 0.16.1 with a budget of 256 MiB. The second request fell from 359.72 ms to 35.28 ms on the Mac and from 47.62 ms to 13.80 ms on idli. Building the summaries can slow the first request. It rose from 140.68 ms to 226.22 ms on idli and changed by about 2% on the Mac.

When the cache holds every file, the second and third requests vary between sessions because Hay may still be indexing in the background.

### Typing and refreshing

These are medians of three sessions with a limit of 64 results. The first two rows time the same request from launch to its first nonempty reply and to its final reply. Later rows time each request separately. A refresh checks the file list and cached contents. The input files stayed unchanged.

**Kernel search**

| Request | Query | Mac 256 MiB | Mac 0 MiB | idli 256 MiB | idli 0 MiB |
|---|---|---:|---:|---:|---:|
| First visible reply | `PM_RESUME` | 49.11 | 481.51 | 34.31 | 63.01 |
| First complete reply | `PM_RESUME` | 488.34 | 481.51 | 228.24 | 63.01 |
| Shorten | `PM` | 1.17 | 0.289 | 2.87 | 1.67 |
| Type | `PM_` | 2.27 | 5.72 | 0.869 | 1.74 |
| Extend | `PM_RESUM` | 79.29 | 445.63 | 23.14 | 53.68 |
| Complete | `PM_RESUME` | 64.49 | 447.14 | 22.26 | 55.41 |
| Backspace | `PM_RESUM` | 74.46 | 452.54 | 23.14 | 54.95 |
| Complete again | `PM_RESUME` | 63.30 | 451.01 | 21.90 | 55.50 |
| Refresh | `PM_RESUME` | 135.48 | 482.78 | 58.47 | 59.04 |
| Repeat | `PM_RESUME` | 63.83 | 445.43 | 21.06 | 54.99 |

With the default 256 MiB budget, Hay can fill the page from cached matches for `PM` and `PM_`. The full `PM_RESUME` query returns only 39 lines, so Hay also searches the uncached files that may contain a match.

**OpenSSL search with a 256 MiB cache**

| Request | Query | Mac | idli |
|---|---|---:|---:|
| First visible reply | `TODO` | 12.42 | 14.60 |
| First complete reply | `TODO` | 28.17 | 23.29 |
| Shorten | `TO` | 0.526 | 1.37 |
| Type | `TOD` | 0.291 | 0.609 |
| Repeat | `TOD` | 0.211 | 0.264 |
| Complete | `TODO` | 0.178 | 0.295 |
| Backspace | `TOD` | 0.166 | 0.331 |
| Complete again | `TODO` | 0.157 | 0.263 |
| Refresh | `TODO` | 3.87 | 2.41 |
| Repeat | `TODO` | 0.140 | 0.331 |

## Repeated searches in memory

The block index helps most when a query requires a rare sequence of bytes. For `PM_RESUME`, the index reduced the kernel text Hay had to search from 953 MB to about 0.3 MB. The five-group regex has no required literal, so Hay still searched all 953 MB.

The [snapshot benchmark](tests/bench_snapshot.py) loads the entire tree and builds an index in memory. It then searches the same text on one thread with and without the index. The table shows medians of nine runs including output. These times exclude setup. A fresh `hay` command reads files as it searches and has no saved index to reuse.

| Tree and query | Mac scan | Mac indexed | idli scan | idli indexed |
|---|---:|---:|---:|---:|
| Kernel, literal `PM_RESUME` | 19.41 | 0.293 | 41.00 | 0.574 |
| Kernel, `[A-Z]+_RESUME` | 25.50 | 1.77 | 48.56 | 2.82 |
| Kernel, `\bPM_RESUME\b` | 19.90 | 0.303 | 39.96 | 0.708 |
| Kernel, four alternatives | 59.66 | 1.50 | 70.75 | 2.67 |
| Kernel, five groups of five word characters | 73.21 | 70.97 | 106.40 | 126.73 |
| OpenSSL, `FIXME\|TODO` | 1.71 | 0.113 | 2.79 | 0.148 |
| OpenSSL, `char\|int\|long\|size_t\|void` | 17.60 | 17.35 | 22.56 | 18.54 |
| OpenSSL, `ssl-?3(\.[0-9]+)?` | 1.23 | 0.769 | 2.39 | 1.25 |

The setup cost matters for short sessions. The table below includes the time from launch through the first complete reply for `PM_RESUME` on the kernel and `FIXME|TODO` on OpenSSL. Each column gives its own median. The index size excludes the text itself.

| Machine | Tree | Load | Build index | First reply | Index MiB |
|---|---|---:|---:|---:|---:|
| Mac | Kernel | 480.07 | 74.38 | 557.40 | 246.69 |
| Mac | OpenSSL | 24.57 | 3.44 | 30.43 | 9.88 |
| idli | Kernel | 338.85 | 128.74 | 469.19 | 246.72 |
| idli | OpenSSL | 18.59 | 6.54 | 25.99 | 9.91 |

To reproduce these measurements, run `python3 -I tests/bench_snapshot.py zig-out/bin/hay kernel ssl --runs 9` from the repository with the [prepared trees](#inputs) named `kernel` and `ssl`. The [editor session](#hay-editor-sessions) uses a cache budget and can answer queries before indexing finishes.

## CPU time

CPU time adds the time spent by all threads in a process. It can exceed elapsed time when several cores work in parallel. On the Mac, Hay used 14.20 ms of CPU for the single log with default settings and `rg` used 25.56 ms. On the subtitle search for `Sherlock Holmes`, Hay finished sooner but used more CPU time (20.58 ms against 11.46 ms).

<details>
<summary>Median CPU milliseconds for all 67 warm command-line tests</summary>

| Search | Tool | Hay (Mac) | Tool (Mac) | Hay (idli) | Tool (idli) |
|---|---|---:|---:|---:|---:|
| Log, one file, one thread | `rg` | 7.38 | 25.66 | 11.80 | 38.59 |
| Log, one file, defaults | `rg` | 14.20 | 25.56 | 25.77 | 40.93 |
| Log, 72 files, defaults | `rg` | 14.50 | 50.91 | 30.53 | 81.43 |
| Kernel, literal `PM_RESUME` | `rg` | 2267.25 | 4817.89 | 406.02 | 630.28 |
| Kernel, `[A-Z]+_RESUME` | `rg` | 2254.17 | 4884.74 | 428.61 | 625.35 |
| Kernel, `\bPM_RESUME\b` | `rg` | 2294.51 | 4873.38 | 408.17 | 632.38 |
| Kernel, four alternatives | `rg` | 2384.49 | 4861.39 | 472.89 | 747.89 |
| Kernel, five groups of five word characters | `rg` | 4869.53 | 5401.84 | 529.26 | 2266.45 |
| OpenSSL, `FIXME\|TODO` | `rg` | 116.69 | 246.19 | 30.39 | 44.15 |
| OpenSSL, `char\|int\|long\|size_t\|void` | `rg` | 122.14 | 280.05 | 60.23 | 100.35 |
| OpenSSL, `ssl-?3(\.[0-9]+)?` | `rg` | 115.68 | 254.84 | 28.91 | 40.76 |
| Subtitles, literal `Sherlock Holmes` | `rg` | 20.58 | 11.46 | 33.60 | 14.48 |
| Subtitles, `Sherlock Holmes` ignoring case | `rg` | 22.77 | 19.11 | 39.33 | 21.58 |
| Subtitles, five names | `rg` | 24.63 | 19.07 | 40.71 | 22.29 |
| Subtitles, `\w+\s+Holmes\s+\w+` | `rg` | 20.67 | 11.43 | 34.55 | 14.85 |
| Subtitles, seven groups of five word characters | `rg` | 30.82 | 157.39 | 55.19 | 182.54 |
| JSON, `abc[a-z0-9]+` | `rg` | 19.33 | 14.05 | 50.53 | 22.57 |
| enwik8, literal `rol` | `rg` | 18.52 | 12.69 | 34.62 | 17.40 |
| enwik8, `cycles\|semigroups` | `rg` | 20.06 | 14.76 | 36.07 | 18.27 |
| enwik8, `[A-Z][a-z]{11}ny` | `rg` | 41.37 | 10.40 | 66.11 | 15.08 |
| enwik8, year/month or month/year | `rg` | 76.67 | 21.05 | 125.75 | 28.34 |
| enwik8 by name, literal `cycles` | `rg` | 24.64 | 11.22 | 43.49 | 13.49 |
| 10,169-byte Zig file by name, literal `int` | `rg` | 0.851 | 1.72 | 0.492 | 1.63 |
| Literal path, `main` | `rg` | 15.32 | 12.18 | 30.49 | 19.25 |
| Literal path, `main` ignoring case | `rg` | 16.80 | 26.87 | 41.54 | 39.75 |
| Literal path, `module-987654` | `rg` | 12.27 | 7.81 | 23.61 | 11.87 |
| Photos, all files | `fd` | 46.55 | 107.53 | 11.38 | 33.05 |
| Photos, `\.jpg$` | `fd` | 46.24 | 109.61 | 11.82 | 37.56 |
| Photos, `[0-9]\.jpg$` | `fd` | 45.68 | 109.93 | 12.19 | 35.83 |
| Kernel, all files | `fd` | 180.14 | 418.02 | 58.97 | 100.89 |
| Kernel, `\.h$` | `fd` | 172.69 | 419.33 | 58.91 | 103.30 |
| 20,000 paths, `main` | `fzf` | 1.62 | 8.89 | 3.44 | 21.24 |
| 1,000,000 paths, `main` | `fzf` | 51.73 | 411.41 | 110.55 | 842.80 |
| 1,000,000 paths, `cmpnt9zig` | `fzf` | 32.79 | 127.46 | 61.00 | 376.25 |
| 1,000,000 paths, `srcmain` | `fzf` | 83.78 | 633.77 | 192.89 | 1358.69 |
| 1,000,000 paths, `main zig` | `fzf` | 36.56 | 296.18 | 68.93 | 757.77 |
| 1,000,000 paths, `987654` | `fzf` | 28.51 | 64.79 | 45.44 | 167.31 |
| Zig, 256 files, path miss | `fd` | 0.949 | 2.75 | 0.529 | 4.45 |
| Zig, 256 files, literal miss | `rg` | 25.87 | 33.87 | 36.18 | 48.57 |
| Zig, 256 files, regex miss | `rg` | 26.72 | 34.70 | 36.04 | 47.99 |
| Zig, 256 files, miss with a limit of 1 byte | `rg` | 0.941 | 2.49 | 3.10 | 3.42 |
| Zig, 256 files, miss with a limit of 8,192 bytes | `rg` | 0.950 | 2.49 | 3.09 | 3.15 |
| Zig, 256 files, fuzzy miss | - | 26.77 | - | 34.56 | - |
| Zig, 2,048 files, path miss | `fd` | 1.32 | 3.09 | 0.681 | 5.60 |
| Zig, 2,048 files, literal miss | `rg` | 50.80 | 113.94 | 36.31 | 57.07 |
| Zig, 2,048 files, regex miss | `rg` | 50.51 | 108.10 | 37.59 | 56.71 |
| Zig, 2,048 files, miss with a limit of 1 byte | `rg` | 1.75 | 4.22 | 5.22 | 4.46 |
| Zig, 2,048 files, miss with a limit of 8,192 bytes | `rg` | 1.69 | 4.16 | 4.54 | 4.69 |
| Zig, 2,048 files, fuzzy miss | - | 50.54 | - | 36.00 | - |
| Zig, 16,384 files, path miss | `fd` | 4.34 | 9.20 | 2.07 | 12.28 |
| Zig, 16,384 files, literal miss | `rg` | 360.29 | 798.70 | 76.11 | 111.96 |
| Zig, 16,384 files, regex miss | `rg` | 363.29 | 778.90 | 78.14 | 111.22 |
| Zig, 16,384 files, miss with a limit of 1 byte | `rg` | 10.96 | 22.05 | 18.30 | 15.50 |
| Zig, 16,384 files, miss with a limit of 8,192 bytes | `rg` | 12.02 | 22.61 | 18.61 | 16.16 |
| Zig, 16,384 files, fuzzy miss | - | 362.41 | - | 72.41 | - |
| OpenSSL, path miss | `fd` | 8.78 | 14.81 | 5.89 | 10.68 |
| OpenSSL, literal miss | `rg` | 116.78 | 256.59 | 27.16 | 37.94 |
| OpenSSL, regex miss | `rg` | 117.15 | 259.61 | 27.87 | 38.58 |
| OpenSSL, miss with a limit of 1 byte | `rg` | 9.03 | 24.96 | 8.32 | 10.46 |
| OpenSSL, miss with a limit of 8,192 bytes | `rg` | 91.01 | 218.42 | 19.78 | 28.36 |
| OpenSSL, fuzzy miss | - | 114.93 | - | 26.40 | - |
| Kernel, path miss | `fd` | 167.82 | 404.11 | 46.87 | 83.83 |
| Kernel, literal miss | `rg` | 2427.41 | 4807.87 | 389.78 | 611.53 |
| Kernel, regex miss | `rg` | 2449.27 | 4902.35 | 398.96 | 616.29 |
| Kernel, miss with a limit of 1 byte | `rg` | 197.76 | 568.58 | 92.67 | 135.78 |
| Kernel, miss with a limit of 8,192 bytes | `rg` | 1682.89 | 3672.91 | 278.22 | 386.07 |
| Kernel, fuzzy miss | - | 2454.59 | - | 395.50 | - |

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

The examples assume the release binary is on `PATH` as `hay`. They use `-g`, which replaced `--in` in Hay 0.16.0. Use `--in` to run them with 0.15.1 or earlier. The timed comparisons used `LC_ALL=C`, disabled color and cleared user search options. The tests used default worker counts unless a row specifies a thread limit.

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
