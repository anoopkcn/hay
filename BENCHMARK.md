# Hay benchmarks

Hay had the lowest median elapsed time in all 62 paired tests on each machine. The size of the difference depended on the search. On Linux, Hay searched a 50 MB log in 5.41 ms and `rg` took 42.01 ms. For a literal search across the kernel tree, the same tools took 53.05 ms and 59.64 ms. The two were within 0.6 ms on long JSON lines. In a [separate trial](#large-files-in-folders), `rg` was faster for a rare literal across twelve large files.

These measurements use a build of Hay made after 0.16.0, including search changes that have not been released. We compiled it with Zig 0.17.1 and `zig build --release` on each machine. In 61 more runs of each version, it was within 3% of 0.16.0 on the three searches in the [README](README.md#performance). Times are **median elapsed milliseconds** unless stated otherwise. Lower is faster. Compare tools on the same machine.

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
| One file, one thread | 28,166 | 8.72 | 26.25 | 11.19 | 39.27 |
| One file, defaults | 28,166 | 4.72 | 26.79 | 5.41 | 42.01 |
| 72 files, defaults | 28,166 | 5.54 | 10.85 | 7.12 | 13.00 |

The single log was a regular file redirected to stdin. Both tools used their default parallelism except in the first row. The directory test split the same lines across 72 files and printed the file, line and column with each match.

### Linux kernel and OpenSSL

These searches cover 79,290 Linux source files (953 MB) and 4,619 OpenSSL 3.1.2 files (45 MB). The counts are matching lines. The last kernel regex has no fixed text that can rule out a file.

| Tree and query | Lines | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| Kernel, literal `PM_RESUME` | 39 | 381.30 | 473.40 | 53.05 | 59.64 |
| Kernel, `[A-Z]+_RESUME` | 2,132 | 379.85 | 473.30 | 55.09 | 61.38 |
| Kernel, `\bPM_RESUME\b` | 9 | 380.46 | 479.38 | 52.74 | 58.33 |
| Kernel, four alternatives | 92 | 380.12 | 479.91 | 60.21 | 66.59 |
| Kernel, five groups of five word characters | 719 | 462.96 | 514.19 | 87.92 | 209.18 |
| OpenSSL, `FIXME\|TODO` | 73 | 21.37 | 30.88 | 5.58 | 9.00 |
| OpenSSL, `char\|int\|long\|size_t\|void` | 101,445 | 24.74 | 32.43 | 12.82 | 16.08 |
| OpenSSL, `ssl-?3(\.[0-9]+)?` | 660 | 21.72 | 29.74 | 5.46 | 8.00 |

The four alternatives were `ERR_SYS|PME_TURN_OFF|LINK_REQ_RST|CFG_BME_EVT`. The five-group regex was `\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}`.

### Time to the first kernel match

Since 0.15.1, Hay sends the first batch of directory matches to the caller while it continues searching. For `PM_RESUME`, the wait for the first line was 379.41 ms in 0.15.0 and is now 12.22 ms on the Mac. On idli it fell from 51.73 ms to 4.23 ms. The time to finish changed little.

| Machine | Command | First line | All 39 lines and exit | CPU ms |
|---|---|---:|---:|---:|
| Mac | Hay 0.15.0 | 379.41 | 379.76 | 2258.84 |
| Mac | Hay | 12.22 | 382.54 | 2273.75 |
| Mac | `rg` | 30.39 | 465.98 | 5256.25 |
| idli | Hay 0.15.0 | 51.73 | 52.19 | 391.14 |
| idli | Hay | 4.23 | 51.95 | 391.88 |
| idli | `rg` | 6.09 | 57.61 | 610.83 |
| idli | Hay `--threads 12` | 4.06 | 46.58 | 493.13 |

For this separate test, we ran the [kernel commands](#commands-and-checks) in random order for one warmup and nine timed rounds with warm filesystem caches. We timed from launch until the reader received a complete line through a pipe and again until the process exited. We checked all 39 lines after sorting each run. File order can vary between runs.

On idli, raising the limit from the default of eight workers to twelve cut elapsed time by 10% and raised CPU time by 26%.

### Large files

The subtitle sample contains 4,640,140 lines in 134 MB. The long JSON lines occupy 103 MB and enwik8 occupies 100 MB. The first ten rows use redirected stdin. The last two select a file by name and print locations.

| Input and query | Lines | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| Subtitles, literal `Sherlock Holmes` | 20 | 4.21 | 12.43 | 5.05 | 14.52 |
| Subtitles, `Sherlock Holmes` ignoring case | 20 | 4.25 | 19.78 | 5.51 | 21.79 |
| Subtitles, five names | 20 | 4.52 | 19.99 | 5.82 | 22.64 |
| Subtitles, `\w+\s+Holmes\s+\w+` | 29 | 4.17 | 12.46 | 5.19 | 15.70 |
| Subtitles, seven groups of five word characters | 0 | 8.59 | 156.52 | 14.88 | 182.91 |
| JSON, `abc[a-z0-9]+` | 840 | 19.45 | 23.54 | 44.78 | 45.31 |
| enwik8, literal `rol` | 13,543 | 6.72 | 13.80 | 7.11 | 18.31 |
| enwik8, `cycles\|semigroups` | 347 | 4.36 | 15.32 | 5.30 | 18.92 |
| enwik8, `[A-Z][a-z]{11}ny` | 5 | 6.28 | 11.04 | 7.73 | 15.77 |
| enwik8, year/month or month/year | 1,020 | 9.46 | 21.73 | 13.31 | 29.99 |
| enwik8 by name, literal `cycles` | 346 | 6.55 | 12.15 | 7.75 | 14.38 |
| 10,169-byte Zig file by name, literal `int` | 15 | 2.42 | 3.29 | 0.559 | 1.73 |

These regexes select the five names, the seven groups of word characters and the two date formats, respectively.

```text
Sherlock Holmes|John Watson|Irene Adler|Inspector Lestrade|Professor Moriarty
\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}
(19|20)[0-9]{2}/(0[1-9]|1[012])|(0[1-9]|1[012])/(19|20)[0-9]{2}
```

### Large files in folders

Since 0.16.0, Hay splits files of at least 16 MiB across threads when you search a folder and raise the size limit with `-S`. Earlier versions read each file whole on one thread. For a regex in one 604 MB file, the time fell from 136.71 ms in 0.15.1 to 56.79 ms on the Mac and from 303.74 ms to 65.95 ms on idli. Peak memory fell from more than 580 MiB to less than 12 MiB.

| Machine | Files and search | Lines | 0.15.1 ms | Hay ms | `rg` ms | 0.15.1 MiB | Hay MiB | `rg` MiB |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| Mac | One 50 MB file, literal | 1 | 8.34 | 3.46 | 9.07 | 50.3 | 9.8 | 6.4 |
| Mac | One 50 MB file, log regex | 28,166 | 13.37 | 6.17 | 38.42 | 55.9 | 10.8 | 11.9 |
| Mac | Twelve 50 MB files, literal | 12 | 32.39 | 16.16 | 15.80 | 292.4 | 15.6 | 6.4 |
| Mac | Twelve 50 MB files, log regex | 337,992 | 45.28 | 53.10 | 66.90 | 328.6 | 15.4 | 77.2 |
| Mac | One 604 MB file, literal | 12 | 86.00 | 17.79 | 61.60 | 578.5 | 9.9 | 6.4 |
| Mac | One 604 MB file, log regex | 337,992 | 136.71 | 56.79 | 396.10 | 584.8 | 11.1 | 49.7 |
| idli | One 50 MB file, literal | 1 | 23.19 | 4.82 | 11.15 | 49.5 | 10.3 | 7.1 |
| idli | One 50 MB file, log regex | 28,166 | 30.30 | 8.26 | 58.04 | 53.3 | 11.7 | 10.6 |
| idli | Twelve 50 MB files, literal | 12 | 75.03 | 30.91 | 20.11 | 389.2 | 10.5 | 7.1 |
| idli | Twelve 50 MB files, log regex | 337,992 | 105.11 | 76.62 | 109.59 | 417.4 | 12.4 | 48.4 |
| idli | One 604 MB file, literal | 12 | 239.72 | 21.90 | 81.51 | 577.7 | 10.5 | 7.2 |
| idli | One 604 MB file, log regex | 337,992 | 303.74 | 65.95 | 639.60 | 582.0 | 11.9 | 48.3 |

Splitting does not help every search. On the Mac, the regex across twelve files took longer than in 0.15.1. In 40 more runs of each version, the median rose from 42.4 ms to 53.7 ms with output to a pipe and fell from 38.7 ms to 37.1 ms with output to `/dev/null`. For the literal across twelve files, `rg` took about two thirds as long as Hay on idli and about the same time on the Mac. Hay splits one file at a time, while `rg` searches several files at once.

CPU time was at most about twice that of 0.15.1. The largest rise was from 11 ms to 23 ms, for the regex in one 50 MB file on the Mac. For the literal across twelve files it fell, from 164 ms to 101 ms on the Mac and from 484 ms to 225 ms on idli.

The 50 MB file and the regex come from the [log test](#logs). The twelve files are copies of it, and the 604 MB file holds the same twelve copies joined together. We used the method described at the top of this report and built 0.15.1 from the source of its release. After sorting, all three commands gave identical output. Peak memory is the median maximum resident set size of three separate runs.

```sh
hay -S 1000000000 -g folder req=0499999
rg --no-config --no-heading --column -Hn -F req=0499999 folder
```

### Literal matches in a list of paths

These searches use the same million paths as the fuzzy tests. They match contiguous text and preserve input order.

| Query | Paths | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---:|---:|---:|---:|---:|
| `main` | 125,000 | 7.17 | 14.30 | 8.06 | 20.55 |
| `main` ignoring case | 375,000 | 13.15 | 30.83 | 16.58 | 44.97 |
| `module-987654` | 1 | 4.30 | 9.32 | 4.05 | 11.88 |

## Finding files with fd

The photo tree contains 32,768 empty files in 512 leaf directories. The kernel tests use the same source tree as the text searches. Both commands included hidden files, disabled ignore rules and listed regular files only.

| Tree and filter | Paths | Mac Hay | Mac `fd` | idli Hay | idli `fd` |
|---|---:|---:|---:|---:|---:|
| Photos, all files | 32,768 | 10.27 | 15.84 | 3.10 | 8.61 |
| Photos, `\.jpg$` | 16,384 | 10.27 | 16.08 | 4.59 | 9.12 |
| Photos, `[0-9]\.jpg$` | 8,192 | 10.14 | 16.12 | 5.16 | 8.92 |
| Kernel, all files | 79,290 | 34.93 | 44.18 | 10.56 | 14.43 |
| Kernel, `\.h$` | 23,532 | 32.58 | 43.70 | 10.79 | 14.77 |

### First walk on a fresh volume

On the Mac, each tool got a separate read-only APFS mount for each of seven trials. The tools took turns going first. Each walk found the same 8,192 names matching `[0-9]\.jpg$`. The clock excluded mounting and detaching the image.

| Mac walk | Hay | `fd` |
|---|---:|---:|
| First | 89.77 | 171.98 |
| Second | 9.90 | 15.80 |
| Third | 9.57 | 15.40 |

This tests the first directory walk after a mount. The backing image may have been cached. No system caches were flushed. The idli tests used warm caches only.

## Fuzzy filtering with fzf

Each command read the same list of paths from stdin and ranked the matches. All six queries returned identical sets of paths. The rankings can differ. These timings include printing the results and exclude interactive picker rendering.

| Input and query | Matches | Mac Hay | Mac `fzf` | idli Hay | idli `fzf` |
|---|---:|---:|---:|---:|---:|
| 20,000 paths, `main` | 7,500 | 2.81 | 7.99 | 2.66 | 9.74 |
| 1,000,000 paths, `main` | 375,000 | 17.87 | 294.34 | 29.55 | 292.43 |
| 1,000,000 paths, `cmpnt9zig` | 18,518 | 7.87 | 49.32 | 9.78 | 118.10 |
| 1,000,000 paths, `srcmain` | 375,000 | 20.76 | 312.48 | 35.70 | 369.18 |
| 1,000,000 paths, `main zig` | 125,000 | 10.54 | 129.23 | 14.65 | 194.19 |
| 1,000,000 paths, `987654` | 57 | 6.57 | 31.59 | 7.64 | 89.46 |

The generated list contains 1,000,000 paths (81 MB). The smaller input contains its first 20,000 paths. On the full list, fuzzy `main` and case-insensitive literal `main` both matched 375,000 paths. The case-sensitive literal matched 125,000.

## Searches with no matches

Splitting the same text across 16,384 files instead of 256 raised the time for a literal miss in Hay from 7.12 ms to 63.20 ms on the Mac and from 7.21 ms to 12.26 ms on idli. The first three inputs contain the same 166,540,010 bytes of Zig 0.17.1 library text split at line boundaries. The last two inputs are the source trees above. Every command returned zero matches.

### File names

The path query was `nonexistent_hay_zzzzz`. Hay checked each path and `fd` checked the file name.

| Tree | Mac Hay | Mac `fd` | idli Hay | idli `fd` |
|---|---:|---:|---:|---:|
| Zig, 256 files | 2.45 | 5.96 | 0.574 | 4.69 |
| Zig, 2,048 files | 2.89 | 6.00 | 0.832 | 4.50 |
| Zig, 16,384 files | 5.86 | 11.10 | 2.32 | 8.10 |
| OpenSSL | 3.99 | 7.89 | 2.39 | 5.60 |
| Kernel | 31.30 | 44.08 | 5.97 | 12.88 |

### File contents

The literal was `nonexistent_hay_zzzzz`. The regex was `\bNONEXISTENT_HAY_[0-9]{3}ZZZZZ\b`. The size tests use the same literal and byte limit in both tools. A limit of one byte excludes almost every file.

| Tree | Query or limit | Mac Hay | Mac `rg` | idli Hay | idli `rg` |
|---|---|---:|---:|---:|---:|
| Zig, 256 files | Literal | 7.12 | 11.03 | 7.21 | 8.39 |
| Zig, 256 files | Regex | 7.17 | 11.27 | 6.74 | 9.00 |
| Zig, 256 files | 1 byte | 2.46 | 5.63 | 1.77 | 3.26 |
| Zig, 256 files | 8,192 bytes | 2.46 | 5.84 | 1.79 | 4.15 |
| Zig, 2,048 files | Literal | 11.66 | 18.37 | 6.76 | 10.51 |
| Zig, 2,048 files | Regex | 12.10 | 18.73 | 6.74 | 10.81 |
| Zig, 2,048 files | 1 byte | 3.28 | 7.16 | 2.20 | 4.84 |
| Zig, 2,048 files | 8,192 bytes | 3.18 | 6.97 | 2.18 | 4.39 |
| Zig, 16,384 files | Literal | 63.20 | 86.91 | 12.26 | 20.24 |
| Zig, 16,384 files | Regex | 64.18 | 86.57 | 13.84 | 20.06 |
| Zig, 16,384 files | 1 byte | 13.42 | 25.64 | 6.07 | 14.05 |
| Zig, 16,384 files | 8,192 bytes | 13.32 | 25.59 | 5.18 | 15.15 |
| OpenSSL | Literal | 22.93 | 31.35 | 5.27 | 8.70 |
| OpenSSL | Regex | 23.09 | 31.75 | 5.44 | 9.10 |
| OpenSSL | 1 byte | 4.25 | 8.72 | 2.45 | 5.14 |
| OpenSSL | 8,192 bytes | 18.02 | 27.26 | 4.07 | 7.70 |
| Kernel | Literal | 384.35 | 472.22 | 51.22 | 57.37 |
| Kernel | Regex | 391.15 | 471.96 | 52.35 | 57.96 |
| Kernel | 1 byte | 36.19 | 60.77 | 13.23 | 15.84 |
| Kernel | 8,192 bytes | 275.21 | 356.69 | 36.13 | 38.92 |

### Fuzzy file contents

Hay also ran a fuzzy search for `candidate~^~^~^~^~^~^` across file contents. This includes walking directories and reading files. The `fzf` test above starts from an existing list of paths.

| Tree | Mac Hay | idli Hay |
|---|---:|---:|
| Zig, 256 files | 7.06 | 6.80 |
| Zig, 2,048 files | 11.89 | 5.74 |
| Zig, 16,384 files | 62.65 | 11.47 |
| OpenSSL | 22.56 | 5.00 |
| Kernel | 405.32 | 51.45 |

## Short pipes and fuzzy file searches

On idli, Hay 0.15.1 nearly halved the time for a 1 MiB regex pipe compared with 0.15.0, but took 15% longer for the 4 MiB digit search. On the Mac, the two pipe timings changed by about 3% or less. Both machines spent less time on the fuzzy search that found no matches in the 50 MB log. The build measured in this report was within 2% of 0.15.1, except for the 1 MiB pipe on idli, where it took 7% less time.

| Machine | Search | 0.14.0 | 0.15.0 | 0.15.1 | Hay |
|---|---|---:|---:|---:|---:|
| Mac | 1 MiB pipe, log regex | 2.684 | 2.702 | 2.693 | 2.680 |
| Mac | 4 MiB pipe, digit regex | 4.798 | 4.348 | 4.481 | 4.511 |
| Mac | 50 MB file, fuzzy `NEEDLE_A` (502 matches) | 10.378 | 7.508 | 7.420 | 7.397 |
| Mac | 50 MB file, fuzzy `NEEDLE_B` (no matches) | 6.968 | 7.364 | 7.017 | 6.975 |
| idli | 1 MiB pipe, log regex | 1.009 | 2.094 | 1.121 | 1.045 |
| idli | 4 MiB pipe, digit regex | 5.147 | 4.464 | 5.153 | 5.110 |
| idli | 50 MB file, fuzzy `NEEDLE_A` (502 matches) | 17.365 | 12.184 | 12.247 | 12.359 |
| idli | 50 MB file, fuzzy `NEEDLE_B` (no matches) | 11.426 | 12.943 | 11.008 | 11.206 |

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
| Mac | Zig, 256 files | 0 | 5.84 | 2.83 | 2.77 | 2.77 | 25.5 |
| Mac | Zig, 256 files | 64 | 9.36 | 2.45 | 2.52 | 2.11 | 81.2 |
| Mac | Zig, 256 files | 256 | 19.68 | 2.90 | 1.19 | 0.162 | 219.5 |
| Mac | Zig, 16,384 files | 0 | 77.10 | 70.59 | 70.89 | 70.33 | 16.1 |
| Mac | Zig, 16,384 files | 64 | 78.06 | 52.41 | 51.92 | 52.23 | 71.0 |
| Mac | Zig, 16,384 files | 256 | 86.25 | 2.63 | 1.11 | 0.153 | 212.4 |
| Mac | Kernel | 0 | 465.25 | 430.08 | 430.48 | 429.32 | 41.6 |
| Mac | Kernel | 256 | 468.58 | 357.43 | 357.97 | 354.70 | 259.9 |
| idli | Zig, 256 files | 0 | 9.85 | 5.70 | 5.56 | 5.61 | 20.4 |
| idli | Zig, 256 files | 64 | 20.65 | 6.08 | 6.14 | 4.97 | 73.9 |
| idli | Zig, 256 files | 256 | 46.24 | 3.43 | 3.11 | 0.570 | 201.6 |
| idli | Zig, 16,384 files | 0 | 15.52 | 10.73 | 10.82 | 10.98 | 17.7 |
| idli | Zig, 16,384 files | 64 | 32.16 | 8.54 | 8.84 | 8.36 | 71.2 |
| idli | Zig, 16,384 files | 256 | 65.06 | 3.45 | 3.15 | 0.416 | 202.6 |
| idli | Kernel | 0 | 61.18 | 53.82 | 52.98 | 53.53 | 27.0 |
| idli | Kernel | 256 | 133.46 | 46.60 | 47.65 | 45.12 | 223.2 |

On idli, Linux inotify counted 256 opens on the first request for 256 files at each budget. With 0, 64 and 256 MiB, each later request opened 256, 186 and 0 files respectively. That build reread every uncached file so edits could appear on the next query. Hay now keeps a summary of each uncached file in memory and opens only those that may contain a match. The session measurements in this section were made before that change.

### Typing and refreshing

These are medians of three sessions with a limit of 64 results. The first two rows time the same request from launch to its first nonempty reply and to its final reply. Later rows time each request separately. A refresh checks the file list and cached contents. The input files stayed unchanged.

**Kernel search**

| Request | Query | Mac 256 MiB | Mac 0 MiB | idli 256 MiB | idli 0 MiB |
|---|---|---:|---:|---:|---:|
| First visible reply | `PM_RESUME` | 57.57 | 463.02 | 34.49 | 62.50 |
| First complete reply | `PM_RESUME` | 467.78 | 463.02 | 136.10 | 62.50 |
| Shorten | `PM` | 2.21 | 0.287 | 3.27 | 1.62 |
| Type | `PM_` | 1.25 | 5.09 | 1.08 | 1.62 |
| Extend | `PM_RESUM` | 355.48 | 430.42 | 44.43 | 53.28 |
| Complete | `PM_RESUME` | 354.85 | 428.38 | 44.72 | 54.27 |
| Backspace | `PM_RESUM` | 354.48 | 431.49 | 44.75 | 54.51 |
| Complete again | `PM_RESUME` | 352.90 | 432.33 | 44.56 | 54.80 |
| Refresh | `PM_RESUME` | 425.45 | 462.38 | 78.75 | 58.73 |
| Repeat | `PM_RESUME` | 356.38 | 425.10 | 44.29 | 54.12 |

With the default 256 MiB budget, Hay can fill the page from cached matches for `PM` and `PM_`. The full `PM_RESUME` query returns only 39 lines, so Hay also searches uncached files.

**OpenSSL search with a 256 MiB cache**

| Request | Query | Mac | idli |
|---|---|---:|---:|
| First visible reply | `TODO` | 12.41 | 14.26 |
| First complete reply | `TODO` | 27.85 | 22.33 |
| Shorten | `TO` | 0.510 | 1.29 |
| Type | `TOD` | 0.289 | 0.507 |
| Repeat | `TOD` | 0.195 | 0.490 |
| Complete | `TODO` | 0.170 | 0.255 |
| Backspace | `TOD` | 0.150 | 0.291 |
| Complete again | `TODO` | 0.145 | 0.211 |
| Refresh | `TODO` | 3.87 | 2.47 |
| Repeat | `TODO` | 0.113 | 0.277 |

## Repeated searches in memory

The block index helps most when a query requires a rare sequence of bytes. For `PM_RESUME`, the index reduced the kernel text Hay had to search from 953 MB to about 0.3 MB. The five-group regex has no required literal, so Hay still searched all 953 MB.

The [snapshot benchmark](tests/bench_snapshot.py) loads the entire tree and builds an index in memory. It then searches the same text on one thread with and without the index. The table shows medians of nine runs including output. These times exclude setup. A fresh `hay` command reads files as it searches and has no saved index to reuse.

| Tree and query | Mac scan | Mac indexed | idli scan | idli indexed |
|---|---:|---:|---:|---:|
| Kernel, literal `PM_RESUME` | 18.06 | 0.264 | 41.11 | 0.576 |
| Kernel, `[A-Z]+_RESUME` | 27.02 | 1.68 | 49.58 | 2.56 |
| Kernel, `\bPM_RESUME\b` | 21.78 | 0.284 | 43.15 | 0.638 |
| Kernel, four alternatives | 54.83 | 1.39 | 69.78 | 2.59 |
| Kernel, five groups of five word characters | 161.94 | 160.95 | 202.64 | 210.01 |
| OpenSSL, `FIXME\|TODO` | 1.77 | 0.119 | 2.92 | 0.144 |
| OpenSSL, `char\|int\|long\|size_t\|void` | 16.18 | 16.05 | 20.59 | 17.43 |
| OpenSSL, `ssl-?3(\.[0-9]+)?` | 1.21 | 0.742 | 2.52 | 1.25 |

The setup cost matters for short sessions. The table below includes the time from launch through the first complete reply for `PM_RESUME` on the kernel and `FIXME|TODO` on OpenSSL. Each column gives its own median. The index size excludes the text itself.

| Machine | Tree | Load | Build index | First reply | Index MiB |
|---|---|---:|---:|---:|---:|
| Mac | Kernel | 480.90 | 67.11 | 551.03 | 246.75 |
| Mac | OpenSSL | 24.17 | 2.93 | 29.46 | 9.91 |
| idli | Kernel | 339.76 | 128.83 | 469.77 | 246.72 |
| idli | OpenSSL | 18.31 | 6.46 | 25.67 | 9.88 |

To reproduce these measurements, run `python3 -I tests/bench_snapshot.py zig-out/bin/hay kernel ssl --runs 9` from the repository with the [prepared trees](#inputs) named `kernel` and `ssl`. The [editor session](#hay-editor-sessions) uses a cache budget and can answer queries before indexing finishes.

## CPU time

CPU time adds the time spent by all threads in a process. It can exceed elapsed time when several cores work in parallel. On the Mac, Hay used 13.03 ms of CPU for the single log with default settings and `rg` used 24.84 ms. On the subtitle search for `Sherlock Holmes`, Hay finished sooner but used more CPU time (20.56 ms against 11.30 ms).

<details>
<summary>Median CPU milliseconds for all 67 warm command-line tests</summary>

| Search | Tool | Hay (Mac) | Tool (Mac) | Hay (idli) | Tool (idli) |
|---|---|---:|---:|---:|---:|
| Log, one file, one thread | `rg` | 6.99 | 24.38 | 10.80 | 38.79 |
| Log, one file, defaults | `rg` | 13.03 | 24.84 | 25.18 | 41.34 |
| Log, 72 files, defaults | `rg` | 14.23 | 50.10 | 30.21 | 79.57 |
| Kernel, literal `PM_RESUME` | `rg` | 2256.87 | 5028.51 | 400.71 | 623.64 |
| Kernel, `[A-Z]+_RESUME` | `rg` | 2255.22 | 4702.98 | 417.02 | 615.09 |
| Kernel, `\bPM_RESUME\b` | `rg` | 2259.60 | 4904.32 | 397.82 | 621.18 |
| Kernel, four alternatives | `rg` | 2255.13 | 4937.78 | 454.17 | 734.74 |
| Kernel, five groups of five word characters | `rg` | 4713.12 | 5308.01 | 674.61 | 2255.45 |
| OpenSSL, `FIXME\|TODO` | `rg` | 114.14 | 246.56 | 29.32 | 43.53 |
| OpenSSL, `char\|int\|long\|size_t\|void` | `rg` | 120.81 | 282.06 | 58.69 | 98.22 |
| OpenSSL, `ssl-?3(\.[0-9]+)?` | `rg` | 113.06 | 240.03 | 27.82 | 39.82 |
| Subtitles, literal `Sherlock Holmes` | `rg` | 20.56 | 11.30 | 33.91 | 14.31 |
| Subtitles, `Sherlock Holmes` ignoring case | `rg` | 22.93 | 18.81 | 38.71 | 21.52 |
| Subtitles, five names | `rg` | 24.52 | 18.89 | 40.90 | 22.16 |
| Subtitles, `\w+\s+Holmes\s+\w+` | `rg` | 21.32 | 11.42 | 34.47 | 15.29 |
| Subtitles, seven groups of five word characters | `rg` | 71.35 | 155.35 | 138.97 | 182.33 |
| JSON, `abc[a-z0-9]+` | `rg` | 18.16 | 12.73 | 50.81 | 21.99 |
| enwik8, literal `rol` | `rg` | 16.48 | 11.65 | 34.31 | 17.19 |
| enwik8, `cycles\|semigroups` | `rg` | 18.42 | 13.69 | 36.29 | 18.66 |
| enwik8, `[A-Z][a-z]{11}ny` | `rg` | 39.99 | 9.48 | 64.97 | 15.37 |
| enwik8, year/month or month/year | `rg` | 75.42 | 20.05 | 123.95 | 29.68 |
| enwik8 by name, literal `cycles` | `rg` | 23.00 | 9.95 | 44.39 | 13.91 |
| 10,169-byte Zig file by name, literal `int` | `rg` | 0.872 | 1.63 | 0.443 | 1.57 |
| Literal path, `main` | `rg` | 14.44 | 11.63 | 29.27 | 19.19 |
| Literal path, `main` ignoring case | `rg` | 16.32 | 25.94 | 41.04 | 40.52 |
| Literal path, `module-987654` | `rg` | 11.59 | 7.21 | 24.05 | 11.72 |
| Photos, all files | `fd` | 45.81 | 108.15 | 11.02 | 33.01 |
| Photos, `\.jpg$` | `fd` | 45.50 | 109.61 | 11.47 | 36.47 |
| Photos, `[0-9]\.jpg$` | `fd` | 45.63 | 108.32 | 11.44 | 36.17 |
| Kernel, all files | `fd` | 180.52 | 416.05 | 58.11 | 97.27 |
| Kernel, `\.h$` | `fd` | 171.16 | 417.64 | 58.13 | 102.69 |
| 20,000 paths, `main` | `fzf` | 1.57 | 9.24 | 3.18 | 22.31 |
| 1,000,000 paths, `main` | `fzf` | 51.73 | 413.98 | 108.63 | 749.29 |
| 1,000,000 paths, `cmpnt9zig` | `fzf` | 33.49 | 129.87 | 60.81 | 373.81 |
| 1,000,000 paths, `srcmain` | `fzf` | 83.25 | 636.14 | 192.31 | 1460.18 |
| 1,000,000 paths, `main zig` | `fzf` | 36.36 | 297.03 | 68.24 | 763.26 |
| 1,000,000 paths, `987654` | `fzf` | 28.41 | 67.55 | 45.61 | 170.02 |
| Zig, 256 files, path miss | `fd` | 0.915 | 2.60 | 0.466 | 4.77 |
| Zig, 256 files, literal miss | `rg` | 24.62 | 33.66 | 36.35 | 47.10 |
| Zig, 256 files, regex miss | `rg` | 25.13 | 33.75 | 36.73 | 48.75 |
| Zig, 256 files, miss with a limit of 1 byte | `rg` | 0.926 | 2.51 | 3.05 | 3.31 |
| Zig, 256 files, miss with a limit of 8,192 bytes | `rg` | 0.917 | 2.43 | 3.11 | 3.84 |
| Zig, 256 files, fuzzy miss | - | 25.90 | - | 35.28 | - |
| Zig, 2,048 files, path miss | `fd` | 1.32 | 3.03 | 0.694 | 5.81 |
| Zig, 2,048 files, literal miss | `rg` | 49.46 | 115.41 | 36.49 | 55.71 |
| Zig, 2,048 files, regex miss | `rg` | 49.94 | 114.09 | 37.74 | 57.47 |
| Zig, 2,048 files, miss with a limit of 1 byte | `rg` | 1.68 | 4.08 | 5.03 | 4.85 |
| Zig, 2,048 files, miss with a limit of 8,192 bytes | `rg` | 1.62 | 3.99 | 4.82 | 4.91 |
| Zig, 2,048 files, fuzzy miss | - | 50.07 | - | 35.50 | - |
| Zig, 16,384 files, path miss | `fd` | 4.24 | 8.75 | 2.22 | 11.92 |
| Zig, 16,384 files, literal miss | `rg` | 348.43 | 815.93 | 74.86 | 110.82 |
| Zig, 16,384 files, regex miss | `rg` | 356.13 | 804.79 | 78.68 | 110.92 |
| Zig, 16,384 files, miss with a limit of 1 byte | `rg` | 11.22 | 21.24 | 20.18 | 14.94 |
| Zig, 16,384 files, miss with a limit of 8,192 bytes | `rg` | 11.25 | 21.41 | 18.49 | 15.16 |
| Zig, 16,384 files, fuzzy miss | - | 347.08 | - | 72.71 | - |
| OpenSSL, path miss | `fd` | 8.70 | 15.55 | 6.05 | 10.86 |
| OpenSSL, literal miss | `rg` | 115.70 | 248.22 | 26.92 | 37.37 |
| OpenSSL, regex miss | `rg` | 116.32 | 251.96 | 27.50 | 37.98 |
| OpenSSL, miss with a limit of 1 byte | `rg` | 9.40 | 23.27 | 8.62 | 10.52 |
| OpenSSL, miss with a limit of 8,192 bytes | `rg` | 87.47 | 193.01 | 19.64 | 27.66 |
| OpenSSL, fuzzy miss | - | 113.33 | - | 25.60 | - |
| Kernel, path miss | `fd` | 164.72 | 403.41 | 46.78 | 84.18 |
| Kernel, literal miss | `rg` | 2272.40 | 5097.03 | 385.35 | 606.13 |
| Kernel, regex miss | `rg` | 2319.91 | 4977.60 | 394.39 | 611.54 |
| Kernel, miss with a limit of 1 byte | `rg` | 192.01 | 580.40 | 93.09 | 136.30 |
| Kernel, miss with a limit of 8,192 bytes | `rg` | 1624.70 | 3799.11 | 270.04 | 384.43 |
| Kernel, fuzzy miss | - | 2387.61 | - | 390.48 | - |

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
