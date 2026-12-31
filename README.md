# hay

`hay` is an extremely fast command-line search tool. Like `rg` but faster.

`hay` is a fuzzy picker for files and lines, and it can search the shell history. Like `fzf` but faster.

`hay` is a finder for entries in your file system. Like `fd` but faster.

```sh
hay main
hay main --in src
hay -e '^pub fn '
hay -p main
hay -f main
hay -fzp
git ls-files | hay -zp
```

In a terminal, `hay`, `hay -h` and `hay --help` show the same help. See [Usage](#usage) for examples of how to combine flags.

Hay runs on macOS and Linux. It uses only Zig's standard library and has no external dependencies.

## Performance

| Benchmark | rg 16.0.0 | Hay 0.11.2 |
|---|---:|---:|
| [Blood's regex search on a 50 MB log](https://github.com/anomalyco/blood-benchmarks/blob/510e46f8465c8fdc10e6c19ef990510a5fadd637/results/v0.0.17/cli-suite.json#L3628-L3684), one thread each | 24.0 ms | 7.07 ms |
| The same search with default settings | 24.0 ms | 2.26 ms |
| The same search with the log split across 72 files | 8.99 ms | 3.08 ms |

Both tools found the same 28,166 lines in all three tests. With default settings, Hay used 12 threads to search the single log and `rg` used one. In the folder test, both tools searched files in parallel and printed the same file, line and column for every match.

The first row limits each tool to one search thread.

```sh
hay --threads 1 -e 'svc-(0[0-9]|1[0-5]).*ms=[89][0-9]{2}' < log.txt
rg -j1 'svc-(0[0-9]|1[0-5]).*ms=[89][0-9]{2}' < log.txt
```

The next table compares fuzzy ranking in Hay and [fzf](https://github.com/junegunn/fzf). Both tools returned the same paths for each query, though the order can differ. These timings measure filtering a list of paths, so they exclude interactive picker response time.

| Fuzzy search | fzf 0.77.0 | Hay 0.11.2 |
|---|---:|---:|
| `main` in 1 million file paths | 267 ms | 10.8 ms |
| `cmpnt9zig` in 1 million file paths | 46.7 ms | 5.66 ms |
| `main` in 20,000 file paths | 6.96 ms | 1.39 ms |

The first fuzzy search reads one million paths from `paths.txt`.

```sh
hay -z main < paths.txt
fzf --filter=main < paths.txt
```

Both tables use the [Hay 0.11.2 release](https://github.com/anoopkcn/hay/releases/tag/v0.11.2) for macOS arm64 on a 12-core Apple M6. The [input generators](https://github.com/anoopkcn/hay/blob/cde933506c1417bb3a6b6f310974752b7eb24444/README.md?plain=1#L55-L78) produce the log and the paths. The smaller fuzzy search uses the first 20,000 paths.

A C program alternated the tools and measured elapsed time from process launch to exit with output sent to `/dev/null`. Each tool ran three sets of 100 searches per regex test and three sets of 50 per fuzzy test. Each cell shows the median of the three set medians.

## How `hay` compares with `rg`

| Task | hay | [ripgrep (`rg`)](https://github.com/BurntSushi/ripgrep) |
|---|---|---|
| List files under `src/` | `hay -f --in src` | `rg --files src` |
| Search file contents under `src/` | `hay 'fn main' --in src` | `rg -n 'fn main' src` |
| Print lines containing `main` from stdin, in order | `hay main` | `rg -F main` |
| Rank fuzzy matches from stdin | `hay -z srcmain` | No fuzzy ranking |
| Search with a regular expression | `hay -e 'fn [a-z]+' --in src` | `rg 'fn [a-z]+' src` |

## Install

The install script downloads the latest release for your system and installs it as `~/.local/bin/hay`. It checks the archive against the published SHA-256 checksum and verifies that the new binary can print its version before replacing an existing installation. Run the same command again later to update.

```sh
curl -fsSL https://raw.githubusercontent.com/anoopkcn/hay/HEAD/install.sh | sh
```

To install into another directory, set `HAY_INSTALL_DIR`:

```sh
curl -fsSL https://raw.githubusercontent.com/anoopkcn/hay/HEAD/install.sh | HAY_INSTALL_DIR=/usr/local/bin sh
```

There are releases for Linux and macOS on `x86_64` and `aarch64`. You can also download an archive from the [releases page](https://github.com/anoopkcn/hay/releases) and unpack it yourself.

### Build from source

Building hay needs [Zig](https://ziglang.org/download/) 0.17.1.

```sh
git clone https://github.com/anoopkcn/hay.git
cd hay
zig build --release --prefix ~/.local
```

This installs the binary as `~/.local/bin/hay`. Without `--prefix`, the binary is written to `zig-out/bin/hay`.

A native build targets the CPU of the build machine. The default `x86_64` archives work without AVX2. On newer x86 machines, you can request the `x86_64_v3` archive for wider vector searches. The installer checks CPU and operating system support before replacing Hay. If the check fails, use the default archive.

```sh
curl -fsSL https://raw.githubusercontent.com/anoopkcn/hay/HEAD/install.sh | HAY_CPU=x86_64_v3 sh
```

If you unpack an `x86_64_v3` archive yourself, run the included `./hay-check-cpu` first. Use the optimized binary only if the check exits with status zero.

hay is tested on an Apple Silicon Mac and on x86_64 Linux.

## Usage

```sh
hay [options] [query]
```

By default, Hay searches file contents under the current directory and prints matching lines with their file, line and column. Matching is literal and case-sensitive. The positional argument is always a query, even when a file or directory has the same name.

Use `-f` to search paths, `-z` to rank fuzzy matches and `-p` to pick results interactively. You can combine these flags in any order.

| Task | Print matches | Pick matches |
|---|---|---|
| Search file contents | `hay main` | `hay -p main` |
| Fuzzy search file contents | `hay -z main` | `hay -zp main` |
| Find files | `hay -f main` | `hay -fp main` |
| Fuzzy search paths | `hay -fz main` | `hay -fzp main` |
| Match a regular expression | `hay -e '^main'` | `hay -ep '^main'` |
| Ignore case | `hay -i main` | `hay -ip main` |

Use `--in` to search one file or a directory and its subdirectories. With `-f`, the path must be a directory. Omit the query to list files with `hay -f` or start with an empty prompt in the picker.

```sh
hay main --in src
hay main --in src/main.zig
hay -f main --in src
hay -fzp --in ~/develop
```

When you print literal or regex matches with `--in file`, Hay applies a size limit only if you set `-S`. Hay prints matches in file order with line and column numbers. For files of at least 3 MiB, it can use up to 12 threads. Hay samples the first KiB to decide whether to save sparse matches while it validates the file. It keeps up to 8 MiB of these matches and rereads sections that exceed their share of that space. If the file changes during validation, Hay reports an error. Use `--threads 1` to search on one thread.

On macOS, Hay starts with up to six workers when printing directory matches for a literal or a regex with a required literal. This reduces contention when opening many small files. Hay can bring in more readers for runs of large files. Setting `--threads` overrides this starting limit.

If Hay cannot read a file you select with `--in`, it reports the error and exits with status 2. When searching a directory, Hay skips unreadable files and continues searching the others.

When searching files, Hay treats LF and CRLF as line endings. A lone carriage return stays part of the text, even at the end of a file.

In linked Git worktrees, Hay applies the repository's shared `info/exclude` rules. Use `-I` to skip those rules and `.gitignore` files.

Quote a query that contains spaces. Put `--` before a query that starts with a dash, as in `hay -- -v`.

Hay searches piped or redirected lines without adding file names or locations. With no query it prints every input line. Use `--in .` to search the current directory even with piped input. The `--files` and `--session` options also select the filesystem.

```sh
git ls-files | hay main
git ls-files | hay -zp
git switch "$(git branch --format='%(refname:short)' | hay -p)"
hay main < messages.txt
```

### Picker keys

The initial picker query must be valid UTF-8. Control characters in the query keep their original meaning. For example, the picker displays a literal tab as `^I` and searches for the tab.

The right side of the prompt shows the number of marked items, the match count and the flags that set the search mode, such as `-zi`. A literal search of file contents or stdin has no flags to show. A count of `2/23` means that two of the 23 files or lines match the query. A `+` marks each item you select with Tab. The marked count includes items hidden by the current query. In a narrow window the prompt drops the flags first, then the match count.

An ellipsis shows where a line is cut. Content matches are listed without their indentation, and Enter prints them unchanged.

| Key | Action |
|---|---|
| Enter | Print the marked lines, or the current line when none is marked, and exit. |
| Esc, Ctrl-C | Exit without printing anything. |
| Up, Ctrl-P | Move to the previous line. |
| Down, Ctrl-N | Move to the next line. |
| PgUp, PgDn | Move by a page. |
| Tab | Mark or unmark the current line, and move down. |
| Shift-Tab | Mark or unmark the current line, and move up. |
| Left, Ctrl-B | Move left in the query. |
| Right, Ctrl-F | Move right in the query. |
| Home, Ctrl-A | Move to the start of the query. |
| End, Ctrl-E | Move to the end of the query. |
| Backspace | Delete the character before the cursor. |
| Delete, Ctrl-D | Delete the character under the cursor. |
| Ctrl-U | Delete from the start of the query to the cursor. |
| Ctrl-W | Delete the word before the cursor. |
| Ctrl-L | Draw the interface again, for when other output has written over it. |

Enter prints marked lines in input order, even when the current query has no matches. When you move to a line, the cursor follows that line as more results arrive. Editing the query returns the cursor to the best match.

### Options

| Option | Meaning |
|---|---|
| `-f`, `--files` | Search file paths under the selected directory.<br>Omit the query to list all paths. |
| `--in <path>` | Search inside a file or directory. |
| `-H`, `--hidden` | Include hidden files and directories in file searches. |
| `-I`, `--no-ignore` | Skip `.gitignore` and `.git/info/exclude` rules. |
| `-i`, `--ignore-case` | Ignore ASCII case in any matching mode. |
| `-z`, `--fuzzy` | Rank fuzzy matches by score. |
| `-e`, `--regex` | Match a regular expression in input order.<br>You cannot combine this with `-z`. |
| `-R`, `--history` | Search shell history supplied newest first.<br>Fuzzy ranking favors recent commands when scores are close.<br>Incompatible with content searches. |
| `-p`, `--picker` | Open the interactive picker. Enter prints your selection. |
| `-r`, `--height <size>` | Set the picker height in rows or as a percentage of the window.<br>The default is `40%`. Use `100%` for the whole window. |
| `-S`, `--max-file-size <n>` | Skip files larger than `n` bytes.<br>Directory searches, fuzzy searches, the picker and sessions default to 1 MiB.<br>Printing literal or regex matches from a single file has no default size limit. |
| `--threads <n>` | Search with at most this many threads.<br>The default depends on the search and the number of CPU cores.<br>Hay adjusts the worker count to the file size and the estimated frequency of matches.<br>The picker and sessions use a few extra threads to read input while they search. |
| `-s`, `--session` | Read queries from stdin.<br>By default file search separates replies with a blank line. |
| `-j`, `--json` | Use one session for file paths and grep.<br>Send one JSON object per line.<br>Grep sessions always use JSON. |
| `-m`, `--grep-memory <MiB>` | Set the text and index budget for grep sessions.<br>The default is 256. |
| `-h`, `--help` | Print the help. |
| `-V`, `--version` | Print the version. |

Combine short options in any order after one dash. For example, `hay -ip test` opens the picker with a case-insensitive query. Both `hay -i test --in src` and `hay --in=src -i test` print matches under `src/`.

Only one option in a group can take a value. Put the value after a space or an equals sign. To start a JSON session with a 512 MiB cache and a 2 MiB file limit, use `hay -sjm 512 -S 2097152`.

The picker needs a terminal. Without `-p`, Hay prints all matches. When reading stdin, Hay adds a final newline if the last line lacks one. If a later read fails, some output may already have been written.

```sh
hay -z 'zig std mem' | head
```

A session reads its queries from stdin, so omit the query and `--picker`. Plain path sessions default to literal matching. Use `-z` for fuzzy matching, `-e` for a regular expression and `-i` to ignore ASCII case.

In a JSON grep session, Hay caches file contents and their line indexes up to the `--grep-memory` budget. Set `-m 0` to search files directly. While filling the cache, Hay searches files that do not fit as it reads them. Cached literal or regex hits come first. On later queries Hay skips uncached files if those hits fill the page. Otherwise, it rereads uncached files even for a repeated query. Send `"refresh": true` in a request to update the file list and check cached contents for changes.

Each grep result includes up to 4096 bytes of the line in `text`. The `matches` array lists only the highlighted bytes in that preview. Both `matches` and the preview's `offset` count bytes from zero at the start of the full line. Hay omits `offset` when it is zero. The first byte of the line is column 1.

### File sessions with a fixed list

Start `hay --in ~/develop --session` and keep the process open. Hay scans the directory once, then searches the paths in memory. The default is the current directory. Each line on stdin is a new query.

```sh
printf 'main\nREADME\n' | hay --in ~/develop --session
```

Hay replies in order. Each reply contains up to 128 paths, one per line without color, followed by a blank line. Fuzzy matches appear in ranked order. Literal and regex matches appear in discovery order. No matches produce just the blank line. An empty query returns the first 128 paths in discovery order. The query limits are the same as in the picker. An oversized query, a query containing a NUL byte or an invalid pattern produces an empty reply and a diagnostic on stderr. The next query still works.

The list stays fixed for the life of the process. Restart it to see created, renamed or deleted files and changes to ignore rules. Closing stdin ends the session. Hay saves nothing to disk. Ordinary file searches still scan on every launch.

This Lua example sends two queries to one job. Neovim can split a line across callbacks, so the example keeps the unfinished part until the next callback.

```lua
local paths, tail = {}, ""
local job = vim.fn.jobstart({ "hay", "--in", vim.fn.expand("~/develop"), "--session" }, {
  on_stdout = function(_, data)
    data[1] = tail .. data[1]
    tail = table.remove(data)
    for _, line in ipairs(data) do
      if line == "" then
        vim.print(paths)
        paths = {}
      else
        table.insert(paths, line)
      end
    end
  end,
})
assert(job > 0)
vim.fn.chansend(job, "main\n")
vim.fn.chansend(job, "README\n")
vim.fn.chanclose(job, "stdin")
```

Keep the channel open while the picker is in use. Send the full query on each edit. Hay narrows the previous matches as you type and retains eight recent result pages for queries you revisit.

### Exit status

| Status | Meaning |
|---|---|
| 0 | Hay printed a selection, a match, help or the version. Sessions return 0 at the end of stdin. |
| 1 | No line matched, or none was selected. |
| 2 | An error occurred. |
| 130 | The user cancelled with Esc or Ctrl-C. |

### Search the shell history with Ctrl-R

The functions below bind Hay to Ctrl-R and pass each command to `--history` once, newest first. What you typed before pressing Ctrl-R becomes the query. Enter puts the selected command on the command line without running it, and Esc leaves the command line as it was.

Hay uses input order to estimate recency. The first line gets eight extra points. The bonus drops by one point at lines 2, 4, 8 and so on, reaching zero at line 256. A stronger match can still outrank a more recent command. Ties go to the earlier line. Paths earn no file name bonus.

In history searches, a contiguous match just after an option's leading `-` or `--` earns the same bonus as a match at the start of a word. For example, `release` matches `zig build --release` and `lb show release-note` equally well, so the more recent command comes first.

For zsh, add this to `~/.zshrc`:

```zsh
hay-history-widget() {
  local selected num ret
  selected=$(fc -rl 1 |
    awk '{ cmd = $0; sub(/^ *[0-9]+[*]? +/, "", cmd); if (!seen[cmd]++) print }' |
    hay -p --history -- "${LBUFFER//$'\n'/ }")
  ret=$?
  if [[ -n $selected ]]; then
    num=${selected[(w)1]}
    zle vi-fetch-history -n ${num%'*'}
  fi
  zle reset-prompt
  return $ret
}
zle -N hay-history-widget
bindkey '^R' hay-history-widget
```

Each line in the list starts with its history number. The function fetches the command by that number, so a command of several lines comes back intact. A digit in the query can match the number as well as the command.

For bash 4 or later, add this to `~/.bashrc`:

```bash
__hay_history() {
    local selected
    selected=$(HISTTIMEFORMAT='' history |
        awk '{ sub(/^ *[0-9]+[* ] /, ""); line[NR] = $0 }
             END { for (i = NR; i > 0; i--) if (!seen[line[i]]++) print line[i] }' |
        hay -p --history -- "${READLINE_LINE//$'\n'/ }") || return
    READLINE_LINE=$selected
    READLINE_POINT=${#READLINE_LINE}
}
bind -x '"\C-r": __hay_history'
```

If another tool binds Ctrl-R in the same file, as fzf's shell integration does, put the function after it, because the later binding wins.

## Development

```sh
zig build                                # debug build in zig-out/bin/hay
zig build test                           # run the tests
zig build bench -- <file> [query...]     # time searches over a file of lines
zig build release                        # pack a binary for each platform in zig-out/releases
```

The source is in `src`. After `zig build`, run `python3 -I tests/cli.py zig-out/bin/hay` to check the interface, filters and installer. These checks use the Python standard library and local fixtures.

To compare two speed-optimized builds, generate the log and the million paths from the [performance section](#performance). Run the comparison with Python 3.11 or later.

```sh
zig build --release
python3 -I tests/bench_performance.py /path/to/old/hay zig-out/bin/hay log.txt paths.txt --runs 17
```

The script checks output and exit status before timing each command. It warms both builds, alternates their order and reports median elapsed time, median CPU time and the 90th percentile of elapsed time in milliseconds. Pipe measurements include `cat`. The session tests compare completed JSON replies and time each request through the final reply. The first request includes startup. The idle tests wait 60 ms between requests and exclude that wait from the timings. Use `--pipes-only` or `--sessions-only` to run a subset.

To compare launching a fresh process with keeping one open, run the session benchmark on a directory and queries you use.

```sh
zig build --release
python3 -I tests/bench_session.py zig-out/bin/hay ~/develop main README haysrcmain
```

The benchmark times each query through the blank line that ends its reply. The launch column includes startup and a directory scan. The in-memory column measures each query once after the scan, and the repeat column measures the same query again. All three include pipe traffic. The benchmark excludes editor rendering.

To compare fuzzy grep with ripgrep, run the following on a UTF-8 source tree with `rg` on your path.

```sh
python3 -I tests/bench_grep.py zig-out/bin/hay src rdfl readfilealloc --limit 32
```

Before timing a query, the script checks that both commands find the same files, line numbers and matching text. It uses ripgrep's `--null` output for this check so that file names can contain colons. It translates `rdfl` to the case-insensitive pattern `r.*d.*f.*l` for ripgrep. Both fresh commands print all results, and Hay also ranks them. Session timings separate initial loading, adding the last character to a query, and repeating that query. They include pipe traffic and JSON decoding and exclude Neovim rendering.

The typing table from `zig build bench` shows the search time for each keystroke. Compare `adaptive` with `narrowed` to see the effect of caching scores. Both search the previous matches. The `full` column starts each search from all lines.

To publish a release, set the version in `build.zig.zon` and push a tag of the same version, such as `v0.2.0`. The release workflow runs the tests, builds the archives and attaches them to a GitHub release, which is where `install.sh` gets them.

## License

hay is released under the MIT license. See [LICENSE](LICENSE).
