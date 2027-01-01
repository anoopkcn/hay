# hay

`hay` searches file contents, finds files by name and ranks fuzzy matches. Use it on the command line or open the interactive picker to search files, lines and shell history.

```sh
hay main
hay main -g src
hay -e '^pub fn '
hay -p main
hay -f main
hay -fzp
git ls-files | hay -zp
```

In a terminal, `hay`, `hay -h` and `hay --help` show the same help. See [Usage](#usage) for examples of how to combine flags.

Hay runs on macOS and Linux. It uses only Zig's standard library and has no external dependencies.

Zig and C applications can use [libhay](LIBRARY.md) to search paths, file contents and in-memory records with the same code as the CLI and picker.

## Performance

We timed Hay 0.17.1 on an Apple M6 Mac and an Intel Core 5 210H machine running Linux. Each result is the median of nine runs with a new process and warm filesystem caches. The [full benchmark report](BENCHMARK.md) covers Hay 0.17.0 and lists the inputs and commands. It also includes results for [large files in folders](BENCHMARK.md#large-files-in-folders) and a [comparison with earlier versions](BENCHMARK.md#short-pipes-and-fuzzy-file-searches).

### Regex search in a 50 MB log

| Platform | `rg` (ms) | `hay`, one thread (ms) | `hay`, default (ms) |
|---|---:|---:|---:|
| Mac | 26.78 | 8.74 | 4.39 |
| Linux | 41.09 | 11.44 | 5.15 |

The log search returned 28,166 lines. `rg` searches stdin with one thread, while Hay uses several by default.

### Finding Linux kernel headers

| Platform | `fd` (ms) | `hay` (ms) |
|---|---:|---:|
| Mac | 43.39 | 32.15 |
| Linux | 14.57 | 11.03 |

### Fuzzy search for `main` in 1 million paths

| Platform | `fzf` (ms) | `hay` (ms) |
|---|---:|---:|
| Mac | 299.00 | 18.53 |
| Linux | 300.51 | 29.21 |

## How `hay` compares with `rg` commands

| Task | [ripgrep (`rg`)](https://github.com/BurntSushi/ripgrep) | `hay` |
|---|---|---|
| List files under `src/` | `rg --files src` | `hay -f -g src` |
| Search file contents under `src/` | `rg -n 'fn main' src` | `hay 'fn main' -g src` |
| Print lines containing `main` from stdin, in order | `rg -F main` | `hay main` |
| Rank fuzzy matches from stdin | No fuzzy ranking | `hay -z srcmain` |
| Search with a regular expression | `rg 'fn [a-z]+' src` | `hay -e 'fn [a-z]+' -g src` |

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

When printing matches in a terminal, Hay shows line numbers in cyan, column numbers in yellow and matches in green. Set `NO_COLOR=1` to disable color. Hay omits color for picker selections, piped or redirected output and terminals with `TERM=dumb`.

Use `-f` to search paths, `-z` to rank fuzzy matches and `-p` to pick results interactively. You can combine these flags in any order.

| Task | Print matches | Pick matches |
|---|---|---|
| Search file contents | `hay main` | `hay -p main` |
| Fuzzy search file contents | `hay -z main` | `hay -zp main` |
| Find files | `hay -f main` | `hay -fp main` |
| Fuzzy search paths | `hay -fz main` | `hay -fzp main` |
| Match a regular expression | `hay -e '^main'` | `hay -ep '^main'` |
| Ignore case | `hay -i main` | `hay -ip main` |

Use `-g` to choose where to search. It takes a file, a folder or a glob. Omit the query to list files with `hay -f` or start with an empty prompt in the picker.

```sh
hay main -g src
hay main -g src/cli/main.zig
hay main -g '*.zig'
hay main -g 'src/*.c' -g 'src/*.h'
hay -f main -g src
hay -fzp -g ~/develop
```

| Value | Hay searches |
|---|---|
| `src` | The `src` folder and everything inside it. |
| `src/main.zig` | Only that file. |
| `'*.zig'` | All Zig files, in any folder. |
| `'src/*.zig'` | All Zig files inside `src`, in any subfolder. |
| `'*test*'` | All files with `test` anywhere in their path. |
| `'**/main.*'` | Files such as `main.c` and `main.zig`, in any folder. |

A glob is a pattern that contains `*`, `?` or `[...]`. It has to match the whole path below the current folder, or below the folder named before the first wildcard. `*` matches any text, including slashes. `?` matches one character, and `[0-9]` matches one character from a set. Quote a glob so that the shell does not expand it. The shell also does not expand `~` inside quotes, so write `~/develop/'*.zig'`. If a file or folder has exactly the name you typed, Hay searches it instead of reading the name as a glob.

Repeat `-g` to search more than one place. Hay searches a file if any of the values selects it, so `-g src -g '*.md'` searches all of `src` and every Markdown file. When you combine values, they must share a folder tree, so `-g src -g ../lib` is an error. They also cannot go through symbolic links.

Hay does not open files that no value selects. A file or folder you name is searched even if it is hidden or ignored. Files that a glob finds still follow the ignore rules, and hidden files need `-H`.

When printing literal or regex matches, Hay checks the first 16 KiB of each file for a NUL byte. If it finds one, it skips the file. Otherwise, Hay searches as it reads. If a NUL byte appears later, Hay stops at the start of the line containing it. Matches on earlier lines still appear and count toward the exit status.

For a single file selected with `-g file`, Hay prints matches in file order with line and column numbers. For files of at least 3 MiB, it can use up to 12 threads. Use `--threads 1` to search on one thread. If the file changes during a search, Hay can report an error after printing some matches.

In a directory search, one worker searches each file smaller than 16 MiB. Hay searches larger files last, splitting one file at a time across threads. If a log grows while Hay reads it, the search stops at the size recorded when Hay opened it.

When printing literal or regex matches from a directory, Hay sends the first batch of results to standard output as soon as it is ready. Batches that arrive within a millisecond of each other can share a write. Workers check for waiting results before they read each file, so a match does not have to wait for the next one or for the search to end.

When printing fuzzy matches from files with `-z`, Hay only indexes files that can contain a match. The picker and sessions keep files available for later queries.

On macOS, Hay starts with up to six workers when printing directory matches for a fuzzy query, a literal or a regex with a required literal. This reduces contention when opening many small files. Hay can bring in more readers for runs of large files. Setting `--threads` overrides this starting limit.

On Linux, Hay starts with up to eight workers when printing literal and regex matches from a directory. On machines with more cores, it uses up to twelve once at least four workers have each read 1,024 files. In the [kernel search](BENCHMARK.md#time-to-the-first-kernel-match), twelve workers cut elapsed time by 11% and used 25% more CPU time than eight. Use `--threads 8` to keep the lower limit.

Literal and regex searches that print their matches read files of any size. Fuzzy searches, the picker and sessions skip files larger than 1 MiB by default, because they load whole files into memory. When a fuzzy search prints its matches, Hay reports the number of skipped files on standard error after the results. The count leaves out files with a NUL byte in the first 16 KiB, which are usually binary, and ignored and hidden files that Hay does not search. Hay prints no report when you set the limit with `-S`, and the exit status stays the same.

If you save matches to a file inside the directory you are searching, as in `hay TODO >> notes.txt`, literal and regex searches skip that file.

If Hay cannot read a single file you select with `-g`, it reports the error and exits with status 2. When searching a directory, Hay skips files and folders it cannot read and continues searching the others. When you print results, it reports how many it could not read on standard error. If it found no match, it then exits with status 2 instead of 1, because a match could be in a file it did not read.

When searching files, Hay treats LF and CRLF as line endings. A lone carriage return stays part of the text, even at the end of a file.

Files do not have to be valid UTF-8. Hay also searches text in encodings such as Latin-1 and prints matching lines unchanged. In a regex, each byte that is not valid UTF-8 counts as one character. The NUL check skips most UTF-16 text. Fuzzy searches, the picker and JSON sessions skip the entire file if it contains a NUL byte anywhere. File names do not have to be valid UTF-8 either when you search file contents. JSON sessions only search files whose names and contents are valid UTF-8.

When searching a directory, Hay skips the files excluded by `.gitignore` files, the repository's `.git/info/exclude`, your global Git ignore file and `.ignore` files. Use `-I` to turn all of these rules off. In linked Git worktrees, Hay applies the repository's shared `info/exclude` rules.

An `.ignore` file uses the same syntax as `.gitignore`. It also works outside Git repositories, and its rules override all the Git rules. For example, the line `!build/` in an `.ignore` file makes Hay search a `build` folder that Git ignores.

Your global Git ignore file only applies inside Git repositories. Hay uses the file that `core.excludesFile` names in `~/.gitconfig` or `~/.config/git/config`, and `~/.config/git/ignore` if neither sets it. If `XDG_CONFIG_HOME` is set, Hay looks in its `git` folder instead of `~/.config/git`. Hay does not look for `core.excludesFile` in a repository's own configuration, the system configuration or included files.

Quote a query that contains spaces. Put `--` before a query that starts with a dash, as in `hay -- -v`.

Hay searches piped or redirected lines without adding file names or locations. With no query it prints every input line. Use `-g .` to search the current directory even with piped input. The `--files` and `--session` options also select the filesystem.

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
| `-g`, `--glob <path>` | Search a file, a folder or the files that match a glob such as `'*.zig'`.<br>You can repeat this option. |
| `-H`, `--hidden` | Include hidden files and directories in file searches. |
| `-I`, `--no-ignore` | Do not apply `.gitignore`, `.git/info/exclude`, `.ignore` or global Git ignore rules. |
| `-i`, `--ignore-case` | Ignore ASCII case in any matching mode. |
| `-z`, `--fuzzy` | Rank fuzzy matches by score. |
| `-e`, `--regex` | Match a regular expression in input order.<br>You cannot combine this with `-z`. |
| `-R`, `--history` | Search shell history supplied newest first.<br>Fuzzy ranking favors recent commands when scores are close.<br>Incompatible with content searches. |
| `-p`, `--picker` | Open the interactive picker. Enter prints your selection. |
| `-r`, `--height <size>` | Set the picker height in rows or as a percentage of the window.<br>The default is `40%`. Use `100%` for the whole window. |
| `-S`, `--max-file-size <n>` | Skip files larger than `n` bytes.<br>Fuzzy searches, the picker and sessions default to 1 MiB.<br>Printing literal or regex matches has no default size limit. |
| `--threads <n>` | Search with at most this many threads.<br>The default depends on the search and the number of CPU cores.<br>Hay adjusts the worker count to the file size and the estimated frequency of matches.<br>The picker and sessions use a few extra threads to read input while they search. |
| `-s`, `--session` | Read queries from stdin.<br>By default file search separates replies with a blank line. |
| `-j`, `--json` | Use one session for file paths and grep.<br>Send one JSON object per line.<br>Grep sessions always use JSON. |
| `-m`, `--grep-memory <MiB>` | Set a cache budget in MiB for source text, indexes and summaries.<br>By default Hay keeps only summaries. Set this to 0 to disable both caches. |
| `-h`, `--help` | Print the help. |
| `-V`, `--version` | Print the version. |

Combine short options in any order after one dash. For example, `hay -ip test` opens the picker with a case-insensitive query. Both `hay -i test -g src` and `hay --glob=src -i test` print matches under `src/`.

Only one option in a group can take a value. Put the value after a space or an equals sign. To start a JSON session with a 512 MiB cache and a 2 MiB file limit, use `hay -sjm 512 -S 2097152`.

The picker needs a terminal. Without `-p`, Hay prints all matches. When reading stdin, Hay adds a final newline if the last line lacks one. If a later read fails, some output may already have been written.

```sh
hay -z 'zig std mem' | head
```

A session reads its queries from stdin, so omit the query and `--picker`. Plain path sessions default to literal matching. Use `-z` for fuzzy matching, `-e` for a regular expression and `-i` to ignore ASCII case.

In a JSON session, `offset` tells Hay how many results to skip and `limit` sets the page size from 1 to 128. The defaults are 0 and 128. For example, repeat a search with `"offset": 128` to get the second page at the default size.

The final reply includes the match count in `total` for both file searches and grep. Replies with `"done": false` can show an early page while Hay is still searching. They omit the count and the order can change. If any files are uncached, fuzzy grep also returns `count` for compatibility with earlier clients.

By default, JSON grep sessions keep up to 32 MiB of file summaries in memory. Hay reads the source text as needed. A summary can rule out a literal or regex match if the file's size, timestamps and inode are unchanged. Summaries do not speed up fuzzy queries or text shorter than three characters.

Use `-m 0` to skip summaries too. Set a positive budget with `-m` or the request field `grep_memory` to cache source text and line indexes for faster repeated searches. Summaries for files that do not fit can use up to half of that budget. File names, metadata, search buffers and the current results use additional memory.

Paging works at every budget. When files are uncached, Hay keeps the number of literal or regex matches per file for the current query. It reads the files needed for the requested page, with cached matches first. For fuzzy grep, Hay keeps up to 8192 ranked locations at a time and searches again to reach later matches.

After edits, send `"refresh": true` with `"offset": 0` to update the file list and restart paging. If Hay detects a change while reading a page, it retries the search once. If the page is still unavailable, the reply includes an error asking you to refresh.

Hay also remembers misses for up to eight recent literals of 3 to 64 bytes. After the same metadata checks, it can reuse a miss for a repeated query or a longer one that contains it. For example, a file without `twitter` cannot contain `twitter.com` under the same case setting.

When a grep request refreshes the file list, Hay reuses those checks for the rest of that request. On macOS, Hay can collect the metadata for many files at once as it reads each directory. A file can change after Hay checks it. The next query checks uncached files again before skipping them based on their summaries. Send another refresh to pick up changes to cached files or the file list.

When you enable text caching, Hay can use idle time after replying to index pairs and triples of bytes within the same cache budget. Later searches can skip blocks of 64 lines that lack a required sequence. For example, `[A-Z]+_RESUME` requires `_RESUME`. Hay checks the full regex on candidate lines. A new request interrupts indexing.

Hay chooses the index size after loading the files and after each refresh. If all files fit in the cache, Hay uses 32 KiB for each group of 4096 lines it indexes. Otherwise, it uses 16 KiB per group and keeps more precise summaries of uncached files when the budget allows.

Hay also remembers which blocks might contain certain regex patterns as it searches. For example, `\d{2}:\d{2}:\d{2}` and `:\d{2}:\d{2}` both require two digits between colons. Once Hay has checked a group of 4096 lines for that sequence, either query can skip blocks where it was absent. Hay keeps up to four of these summaries per group within the session's cache budget.

Each grep result includes up to 4096 bytes of the line in `text`. The `matches` array lists only the highlighted bytes in that preview. Both `matches` and the preview's `offset` count bytes from zero at the start of the full line. Hay omits `offset` when it is zero. The first byte of the line is column 1.

### File sessions with a fixed list

Start `hay -g ~/develop --session` and keep the process open. Hay scans the directory once, then searches the paths in memory. The default is the current directory. Each line on stdin is a new query.

```sh
printf 'main\nREADME\n' | hay -g ~/develop --session
```

Hay replies in order. Each reply contains up to 128 paths, one per line without color, followed by a blank line. Fuzzy matches appear in ranked order. Literal and regex matches appear in discovery order. No matches produce just the blank line. An empty query returns the first 128 paths in discovery order. The query limits are the same as in the picker. An oversized query, a query containing a NUL byte or an invalid pattern produces an empty reply and a diagnostic on stderr. The next query still works.

The list stays fixed for the life of the process. Restart it to see created, renamed or deleted files and changes to ignore rules. Closing stdin ends the session. Hay saves nothing to disk. Ordinary file searches still scan on every launch.

This Lua example sends two queries to one job. Neovim can split a line across callbacks, so the example keeps the unfinished part until the next callback.

```lua
local paths, tail = {}, ""
local job = vim.fn.jobstart({ "hay", "-g", vim.fn.expand("~/develop"), "--session" }, {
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

The search library lives in [`src/libhay/`](src/libhay/) and the command-line interface in [`src/cli/`](src/cli/). The benchmark and CPU check live directly under `src/`.

After `zig build`, run `python3 -I tests/cli.py zig-out/bin/hay` to check the interface, filters and installer. These checks use the Python standard library and local fixtures.

To compare two speed-optimized builds, generate the [benchmark log and path list](BENCHMARK.md#inputs). Run the comparison with Python 3.11 or later.

```sh
zig build --release
python3 -I tests/bench_performance.py /path/to/old/hay zig-out/bin/hay log.txt paths.txt --runs 17
```

The script checks output and exit status before timing each command. It warms both builds, alternates their order and reports median elapsed time, median CPU time and the 90th percentile of elapsed time in milliseconds.

The tests include a fuzzy search with no matches in the full log and a regex search on the first 1 MiB of the log. Pipe timings include `cat`. Use `--pipes-only` to run just the pipe tests.

The session tests compare completed JSON replies and time each request through the final reply. The first request includes startup. The idle tests wait 60 ms between requests and exclude that wait from the timings. Use `--sessions-only` to run just the session tests.

To compare launching a fresh process with keeping one open, run the session benchmark on a directory and queries you use.

```sh
zig build --release
python3 -I tests/bench_session.py zig-out/bin/hay ~/develop main README haysrcmain
```

The benchmark times each query through the blank line that ends its reply. The launch column includes startup and a directory scan. The in-memory column measures each query once after the scan, and the repeat column measures the same query again. All three include pipe traffic. The benchmark excludes editor rendering.

To measure [how much work the block index saves](BENCHMARK.md#repeated-searches-in-memory), use the [prepared kernel and OpenSSL trees](BENCHMARK.md#inputs).

```sh
python3 -I tests/bench_snapshot.py zig-out/bin/hay kernel ssl --runs 9
```

The script checks that Hay, `rg` and both snapshot searches return the same lines and columns. Compare `Fresh Hay` with `Fresh rg` for the time to launch each command, read the files and deliver all matches. Compare `RAM scan` with `RAM index` to measure how much time skipping blocks saves on the same data in memory. Both in-memory searches use one thread. The benchmark reports the cost of loading and indexing the entire tree separately. An editor session can search while its index is incomplete.

To compare fuzzy grep with ripgrep, run the following on a UTF-8 source tree with `rg` on your path.

```sh
python3 -I tests/bench_grep.py zig-out/bin/hay src rdfl readfilealloc --limit 32
```

Before timing a query, the script checks that both commands find the same files, line numbers and matching text. It uses ripgrep's `--null` output for this check so that file names can contain colons. It translates `rdfl` to the case-insensitive pattern `r.*d.*f.*l` for ripgrep. Both fresh commands print all results, and Hay also ranks them. Session timings separate initial loading, adding the last character to a query, and repeating that query. They include pipe traffic and JSON decoding and exclude Neovim rendering.

The typing table from `zig build bench` shows the search time for each keystroke. Compare `adaptive` with `narrowed` to see the effect of caching scores. Both search the previous matches. The `full` column starts each search from all lines.

To publish a release, set the version in `build.zig.zon` and push a tag of the same version, such as `v0.2.0`. The release workflow runs the tests, builds the archives and attaches them to a GitHub release, which is where `install.sh` gets them.

## License

hay is released under the MIT license. See [LICENSE](LICENSE).
