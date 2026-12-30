# hay

`hay` is an extremely fast command-line search tool. Like `rg` but faster.
`hay` also includes a fuzzy picker for files and lines, and it can search the shell history. Like `fzf` but faster.
`hay` also find entries in your file system. Like `fd` but faster.

```sh
hay 'main'
hay -d src 'main'
hay -e '^pub fn '
hay -p 'main'
hay --files 'main'
git ls-files | hay -p
```

Run `hay` for help.

`hay` has no dependencies and uses only Zig's standard library and runs on macOS and Linux.

## Performance

| Benchmark | rg 16.0.0 | Hay 0.9.2 |
|---|---:|---:|
| [Blood's regex search on a 50 MB log](https://github.com/anomalyco/blood-benchmarks/blob/510e46f8465c8fdc10e6c19ef990510a5fadd637/results/v0.0.17/cli-suite.json#L3628-L3684), one core | 24.5 ms | 7.31 ms |
| The same search with default settings (hay uses 12 cores) | 24.8 ms | 2.39 ms |
| The same search in a folder, with the log split into 72 files | 9.27 ms | 3.08 ms |

`rg` searches a single file on one core. In the folder search, which also uses default settings, both tools search several files at once.

The one-core row compares these two commands:

```sh
hay --threads 1 -e 'svc-(0[0-9]|1[0-5]).*ms=[89][0-9]{2}' < log.txt
rg -j1 'svc-(0[0-9]|1[0-5]).*ms=[89][0-9]{2}' < log.txt
```

In each row, both tools printed the same lines. Times are medians of 100 local runs on a 12-core Apple M6 with output sent to `/dev/null`. The single log was redirected to stdin. In the folder search, both tools also printed the file, line and column of each match. A small C program started each process and alternated between the tools. Each row is from the middle of three sets of runs.

This table compares fuzzy ranking in hay and [fzf](https://github.com/junegunn/fzf):

| Fuzzy search | fzf 0.77.0 | Hay 0.9.2 |
|---|---:|---:|
| `main` in 1 million file paths | 267 ms | 11.1 ms |
| `cmpnt9zig` in 1 million file paths | 47.1 ms | 5.88 ms |
| `main` in 20,000 file paths | 7.15 ms | 1.53 ms |

The first row compares these two commands:

```sh
hay -f main < paths.txt
fzf --filter=main < paths.txt
```

Both tools use several cores and matched the same lines, though they may rank them in a different order. Times are medians of 50 runs on a generated list of paths, measured in the same way as the table above. They do not show how fast the interactive pickers respond.

## How `hay` compares with `rg`

| Task | hay | [ripgrep (`rg`)](https://github.com/BurntSushi/ripgrep) |
|---|---|---|
| List files under `src/` | `hay --files -d src` | `rg --files src` |
| Search file contents under `src/` | `hay -d src 'fn main'` | `rg -n 'fn main' src` |
| Print lines containing `main` from stdin, in order | `hay main` | `rg -F main` |
| Rank fuzzy matches from stdin | `hay -f srcmain` | No fuzzy ranking |
| Search with a regular expression | `hay -ed src 'fn [a-z]+'` | `rg 'fn [a-z]+' src` |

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

A build from source uses every vector instruction your CPU has. The `x86_64` release binaries are built to run on any `x86_64` CPU, so they do not use AVX2. On the Intel laptop this was measured on, that made searches up to 20% slower.

hay is tested on an Apple Silicon Mac and on x86_64 Linux.

## Usage

```sh
hay [options] query
hay -p [options] [query]
hay --files [options] [query]
```

Hay prints matching lines from files under the current directory. The query is the text to find, even if a file or directory has the same name. Use `-d` to choose a search directory, `--file` to search one file or `--files` to search paths.

| Command | What it does |
|---|---|
| `hay` | Show help in a terminal. |
| `hay main` | Print lines containing `main` with their file, line and column. |
| `hay -d src main` | Limit the search to files under `src/`. |
| `hay --file src/main.zig main` | Search only `src/main.zig`. |
| `hay -i main` | Match `main`, `Main` and `MAIN`. |
| `hay -e '^pub fn '` | Print lines that start with `pub fn `. |
| `hay -f rdcfg` | Rank fuzzy matches such as `readConfig(value)`. |
| `hay -p main` | Open the picker with `main` in the prompt. |
| `hay --files -d src` | List file paths under `src/`. |
| `hay --files -fp mnz` | Pick a file by fuzzy matching its path. |
| `hay -- -v` | Print lines containing `-v`. |

Quote a query that contains spaces. Put `--` before a query that starts with a dash. Use `hay -p` to start with an empty prompt. Press Enter to print the selection.

Hay searches piped or redirected lines without adding file names or locations. With no query it prints every input line. Use `-d .` to search the current directory even with piped input. The `--file`, `--files` and `--session` options also select the filesystem.

```sh
git ls-files | hay main
git switch "$(git branch --format='%(refname:short)' | hay -p)"
hay main < messages.txt
```

### Keys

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

Marks survive changes to the query, and marked lines are printed in input order. When you move to a line, the cursor follows that line as more results arrive. Editing the query returns the cursor to the best match.

### Options

| Option | Meaning |
|---|---|
| `-d`, `--dir <path>` | Search a directory.<br>The default is the current directory when stdin is a terminal. |
| `--files` | Search paths under the selected directory.<br>Omit the query to list all paths. |
| `--file <path>` | Search one file and include locations.<br>You cannot combine this with `-d`. |
| `-f`, `--fuzzy` | Rank fuzzy matches by score. |
| `-e`, `--regex` | Match a regular expression in input order.<br>You cannot combine this with `-f`. |
| `-i`, `--ignore-case` | Ignore ASCII case in any matching mode. |
| `-S`, `--max-file-size <bytes>` | Skip larger files when searching contents.<br>The default is 1048576. |
| `--threads <n>` | Search with at most this many threads.<br>The default depends on the search and the number of CPU cores.<br>The picker and sessions use a few more threads,<br>because they read input while they search. |
| `-m`, `--grep-memory <MiB>` | Set the text and index budget for grep sessions.<br>The default is 256. |
| `-s`, `--session` | Read queries from stdin.<br>By default file search separates replies with a blank line. |
| `-j`, `--json` | Use one session for file paths and grep.<br>Send one JSON object per line.<br>Grep sessions always use JSON. |
| `-H`, `--hidden` | Include hidden files and directories in file searches. |
| `-I`, `--no-ignore` | Skip `.gitignore` and `.git/info/exclude` rules. |
| `-p`, `--picker` | Open the interactive picker. Enter prints your selection. |
| `-r`, `--height <rows>` | Draw on this many rows, or on a share of the window<br>such as `40%`, which is the default.<br>`100%` takes the whole window. |
| `-R`, `--history` | Use fuzzy ranking for shell history given newest first.<br>Ties go to the earlier line, and paths earn no file name bonus.<br>Incompatible with content searches. |
| `-V`, `--version` | Print the version. |
| `-h`, `--help` | Print the help. |

Combine short options in any order after one dash. For example, `hay -ip test` opens the picker with a case-insensitive query. Both `hay -id src test` and `hay -di=src test` print matches under `src/`.

Only one option in a group can take a value. Put the value after a space or an equals sign. To start a JSON session with a 512 MiB cache and a 2 MiB file limit, use `hay -sjm 512 -S 2097152`.

The picker needs a terminal. Without `-p`, Hay prints all matches. When reading stdin, Hay adds a final newline if the last line lacks one. If a later read fails, some output may already have been written.

```sh
hay -f 'zig std mem' | head
```

A session reads its queries from stdin, so omit the query and `--picker`. Plain path sessions default to literal matching. Use `-f` for fuzzy matching, `-e` for a regular expression and `-i` to ignore ASCII case.

### File sessions with a fixed list

Start `hay -d ~/develop --session` and keep the process open. Hay scans the directory once, then searches the paths in memory. The default is the current directory. Each line on stdin is a new query.

```sh
printf 'main\nREADME\n' | hay -d ~/develop --session
```

Hay replies in order. Each reply contains up to 128 paths, one per line without color, followed by a blank line. Fuzzy matches appear in ranked order. Literal and regex matches appear in discovery order. No matches produce just the blank line. An empty query returns the first 128 paths in discovery order. The query limits are the same as in the picker. An oversized query or invalid pattern produces an empty reply and a diagnostic on stderr. The next query still works.

The list stays fixed for the life of the process. Restart it to see created, renamed or deleted files and changes to ignore rules. Closing stdin ends the session. Hay saves nothing to disk. Ordinary file searches still scan on every launch.

This Lua example sends two queries to one job. Neovim can split a line across callbacks, so the example keeps the unfinished part until the next callback.

```lua
local paths, tail = {}, ""
local job = vim.fn.jobstart({ "hay", "-d", vim.fn.expand("~/develop"), "--session" }, {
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

hay has no shell integration of its own, but a short function in your shell's startup file binds it to Ctrl-R. With either function below, the list shows the newest command first and each command once. What you typed before pressing Ctrl-R becomes the query. The functions pass `--history`, so that the newer of two equally good matches comes first, and a command does not rank higher for containing a path. Enter puts the selected command on the command line without running it, and Esc leaves the command line as it was.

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

The script checks that the two commands find the same file and line pairs. It translates `rdfl` to the case-insensitive pattern `r.*d.*f.*l` for ripgrep. Both fresh commands print all results, and Hay also ranks them. Session timings separate initial loading, adding the last character to a query, and repeating that query. They include pipe traffic and JSON decoding and exclude Neovim rendering.

The typing table from `zig build bench` shows the search time for each keystroke. Compare `adaptive` with `narrowed` to see the effect of caching scores. Both search the previous matches. The `full` column starts each search from all lines.

To publish a release, set the version in `build.zig.zon` and push a tag of the same version, such as `v0.2.0`. The release workflow runs the tests, builds the archives and attaches them to a GitHub release, which is where `install.sh` gets them.

## License

hay is released under the MIT license. See [LICENSE](LICENSE).
