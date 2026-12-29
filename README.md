# hay

`hay` is a terminal fuzzy finder written in Zig. It searches file paths or lines from stdin as you type and prints your selections to stdout.

```sh
hay
hay ~/develop -q main
git ls-files | hay
```

hay is inspired by [fzf](https://github.com/junegunn/fzf), but it is not a clone. It trades features for a small code base and fast searches, and it does not aim to be compatible with fzf's flags or ranking. It uses only Zig's standard library and runs on macOS and Linux.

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

Run `hay` in a terminal to search file paths recursively from the current directory. Supply a directory to start somewhere else.

```sh
hay ~/develop
hay src -f main
hay --hidden --no-ignore
vim -- "$(hay)"
```

An explicit directory takes precedence over stdin. Without one, hay searches the lines you pipe in or redirect from a file, except in `--session` mode. Use `hay .` to search the current directory even with redirected input and `hay -- -project` for a directory whose name starts with a dash.

```sh
cd "$(fd --type d | hay)"
git switch "$(git branch --format='%(refname:short)' | hay)"
hay < paths.txt
```

Hay matches and prints the same paths. With `hay` or `hay .`, a result looks like `src/main.zig`. With `hay src`, the result still includes `src/`. An absolute directory gives absolute paths.

Hay skips hidden files and directories, symbolic links, special files and names containing a newline. It reads `.gitignore` files in the tree, including outside Git repositories. Inside a repository it also reads parent rules up to the repository root and the local `.git/info/exclude` file. Use `--hidden` to include dotfiles and `--no-ignore` to skip ignore rules. The two flags work independently.

Hay scans directories in parallel. You can select a file as soon as it appears. Discovery order can change between runs, including the order of equally ranked paths. If hay cannot open the starting directory, it reports the error and exits with status 2. It skips subdirectories it lacks permission to open.

hay draws on the rows below the cursor, so earlier output stays in view, and it clears those rows when it exits. The prompt is on the first row and the best match is directly below it. The list fills in while input is still arriving.

On a terminal, hay highlights matches in green. Literal search highlights every occurrence. The fuzzy finder and `--filter` highlight the characters that contributed to each match. Hay adds no color to selected lines or redirected output, including pipes. Set `NO_COLOR` or `TERM=dumb` to disable color.

### Literal search

Use `-l` or `--literal` to print paths or input lines that contain the search text. Matching is case-sensitive by default. For example, `hay -l main` matches `src/main.zig` and `domain`. It skips `MAIN` and `m-a-i-n`.

Add `-i` or `--ignore-case` to ignore ASCII case. For example, `hay -il main` is short for `hay -i -l main`. Both match `main`, `Main` and `MAIN` and preserve the original spelling. Spaces, punctuation and non-ASCII bytes still match exactly.

```sh
hay ~/develop -l .zig
hay ~/develop -il readme
git ls-files | hay -l main
git ls-files | hay --ignore-case --literal main
hay --literal "hello world" < messages.txt
hay -l -f < commands.txt
```

A positional argument always names a directory. Update scripts that used `hay main` for literal search to use `hay -l main`. The search text must fit on one line. `hay -l ""` matches every line.

Hay prints each matching line once as input arrives. It adds a newline if the last matching line lacks one. If a later read fails, some output may already have been written.

### Fuzzy queries

Run `hay` or `hay -q main` to search interactively. Use `hay -f main` to print fuzzy matches in ranked order.

- A query is split on spaces into terms. A line matches when every term matches, in any order.
- A term matches a line when its characters appear in the line in order, with any gaps between them. For example, `srcmain` matches `src/main.zig`.
- A term ignores case unless it contains an uppercase letter. Case folding covers ASCII letters only.
- An empty query shows every line in input order.

A query can contain up to eight terms of 64 bytes each. The interactive prompt holds up to 1,024 bytes including spaces. Hay rejects an oversized command-line query with exit status 2. If you exceed a limit while typing, the interface shows the limit and waits for you to edit the query before you can select a line.

Matches are listed best first. A match scores higher when its characters start a word or follow each other, and when it falls in the file name of a path, which is the text after the last `/`. Between equal scores, the shorter line comes first, and then the line that came earlier in the input. With `--history`, a line gets no bonus for its file name, and between equal scores the line that came earlier in the input comes first, whatever the lengths.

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
| `-q`, `--query <text>` | Start the fuzzy finder with this query. |
| `-f`, `--filter <text>` | Print fuzzy matches, best first, without opening the interface. |
| `-l`, `--literal <text>` | Print literal matches in input order. Matching is case-sensitive by default. |
| `-i`, `--ignore-case` | Ignore ASCII case in literal searches. Requires `-l` or `--literal`. |
| `--session` | Scan once and answer fuzzy queries from stdin. Each response ends with a blank line. |
| `--hidden` | Include hidden files and directories in file searches. |
| `--no-ignore` | Skip `.gitignore` and `.git/info/exclude` rules. |
| `--height <rows>` | Draw on this many rows, or on a share of the window such as `40%`, which is the default. `100%` takes the whole window. |
| `--history` | Rank the lines as shell history given newest first. Ties go to the earlier line, and paths earn no file name bonus. |
| `--version` | Print the version. |
| `-h`, `--help` | Print the help. |

Choose at most one of `-q`, `-f`, `-l` and `--session`. Using `-i` without `-l` or `--literal` exits with status 2. A value follows its option after a space or an equals sign, as in `--height 15` or `--height=15`.

Both `--filter` and `--literal` work without a terminal.

```sh
hay . --filter 'zig std mem' | head
```

An empty or spaces-only `--filter` copies input to stdout as it arrives. Hay adds a final newline if the last line lacks one. If a later read fails, some output may already have been written.

### Repeated searches from Neovim

Start `hay --session ~/develop` and keep the process open. Hay scans the directory once, then searches the paths in memory. The default is the current directory. Each line on stdin is a new fuzzy query.

```sh
printf 'main\nREADME\n' | hay --session ~/develop
```

Hay replies in order. Each reply contains up to 128 ranked paths, one per line without color, followed by a blank line. No matches produce just the blank line. An empty query returns the first 128 paths in discovery order. The query limits are the same as in the picker. An oversized query produces an empty reply and a diagnostic on stderr. The next query still works.

The list stays fixed for the life of the process. Restart it to see created, renamed or deleted files and changes to ignore rules. Closing stdin ends the session. Hay saves nothing to disk. Ordinary file searches still scan on every launch.

This Lua example sends two queries to one job. Neovim can split a line across callbacks, so the example keeps the unfinished part until the next callback.

```lua
local paths, tail = {}, ""
local job = vim.fn.jobstart({ "hay", "--session", vim.fn.expand("~/develop") }, {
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
| 0 | A line was selected, a search printed a match, or a session reached the end of stdin. |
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
    hay --history --query "$LBUFFER")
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
        hay --history --query "$READLINE_LINE") || return
    READLINE_LINE=$selected
    READLINE_POINT=${#READLINE_LINE}
}
bind -x '"\C-r": __hay_history'
```

If another tool binds Ctrl-R in the same file, as fzf's shell integration does, put the function after it, because the later binding wins.

## What hay leaves out

These features are left out on purpose, to keep hay small:

- regex matching and fzf's query operators, such as `'exact`, `^`, `$` and `!`
- a preview window
- a history file or any other stored state
- configurable key bindings and colors
- ANSI color codes in the input, which the interactive finder shows escaped
- shell integration scripts, although a short function binds hay to Ctrl-R, as shown above

The width of a character on screen comes from a short list of hand-written ranges, not from the full Unicode tables. East Asian scripts and the common emoji blocks are measured as two columns, and a wide symbol outside those blocks can be measured as one.

## Performance

hay is built to stay interactive on about a million lines. The fuzzy finder searches on all cores, compares 32 or 64 bytes of a line at a time with vector instructions, and scores only the lines that can still reach the best results.

The table gives the time of one whole run in fuzzy filter mode, in which both tools read the input and rank every match.

| Query | Matching lines | hay 0.2.1 | fzf 0.75.0 |
|---|---|---|---|
| `m` | 928,784 | 21 ms | 668 ms |
| `main` | 653,567 | 24 ms | 545 ms |
| `srcmain` | 455,897 | 22 ms | 422 ms |
| `zig std mem` | 69,171 | 9 ms | 184 ms |
| `README` | 5,156 | 6 ms | 45 ms |
| `qzxjkv` | 2 | 6 ms | 40 ms |

These times were measured on 2026-11-23 on an Apple M6 with 12 cores, on a file of 969,964 file paths (115 MB), with the output sent to `/dev/null`. Each is the fastest of 7 runs. Both tools matched the same number of lines for every query.

Both tools read the input from a file here. For a ranked fuzzy search, hay maps the file into memory. This saved about 9 ms per run. Input from a pipe does not get that benefit.

The interface keeps only the best results, so a search there is faster than a run in filter mode. On the same file and machine it takes at most 9 ms for these queries. The time fzf takes per keystroke in its interface was not measured.

When you extend a fuzzy query, the interface searches the previous matches and any new lines. Where many lines need scoring, hay saves partial scores for the next keystroke. It can reuse them when you append one ASCII character to a single ASCII term without changing case sensitivity.

The cache grows on demand up to 16 MiB. Hay scores lines as usual when it cannot reuse a score or allocate space. Caching preserves the result order. Literal searches and `--filter` leave the cache off.

To compare literal search with ripgrep, build hay for speed and give both tools the same text file on stdin. The `-F` flag tells ripgrep to treat the search text literally.

```sh
zig build --release
time zig-out/bin/hay -l main < paths.txt > /dev/null
time rg --no-config -F main < paths.txt > /dev/null
time zig-out/bin/hay -il main < paths.txt > /dev/null
time rg --no-config -Fi main < paths.txt > /dev/null
```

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

The typing table from `zig build bench` shows the search time for each keystroke. Compare `adaptive` with `narrowed` to see the effect of caching scores. Both search the previous matches. The `full` column starts each search from all lines.

To publish a release, set the version in `build.zig.zon` and push a tag of the same version, such as `v0.2.0`. The release workflow runs the tests, builds the archives and attaches them to a GitHub release, which is where `install.sh` gets them.

## License

hay is released under the MIT license. See [LICENSE](LICENSE).
