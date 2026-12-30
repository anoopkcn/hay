# hay

Hay searches file contents in the current directory and prints matching lines with their locations. Run `hay main` to find the literal text `main`. Add `-p` to pick matches interactively.

```sh
hay main
hay -d src main
hay -e '^pub fn '
hay -p main
hay --files main
git ls-files | hay -p
```

Run `hay` for help. See [Usage](#usage) for more examples and [updating scripts](#updating-scripts) for changes since 0.6.0.

hay uses only Zig's standard library and runs on macOS and Linux. It takes inspiration from [fzf](https://github.com/junegunn/fzf). The two tools use different flags and can rank the same matches differently.

## Performance

| Benchmark | rg 16.0.0 | Hay 0.7.0 |
|---|---:|---:|
| [Blood's regex search on a 50 MB log](https://github.com/anomalyco/blood-benchmarks/blob/510e46f8465c8fdc10e6c19ef990510a5fadd637/results/v0.0.17/cli-suite.json#L3628-L3684) | 24.04 ms | 3.77 ms |

Both tools printed the same 28,166 lines. Times are medians of 10 local runs on a 12-core Apple M6 with the log redirected to stdin and output sent to `/dev/null`. Hay could use all 12 cores.

## How hay compares with rg and fzf

| Task | hay (current source) | [ripgrep (`rg`)](https://github.com/BurntSushi/ripgrep) | [fzf](https://github.com/junegunn/fzf) |
|---|---|---|---|
| Pick a file under `src/` | `hay --files -pd src` | `rg --files src` lists paths | `fzf --walker-root=src` |
| Search file contents under `src/` | `hay -d src 'fn main'` | `rg -n 'fn main' src` prints matching lines | `rg -n 'fn main' src \| fzf` lets you pick from rg's matches |
| Print lines containing `main` from stdin, in order | `hay main` | `rg -F main` | `fzf -e +x +i +s -f main` |
| Rank fuzzy matches from stdin | `hay -f srcmain` | No fuzzy ranking | `fzf -f srcmain` |
| Search with a regular expression | `hay -ed src 'fn [a-z]+'` | `rg 'fn [a-z]+' src` | Use a command such as `rg` to supply matches |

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

### Updating scripts

**The `-p` flag now opens the picker.** Remove `-p` or `--print` from commands that print matches. Hay searches file contents by default, so remove `-g` or `--grep`. Use `--files` for paths.

Pass the query directly and remove `-q` or `--query`. Use `-d` for a directory or `--file` for one file. Remove `-l` or `--literal` because literal search is now the default. Add `-f` to keep fuzzy matching.

| Hay 0.6.0 | Current source | Result |
|---|---|---|
| `hay .` | `hay --files -fp` | Browse paths with fuzzy matching. |
| `hay src -lp main` | `hay --files -d src main` | Print paths containing `main`. |
| `hay src -glp main` | `hay -d src main` | Print matching lines from files. |
| `hay src -gp rdcfg` | `hay -fd src rdcfg` | Print ranked fuzzy matches in files. |
| `hay -g -q rdcfg` | `hay -fp rdcfg` | Pick a line by fuzzy matching its text. |

### File paths

Hay matches and prints the same paths. With `hay --files`, a result looks like `src/main.zig`. With `hay --files -d src`, the result still includes `src/`. An absolute directory gives absolute paths.

Hay skips hidden files and directories, symbolic links, special files and names containing a newline. It reads `.gitignore` files in the tree, including outside Git repositories. Inside a repository it also reads parent rules up to the repository root and the local `.git/info/exclude` file. Use `--hidden` to include dotfiles and `--no-ignore` to skip ignore rules. The two flags work independently.

Hay scans directories in parallel. You can select a file as soon as it appears. Discovery order can change between runs, including the order of equally ranked paths. If the starting path is missing or hay cannot open the starting directory, it reports the error and exits with status 2. It skips subdirectories it lacks permission to open.

With `-p`, Hay draws on the rows below the cursor, so earlier output stays in view, and it clears those rows when it exits. The prompt is on the first row and the best match is directly below it. The list fills in while input is still arriving.

On a terminal, hay highlights matches in green. Fuzzy searches highlight the characters that contributed to each match. Literal searches highlight the first occurrence in the picker and every occurrence when printing all matches. Regex searches highlight the first match on each line. Hay adds no color to selected lines or redirected output, including pipes. Set `NO_COLOR` or `TERM=dumb` to disable color.

### Search file contents

Use `hay readConfig` to find lines containing `readConfig`. For a fuzzy search, `hay -f rdcfg` also matches `readConfig(value)`. Hay searches each line independently and ignores the file name when matching its contents.

Each result has the form `path:line:column:text`. The line number and the byte column of the first match both start at 1. For example, `src/main.zig:24:3:  readConfig(value)` points to the `r` after two spaces.

Directory searches use the same hidden file and ignore rules as file search. Use `--file` to search a hidden or ignored file directly. Hay reads saved UTF-8 files up to 1 MiB and skips unreadable files, invalid UTF-8 paths and files containing a NUL byte. Set `--max-file-size` in bytes to change the limit. The picker and ranked searches keep the searchable text in memory. When printing literal or regex matches, each worker reads one file at a time.

### Literal search

Hay matches a substring, including any spaces and punctuation. For example, `hay main` matches lines containing `fn main()` or `domain`. It skips `MAIN` and `m-a-i-n`. Add `-i` to match `main`, `Main` and `MAIN` while preserving the original spelling. Non-ASCII bytes still match exactly.

```sh
hay --files -d ~/develop .zig
hay -id ~/develop readme
git ls-files | hay main
hay "hello world" < messages.txt
hay -- -v < commands.txt
```

The search text must fit on one line. The picker and sessions accept up to 1,024 bytes, including spaces. When printing literal matches, Hay accepts longer queries and prints each matching line once. An explicit empty query (`hay ""`) matches every line.

### Regular expressions

Use `-e` or `--regex` to search paths, file contents or lines from stdin. Quote the pattern so the shell passes it to Hay unchanged. For example, `foo.bar` matches both `foo-bar` and `foo.bar`. Use `foo\.bar` to match the dot itself.

```sh
hay --files -d src -e '\.(zig|zon)$'
hay -d src -e '^pub fn [a-zA-Z_]+\('
hay -d src -ie '\b(todo|fixme)\b'
git ls-files | hay -e '^tests/.*\.py$'
```

Regex searches are case-sensitive by default. Add `-i` to ignore ASCII case. Hay searches each line separately and returns it once, in input order. An empty pattern matches every line.

Hay uses the earliest match on the line. When several alternatives match at the same position, the first one wins. For example, `foo|foobar` highlights `foo` in `foobar`.

- `.` matches one UTF-8 character. Brackets match one character from a set or range, as in `[abc]`, `[0-9]` or `[^/]`.
- `^` and `$` match the start and end of the line. Use `^$` to find empty lines.
- Parentheses group expressions. Both `(foo|bar)` and `(?:foo|bar)` match either word. Hay reports the whole match.
- Use `*` for zero or more repetitions, `+` for one or more and `?` for an optional match. Use `{3}` for exactly three, `{3,}` for at least three and `{3,5}` for three to five. These apply to the preceding character, class or group.
- Repetition is greedy by default. Add `?` to prefer the shortest match. In `a1b2b`, `a.*b` matches the whole line and `a.*?b` matches `a1b`.
- `\d`, `\w` and `\s` match ASCII digits, word characters and whitespace. Word characters include letters, digits and the underscore. The uppercase forms match the opposite sets. Use `\b` for a word boundary and `\B` for any other position.
- Named ASCII classes work inside brackets. For example, `[[:xdigit:]]{2}` matches two hexadecimal digits and `[[:^digit:]]` matches a character other than an ASCII digit. Hay accepts `alnum`, `alpha`, `ascii`, `blank`, `cntrl`, `digit`, `graph`, `lower`, `print`, `punct`, `space`, `upper`, `word` and `xdigit`.
- Hexadecimal escapes name Unicode characters. Use two digits with `\x41`, four with `\u0041`, eight with `\U00000041` or braces with `\x{41}`. All four match `A`.

Inline flags apply to the rest of the current group. Use `(?i)error` to ignore ASCII case, `(?i:error)Code` to keep `Code` case-sensitive or `(?-i:Code)` to override `-i` inside a group.

| Flag | Effect |
|---|---|
| `i` | Ignore ASCII case. |
| `U` | Swap greedy and lazy repetition. |
| `x` | Ignore unescaped ASCII whitespace and treat an unescaped `#` as the start of a comment. |
| `R` | Treat a carriage return as a line break for anchors and exclude it from `.` by default. |
| `m` | Enable line anchors. This is on by default. With `R`, `(?-m)` limits anchors to the ends of the input line. |
| `s` | Allow `.` to match line breaks, including a carriage return in `R` mode. Hay still searches one line at a time. |

A pattern can contain up to 1,024 UTF-8 bytes and 64 levels of nested groups. Hay rejects repeats that expand beyond its fixed regex buffer. Backreferences, lookarounds, named captures and Unicode property classes are unsupported. An invalid command-line pattern exits with status 2. In the picker, you can keep editing an incomplete pattern.

### Fuzzy queries

Run `hay -f main` to print fuzzy matches in ranked order. Use `hay -fp` or `hay -fp main` to search interactively.

- A query is split on spaces into terms. A line matches when every term matches, in any order.
- A term matches a line when its characters appear in the line in order, with any gaps between them. For example, `srcmain` matches `src/main.zig`.
- A term ignores case unless it contains an uppercase letter. Use `-i` to ignore case even for uppercase terms. Case folding covers ASCII letters only.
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
| `-d`, `--dir <path>` | Search a directory. The default is the current directory when stdin is a terminal. |
| `--files` | Search paths under the selected directory. Omit the query to list all paths. |
| `--file <path>` | Search one file and include locations. You cannot combine this with `-d`. |
| `-f`, `--fuzzy` | Rank fuzzy matches by score. |
| `-e`, `--regex` | Match a regular expression in input order. You cannot combine this with `-f`. |
| `-i`, `--ignore-case` | Ignore ASCII case in any matching mode. |
| `-p`, `--picker` | Open the interactive picker. Enter prints your selection. |
| `-S`, `--max-file-size <bytes>` | Skip larger files when searching contents. The default is 1048576. |
| `-m`, `--grep-memory <MiB>` | Set the text and index budget for grep sessions. The default is 256. |
| `-s`, `--session` | Read queries from stdin. By default file search separates replies with a blank line. |
| `-j`, `--json` | Use one session for file paths and grep. Send one JSON object per line. Grep sessions always use JSON. |
| `-H`, `--hidden` | Include hidden files and directories in file searches. |
| `-I`, `--no-ignore` | Skip `.gitignore` and `.git/info/exclude` rules. |
| `-r`, `--height <rows>` | Draw on this many rows, or on a share of the window such as `40%`, which is the default. `100%` takes the whole window. |
| `-R`, `--history` | Use fuzzy ranking for shell history given newest first. Ties go to the earlier line, and paths earn no file name bonus. Incompatible with content searches. |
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
    hay -p --history -- "$LBUFFER")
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
        hay -p --history -- "$READLINE_LINE") || return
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
