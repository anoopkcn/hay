# Hay benchmarks

Hay had the lowest median elapsed time in all 62 paired tests on both the Mac and idli, the Linux machine. The size of the difference depended on the search. On idli, Hay searched a 50 MB log in 5.11 ms and `rg` took 42.34 ms. For a literal search across the kernel tree, the same tools took 48.32 ms and 60.89 ms. The search of long JSON lines on idli was close to a tie, at 47.37 ms for Hay and 47.82 ms for `rg`. In a [separate trial](#large-files-in-folders), `rg` was faster on idli for a rare literal across folders of large files.

These measurements use Hay 0.17.0, compiled with Zig 0.17.1 and `zig build --release` on each machine. In 61 more runs of each version, its medians were within 1% of those for 0.16.1 on the three searches in the [README](README.md#performance). Times are **median elapsed milliseconds** unless stated otherwise. Lower is faster. Compare tools on the same machine.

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
| One file, one thread | 28,166 | 9.06 | 26.64 | 11.53 | 38.44 |
| One file, defaults | 28,166 | 4.96 | 27.23 | 5.11 | 42.34 |
| 72 files, defaults | 28,166 | 5.96 | 11.52 | 7.04 | 12.98 |

The single log was a regular file redirected to stdin. Both tools used their default parallelism except in the first row. The directory test split the same lines across 72 files and printed the file, line and column with each match.

### Linux kernel and OpenSSL

These searches cover 79,290 Linux source files (953 MB) and 4,619 OpenSSL 3.1.2 files (45 MB). The counts are matching lines. The last kernel regex has no fixed text that can rule out a file.

| Tree and query | Lines | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| Kernel, literal `PM_RESUME` | 39 | 383.80 | 483.18 | 48.32 | 60.89 |
| Kernel, `[A-Z]+_RESUME` | 2,132 | 378.98 | 482.89 | 50.49 | 61.77 |
| Kernel, `\bPM_RESUME\b` | 9 | 383.90 | 480.00 | 47.57 | 59.06 |
| Kernel, four alternatives | 92 | 386.39 | 475.63 | 52.78 | 69.37 |
| Kernel, five groups of five word characters | 719 | 469.65 | 519.92 | 61.05 | 207.11 |
| OpenSSL, `FIXME\|TODO` | 73 | 21.84 | 30.21 | 6.04 | 8.35 |
| OpenSSL, `char\|int\|long\|size_t\|void` | 101,445 | 25.22 | 32.02 | 12.78 | 16.91 |
| OpenSSL, `ssl-?3(\.[0-9]+)?` | 660 | 21.87 | 30.83 | 5.72 | 9.24 |

The four alternatives were `ERR_SYS|PME_TURN_OFF|LINK_REQ_RST|CFG_BME_EVT`. The five-group regex was `\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}`.

### Time to the first kernel match

Since 0.15.1, Hay sends the first batch of directory matches to the caller while it continues searching. For `PM_RESUME`, the wait for the first line was 411.83 ms in 0.15.0 and is now 12.67 ms on the Mac. On idli it fell from 52.76 ms to 4.56 ms. The time to finish changed by less than 1% on the Mac and fell from 53.17 ms to 47.16 ms on idli.

| Machine | Command | First line | All 39 lines and exit | CPU ms |
|---|---|---:|---:|---:|
| Mac | Hay 0.15.0 | 411.83 | 412.19 | 2445.57 |
| Mac | Hay | 12.67 | 415.62 | 2471.42 |
| Mac | `rg` | 63.38 | 480.87 | 5032.70 |
| idli | Hay 0.15.0 | 52.76 | 53.17 | 400.11 |
| idli | Hay | 4.56 | 47.16 | 500.96 |
| idli | `rg` | 6.78 | 58.79 | 606.57 |
| idli | Hay `--threads 8` | 4.25 | 53.26 | 400.55 |

For this separate test, we ran the [kernel commands](#commands-and-checks) in random order for one warmup and nine timed rounds with warm filesystem caches. We timed from launch until the reader received a complete line through a pipe and again until the process exited. We checked all 39 lines after sorting each run. File order can vary between runs.

Since 0.17.0, printed literal and regex searches of large directories on Linux use up to twelve workers by default. Earlier versions used eight. On idli, twelve workers took 11% less time than eight and used 25% more CPU time.

### Large files

The subtitle sample contains 4,640,140 lines in 134 MB. The long JSON lines occupy 103 MB and enwik8 occupies 100 MB. The first ten rows use redirected stdin. The last two select a file by name and print locations.

| Input and query | Lines | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| Subtitles, literal `Sherlock Holmes` | 20 | 4.01 | 12.22 | 4.96 | 15.58 |
| Subtitles, `Sherlock Holmes` ignoring case | 20 | 4.01 | 19.67 | 5.55 | 22.34 |
| Subtitles, five names | 20 | 4.46 | 19.68 | 5.90 | 22.70 |
| Subtitles, `\w+\s+Holmes\s+\w+` | 29 | 3.99 | 12.13 | 5.22 | 15.27 |
| Subtitles, seven groups of five word characters | 0 | 4.81 | 157.82 | 7.34 | 185.20 |
| JSON, `abc[a-z0-9]+` | 840 | 20.41 | 25.19 | 47.37 | 47.82 |
| enwik8, literal `rol` | 13,543 | 7.01 | 14.64 | 7.39 | 18.86 |
| enwik8, `cycles\|semigroups` | 347 | 4.91 | 16.12 | 5.24 | 18.88 |
| enwik8, `[A-Z][a-z]{11}ny` | 5 | 6.43 | 11.92 | 7.89 | 16.29 |
| enwik8, year/month or month/year | 1,020 | 9.80 | 22.44 | 13.44 | 29.44 |
| enwik8 by name, literal `cycles` | 346 | 7.11 | 13.16 | 7.91 | 13.90 |
| 10,169-byte Zig file by name, literal `int` | 15 | 2.47 | 3.42 | 0.594 | 1.70 |

These regexes select the five names, the seven groups of word characters and the two date formats, respectively.

```text
Sherlock Holmes|John Watson|Irene Adler|Inspector Lestrade|Professor Moriarty
\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}
(19|20)[0-9]{2}/(0[1-9]|1[012])|(0[1-9]|1[012])/(19|20)[0-9]{2}
```

### Large files in folders

Since 0.16.0, Hay splits files of at least 16 MiB across threads when you search a folder. Earlier versions read each file whole on one thread. For a regex in one 604 MB file, the time fell from 139.68 ms in 0.15.1 to 56.21 ms on the Mac and from 307.64 ms to 66.23 ms on idli. Peak memory fell from more than 580 MiB to less than 12 MiB.

Since 0.17.0, Hay also reads files of 1 to 16 MiB in pieces, with one thread for each file. For a literal in 48 such files, the time fell from 26.06 ms in 0.16.1 to 14.35 ms on the Mac and from 49.94 ms to 20.08 ms on idli. Peak memory fell from more than 100 MiB to less than 9 MiB. Printed literal and regex searches no longer have a default size limit, so the Hay command below needs no `-S`. We passed `-S` to the earlier versions.

| Machine | Files and search | Lines | 0.15.1 ms | Hay ms | `rg` ms | 0.15.1 MiB | Hay MiB | `rg` MiB |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| Mac | One 50 MB file, literal | 1 | 8.73 | 3.52 | 10.75 | 50.3 | 9.8 | 6.4 |
| Mac | One 50 MB file, log regex | 28,166 | 13.52 | 6.25 | 38.77 | 55.9 | 10.9 | 11.9 |
| Mac | 48 files of 12.6 MB, literal | 12 | 25.81 | 14.35 | 15.06 | 126.1 | 8.6 | 6.4 |
| Mac | 48 files of 12.6 MB, log regex | 337,992 | 39.16 | 32.13 | 65.79 | 167.3 | 24.2 | 21.3 |
| Mac | Twelve 50 MB files, literal | 12 | 35.07 | 17.74 | 18.10 | 292.4 | 13.2 | 6.4 |
| Mac | Twelve 50 MB files, log regex | 337,992 | 48.05 | 55.44 | 68.90 | 327.2 | 15.9 | 75.5 |
| Mac | One 604 MB file, literal | 12 | 88.79 | 17.98 | 60.81 | 578.5 | 9.9 | 6.4 |
| Mac | One 604 MB file, log regex | 337,992 | 139.68 | 56.21 | 390.67 | 584.8 | 11.1 | 49.7 |
| idli | One 50 MB file, literal | 1 | 24.19 | 4.90 | 11.37 | 49.5 | 10.4 | 6.9 |
| idli | One 50 MB file, log regex | 28,166 | 29.37 | 7.93 | 57.91 | 53.3 | 11.7 | 10.5 |
| idli | 48 files of 12.6 MB, literal | 12 | 52.31 | 20.08 | 19.12 | 101.2 | 7.2 | 7.0 |
| idli | 48 files of 12.6 MB, log regex | 337,992 | 84.59 | 55.65 | 102.82 | 109.3 | 15.4 | 18.5 |
| idli | Twelve 50 MB files, literal | 12 | 75.33 | 30.27 | 20.19 | 389.2 | 10.4 | 7.0 |
| idli | Twelve 50 MB files, log regex | 337,992 | 102.56 | 76.83 | 111.96 | 417.4 | 12.3 | 48.9 |
| idli | One 604 MB file, literal | 12 | 244.65 | 21.58 | 80.87 | 577.7 | 10.4 | 7.2 |
| idli | One 604 MB file, log regex | 337,992 | 307.64 | 66.23 | 636.93 | 582.0 | 11.9 | 48.3 |

Splitting does not help every search. On the Mac, the regex across twelve files took longer than in 0.15.1. In 40 more runs of each version, the median rose from 43.6 ms to 53.0 ms with output to a pipe and fell from 41.9 ms to 39.7 ms with output to `/dev/null`. For the literal across twelve files, `rg` took about two thirds as long as Hay on idli and about the same time on the Mac. Hay splits one large file at a time, while `rg` searches several files at once. For the literal across 48 files, `rg` took 5% less time than Hay on idli and 5% more on the Mac.

CPU time was at most about twice that of 0.15.1. The largest relative rise was from 11 ms to 23 ms, for the regex in one 50 MB file on the Mac. For the literal across twelve files it fell, from 173 ms to 110 ms on the Mac and from 482 ms to 223 ms on idli.

The 50 MB file and the regex come from the [log test](#logs). The twelve files are copies of it, and the 604 MB file holds the same twelve copies joined together. The 48 files hold the same text, with each copy cut into four files of 125,000 lines. We used the method described at the top of this report and built 0.15.1 and 0.16.1 from the source of their releases. After sorting, all commands gave identical output. Peak memory is the median maximum resident set size of three separate runs.

```sh
hay -g folder req=0499999
rg --no-config --no-heading --column -Hn -F req=0499999 folder
```

### Literal matches in a list of paths

These searches use the same million paths as the fuzzy tests. They match contiguous text and preserve input order.

| Query | Paths | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| `main` | 125,000 | 7.56 | 15.31 | 7.97 | 20.26 |
| `main` ignoring case | 375,000 | 13.31 | 32.11 | 15.41 | 43.28 |
| `module-987654` | 1 | 4.74 | 10.30 | 4.03 | 12.21 |

## Finding files with fd

The photo tree contains 32,768 empty files in 512 leaf directories. The kernel tests use the same source tree as the text searches. Both commands included hidden files, disabled ignore rules and listed regular files only.

| Tree and filter | Paths | Mac Hay | Mac `fd` | idli Hay | idli `fd` |
|---|---:|---:|---:|---:|---:|
| Photos, all files | 32,768 | 10.40 | 15.93 | 3.21 | 8.46 |
| Photos, `\.jpg$` | 16,384 | 10.19 | 16.36 | 4.69 | 8.38 |
| Photos, `[0-9]\.jpg$` | 8,192 | 10.18 | 16.46 | 5.39 | 9.03 |
| Kernel, all files | 79,290 | 35.24 | 44.33 | 10.63 | 14.52 |
| Kernel, `\.h$` | 23,532 | 33.15 | 44.61 | 10.93 | 15.23 |

### First walk on a fresh volume

On the Mac, each tool got a separate read-only APFS mount for each of seven trials. The tools took turns going first. Each walk found the same 8,192 names matching `[0-9]\.jpg$`. The clock excluded mounting and detaching the image.

| Mac walk | Hay | `fd` |
|---|---:|---:|
| First | 57.67 | 151.19 |
| Second | 10.85 | 15.49 |
| Third | 9.66 | 15.53 |

This tests the first directory walk after a mount. The backing image may have been cached. No system caches were flushed. The idli tests used warm caches only.

## Fuzzy filtering with fzf

Each command read the same list of paths from stdin and ranked the matches. All six queries returned identical sets of paths. The rankings can differ. These timings include printing the results and exclude interactive picker rendering.

| Input and query | Matches | Mac Hay | Mac `fzf` | idli Hay | idli `fzf` |
|---|---:|---:|---:|---:|---:|
| 20,000 paths, `main` | 7,500 | 2.89 | 8.23 | 2.58 | 9.92 |
| 1,000,000 paths, `main` | 375,000 | 18.61 | 296.05 | 29.73 | 301.82 |
| 1,000,000 paths, `cmpnt9zig` | 18,518 | 8.21 | 49.92 | 9.52 | 120.70 |
| 1,000,000 paths, `srcmain` | 375,000 | 21.52 | 316.04 | 36.16 | 349.27 |
| 1,000,000 paths, `main zig` | 125,000 | 11.02 | 130.15 | 14.62 | 189.49 |
| 1,000,000 paths, `987654` | 57 | 6.81 | 32.15 | 7.13 | 88.38 |

The generated list contains 1,000,000 paths (81 MB). The smaller input contains its first 20,000 paths. On the full list, fuzzy `main` and case-insensitive literal `main` both matched 375,000 paths. The case-sensitive literal matched 125,000.

## Searches with no matches

Splitting the same text across 16,384 files instead of 256 raised the time for a literal miss in Hay from 7.38 ms to 63.92 ms on the Mac and from 7.02 ms to 11.92 ms on idli. The first three inputs contain the same 166,540,010 bytes of Zig 0.17.1 library text split at line boundaries. The last two inputs are the source trees above. Every command returned zero matches.

### File names

The path query was `nonexistent_hay_zzzzz`. Hay checked each path and `fd` checked the file name.

| Tree | Mac Hay | Mac `fd` | idli Hay | idli `fd` |
|---|---:|---:|---:|---:|
| Zig, 256 files | 2.53 | 6.22 | 0.647 | 4.04 |
| Zig, 2,048 files | 2.88 | 6.19 | 0.806 | 4.24 |
| Zig, 16,384 files | 5.99 | 11.32 | 2.36 | 8.82 |
| OpenSSL | 4.08 | 8.46 | 2.36 | 6.02 |
| Kernel | 31.81 | 43.94 | 5.99 | 12.70 |

### File contents

The literal was `nonexistent_hay_zzzzz`. The regex was `\bNONEXISTENT_HAY_[0-9]{3}ZZZZZ\b`. The size tests use the same literal and byte limit in both tools. A limit of one byte excludes almost every file.

| Tree | Query or limit | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---|---:|---:|---:|---:|
| Zig, 256 files | Literal | 7.38 | 11.49 | 7.02 | 8.60 |
| Zig, 256 files | Regex | 7.41 | 11.58 | 6.80 | 9.00 |
| Zig, 256 files | 1 byte | 2.51 | 5.89 | 1.83 | 3.91 |
| Zig, 256 files | 8,192 bytes | 2.52 | 5.90 | 1.77 | 4.05 |
| Zig, 2,048 files | Literal | 13.06 | 19.48 | 6.58 | 10.26 |
| Zig, 2,048 files | Regex | 12.76 | 19.22 | 6.91 | 11.30 |
| Zig, 2,048 files | 1 byte | 3.54 | 7.33 | 2.11 | 4.54 |
| Zig, 2,048 files | 8,192 bytes | 3.43 | 7.28 | 2.13 | 4.72 |
| Zig, 16,384 files | Literal | 63.92 | 89.51 | 11.92 | 20.69 |
| Zig, 16,384 files | Regex | 64.20 | 89.16 | 13.47 | 19.47 |
| Zig, 16,384 files | 1 byte | 13.80 | 27.16 | 5.42 | 15.16 |
| Zig, 16,384 files | 8,192 bytes | 15.83 | 27.54 | 5.20 | 14.02 |
| OpenSSL | Literal | 23.07 | 31.82 | 5.34 | 8.80 |
| OpenSSL | Regex | 23.30 | 32.13 | 5.66 | 8.62 |
| OpenSSL | 1 byte | 4.43 | 8.90 | 2.60 | 5.00 |
| OpenSSL | 8,192 bytes | 19.20 | 27.64 | 4.11 | 7.86 |
| Kernel | Literal | 398.45 | 480.31 | 47.19 | 58.64 |
| Kernel | Regex | 402.58 | 481.84 | 47.57 | 58.54 |
| Kernel | 1 byte | 37.73 | 61.07 | 13.32 | 17.09 |
| Kernel | 8,192 bytes | 284.18 | 361.80 | 35.00 | 39.15 |

### Fuzzy file contents

Hay also ran a fuzzy search for `candidate~^~^~^~^~^~^` across file contents. This includes walking directories and reading files. The `fzf` test above starts from an existing list of paths.

| Tree | Mac Hay | idli Hay |
|---|---:|---:|
| Zig, 256 files | 7.55 | 6.82 |
| Zig, 2,048 files | 12.44 | 5.81 |
| Zig, 16,384 files | 63.95 | 11.31 |
| OpenSSL | 22.98 | 5.26 |
| Kernel | 410.69 | 53.36 |

## Short pipes and fuzzy file searches

On idli, Hay 0.15.1 nearly halved the time for a 1 MiB regex pipe compared with 0.15.0, but took 14% longer for the 4 MiB digit search. On the Mac, the two pipe timings changed by about 3% or less. Both machines spent less time on the fuzzy search that found no matches in the 50 MB log. Hay 0.17.0 was within about 1% of 0.15.1, except for the 1 MiB pipe on idli, where it took 5% less time.

| Machine | Search | 0.14.0 | 0.15.0 | 0.15.1 | Hay |
|---|---|---:|---:|---:|---:|
| Mac | 1 MiB pipe, log regex | 2.614 | 2.614 | 2.630 | 2.646 |
| Mac | 4 MiB pipe, digit regex | 4.906 | 4.452 | 4.598 | 4.643 |
| Mac | 50 MB file, fuzzy `NEEDLE_A` (502 matches) | 9.826 | 7.295 | 7.224 | 7.240 |
| Mac | 50 MB file, fuzzy `NEEDLE_B` (no matches) | 6.556 | 7.019 | 6.624 | 6.569 |
| idli | 1 MiB pipe, log regex | 1.056 | 2.143 | 1.154 | 1.096 |
| idli | 4 MiB pipe, digit regex | 5.312 | 4.586 | 5.216 | 5.284 |
| idli | 50 MB file, fuzzy `NEEDLE_A` (502 matches) | 17.329 | 12.569 | 12.481 | 12.448 |
| idli | 50 MB file, fuzzy `NEEDLE_B` (no matches) | 11.542 | 13.459 | 11.298 | 11.281 |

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
| Mac | Zig, 256 files | 0 | 5.48 | 2.95 | 2.82 | 2.74 | 26.3 |
| Mac | Zig, 256 files | 64 | 9.99 | 2.15 | 2.17 | 1.81 | 80.3 |
| Mac | Zig, 256 files | 256 | 19.72 | 2.90 | 1.94 | 0.182 | 215.5 |
| Mac | Zig, 16,384 files | 0 | 78.50 | 72.41 | 72.45 | 73.17 | 16.4 |
| Mac | Zig, 16,384 files | 64 | 82.34 | 6.32 | 6.46 | 6.04 | 70.7 |
| Mac | Zig, 16,384 files | 256 | 86.29 | 5.30 | 0.910 | 0.155 | 230.5 |
| Mac | Kernel | 0 | 488.43 | 455.00 | 453.19 | 452.59 | 42.6 |
| Mac | Kernel | 256 | 490.64 | 33.13 | 32.49 | 31.55 | 255.3 |
| idli | Zig, 256 files | 0 | 9.67 | 5.61 | 5.59 | 5.38 | 20.5 |
| idli | Zig, 256 files | 64 | 24.07 | 5.28 | 5.52 | 4.36 | 74.0 |
| idli | Zig, 256 files | 256 | 48.59 | 3.73 | 3.18 | 0.493 | 201.8 |
| idli | Zig, 16,384 files | 0 | 15.80 | 11.14 | 11.34 | 11.02 | 17.3 |
| idli | Zig, 16,384 files | 64 | 50.87 | 3.64 | 3.70 | 2.74 | 69.1 |
| idli | Zig, 16,384 files | 256 | 65.11 | 3.47 | 3.31 | 0.424 | 202.6 |
| idli | Kernel | 0 | 62.04 | 53.49 | 54.52 | 54.40 | 27.3 |
| idli | Kernel | 256 | 225.85 | 12.91 | 12.74 | 10.52 | 219.0 |

Since 0.16.1, Hay keeps a summary of each uncached file in memory and opens only the files that may contain a match. Summaries share the cache budget, so a session with a budget of 0 MiB has none. Each later request still checks the size and timestamps of an unchanged file before skipping it, so edits appear on the next query. On idli, Linux inotify counted 256 opens on the first request for 256 files at each budget. With 0, 64 and 256 MiB, each later request opened 256, 139 and 0 files respectively. Hay 0.16.1 used smaller summaries and opened 115 to 118 files with 64 MiB. The request times were similar in both versions.

The summaries help most when the cache cannot hold the whole tree. We alternated nine kernel sessions each of 0.16.0, 0.16.1 and 0.17.0 with a budget of 256 MiB. Between 0.16.0 and 0.17.0, the second request fell from 363.53 ms to 33.98 ms on the Mac and from 46.79 ms to 13.15 ms on idli. Building the summaries can slow the first request. It rose from 138.38 ms to 225.84 ms on idli and by about 2% on the Mac. Hay 0.16.1 was within 4% of 0.17.0 on every request.

When the cache holds every file, the second and third requests vary between sessions because Hay may still be indexing in the background.

### Typing and refreshing

These are medians of three sessions with a limit of 64 results. The first two rows time the same request from launch to its first nonempty reply and to its final reply. Later rows time each request separately. A refresh checks the file list and cached contents. The input files stayed unchanged.

**Kernel search**

| Request | Query | Mac 256 MiB | Mac 0 MiB | idli 256 MiB | idli 0 MiB |
|---|---|---:|---:|---:|---:|
| First visible reply | `PM_RESUME` | 49.40 | 478.00 | 42.16 | 63.32 |
| First complete reply | `PM_RESUME` | 485.68 | 478.00 | 226.47 | 63.32 |
| Shorten | `PM` | 6.13 | 0.302 | 2.77 | 1.77 |
| Type | `PM_` | 0.362 | 4.83 | 0.870 | 2.13 |
| Extend | `PM_RESUM` | 59.49 | 452.37 | 19.72 | 54.41 |
| Complete | `PM_RESUME` | 52.73 | 460.43 | 19.05 | 55.91 |
| Backspace | `PM_RESUM` | 58.44 | 447.46 | 20.42 | 55.89 |
| Complete again | `PM_RESUME` | 51.47 | 452.75 | 19.79 | 55.44 |
| Refresh | `PM_RESUME` | 123.50 | 478.85 | 54.48 | 59.37 |
| Repeat | `PM_RESUME` | 50.53 | 453.70 | 18.60 | 54.93 |

With the default 256 MiB budget, Hay can fill the page from cached matches for `PM` and `PM_`. The full `PM_RESUME` query returns only 39 lines, so Hay also searches the uncached files that may contain a match.

**OpenSSL search with a 256 MiB cache**

| Request | Query | Mac | idli |
|---|---|---:|---:|
| First visible reply | `TODO` | 12.73 | 14.19 |
| First complete reply | `TODO` | 31.42 | 23.66 |
| Shorten | `TO` | 0.740 | 1.31 |
| Type | `TOD` | 0.419 | 0.617 |
| Repeat | `TOD` | 0.165 | 0.375 |
| Complete | `TODO` | 0.235 | 0.329 |
| Backspace | `TOD` | 0.156 | 0.325 |
| Complete again | `TODO` | 0.201 | 0.264 |
| Refresh | `TODO` | 4.17 | 2.47 |
| Repeat | `TODO` | 0.151 | 0.357 |

## Repeated searches in memory

The block index helps most when a query requires a rare sequence of bytes. For `PM_RESUME`, the index reduced the kernel text Hay had to search from 953 MB to about 0.3 MB. The five-group regex has no required literal, so Hay still searched all 953 MB.

The [snapshot benchmark](tests/bench_snapshot.py) loads the entire tree and builds an index in memory. It then searches the same text on one thread with and without the index. The table shows medians of nine runs including output. These times exclude setup. A fresh `hay` command reads files as it searches and has no saved index to reuse.

| Tree and query | Mac scan | Mac indexed | idli scan | idli indexed |
|---|---:|---:|---:|---:|
| Kernel, literal `PM_RESUME` | 19.47 | 0.292 | 40.11 | 0.551 |
| Kernel, `[A-Z]+_RESUME` | 25.25 | 1.83 | 56.63 | 2.57 |
| Kernel, `\bPM_RESUME\b` | 19.74 | 0.307 | 40.92 | 0.650 |
| Kernel, four alternatives | 60.74 | 1.51 | 70.05 | 2.58 |
| Kernel, five groups of five word characters | 72.83 | 70.87 | 111.20 | 119.27 |
| OpenSSL, `FIXME\|TODO` | 1.71 | 0.117 | 2.79 | 0.157 |
| OpenSSL, `char\|int\|long\|size_t\|void` | 17.31 | 16.76 | 20.13 | 18.32 |
| OpenSSL, `ssl-?3(\.[0-9]+)?` | 1.21 | 0.489 | 2.45 | 0.640 |

The setup cost matters for short sessions. The table below includes the time from launch through the first complete reply for `PM_RESUME` on the kernel and `FIXME|TODO` on OpenSSL. Each column gives its own median. The index size excludes the text itself.

| Machine | Tree | Load | Build index | First reply | Index MiB |
|---|---|---:|---:|---:|---:|
| Mac | Kernel | 518.20 | 81.54 | 604.61 | 246.72 |
| Mac | OpenSSL | 24.58 | 3.30 | 30.27 | 9.88 |
| idli | Kernel | 348.79 | 129.41 | 482.67 | 246.72 |
| idli | OpenSSL | 18.46 | 6.48 | 25.77 | 9.88 |

To reproduce these measurements, run `python3 -I tests/bench_snapshot.py zig-out/bin/hay kernel ssl --runs 9` from the repository with the [prepared trees](#inputs) named `kernel` and `ssl`. The [editor session](#hay-editor-sessions) uses a cache budget and can answer queries before indexing finishes.

## CPU time

CPU time adds the time spent by all threads in a process. It can exceed elapsed time when several cores work in parallel. On the Mac, Hay used 13.58 ms of CPU for the single log with default settings and `rg` used 25.17 ms. On the subtitle search for `Sherlock Holmes`, Hay finished sooner but used more CPU time (19.86 ms against 11.07 ms).

<details>
<summary>Median CPU milliseconds for all 67 warm command-line tests</summary>

| Search | Tool | Hay (Mac) | Tool (Mac) | Hay (idli) | Tool (idli) |
|---|---|---:|---:|---:|---:|
| Log, one file, one thread | `rg` | 7.21 | 24.71 | 11.13 | 38.01 |
| Log, one file, defaults | `rg` | 13.58 | 25.17 | 25.31 | 41.46 |
| Log, 72 files, defaults | `rg` | 14.86 | 50.35 | 30.19 | 79.29 |
| Kernel, literal `PM_RESUME` | `rg` | 2277.34 | 4637.67 | 511.70 | 631.95 |
| Kernel, `[A-Z]+_RESUME` | `rg` | 2246.96 | 4550.07 | 508.97 | 623.50 |
| Kernel, `\bPM_RESUME\b` | `rg` | 2280.92 | 4823.05 | 503.97 | 626.35 |
| Kernel, four alternatives | `rg` | 2297.12 | 5035.77 | 557.22 | 740.03 |
| Kernel, five groups of five word characters | `rg` | 4803.43 | 5429.43 | 617.85 | 2266.29 |
| OpenSSL, `FIXME\|TODO` | `rg` | 115.55 | 256.57 | 30.17 | 43.03 |
| OpenSSL, `char\|int\|long\|size_t\|void` | `rg` | 121.68 | 280.64 | 58.51 | 98.89 |
| OpenSSL, `ssl-?3(\.[0-9]+)?` | `rg` | 115.49 | 257.62 | 28.99 | 40.48 |
| Subtitles, literal `Sherlock Holmes` | `rg` | 19.86 | 11.07 | 33.23 | 15.25 |
| Subtitles, `Sherlock Holmes` ignoring case | `rg` | 22.11 | 18.53 | 39.32 | 22.08 |
| Subtitles, five names | `rg` | 24.07 | 18.64 | 40.68 | 22.31 |
| Subtitles, `\w+\s+Holmes\s+\w+` | `rg` | 19.92 | 11.10 | 34.35 | 15.03 |
| Subtitles, seven groups of five word characters | `rg` | 29.40 | 156.56 | 55.26 | 184.64 |
| JSON, `abc[a-z0-9]+` | `rg` | 18.88 | 13.56 | 51.67 | 23.89 |
| enwik8, literal `rol` | `rg` | 17.96 | 12.24 | 34.43 | 17.95 |
| enwik8, `cycles\|semigroups` | `rg` | 19.42 | 14.29 | 35.69 | 18.56 |
| enwik8, `[A-Z][a-z]{11}ny` | `rg` | 40.85 | 9.98 | 65.24 | 15.61 |
| enwik8, year/month or month/year | `rg` | 76.14 | 20.63 | 123.41 | 29.12 |
| enwik8 by name, literal `cycles` | `rg` | 24.05 | 10.61 | 44.22 | 13.64 |
| 10,169-byte Zig file by name, literal `int` | `rg` | 0.883 | 1.73 | 0.490 | 1.55 |
| Literal path, `main` | `rg` | 15.45 | 12.27 | 29.25 | 19.10 |
| Literal path, `main` ignoring case | `rg` | 17.04 | 26.94 | 40.98 | 40.33 |
| Literal path, `module-987654` | `rg` | 12.66 | 7.79 | 23.53 | 12.00 |
| Photos, all files | `fd` | 45.65 | 108.42 | 11.56 | 33.28 |
| Photos, `\.jpg$` | `fd` | 45.46 | 110.48 | 11.33 | 37.24 |
| Photos, `[0-9]\.jpg$` | `fd` | 45.02 | 110.04 | 11.95 | 35.83 |
| Kernel, all files | `fd` | 180.85 | 418.45 | 58.32 | 97.78 |
| Kernel, `\.h$` | `fd` | 172.39 | 418.68 | 58.56 | 102.84 |
| 20,000 paths, `main` | `fzf` | 1.62 | 9.35 | 3.08 | 21.69 |
| 1,000,000 paths, `main` | `fzf` | 51.93 | 414.97 | 109.26 | 762.36 |
| 1,000,000 paths, `cmpnt9zig` | `fzf` | 33.92 | 127.35 | 60.69 | 380.68 |
| 1,000,000 paths, `srcmain` | `fzf` | 83.36 | 636.96 | 192.19 | 1357.87 |
| 1,000,000 paths, `main zig` | `fzf` | 36.78 | 296.73 | 68.01 | 758.32 |
| 1,000,000 paths, `987654` | `fzf` | 27.95 | 66.04 | 45.79 | 170.14 |
| Zig, 256 files, path miss | `fd` | 0.943 | 2.80 | 0.510 | 4.73 |
| Zig, 256 files, literal miss | `rg` | 25.20 | 33.34 | 35.92 | 46.82 |
| Zig, 256 files, regex miss | `rg` | 25.93 | 34.29 | 35.99 | 48.25 |
| Zig, 256 files, miss with a limit of 1 byte | `rg` | 0.945 | 2.50 | 3.19 | 3.46 |
| Zig, 256 files, miss with a limit of 8,192 bytes | `rg` | 0.931 | 2.61 | 3.25 | 3.70 |
| Zig, 256 files, fuzzy miss | - | 25.41 | - | 35.22 | - |
| Zig, 2,048 files, path miss | `fd` | 1.30 | 3.05 | 0.712 | 5.95 |
| Zig, 2,048 files, literal miss | `rg` | 51.52 | 112.55 | 36.70 | 56.30 |
| Zig, 2,048 files, regex miss | `rg` | 50.98 | 107.73 | 37.59 | 57.61 |
| Zig, 2,048 files, miss with a limit of 1 byte | `rg` | 1.78 | 4.18 | 4.72 | 5.04 |
| Zig, 2,048 files, miss with a limit of 8,192 bytes | `rg` | 1.73 | 4.25 | 4.65 | 5.33 |
| Zig, 2,048 files, fuzzy miss | - | 50.88 | - | 35.63 | - |
| Zig, 16,384 files, path miss | `fd` | 4.30 | 8.82 | 2.18 | 12.64 |
| Zig, 16,384 files, literal miss | `rg` | 353.52 | 803.72 | 88.37 | 110.59 |
| Zig, 16,384 files, regex miss | `rg` | 354.10 | 824.43 | 91.08 | 114.18 |
| Zig, 16,384 files, miss with a limit of 1 byte | `rg` | 11.22 | 22.61 | 19.48 | 15.53 |
| Zig, 16,384 files, miss with a limit of 8,192 bytes | `rg` | 13.10 | 22.99 | 19.70 | 15.36 |
| Zig, 16,384 files, fuzzy miss | - | 352.58 | - | 73.08 | - |
| OpenSSL, path miss | `fd` | 8.83 | 17.53 | 5.63 | 10.77 |
| OpenSSL, literal miss | `rg` | 114.27 | 258.61 | 27.73 | 38.00 |
| OpenSSL, regex miss | `rg` | 115.39 | 253.97 | 28.18 | 38.30 |
| OpenSSL, miss with a limit of 1 byte | `rg` | 9.58 | 24.43 | 8.80 | 10.43 |
| OpenSSL, miss with a limit of 8,192 bytes | `rg` | 91.25 | 213.82 | 20.18 | 28.80 |
| OpenSSL, fuzzy miss | - | 114.04 | - | 26.48 | - |
| Kernel, path miss | `fd` | 165.98 | 402.18 | 46.40 | 84.74 |
| Kernel, literal miss | `rg` | 2351.46 | 4988.97 | 490.47 | 612.46 |
| Kernel, regex miss | `rg` | 2386.00 | 4958.85 | 501.91 | 621.63 |
| Kernel, miss with a limit of 1 byte | `rg` | 195.92 | 575.36 | 92.85 | 136.63 |
| Kernel, miss with a limit of 8,192 bytes | `rg` | 1661.18 | 3731.41 | 360.31 | 387.05 |
| Kernel, fuzzy miss | - | 2434.30 | - | 399.52 | - |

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
