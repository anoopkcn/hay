from contextlib import contextmanager
import fcntl
import hashlib
import io
import json
import os
from itertools import groupby
from pathlib import Path
import pty
import re
import select
import shutil
import signal
import struct
import subprocess
import sys
import tarfile
import tempfile
import termios
import time
import tty
import unittest


hay = Path(sys.argv.pop(1)).resolve()
os.environ.update(HOME=os.devnull, XDG_CONFIG_HOME=os.devnull)


def attach_terminal():
    os.setsid()
    fcntl.ioctl(2, termios.TIOCSCTTY, 0)


def color_env(**overrides):
    env = dict(os.environ, TERM="xterm-256color")
    env.pop("NO_COLOR", None)
    env.update(overrides)
    return env


def count_threads(pid):
    if sys.platform == "linux":
        return len(os.listdir(f"/proc/{pid}/task"))
    return len(subprocess.check_output(["ps", "-M", str(pid)]).splitlines()) - 1


class Cli(unittest.TestCase):
    def start(self, *args, rows=12, env=None, cwd=None, terminal_stdin=False):
        self.master, slave = pty.openpty()
        self.resize(rows)
        try:
            self.child = subprocess.Popen(
                [hay, *args], stdin=slave if terminal_stdin else subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=slave, preexec_fn=attach_terminal, env=env, cwd=cwd,
            )
        finally:
            os.close(slave)
        self.addCleanup(self.stop)

    def resize(self, rows, cols=80):
        fcntl.ioctl(self.master, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))

    def stop(self):
        if self.child.poll() is None:
            self.child.kill()
        os.close(self.master)
        self.child.wait(timeout=5)
        if self.child.stdin:
            self.child.stdin.close()
        self.child.stdout.close()

    def feed(self, data):
        self.child.stdin.write(data)
        self.child.stdin.flush()

    def wait_for(self, marker):
        screen = bytearray()
        deadline = time.monotonic() + 10
        while marker not in screen:
            remaining = max(0, deadline - time.monotonic())
            self.assertTrue(select.select([self.master], [], [], remaining)[0], screen[-400:])
            chunk = os.read(self.master, 65536)
            self.assertTrue(chunk, screen[-400:])
            screen.extend(chunk)
        return screen

    def accept(self, keys, expected):
        os.write(self.master, keys + b"\r")
        self.wait_for(b"\x1b[?7h")
        self.assertEqual(self.child.wait(timeout=10), 0)
        self.assertEqual(self.child.stdout.read(), expected)

    def test_burst(self):
        self.start("-p")
        self.feed(b"a\nab\n")
        self.wait_for(b"2/2")
        self.accept(b"a\tb", b"a\n")

    def test_resize(self):
        self.start("--picker", "--height", "5", rows=4)
        self.feed(b"".join(b"line%d\n" % i for i in range(50)))
        self.wait_for(b"line2")
        self.resize(30)
        self.wait_for(b"line3")
        self.accept(b"\x1b[6~", b"line4\n")

    def test_picker_page_size_follows_terminal_size(self):
        self.start("-p", rows=4, env=color_env(NO_COLOR="1"))
        self.feed(b"".join(b"line%d\n" % i for i in range(20)))
        screen = self.wait_for(b"line2")
        self.assertNotIn(b"line3", screen)
        self.assertNotIn(b"literal", screen)
        self.resize(24)
        screen = self.wait_for(b"line8")
        self.assertNotIn(b"line9", screen)
        self.assertNotIn(b"Enter print", screen)
        self.assertNotIn("─".encode(), screen)
        self.accept(b"\x1b[6~", b"line9\n")

    def test_blocked_output(self):
        self.start("-p")
        self.feed(b"x" * (2 * 1024 * 1024) + b"\n")
        self.wait_for(b"1/1")
        os.write(self.master, b"\r")
        self.wait_for(b"\x1b[?7h")
        self.assertTrue(select.select([self.child.stdout], [], [], 10)[0])
        self.child.terminate()
        self.assertEqual(self.child.wait(timeout=5), -signal.SIGTERM)

    def test_version(self):
        result = subprocess.run([hay, "--version"], input=b"--version\n", capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertRegex(result.stdout, rb"\Ahay \d+\.\d+\.\d+\S*\n\Z")
        self.assertEqual(result.stderr, b"")
        self.assertEqual(subprocess.check_output([hay, "-V"], timeout=5), result.stdout)

    def test_short_flags(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "plain").write_text("test\nTEST\nt-e-s-t\n")
            (root / ".hidden").write_text("test\n")
            (root / ".gitignore").write_text("ignored\n")
            (root / "ignored").write_text("test\n")
            cases = [
                (["-g", ".", "test"], ["plain:1:1:test"]),
                (["-i", "-g", ".", "test"], ["plain:1:1:test", "plain:2:1:TEST"]),
                (["-i", "test", "--glob=."], ["plain:1:1:test", "plain:2:1:TEST"]),
                (["-z", "-g", ".", "tst"], ["plain:1:1:test", "plain:2:1:TEST", "plain:3:1:t-e-s-t"]),
                (["-g", ".", "-HIS=5", "test"], [".hidden:1:1:test", "ignored:1:1:test"]),
                (["--files", "-HI", "hidden"], [".hidden"]),
                (["-f", "plain"], ["plain"]),
                (["-fz", "pln"], ["plain"]),
                (["-fe", "^pla"], ["plain"]),
            ]
            for args, lines in cases:
                with self.subTest(args=args):
                    output = subprocess.check_output([hay, *args], input=b"test\n", cwd=root, timeout=5)
                    self.assertCountEqual(output.decode().splitlines(), lines)
            output = subprocess.check_output([hay, "-jsm", "0"], cwd=root, timeout=5,
                                             input=b'{"id":1,"mode":"grep","query":"TEST"}\n')
            self.assertEqual(json.loads(output.splitlines()[-1])["results"][0]["line"], 2)

    def test_terminal_stdin(self):
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "hello.txt").touch()
            for args in (["-f", "hello"], ["-fz", "hlo"], ["--files"]):
                with self.subTest(args=args):
                    result = subprocess.run([hay, *args], cwd=tmp, stdin=slave, capture_output=True, timeout=5)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(result.stdout, b"hello.txt\n")
                    self.assertEqual(result.stderr, b"")
        for flag in ("--help", "--version"):
            result = subprocess.run([hay, flag], stdin=slave, capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(result.stdout)
            self.assertEqual(result.stderr, b"")

    def test_bare_hay_prints_help(self):
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        help_text = subprocess.check_output([hay, "--help"], timeout=5)
        self.assertTrue(help_text.startswith(b"Usage: hay"))
        self.assertEqual(subprocess.check_output([hay, "-h"], timeout=5), help_text)
        for heading in (b"Search", b"Matching", b"Picker", b"Performance", b"Sessions", b"General"):
            self.assertIn(heading, help_text.splitlines())
        for option in (b"-f, --files", b"-z, --fuzzy", b"-g, --glob <path>"):
            self.assertIn(option, help_text)
        self.assertNotRegex(help_text, rb"--(file|dir)\b")
        self.assertNotIn(b"-R", help_text)
        self.assertNotIn(b"--history", help_text)
        for stdin in (slave, subprocess.DEVNULL):
            with self.subTest(stdin=stdin):
                result = subprocess.run([hay], stdin=stdin, capture_output=True, timeout=5)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, help_text)
                self.assertEqual(result.stderr, b"")

    def test_finder_in_current_directory(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "hello.txt").touch()
            self.start("-fp", cwd=tmp, terminal_stdin=True, env=color_env(NO_COLOR="1"))
            self.wait_for(b"hello.txt")
            self.accept(b"", b"hello.txt\n")

    def test_finder_in_explicit_directory(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "proj"
            root.mkdir()
            (root / "main.zig").touch()
            (root / "readme").touch()
            self.start("--picker", "--files", "-g", "proj", "--fuzzy", "mnz", cwd=tmp, env=color_env(NO_COLOR="1"))
            self.wait_for(b"proj/main.zig")
            self.accept(b"", b"proj/main.zig\n")

    def test_fuzzy_file_picker_shows_marks_after_query_changes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "src"
            root.mkdir()
            (root / "main.zig").touch()
            (root / "README").touch()
            self.start("-fzp", "mnz", "-g", "src", cwd=tmp, env=color_env(NO_COLOR="1"))
            screen = self.wait_for(b"src/main.zig")
            self.assertIn("❯ mnz".encode(), screen)
            self.assertIn(b"-fz", screen)
            self.assertIn(b"1/2", screen)
            os.write(self.master, b"\t")
            self.wait_for(b"1 marked")
            os.write(self.master, b"q")
            screen = self.wait_for(b"No matches. Enter prints the marked selection.")
            self.assertRegex(screen, rb"1 marked\x1b\[0m   \x1b\[2m0/2\x1b\[0m   -fz")
            self.accept(b"", b"src/main.zig\n")

    def test_history_favors_recent_commands_when_scores_are_close(self):
        data = b"go init\n./git status\n" + b"ls\n" * 100 + b"git log\n"
        out = subprocess.check_output([hay, "--history", "git"], input=data, timeout=5)
        self.assertEqual(out, b"./git status\ngit log\ngo init\n")

        self.start("--history", "-p", "git", env=color_env(NO_COLOR="1"))
        self.feed(data)
        self.assertIn(b"-R", self.wait_for(b"3/103"))
        self.accept(b"", b"./git status\n")

    def test_history_ranks_option_names_like_words(self):
        build = b"zig build --release\n"
        show = b"lb show release-note\n"
        for data in (build + show, show + build):
            out = subprocess.check_output([hay, "-R", "release"], input=data, timeout=5)
            self.assertEqual(out, data)

        self.start("--history", "-p", env=color_env(NO_COLOR="1"))
        self.feed(b"  101  " + build + b"  100  " + show + b"   99  echo releas\n")
        self.wait_for(b"3/3")
        os.write(self.master, b"release")
        self.wait_for(b"2/3")
        self.accept(b"", b"  101  " + build)

    def test_history_picker_with_numbers(self):
        self.start("-Rp", "git", env=color_env())
        self.feed(b"  101  git status\n   99* ls\n   98  git log\n")
        screen = self.wait_for(b" log")
        self.assertIn(b"101  \x1b[0m\x1b[1m\x1b[39m\x1b[32mgit\x1b[39m status", screen)
        self.assertIn(b"\x1b[2m98   \x1b[0m", screen)
        self.accept(b"", b"  101  git status\n")

    def test_directory_size_limit_preserves_nested_rules_and_batch_boundaries(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sub = root / "sub"
            sub.mkdir()
            (root / ".gitignore").write_text("ignored*\n")
            (sub / ".gitignore").write_text("!ignored-ok\n")
            (root / "ignored").write_bytes(b"find")
            (sub / "ignored-ok").write_bytes(b"find")
            (sub / "link").symlink_to("ignored-ok")
            (root / "empty").touch()
            (root / ".hidden").write_bytes(b"find")
            expected = ["sub/ignored-ok:1:1:find"]
            for i in range(1200):
                path = root / f"part-{i:04}"
                if i % 53 == 0:
                    path.write_bytes(b"find")
                    expected.append(f"{path.name}:1:1:find")
                else:
                    path.write_bytes(b"find\n")
            for args in ([], ["--threads", "1"], ["-e"], ["-z"]):
                output = subprocess.check_output([hay, "-g", ".", "-S", "4", *args, "find"], cwd=root)
                self.assertCountEqual(output.decode().splitlines(), expected)

    def test_directory_workers_keep_the_parent_of_each_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tree = root / "café tree"
            expected = []
            for name in ("left", "right/deep"):
                folder = tree / name
                folder.mkdir(parents=True)
                (folder / ".gitignore").write_text("skip*\n")
                (folder / "skip").write_text("needle")
                (folder / "link").symlink_to("0.txt")
                for i in range(600):
                    path = folder / f"{i}.txt"
                    line = f"needle {name} {i}"
                    path.write_text(f"first\n{line}")
                    expected.append(f"{path.relative_to(tree)}:2:1:{line}")
            (root / "0.txt").write_text("needle in the wrong directory")
            for prefix, args in [(tree.name, []), (str(tree), ["--threads", "3"]), (tree.name, ["--threads", "1"])]:
                output = subprocess.check_output([hay, "-g", prefix + "/", *args, "needle"], cwd=root, timeout=10)
                self.assertCountEqual(output.decode().splitlines(), [f"{prefix}/{row}" for row in expected])

    def test_uneven_subtrees_keep_ignore_rules_and_yield_each_file_once(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / ".gitignore").write_text("*.tmp\n")
            expected = []
            for i in range(48):
                folder = root / "deep" / "branch" / str(i) if i else root / "shallow"
                folder.mkdir(parents=True)
                (folder / ".gitignore").write_text(f"!{i}.tmp\n")
                for j in range(3):
                    path = folder / f"{i + j}.tmp"
                    path.write_text(f"needle {i}")
                    if j == 0:
                        expected.append(str(path.relative_to(root)))
            for count in (1, 2, 3, 8, 12):
                command = [hay, "--threads", str(count), "-g", "."]
                names = subprocess.check_output(command + ["-f"], cwd=root, text=True, timeout=10)
                self.assertCountEqual(names.splitlines(), expected)
                rows = subprocess.check_output(command + ["needle"], cwd=root, text=True, timeout=10)
                self.assertCountEqual(rows.splitlines(), [f"{path}:1:1:needle {i}" for i, path in enumerate(expected)])

    def test_file_matches_skip_early_nuls_and_only_strip_crlf(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "text").write_bytes(b"skip\r\nneedle\r\nneedle\r\r\nother\nneedle\r")
            (root / "binary").write_bytes(b"needle\r\n\0")
            rows = [b"text:2:1:needle", b"text:3:1:needle\r", b"text:5:1:needle\r"]
            for args, expected in [
                (["needle"], rows),
                (["needle\r"], rows[1:]),
                (["-e", "^needle$"], rows[:1]),
                (["-e", r"needle\r$"], rows[1:]),
                (["-e", "needle|unused"], rows),
                (["-e", "^[a-z]{6}$"], rows[:1]),
            ]:
                with self.subTest(args=args):
                    output = subprocess.check_output([hay, "-g", ".", *args], cwd=root, timeout=5)
                    self.assertEqual(output, b"\n".join(expected) + b"\n")

    def test_search_files_that_are_not_valid_utf8(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "latin1").write_bytes(b"caf\xe9 needle\r\nna\xefve\r\n")
            (root / "binary").write_bytes(b"\xe9 needle\n\0")
            (root / "utf16").write_bytes("needle\n".encode("utf-16"))
            for target in (".", "latin1"):
                for args in (["needle"], ["-i", "NEEDLE"], ["-e", r"^caf.\sneedle$"], ["-e", r"^\S{4}\s\w+$"], ["-z", "cfndl"]):
                    with self.subTest(target=target, args=args):
                        result = subprocess.run([hay, "-g", target, *args], cwd=root, capture_output=True, timeout=5)
                        column = b"6" if args[-1].lower() == "needle" else b"1"
                        self.assertEqual((result.returncode, result.stdout, result.stderr),
                                         (0, b"latin1:1:" + column + b":caf\xe9 needle\n", b""))
            with self.session("-g", ".", "-sj", cwd=root) as child:
                self.assertEqual(self.session_pages(child, 1, "needle", mode="grep")[-1]["results"], [])

    def test_search_files_whose_names_are_not_valid_utf8(self):
        with tempfile.TemporaryDirectory() as tmp:
            name = b"d\xe9/caf\xe9.txt"
            path = os.path.join(os.fsencode(tmp), name)
            try:
                os.mkdir(os.path.dirname(path))
            except OSError:
                self.skipTest("this file system only accepts UTF-8 names")
            with open(path, "wb") as file:
                file.write(b"needle\n")
            for target in (".", "*.txt", b"d\xe9", b"d\xe9/*", name):
                for args in (["needle"], ["-e", "^needle$"], ["-z", "ndl"]):
                    with self.subTest(target=target, args=args):
                        result = subprocess.run([hay, *args, "-g", target], cwd=tmp, capture_output=True, timeout=5)
                        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, name + b":1:1:needle\n", b""))
            with self.session("-g", ".", "-sj", cwd=tmp) as child:
                self.assertEqual(self.session_pages(child, 1, "needle", mode="grep")[-1]["results"], [])
            self.start("-g", ".", "-pi", "needle", cwd=tmp, env=color_env(NO_COLOR="1"))
            self.wait_for(b".txt:1  ")
            self.accept(b"", name + b":1:1:needle\n")

    def test_search_large_files_that_are_not_valid_utf8(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root, "large")
            for newline in (b"\n", b"\r\n"):
                data = bytearray()
                expected = []
                for i in range(1, 25):
                    data.extend(b"\x80" * (i * (256 << 10) - len(data) + 9) + newline)
                    data.extend(b"\xe9 needle %d" % i + newline)
                    expected.append(b"large:%d:%%d:\xe9 needle %d" % (2 * i, i))
                path.write_bytes(data)
                for args, column in [(["needle"], 3), (["-e", r"^\S needle \d+$"], 1), (["-e", r"n\w+ \d"], 3),
                                     (["--threads", "1", "needle"], 3), (["-z", "-S", "10000000", "needle"], 3)]:
                    with self.subTest(newline=newline, args=args):
                        out = subprocess.check_output([hay, "-g", "large", *args], cwd=root, timeout=15)
                        self.assertCountEqual(out.splitlines(), [row % column for row in expected])
                path.write_bytes(data + b"\0")
                out = subprocess.check_output([hay, "-g", "large", "needle"], cwd=root, timeout=15)
                self.assertEqual(out.splitlines(), [row % 3 for row in expected])
                result = subprocess.run([hay, "-g", "large", "-z", "-S", "10000000", "needle"],
                                        cwd=root, capture_output=True, timeout=15)
                self.assertEqual((result.returncode, result.stdout), (1, b""))

    def test_report_unreadable_files_and_folders(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "open").write_text("needle\n")
            (root / "locked").write_text("needle\n")
            (root / "folder").mkdir()
            (root / "ignored").mkdir()
            (root / ".gitignore").write_text("ignored\n")
            self.addCleanup(lambda: [path.chmod(0o700) for path in (root / "folder", root / "ignored") if path.exists()])
            (root / "folder").chmod(0)
            (root / "ignored").chmod(0)
            if os.access(root / "folder", os.R_OK):
                self.skipTest("permissions do not apply to this user")

            def check(*args, code, count):
                with self.subTest(args=args, count=count):
                    result = subprocess.run([hay, "-g", ".", *args], cwd=root, capture_output=True, text=True, timeout=5)
                    noun = "file or folder" if count == 1 else "files or folders"
                    self.assertEqual((result.returncode, result.stderr), (code, f"hay: could not read {count} {noun}.\n"))

            for args in (["needle"], ["-e", "need.e"], ["-z", "needle"], ["-f", "open"], ["-fz", "open"]):
                check(*args, code=0, count=1)
            for args in (["absent"], ["-e", "abs.nt"], ["-z", "absent"], ["-f", "absent"], ["-fz", "absent"]):
                check(*args, code=2, count=1)
            (root / "locked").chmod(0)
            check("needle", code=0, count=2)
            check("-z", "absent", code=2, count=2)
            (root / "folder").chmod(0o700)
            (root / "ignored").chmod(0o700)

    def test_binary_checks_keep_long_text_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sizes = ((1 << 16) - 1, 1 << 16, 1 << 20)
            head = b"x" * ((1 << 14) - 4) + b"\nneedle\n"
            for size in sizes:
                data = head.ljust(size, b"y")
                (root / f"text{size}").write_bytes(data)
                for at in (0, (1 << 14) - 1, 1 << 14, size - 1):
                    (root / f"binary{size}-{at}").write_bytes(data[:at] + b"\0" + data[at + 1:])
            expected = [f"text{size}:2:1:needle" for size in sizes]
            for args in (["needle"], ["-e", "^need[a-z]e$"], ["-z", "needle"]):
                with self.subTest(args=args):
                    result = subprocess.run([hay, "-g", ".", *args], cwd=root, capture_output=True, text=True, timeout=10)
                    self.assertEqual((result.returncode, result.stderr), (0, ""))
                    rows = expected.copy()
                    if args[0] != "-z":
                        rows.extend(f"binary{size}-{size - 1}:2:1:needle" for size in sizes)
                    self.assertCountEqual(result.stdout.splitlines(), rows)

    def test_stream_until_the_first_line_with_a_late_nul(self):
        probe = 16 << 10
        piece = 256 << 10
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp, "log")
            path.write_bytes(b"z\n" * (9 << 20) + b"hit at end\n")
            for offset in (probe - 1, probe, probe + 1, probe + piece - 1, probe + piece,
                           probe + 2 * piece - 1, probe + 2 * piece, probe + 4 * piece + 7):
                before = b"hit first\r\nhit unfinished"
                expected = b"log:1:1:hit first\n" if offset >= probe else b""
                if offset > probe + piece:
                    before = b"hit first\r\n".ljust(probe - 1, b"x") + b"\r\nhit second\nhit unfinished"
                    expected += b"log:3:1:hit second\n"
                with path.open("r+b") as log:
                    log.write(before.ljust(offset, b"x") + b"\0hit\nhit later\n")
                for target in ("log", "."):
                    for args in (["hit"], ["--threads", "1", "hit"], ["--threads", "3", "-e", "^hit"]):
                        with self.subTest(offset=offset, target=target, args=args):
                            result = subprocess.run([hay, "-g", target, *args], cwd=tmp, capture_output=True, timeout=10)
                            self.assertEqual((result.returncode, result.stdout, result.stderr),
                                             (0 if expected else 1, expected, b""))

    def test_grep(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            path = "café: file"
            (root / path).write_bytes("head\r\né readConfig(x)\r\nrdcfg".encode())
            (root / ".hidden").write_text("rdcfg")
            (root / ".gitignore").write_text("ignore\n")
            (root / "ignore").write_text("rdcfg")
            (root / "rdcfg").write_text("name only")
            (root / "link").symlink_to(path)
            (root / "binary").write_bytes(b"rdcfg\n\0")

            def grep(*args, code=0):
                result = subprocess.run([hay, "-g", ".", *args], cwd=root, input=b"rdcfg\n", capture_output=True, timeout=5)
                self.assertEqual(result.returncode, code, result.stderr)
                self.assertEqual(result.stderr, b"")
                return result.stdout.decode().splitlines()

            exact = f"{path}:3:1:rdcfg"
            fuzzy = f"{path}:2:4:é readConfig(x)"
            self.assertEqual(grep("-z", "rdcfg"), [exact, fuzzy])
            self.assertEqual(grep("readconfig", code=1), [])
            self.assertEqual(grep("-i", "readconfig"), [fuzzy])
            self.assertEqual(grep("rdcfg"), [exact])
            self.assertEqual(grep("rdcfg", "--max-file-size=6", code=1), [])
            self.assertCountEqual(grep("--hidden", "--no-ignore", "rdcfg"),
                                  [exact, ".hidden:1:1:rdcfg", "ignore:1:1:rdcfg"])
            self.assertCountEqual(grep(""), [f"{path}:1:1:head", f"{path}:2:1:é readConfig(x)",
                                                  exact, "rdcfg:1:1:name only"])

    def test_report_files_over_the_default_size_limit(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "src").mkdir()
            (root / "src" / "small").write_bytes(b"needle\n")
            (root / "fits").write_bytes(b"x" * (1 << 20))
            (root / ".gitignore").write_text("ignored\n")
            large = b"needle\n" + b"x" * (1 << 20)
            for name in ("ignored", ".hidden", "src/large0"):
                (root / name).write_bytes(large)
            (root / "binary").write_bytes(b"\0" + large)
            one = b"hay: skipped 1 file larger than 1 MiB. Use -S to raise the limit.\n"
            many = b"hay: skipped 9 files larger than 1 MiB. Use -S to raise the limit.\n"

            def check(*args, code, stderr):
                with self.subTest(args=args):
                    result = subprocess.run([hay, *args], cwd=root, stdin=subprocess.DEVNULL, capture_output=True, timeout=10)
                    self.assertEqual((result.returncode, result.stderr), (code, stderr))
                    return result.stdout

            both = [b"src/large0:1:1:needle", b"src/small:1:1:needle"]
            for mode, lines, stderr in (([], both, b""), (["-e"], both, b""), (["-z"], both[1:], one)):
                output = check(*mode, "needle", "-g", ".", code=0, stderr=stderr)
                self.assertEqual(sorted(output.splitlines()), lines)
                check(*mode, "absent", "-g", ".", code=1, stderr=stderr)
                check(*mode, "needle", "-g", ".", "-S", "1048576", code=0, stderr=b"")
                output = check(*mode, "needle", "-g", ".", "-S", "2097152", code=0, stderr=b"")
                self.assertEqual(len(output.splitlines()), 2)
            check("-z", "needle", "-g", "src/large0", code=1, stderr=one)
            check("needle", "-g", "src/large0", code=0, stderr=b"")
            check("-f", "large", "-g", ".", code=0, stderr=b"")
            for i in range(1, 9):
                (root / "src" / f"large{i}").write_bytes(large)
            for threads in ("1", "4"):
                check("-z", "needle", "-g", ".", "--threads", threads, code=0, stderr=many)

    def test_directory_search_skips_its_own_output(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "a").write_bytes(b"needle\n")
            os.link(root / "a", root / "b")
            expected = [b"a:1:1:needle", b"b:1:1:needle"]
            for size in (0, 17 << 20):
                old = b"needle\n" + b"old line\n" * (size // 9)
                for args in (["needle"], ["-e", "needl."], ["--threads", "1", "needle"]):
                    with self.subTest(size=size, args=args):
                        (root / "out").write_bytes(old)
                        with (root / "out").open("ab") as out:
                            subprocess.run([hay, "-g", ".", *args], cwd=root, stdin=subprocess.DEVNULL, stdout=out, check=True, timeout=10)
                        self.assertEqual(sorted((root / "out").read_bytes()[len(old):].splitlines()), expected)
            with (root / "out").open("ab") as out:
                size = out.tell()
                subprocess.run([hay, "-g", "out", "needle"], cwd=root, stdin=subprocess.DEVNULL, stdout=out, check=True, timeout=10)
            self.assertIn(b"out:1:1:needle\n", (root / "out").read_bytes()[size:])

    @unittest.skipUnless(shutil.which("rg"), "grep benchmark requires ripgrep")
    def test_grep_benchmark_colons(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "notes").write_bytes(b"1:needle\n")
            (Path(tmp) / "notes:1").write_bytes(b"needle\n")
            (Path(tmp) / "café: file").write_bytes(b"\xef\xbb\xbf2:3:needle\r\nneedle:4:5\n")
            bench = Path(__file__).with_name("bench_grep.py")
            out = subprocess.check_output([sys.executable, "-I", bench, hay, tmp, "needle", "--runs", "1"],
                                          timeout=10)
            self.assertEqual(out.splitlines()[-1].split()[:2], [b"needle", b"4"])

    def test_grep_final_carriage_return(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "target").write_bytes(b"one\r\ntwo\r")
            out = subprocess.check_output([hay, "-g", "target", ""], cwd=tmp, timeout=5)
            self.assertEqual(out, b"target:1:1:one\ntarget:2:1:two\r\n")
            with self.session("-g", "target", "-esj", cwd=tmp) as child:
                hits = self.session_pages(child, 1, r"\r$")[-1]["results"]
                self.assertEqual([(h["line"], h["column"], h["text"]) for h in hits], [(2, 4, "two\r")])

    def test_grep_picker(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "target").write_text("first\n  readConfig(value)\n")
            self.start("-pz", "rdcfg", terminal_stdin=True, cwd=tmp, env=color_env(NO_COLOR="1"))
            self.wait_for(b"target:2  ")
            self.accept(b"", b"target:2:3:  readConfig(value)\n")

    def test_grep_picker_keeps_text_that_is_not_valid_utf8(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "latin1").write_bytes(b"first\ncaf\xe9 needle\n")
            self.start("-p", "needle", terminal_stdin=True, cwd=tmp, env=color_env(NO_COLOR="1"))
            self.wait_for(b"latin1:2  ")
            self.accept(b"", b"latin1:2:6:caf\xe9 needle\n")

    def test_file_picker(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "nvim"
            root.mkdir()
            (root / "init.lua").write_text("first\n  myText()\n")
            (root / "other.lua").write_text("mytext\n")
            self.start("-g", "nvim/init.lua", "-pi", "mytext", cwd=tmp, env=color_env(NO_COLOR="1"))
            self.wait_for(b"myText()")
            self.accept(b"", b"nvim/init.lua:2:3:  myText()\n")

    def test_file_picker_with_empty_query(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "init.lua").write_text("first\n  myText()\n")
            self.start("-g", "init.lua", "-zp", cwd=tmp, env=color_env(NO_COLOR="1"))
            self.wait_for(b"init.lua:2  ")
            self.accept(b"mtxt", b"init.lua:2:3:  myText()\n")

    def test_directory_grep_picker(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "nvim"
            root.mkdir()
            (root / "init.lua").write_text("first\n  myText()\n")
            (Path(tmp) / "other.lua").write_text("mytext\n")
            self.start("-p", "-g", "nvim", "myText", cwd=tmp, env=color_env(NO_COLOR="1"))
            self.wait_for(b"myText()")
            self.accept(b"", b"nvim/init.lua:2:3:  myText()\n")

    def test_grep_query_named_like_a_directory(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "nvim").mkdir()
            (Path(tmp) / "config").write_text("use nvim\n")
            self.start("-p", "nvim", terminal_stdin=True, cwd=tmp, env=color_env(NO_COLOR="1"))
            self.wait_for(b"config:1  ")
            self.accept(b"", b"config:1:5:use nvim\n")

    def test_regex_picker(self):
        self.start("-pe", "foo", env=color_env())
        self.feed(b"bar first\nfoo\nneither\n")
        self.wait_for(b"1/3")
        os.write(self.master, b"|[")
        self.wait_for(b"unclosed regex")
        os.write(self.master, b"b]ar")
        self.wait_for(b"\x1b[32mbar\x1b[39m first")
        self.accept(b"", b"bar first\n")

    def test_regex_grep_picker(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "target").write_text("   abcd\n  other\n")
            self.start("-pe", "a[b-d]+$", terminal_stdin=True, cwd=tmp, env=color_env())
            screen = self.wait_for(b"\x1b[32mabcd\x1b[39m")
            self.assertIn(b"-e", screen)
            self.assertIn(b"1/2", screen)
            self.assertIn(b"target:1  \x1b[0m", screen)
            self.accept(b"\t\x15$\x1b[B\t", b"target:1:4:   abcd\ntarget:2:8:  other\n")

    def test_literal_picker(self):
        self.start("--picker", "a b", env=color_env(NO_COLOR="1"))
        self.feed(b"a-b\na Bc\na  bc\na b\nlong a bc\na bc\n")
        self.wait_for(b"3/6")
        os.write(self.master, b"c")
        self.wait_for(b"2/6")
        self.accept(b"", b"long a bc\n")

    def test_picker_preserves_initial_tab(self):
        for mode in ("-p", "-ep", "-zp"):
            with self.subTest(mode=mode):
                self.start(mode, "a\tb", env=color_env(NO_COLOR="1"))
                self.feed(b"ab\na\tb\n")
                screen = self.wait_for(b"1/2")
                self.assertIn(b"a^Ib", screen)
                self.accept(b"", b"a\tb\n")
            self.doCleanups()

    def test_literal_grep_picker(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "target").write_text("ab cd\n a-b cd\n  ab CD\n")
            self.start("-pi", "AB C", terminal_stdin=True, cwd=tmp, env=color_env(NO_COLOR="1"))
            self.wait_for(b"2/3")
            self.accept(b"", b"target:1:1:ab cd\n")

    def test_print_file_and_directory(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "nvim"
            root.mkdir()
            (root / "init.lua").write_text("header\n  myText()\nmy-t-e-x-t\n")
            (root / "other").write_text("mytext\n")
            first = b"nvim/init.lua:2:3:  myText()\n"
            second = b"nvim/init.lua:3:1:my-t-e-x-t\n"
            for args, expected in [
                (["-g", "nvim/init.lua", "-z", "mytext"], first + second),
                (["-g", "nvim/init.lua", "-iz", "MYTEXT"], first + second),
                (["myT", "-g", "nvim/init.lua"], first),
                (["-g", "nvim/init.lua", ""], b"nvim/init.lua:1:1:header\nnvim/init.lua:2:1:  myText()\n" + second),
                (["mytext", "-g", "nvim"], b"nvim/other:1:1:mytext\n"),
                (["-g", "nvim", "-i", "MYTEXT()"], first),
            ]:
                with self.subTest(args=args):
                    out = subprocess.check_output([hay, *args], input=b"mytext\n", cwd=tmp, timeout=5)
                    self.assertEqual(out, expected)
            for args, code in [(["-S", "6", "myT"], 1), (["--history", "myT"], 2)]:
                with self.subTest(args=args):
                    result = subprocess.run([hay, "-g", "nvim/init.lua", *args], cwd=tmp, capture_output=True, timeout=5)
                    self.assertEqual(result.returncode, code)
                    self.assertEqual(result.stdout, b"")

    def test_regex_paths(self):
        with tempfile.TemporaryDirectory() as tmp:
            for name in ("foo.zig", "bar.ZIG", "fooXzig", "baz"):
                (Path(tmp) / name).touch()
            output = subprocess.check_output([hay, "--files", "-ie", r"^(foo|bar)\.zig$"],
                                             cwd=tmp, input=b"", timeout=5)
            self.assertCountEqual(output.splitlines(), [b"foo.zig", b"bar.ZIG"])
            result = subprocess.run([hay, "-g", ".", "-es"], cwd=tmp, capture_output=True,
                                    input=b"^foo\\.\n(\n^foo\\.|bar\n", timeout=5)
            self.assertEqual(result.returncode, 0)
            self.assertIn(b"regex", result.stderr)
            lines = result.stdout.splitlines()
            self.assertEqual(lines[:3], [b"foo.zig", b"", b""])
            self.assertCountEqual(lines[3:-1], [b"foo.zig", b"bar.ZIG"])
            self.assertEqual(lines[-1], b"")

    def test_regex_json_session(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "src.zig").write_text("é BAR123\nfoo\nbar\nfoo|bar\nf-o-o\n\n")
            with self.session("-g", ".", "-esj", cwd=tmp) as child:
                def search(i, query, **args):
                    return self.session_pages(child, i, query, mode="grep", **args)[-1]

                self.assertEqual(self.session_pages(child, 1, r"\.zig$")[-1]["results"], ["src.zig"])
                self.assertEqual([r["line"] for r in search(2, "foo")["results"]], [2, 4])
                self.assertEqual([r["line"] for r in search(3, "foo|bar")["results"]], [2, 3, 4])
                self.assertEqual([r["line"] for r in search(4, "foo|bar", literal=True)["results"]], [4])
                self.assertEqual({r["line"] for r in search(5, "foo", regex=False)["results"]}, {2, 4, 5})
                conflict = search(6, "foo", regex=True, literal=True)
                self.assertIn("literal", conflict["error"])
                self.assertEqual(conflict["results"], [])
                invalid = search(7, "[")
                self.assertIn("character class", invalid["error"])
                self.assertEqual(invalid["results"], [])
                for i, budget in enumerate([256, 0], 8):
                    page = search(i, r"bar\d+$", ignore_case=True, grep_memory=budget)
                    self.assertEqual(page["results"], [dict(path="src.zig", line=1, column=4, text="é BAR123",
                                                            matches=list(range(3, 9)))])
                hit = search(10, "$", limit=1)["results"][0]
                self.assertEqual((hit["column"], hit["matches"]), (10, []))
                self.assertEqual(search(11, "^$")["results"][0]["line"], 6)
                self.assertEqual(search(12, "")["results"], [])
                for i, budget in enumerate([256, 0], 13):
                    page = search(i, r"(?i:bar)[[:digit:]]{1,3}?", grep_memory=budget)
                    self.assertEqual(page["results"], [dict(path="src.zig", line=1, column=4, text="é BAR123",
                                                            matches=list(range(3, 7)))])
                self.assertIn("error", search(15, r"bar{3,2}"))
                self.assertEqual(search(16, r"(?i)bar\d{3}")["results"][0]["line"], 1)

    def test_regex_session_cancels_long_line(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "target").write_text("a" * 900000 + "\nfinish\n")
            for budget in (256, 0):
                with self.session("-g", "target", "-es", "-m", str(budget), cwd=tmp) as child:
                    self.session_pages(child, 1, "")
                    request = dict(id=2, query="a?" * 500 + "b")
                    child.stdin.write(json.dumps(request).encode() + b"\n")
                    child.stdin.flush()
                    time.sleep(0.05)
                    child.stdin.write(b'{"id":3,"query":"finish"}\n')
                    child.stdin.flush()
                    page = next(r for r in self.replies(child) if r["id"] == 3 and r["done"])
                    self.assertEqual([r["line"] for r in page["results"]], [2])

    def test_regex_preview(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "target").write_text("é" * 3000 + "猫" * 2000)
            with self.session("-g", ".", "-sj", cwd=tmp) as child:
                hit = self.session_pages(child, 1, "猫+$", mode="grep", regex=True)[-1]["results"][0]
                self.assertEqual(hit["column"], 6001)
                end = hit["offset"] + len(hit["text"].encode())
                self.assertEqual(hit["matches"], list(range(6000, end)))
                self.assertGreater(len(hit["matches"]), 1024)
                hit = self.session_pages(child, 2, "$", mode="grep", regex=True)[-1]["results"][0]
                self.assertEqual(hit["column"], 12001)
                self.assertEqual(hit["matches"], [])

    def test_literal_path_sessions(self):
        with tempfile.TemporaryDirectory() as tmp:
            for name in ("hello.txt", "HELLO.md", "H-e-l-l-o.txt"):
                (Path(tmp) / name).touch()
            for flag in ("-s", "-is", "-sj", "-isj"):
                with self.subTest(flag=flag):
                    query = b'{"id":1,"query":"HELLO","literal":true}\n' if "j" in flag else b"HELLO\n"
                    out = subprocess.check_output([hay, "-g", ".", flag], cwd=tmp, input=query, timeout=5)
                    names = json.loads(out.splitlines()[-1])["results"] if "j" in flag else out.strip().decode().splitlines()
                    self.assertCountEqual(names, ["HELLO.md", "hello.txt"] if "i" in flag else ["HELLO.md"])

    def test_literal_session_limits(self):
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "notes"
            text = "a " * 512
            target.write_text("start " + text + "\n" + "a b\n" * 30000)
            (Path(tmp) / "overflow").write_text("a\n" * 50000 + "end\n")
            with self.session("-g", ".", "-sj", "-m", "1", cwd=tmp) as child:
                hits = self.session_pages(child, 1, "a", mode="grep", literal=True)[-1]["results"]
                self.assertEqual({r["path"] for r in hits}, {"notes"})
                self.assertEqual([r["line"] for r in hits], list(range(1, 129)))
                hits = self.session_pages(child, 2, "a b", mode="grep", literal=True)[-1]["results"]
                self.assertEqual([r["line"] for r in hits], list(range(2, 130)))
                hits = self.session_pages(child, 3, text, mode="grep", literal=True)[-1]["results"]
                self.assertEqual(len(hits), 1)
                self.assertEqual(hits[0]["matches"], list(range(6, 1030)))
                self.assertIn("error", self.session_pages(child, 4, text + "a", mode="grep", literal=True)[-1])
                hits = self.session_pages(child, 5, "end", mode="grep", literal=True)[-1]["results"]
                self.assertEqual([r["path"] for r in hits], ["overflow"])

    def test_single_file_session(self):
        for memory in (0, 1):
            with self.subTest(memory=memory), tempfile.TemporaryDirectory() as tmp:
                target = Path(tmp) / ".config"
                target.write_text("a-b\n    abcd\nab\n")
                (Path(tmp) / "other").write_text("ab\n")
                with self.session("-g", ".config", "-is", "-m", str(memory), cwd=tmp) as child:
                    page = self.session_pages(child, 1, "AB", literal=True)[-1]
                    self.assertEqual([r["line"] for r in page["results"]], [2, 3])
                    self.assertEqual(page["results"][0]["matches"], [4, 5])
                    target.write_text("  AB\n")
                    page = self.session_pages(child, 2, "AB", refresh=True, literal=True)[-1]
                    self.assertEqual(page["results"], [dict(path=".config", line=1, column=3,
                                                           text="  AB", matches=[2, 3])])
                    target.unlink()
                    target.mkdir()
                    (target / "new").write_text("AB\n")
                    self.assertEqual(self.session_pages(child, 3, "AB", refresh=True, literal=True)[-1]["results"], [])
                    (target / "new").unlink()
                    target.rmdir()
                    target.write_text("AB again\n")
                    page = self.session_pages(child, 4, "AB", refresh=True, literal=True)[-1]
                    self.assertEqual([r["text"] for r in page["results"]], ["AB again"])

    def test_grep_marks_keep_original_column(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "target").write_text("   alpha\n  beta\n")
            self.start("-p", "alp", terminal_stdin=True, cwd=tmp, env=color_env(NO_COLOR="1"))
            self.wait_for(b"target:1  ")
            self.accept(b"\t\x15bet\t", b"target:1:4:   alpha\ntarget:2:3:  beta\n")

    def test_grep_preview(self):
        with tempfile.TemporaryDirectory() as tmp:
            text = "猫" * 2500 + "target" + "é" * 2500
            (Path(tmp) / "long").write_text(text)
            output = subprocess.check_output([hay, "--json", "--session"], cwd=tmp, timeout=5,
                                             input=b'{"id":1,"mode":"grep","query":"target"}\n')
            hit = json.loads(output.splitlines()[-1])["results"][0]
            self.assertEqual(hit["column"], 7501)
            self.assertEqual(hit["matches"], list(range(7500, 7506)))
            preview = hit["text"].encode()
            self.assertLessEqual(len(preview), 4096)
            self.assertEqual(hit["offset"] + preview.index(b"target"), 7500)

    def test_fuzzy_file_filter_keeps_line_numbers_and_later_queries(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "one").write_text("α\r\nβ other\nother αxβ")
            (root / "two").write_text("α\nβ\nother\nnew query")
            (root / "bad").write_bytes("αβ other\n".encode() + b"\xff")
            out = subprocess.check_output([hay, "-z", "-g", ".", "αβ other"], cwd=root, timeout=5)
            self.assertEqual(out.decode(), "bad:1:1:αβ other\none:3:1:other αxβ\n")
            for budget in ("0", "1"):
                with self.session("-szj", "-m", budget, cwd=root) as child:
                    hits = self.session_pages(child, 1, "αβ other", mode="grep")[-1]["results"]
                    self.assertEqual([(h["path"], h["line"]) for h in hits], [("one", 3)])
                    hits = self.session_pages(child, 2, "nwqr", mode="grep")[-1]["results"]
                    self.assertEqual([(h["path"], h["line"]) for h in hits], [("two", 4)])

    def test_large_fuzzy_file_checks_the_whole_boundary_line(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp, "large")
            data = b"early\n".ljust((1 << 20) - 4, b"x") + "\naXé xyz\r\n".encode()
            data += b"x" * (3 << 20) + b"\nlate"
            path.write_bytes(data)
            args = ["-g", path.name, "-S", str(len(data) + 1), "--threads", "4", "-z"]
            for query, expected in [("early", "large:1:1:early\n"), ("aé xyz", "large:3:1:aXé xyz\n"),
                                    ("late", "large:5:1:late\n"), ("absent", "")]:
                with self.subTest(query=query):
                    result = subprocess.run([hay, *args, query], cwd=tmp, capture_output=True, timeout=10)
                    self.assertEqual((result.returncode, result.stdout), (0 if expected else 1, expected.encode()))
            for budget in ("0", "16"):
                with self.session(*args, "-sj", "-m", budget, cwd=tmp) as child:
                    self.assertEqual(self.session_pages(child, 1, "absent", mode="grep")[-1]["results"], [])
                    hits = self.session_pages(child, 2, "aé xyz", mode="grep")[-1]["results"]
                    self.assertEqual([(h["line"], h["text"]) for h in hits], [(3, "aXé xyz")])
            for suffix, expected in [(b"\0", (1, b"", b"")), (b"\xff", (0, b"large:1:1:early\n", b""))]:
                path.write_bytes(data + suffix)
                result = subprocess.run([hay, *args, "early"], cwd=tmp, capture_output=True, timeout=10)
                self.assertEqual((result.returncode, result.stdout, result.stderr), expected)

    def test_fuzzy_preview_clips_matches(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "long").write_text("x" * 600 + "a" + "x" * 3838 + "bc")
            for budget in ("0", "1"):
                with self.session("-szj", "-m", budget, cwd=tmp) as child:
                    hit = self.session_pages(child, 1, "abc", mode="grep")[-1]["results"][0]
                    self.assertEqual(hit["column"], 601)
                    self.assertEqual(hit["offset"] + len(hit["text"]), 4440)
                    self.assertEqual(hit["matches"], [600, 4439])

    @contextmanager
    def session(self, *args, cwd):
        with subprocess.Popen([hay, *args], cwd=cwd, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
            try:
                yield child
                child.stdin.close()
                self.assertEqual(child.wait(timeout=5), 0)
            finally:
                if child.poll() is None:
                    child.kill()

    def session_pages(self, child, seq, query, **options):
        child.stdin.write(json.dumps(dict(id=seq, query=query, **options)).encode() + b"\n")
        child.stdin.flush()
        return list(self.replies(child, seq))

    def replies(self, child, seq=None):
        pending = b""
        while True:
            while b"\n" not in pending:
                self.assertTrue(select.select([child.stdout], [], [], 5)[0])
                data = os.read(child.stdout.fileno(), 65536)
                self.assertTrue(data)
                pending += data
            line, pending = pending.split(b"\n", 1)
            page = json.loads(line)
            if seq is not None:
                self.assertEqual(page["id"], seq)
            if not page["done"]:
                self.assertNotIn("total", page)
            yield page
            if seq is not None and page["done"]:
                self.assertFalse(pending)
                return

    def test_session_switches_modes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "needle").touch()
            (root / "binary").write_bytes(b"needle\x00")
            (root / "large").write_text("needle" * 20)
            (root / "source").write_text("needle")
            with self.session("-g", ".", "-sj", "-S", "32", "-m", "0", cwd=root) as child:
                def send(seq, query, **options):
                    return self.session_pages(child, seq, query, **options)[-1]["results"]

                self.assertEqual(send(1, "needle", mode="files"), ["needle"])
                hits = send(2, "needle", mode="grep")
                self.assertEqual(hits, [dict(path="source", line=1, column=1, text="needle",
                                             matches=list(range(6)))])
                self.assertEqual(send(3, "needle", mode="files"), ["needle"])
                self.assertEqual(send(4, "needle"), ["needle"])
                self.assertEqual(send(5, "", mode="grep"), [])
                self.assertCountEqual(send(6, "", mode="files"), ["needle", "binary", "large", "source"])
                self.assertIn("error", self.session_pages(child, 7, "needle", mode="unknown")[-1])
                self.assertEqual(send(8, "needle", mode="grep"), hits)

    def test_session_shares_discovery_and_refresh(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = root / "alpha"
            source.write_text("before")
            with self.session("-g", ".", "-sj", cwd=root) as child:
                def send(seq, mode, text, **options):
                    return self.session_pages(child, seq, text, mode=mode, **options)[-1]["results"]

                self.assertEqual(send(1, "files", ""), ["alpha"])
                source.write_text("changed")
                (root / "beta").write_text("changed")
                self.assertEqual([r["path"] for r in send(2, "grep", "changed")], ["alpha"])
                source.write_text("other")
                self.assertCountEqual(send(3, "files", "", refresh=True), ["alpha", "beta"])
                self.assertEqual([r["path"] for r in send(4, "grep", "changed")], ["beta"])
                (root / ".gitignore").write_text("beta\n")
                source.rename(root / "gamma")
                self.assertEqual([r["path"] for r in send(5, "grep", "other", refresh=True)], ["gamma"])
                self.assertEqual(send(6, "files", ""), ["gamma"])
                self.assertEqual(send(7, "grep", "changed"), [])

    def test_session_pages_cover_every_match(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for i in range(20):
                (root / f"part{i}").write_text("".join(f"{'pad ' * (n % 7)}needle {i} {n}\n" for n in range(20)))
            for i in range(280):
                (root / f"needle{i}").touch()
            with self.session("-g", ".", "-sj", cwd=root) as child:
                seq = 0

                def send(query, **options):
                    nonlocal seq
                    seq += 1
                    return self.session_pages(child, seq, query, **options)[-1]

                def key(row):
                    return row if isinstance(row, str) else (row["path"], row["line"])

                for mode, query, kind, count in (
                    ("files", "", {}, 300), ("files", "needle", {"literal": True}, 280),
                    ("files", "ndl", {}, 280), ("files", "needle[0-9]$", {"regex": True}, 10),
                    ("grep", "needle", {"literal": True}, 400), ("grep", "ndl", {}, 400),
                    ("grep", "needle 1[0-9] ", {"regex": True}, 200),
                ):
                    with self.subTest(mode=mode, query=query):
                        options = dict(kind, mode=mode)
                        rows = []
                        while len(rows) < count:
                            page = send(query, offset=len(rows), **options)
                            self.assertEqual(page["total"], count)
                            self.assertEqual(len(page["results"]), min(128, count - len(rows)))
                            rows += map(key, page["results"])
                        self.assertEqual(len(set(rows)), count)
                        end = send(query, offset=count, **options)
                        self.assertEqual((end["results"], end["total"]), ([], count))
                        small = send(query, offset=3, limit=5, **options)["results"]
                        self.assertEqual([key(row) for row in small], rows[3:8])
                        first = send(query, **options)["results"]
                        self.assertEqual([key(row) for row in first], rows[:128])
                self.assertEqual(send("absent", mode="grep", literal=True)["total"], 0)
                self.assertEqual(send("", mode="grep")["total"], 0)
                self.assertIn("offset", send("needle", offset=-1)["error"])
                self.assertEqual(send("needle", offset=2**63 - 1)["results"], [])

    def test_session_grep_pages_without_a_full_cache(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "small").write_text("needle\n" * 300)
            extra = root / "extra"
            extra.write_text("row\n" * 50000 + "uncached\n")
            for memory in (0, 1):
                with self.subTest(memory=memory), self.session("-sj", "-m", str(memory), cwd=root) as child:
                    def send(seq, query, **options):
                        return self.session_pages(child, seq, query, mode="grep", literal=True, **options)

                    pages = send(1, "needle", offset=128)
                    self.assertEqual(len(pages), 1)
                    self.assertEqual([r["line"] for r in pages[0]["results"]], list(range(129, 257)))
                    for seq, (query, count) in enumerate((("needle", 300), ("uncached", 1), ("", 0)), 2):
                        page = send(seq, query, offset=0)[-1]
                        self.assertEqual(page["total"], count)
                        self.assertEqual(len(page["results"]), min(count, 128))
                    self.assertEqual(send(5, "", offset=1)[-1]["total"], 0)
                    if memory:
                        extra.unlink()
                        page = send(6, "needle", offset=256, refresh=True)[-1]
                        self.assertEqual((len(page["results"]), page["total"]), (44, 300))

    def test_session_fuzzy_grep_counts_uncached_matches(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "small").write_text("needle\n" * 300)
            (root / "extra").write_text("row\n" * 50000 + "uncached\n" * 200)
            counts = {"ed": 500, "ndl": 300, "uncached": 200, "absent": 0, "warm": 0}
            for memory in (0, 1):
                for first in ("ed", "warm"):
                    with self.subTest(memory=memory, first=first), self.session("-sj", "-m", str(memory), cwd=root) as child:
                        def send(seq, query, **options):
                            return self.session_pages(child, seq, query, mode="grep", **options)

                        send(1, first)
                        for seq, query in enumerate(("ed", "ndl", "uncached", "absent", "ed"), 2):
                            pages = send(seq, query)
                            self.assertEqual(pages[-1]["count"], counts[query])
                            self.assertEqual(pages[-1]["total"], counts[query])
                            self.assertEqual(len(pages[-1]["results"]), min(128, counts[query]))
                            for page in pages[:-1]:
                                self.assertNotIn("count", page)
                        self.assertNotIn("count", send(7, "needle", literal=True)[-1])
                        self.assertNotIn("count", send(8, "ne+dle", regex=True)[-1])
                        self.assertEqual(len(send(9, "ed", offset=128)[-1]["results"]), 128)
                    with self.subTest(memory=memory, first="count"), self.session("-sj", "-m", str(memory), cwd=root) as child:
                        self.assertEqual(self.session_pages(child, 1, first, mode="grep")[-1]["count"], counts[first])

    def test_grep_pages_across_files_in_all_cache_modes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in ("b", "a", "c"):
                prefix = "row\n" * 50000 if name == "b" else ""
                (root / name).write_bytes((prefix + "needle\r\n" * 163 + "needle").encode())
            for args in ([], ["-m", "0"], ["-m", "1"], ["-m", "4"]):
                with self.subTest(args=args), self.session("-sj", *args, cwd=tmp) as child:
                    seq = 0
                    for query, options in (("needle", dict(literal=True)), ("^ne+dle$", dict(regex=True)), ("ndl", {})):
                        def page(offset, limit):
                            nonlocal seq
                            seq += 1
                            reply = self.session_pages(child, seq, query, mode="grep", offset=offset, limit=limit, **options)[-1]
                            self.assertEqual(reply["total"], 492)
                            self.assertTrue(all(r["text"] == "needle" and r["column"] == 1 for r in reply["results"]))
                            return [(r["path"], r["line"]) for r in reply["results"]]

                        rows = [r for offset in range(0, 492, 89) for r in page(offset, 89)]
                        expected = [(name, n + (50000 if name == "b" else 0)) for name in "abc" for n in range(1, 165)]
                        self.assertCountEqual(rows, expected)
                        self.assertEqual(page(130, 44), rows[130:174])
                        self.assertEqual(page(0, 128), rows[:128])
                        self.assertEqual(page(2**63 - 1, 128), [])

    def test_fuzzy_pages_across_ranking_windows(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "log").write_text("needle\n" * 17000)
            with self.session("-sj", "-m", "0", cwd=tmp) as child:
                for seq, offset in enumerate((8170, 8192, 16600, 256, 16995, 2**63 - 1), 1):
                    reply = self.session_pages(child, seq, "ndl", mode="grep", offset=offset)[-1]
                    self.assertEqual(reply["total"], 17000)
                    self.assertEqual([r["line"] for r in reply["results"]], list(range(offset + 1, min(17000, offset + 128) + 1)))

    def test_uncached_single_file_pages_across_pieces(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp, "log")
            data = (b"needle\r\n" * 100 + b"x" * 1100000 + b"\n") * 5 + b"needle"
            path.write_bytes(data)
            with self.session("-g", "log", "-sj", "-m", "0", "-S", str(len(data)), "--threads", "4", cwd=tmp) as child:
                for flags in (dict(literal=True), dict(regex=True)):
                    lines = []
                    for seq, offset in enumerate(range(0, 501, 91), 1):
                        reply = self.session_pages(child, seq, "needle", mode="grep", offset=offset, limit=91, **flags)[-1]
                        self.assertEqual(reply["total"], 501)
                        self.assertTrue(all(r["text"] == "needle" for r in reply["results"]))
                        lines.extend(r["line"] for r in reply["results"])
                    self.assertEqual(lines, [i for i in range(1, 507) if i % 101])

    def test_summary_session_checks_edits_and_refresh_between_pages(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp, "log")
            log.write_text("before\n" * 300)
            with self.session("-sj", cwd=tmp) as child:
                for seq, flags in enumerate((dict(literal=True), dict(regex=True), {}), 1):
                    def send(query, **options):
                        return self.session_pages(child, seq, query, mode="grep", **flags, **options)[-1]

                    self.assertEqual(send("before")["total"], 300)
                    log.write_text("before\n" * 150 + "after\n")
                    self.assertEqual(len(send("before", offset=128)["results"]), 22)
                    self.assertEqual(send("after")["total"], 1)
                    log.write_text("before\n" * 300)
                    self.assertEqual(send("before", offset=256, refresh=True)["total"], 300)

                cached = self.session_pages(child, 4, "before", mode="grep", grep_memory=1)[-1]
                self.assertEqual(cached["total"], 300)
                self.assertNotIn("count", cached)
                log.write_text("before\n")
                self.assertEqual(self.session_pages(child, 5, "before", mode="grep")[-1]["total"], 1)

    def test_session_mode_errors_keep_the_target(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "target").write_text("value")
            (Path(tmp) / "other").write_text("value")
            with self.session("-g", "target", "-sj", cwd=tmp) as child:
                self.assertIn("error", self.session_pages(child, 1, "", mode="files")[-1])
                page = self.session_pages(child, 2, "value", mode="grep")[-1]
                self.assertEqual([r["path"] for r in page["results"]], ["target"])
            with self.session("-g", ".", "-sjR", cwd=tmp) as child:
                self.assertIn("error", self.session_pages(child, 1, "value", mode="grep")[-1])
                self.assertEqual(self.session_pages(child, 2, "target")[-1]["results"], ["target"])

    def test_session_request_options(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "a-b-c").write_text("a-b-c")
            (Path(tmp) / "ABC").write_text("ABC")
            with self.session("-g", ".", "-sji", cwd=tmp) as child:
                seq = 0

                def send(mode, **options):
                    nonlocal seq
                    seq += 1
                    options.setdefault("literal", True)
                    rows = self.session_pages(child, seq, "abc", mode=mode, **options)[-1]["results"]
                    return rows if mode == "files" else [row["path"] for row in rows]

                for mode in ("files", "grep"):
                    self.assertEqual(send(mode), ["ABC"])
                    self.assertEqual(send(mode, ignore_case=False), [])
                    self.assertCountEqual(send(mode, literal=False), ["ABC", "a-b-c"])
                    self.assertEqual(send(mode), ["ABC"])
                self.assertEqual(send("grep", max_file_size=2), [])
                self.assertEqual(send("grep"), ["ABC"])
                (Path(tmp) / "ABC").write_text("other")
                self.assertEqual(send("grep", grep_memory=0), [])

    def test_session_switch_during_load(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for i in range(32):
                (root / f"part{i}").write_text("needle\n" * 10000)
            with self.session("-g", ".", "-sj", cwd=root) as child:
                child.stdin.write(b'{"id":1,"mode":"grep","query":"needle","limit":1}\n')
                child.stdin.flush()
                replies = self.replies(child)
                first = next(replies)
                self.assertEqual(first["id"], 1)
                self.assertFalse(first["done"])
                (root / "added").write_text("unique")
                requests = [dict(id=i, mode="grep" if i % 2 else "files", query="part", refresh=i % 10 == 0)
                            for i in range(2, 100)]
                requests.append(dict(id=100, mode="files", query="added", refresh=True))
                child.stdin.write(b"".join(json.dumps(r).encode() + b"\n" for r in requests))
                child.stdin.flush()
                reply = next(page for page in replies if page["id"] == 100 and page["done"])
                self.assertEqual(reply["results"], ["added"])
                page = self.session_pages(child, 101, "unique", mode="grep")[-1]
                self.assertEqual([r["path"] for r in page["results"]], ["added"])

    def test_file_session_refresh(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            old = root / 'alpha "café":one'
            old.touch()
            (root / "alpha-hidden").touch()
            (root / ".gitignore").write_text("alpha-hidden\n")
            (root / "other").touch()
            with subprocess.Popen([hay, "-sj", "-g", "."], cwd=root, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
                try:
                    first = self.session_pages(child, 1, "alpha")
                    self.assertEqual(first, [dict(id=1, done=True, total=1, results=[old.name])])
                    old.rename(root / "alpha-two")
                    (root / ".gitignore").write_text("alpha-two\n")
                    self.assertEqual(self.session_pages(child, 2, "alpha")[0]["results"], [old.name])
                    self.assertEqual(self.session_pages(child, 3, "alpha", refresh=True), [
                        dict(id=3, done=False, results=[old.name]),
                        dict(id=3, done=True, total=1, results=["alpha-hidden"]),
                    ])
                    self.assertEqual(self.session_pages(child, 4, "alpha")[0]["results"], ["alpha-hidden"])
                    self.assertIn("error", self.session_pages(child, 5, "a", limit=0)[0])
                    self.assertEqual(len(self.session_pages(child, 6, "", limit=1)[0]["results"]), 1)
                    (root / "alpha-hidden").unlink()
                    (root / "alpha-new").touch()
                    pages = self.session_pages(child, 7, "", refresh=True)
                    self.assertCountEqual(pages[-1]["results"], ["alpha-new", "other"])
                    self.assertEqual(self.session_pages(child, 8, "alpha")[0]["results"], ["alpha-new"])
                    child.stdin.close()
                    self.assertEqual(child.wait(timeout=5), 0)
                finally:
                    if child.poll() is None:
                        child.kill()

    def test_file_session_burst(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "src").mkdir()
            (root / "src" / "main.zig").touch()
            (root / "src" / ".more").touch()
            requests = [dict(id=i, query="main"[:i % 4 + 1], refresh=i in (1, 150)) for i in range(1, 200)]
            requests.append(dict(id=200, query="src mr"))
            output = subprocess.check_output([hay, "--session", "--json", "--hidden", "-g", "src"], cwd=root,
                                             input=b"".join(json.dumps(r).encode() + b"\n" for r in requests), timeout=5)
            self.assertEqual(json.loads(output.splitlines()[-1]), dict(id=200, done=True, total=1, results=["src/.more"]))

    def test_grep_session(self):
        for memory in (0, 1, 2):
            with self.subTest(memory=memory), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                main = root / "café:file"
                main.write_text("test\n" * 45000 + '  readConfig("x")\r\n\n')
                (root / "extra").write_text("rdcfg\n")
                with subprocess.Popen([hay, "--session", "--json", "--grep-memory", str(memory)],
                                      cwd=root, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
                    seq = 0

                    def send(query, **options):
                        nonlocal seq
                        seq += 1
                        return self.session_pages(child, seq, query, mode="grep", **options)[-1]

                    try:
                        full = send("rdcfg")["results"]
                        self.assertEqual(len(full), 2)
                        self.assertEqual(full[0]["path"], "extra")
                        self.assertEqual(full[1], dict(path=main.name, line=45001, column=3,
                                                       text='  readConfig("x")', matches=[2, 5, 6, 9, 11]))
                        self.assertEqual(send("rdcfg", limit=1)["results"], full[:1])
                        self.assertEqual(send("rdcfg")["results"], full)
                        self.assertEqual(len(send("t")["results"]), 128)
                        self.assertEqual(send("rdcfg x")["results"][0]["line"], 45001)
                        self.assertIn("error", send("x" * 65))
                        self.assertIn("error", send("x", limit=129))
                        self.assertEqual(send("")["results"], [])
                        (root / "extra").write_text("replaced")
                        self.assertEqual(send("rdcfg", refresh=True)["results"], full[1:])
                        self.assertEqual(send("replaced")["results"][0]["path"], "extra")
                        main.unlink()
                        (root / "new").write_text("rdcfg")
                        self.assertEqual([r["path"] for r in send("rdcfg", refresh=True)["results"]], ["new"])
                        (root / ".gitignore").write_text("new\n")
                        self.assertEqual(send("rdcfg", refresh=True)["results"], [])
                        child.stdin.close()
                        self.assertEqual(child.wait(timeout=5), 0)
                    finally:
                        if child.poll() is None:
                            child.kill()

    @unittest.skipUnless(sys.platform == "linux", "requires inotify")
    def test_initial_grep_opens_each_file_once(self):
        import ctypes

        libc = ctypes.CDLL(None)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "small").write_text("needle\n")
            (root / "dense").write_text("x\n" * 50000 + "needle\nTWITTER.COM\n")
            (root / "large").write_text("x" * (1 << 20) + "\nneedle\n")
            fd = libc.inotify_init1(os.O_CLOEXEC | os.O_NONBLOCK)
            self.assertGreaterEqual(fd, 0)
            self.addCleanup(os.close, fd)
            self.assertGreaterEqual(libc.inotify_add_watch(fd, os.fsencode(root), 0x20 | 0x10), 0)

            def opens():
                names = []
                while True:
                    try:
                        data = os.read(fd, 4096)
                    except BlockingIOError:
                        return names
                    i = 0
                    while i < len(data):
                        _, mask, _, size = struct.unpack_from("iIII", data, i)
                        if mask == 0x20:
                            names.append(os.fsdecode(data[i + 16:i + 16 + size].rstrip(b"\0")))
                        i += 16 + size

            paths = ["small", "dense", "large"]
            for budget, uncached in ((0, paths), (1, ["dense", "large"]), (4, [])):
                with self.subTest(budget=budget), self.session("-sjHI", "-S", "2000000", "-m", str(budget), cwd=tmp) as child:
                    for seq in (1, 2):
                        hits = self.session_pages(child, seq, "needle$", mode="grep", regex=True)[-1]["results"]
                        self.assertCountEqual([hit["path"] for hit in hits], paths)
                        self.assertCountEqual(opens(), paths if seq == 1 else uncached)

            with self.subTest("ruled out"), self.session("-sjHI", "-S", "2000000", "-m", "1", cwd=tmp) as child:
                time.sleep(1.1)
                expected = [("needle", paths), ("needle", ["dense", "large"]), ("absent", []), ("n.*[xyz]{2}absent", [])]
                for seq, (query, opened) in enumerate(expected, 1):
                    found = self.session_pages(child, seq, query, mode="grep", regex=True)[-1]["results"]
                    self.assertCountEqual([hit["path"] for hit in found], paths if query == "needle" else [])
                    self.assertCountEqual(opens(), opened)

                cases = [
                    ("twitter", False, ["dense"]),
                    ("twitter", False, []),
                    ("twitter.com", False, []),
                    ("twitter", True, ["dense"]),
                    ("twitter", True, ["dense"]),
                ]
                for seq, (query, fold, opened) in enumerate(cases, len(expected) + 1):
                    page = self.session_pages(child, seq, query, mode="grep", literal=True, ignore_case=fold)[-1]
                    self.assertEqual([hit["path"] for hit in page["results"]], ["dense"] if fold else [])
                    self.assertCountEqual(opens(), opened)

    def test_session_finds_every_edit_of_an_uncached_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp, "log")
            other = Path(tmp, "other")
            rows = "FRESH\n" + "row\n" * 60000
            path.write_text(rows + "first\n")
            other.write_bytes(b"\0" * 1500000)
            time.sleep(1.1)
            with self.session("-sj", "-S", "2000000", "-m", "1", cwd=tmp) as child:
                seq = 0

                def search(query, **options):
                    nonlocal seq
                    seq += 1
                    page = self.session_pages(child, seq, query, mode="grep", **options)[-1]
                    return [hit["text"] for hit in page["results"]]

                self.assertEqual(search(""), [])
                for query in ("first", "fresh", "Later", "swapped", "text"):
                    self.assertEqual(search(query, literal=True), ["first"] if query == "first" else [])
                self.assertEqual(search("FIRST", literal=True, ignore_case=True), ["first"])
                self.assertEqual(search("fi[r-s]+t$", regex=True), ["first"])
                self.assertEqual(search("FIRST", literal=True), [])
                before = path.stat()
                with path.open("r+") as file:
                    file.seek(len(rows))
                    file.write("fresh")
                os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns))
                self.assertEqual(path.stat().st_size, before.st_size)
                self.assertEqual(search("fresh", literal=True), ["fresh"])
                self.assertEqual(search("first", literal=True), [])
                with path.open("a") as file:
                    file.write("Later\n")
                self.assertEqual(search("Later", literal=True), ["Later"])
                replacement = Path(tmp, "replacement")
                replacement.write_text(rows + "swapped\n")
                replacement.replace(path)
                self.assertEqual(search("swapped", literal=True), ["swapped"])
                other.write_text("row\n" * 60000 + "text\n")
                self.assertEqual(search("text", literal=True), ["text"])
                path.unlink()
                self.assertEqual(search("swapped", literal=True), [])

    def test_refresh_checks_apply_only_to_the_current_grep_request(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cached = root / "small"
            overflow = root / "large"
            cached.write_text("before\n")
            overflow.write_text("before\n" + "row\n" * 300000)
            time.sleep(1.1)
            with self.session("-sj", "-m", "1", "-S", "2000000", cwd=tmp) as child:
                def search(refresh=False):
                    page = self.session_pages(child, 1, "needle", mode="grep", literal=True, refresh=refresh)[-1]
                    return sorted(hit["path"] for hit in page["results"])

                def edit(path):
                    before = path.stat()
                    with path.open("r+") as file:
                        file.write("needle")
                    os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns))

                self.assertEqual(search(), [])
                edit(cached)
                self.assertEqual(search(refresh=True), ["small"])
                edit(overflow)
                self.assertEqual(search(), ["large", "small"])
                overflow.rename(root / "renamed")
                cached.unlink()
                self.assertEqual(search(refresh=True), ["renamed"])
                (root / "renamed").write_text("")
                self.assertEqual(search(refresh=True), [])
                self.assertEqual(self.session_pages(child, 1, "", mode="files")[-1]["results"], ["renamed"])

    def test_session_keeps_chunk_boundaries_searchable_as_the_tree_outgrows_the_cache(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            rows = ["ordinary"] * 4096
            rows[63], rows[-1] = "abx", "abc"
            (root / "cached").write_text("\n".join(rows))
            extra = root / "extra"
            with self.session("-sj", "-m", "1", cwd=tmp) as child:
                def search(i, text, **opts):
                    page = self.session_pages(child, i, text, mode="grep", **opts)[-1]
                    return sorted((hit["path"], hit["line"]) for hit in page["results"])

                cached = [("cached", 4096)]
                self.assertEqual(search(1, "abc", literal=True), cached)
                extra.write_text("row\n" * 50000 + "abc\n")
                both = cached + [("extra", 50001)]
                self.assertEqual(search(2, "abc", refresh=True, literal=True), both)
                self.assertEqual(search(3, "ABC$", regex=True, ignore_case=True), both)
                self.assertEqual(search(4, "abx", literal=False), [("cached", 64)])
                extra.unlink()
                self.assertEqual(search(5, "abc", refresh=True, literal=True), cached)
                self.assertEqual(search(6, "abc|abx", regex=True), [("cached", 64), *cached])

    def test_grep_refresh_reuses_the_replaced_files_budget(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp, "log")
            path.write_text("row\n" * 30000 + "first\n")
            with self.session("-sj", "-m", "1", cwd=tmp) as child:
                def search(seq, query, refresh=False):
                    page = self.session_pages(child, seq, query, mode="grep", literal=True, refresh=refresh)[-1]
                    return [hit["text"] for hit in page["results"]]

                self.assertEqual(search(1, "first"), ["first"])
                path.write_text("row\n" * 30000 + "second\n")
                self.assertEqual(search(2, "second", True), ["second"])
                path.write_text("third\n")
                self.assertEqual(search(3, "econd"), ["second"])
                self.assertEqual(search(4, "third", True), ["third"])
                self.assertEqual(search(5, "second"), [])

    def test_grep_rereads_files_outside_the_cache(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp, "log")
            path.write_text("before\n")
            with self.session("-sj", "-m", "0", cwd=tmp) as child:
                def search(seq, query, limit=128):
                    page = self.session_pages(child, seq, query, mode="grep", literal=True, limit=limit)[-1]
                    return [hit["text"] for hit in page["results"]]

                self.assertEqual(search(1, "before"), ["before"])
                self.assertEqual(search(2, "after"), [])
                path.write_text("after\n")
                self.assertEqual(search(3, "after", limit=1), ["after"])
                self.assertEqual(search(4, "before"), [])
                self.assertEqual(search(5, "after"), ["after"])

    def test_grep_skips_files_replaced_by_named_pipes(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "data"
            path.write_text("needle")
            with self.session("-g", ".", "-sj", "-m", "0", cwd=tmp) as child:
                self.assertEqual(len(self.session_pages(child, 1, "needle", mode="grep")[-1]["results"]), 1)
                path.unlink()
                os.mkfifo(path)
                self.assertEqual(self.session_pages(child, 2, "need", mode="grep")[-1]["results"], [])

    def test_grep_burst(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "data").write_text("read file\n" * 20000 + "last result")
            requests = [dict(id=i, mode="grep", query="rdfl"[:i % 4 + 1]) for i in range(1, 200)]
            requests.append(dict(id=200, mode="grep", query="lst rslt"))
            result = subprocess.run([hay, "--json", "--session"], cwd=tmp, timeout=10, capture_output=True, check=True,
                                    input=b"".join(json.dumps(r).encode() + b"\n" for r in requests))
            self.assertEqual(result.stderr, b"")
            last = json.loads(result.stdout.splitlines()[-1])
            self.assertTrue(last["done"])
            self.assertEqual(last["id"], 200)
            self.assertEqual(last["results"][0]["line"], 20001)

    def test_session_ranks_each_query(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in ("main.zig", "m-a-i-n.txt", "README.md", "main test", "mail", "Maine", "maîn", "café", ".hidden"):
                (root / name).touch()
            queries = [b"", b"m", b"ma", b"main", b"main", b"main z", b"m", b"M", b"xyz", b"  ", "é".encode()]
            result = subprocess.run([hay, "--session", "--fuzzy"], cwd=root, input=b"\n".join(queries),
                                    capture_output=True, timeout=5, check=True, env=color_env())
            self.assertEqual(result.stderr, b"")
            lines = result.stdout.split(b"\n")
            paths = lines[:lines.index(b"")]
            self.assertEqual(len(paths), 8)
            self.assertNotIn(b".hidden", paths)
            snapshot = b"".join(path + b"\n" for path in paths)
            expected = bytearray()
            for query in queries:
                ranked = subprocess.run([hay, "-z", query], input=snapshot, capture_output=True, timeout=5)
                self.assertIn(ranked.returncode, (0, 1))
                expected.extend(ranked.stdout + b"\n")
            self.assertEqual(result.stdout, expected)

    def test_session_snapshot(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "old").touch()
            with subprocess.Popen([hay, "--session", "-g", "."], cwd=root, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
                try:
                    for query in (b"o", b"ol"):
                        child.stdin.write(query + b"\n")
                        child.stdin.flush()
                        self.assertTrue(select.select([child.stdout], [], [], 5)[0])
                        self.assertEqual(os.read(child.stdout.fileno(), 1024), b"old\n\n")
                        if query == b"o":
                            (root / "old").rename(root / "other")
                    self.assertEqual(subprocess.check_output([hay, "--files", "-g", ".", "o"], cwd=root, timeout=5), b"other\n")
                    child.stdin.close()
                    self.assertEqual(child.wait(timeout=5), 0)
                finally:
                    if child.poll() is None:
                        child.kill()
            self.assertEqual(subprocess.check_output([hay, "-g", ".", "--session"], cwd=root, input=b"o\n", timeout=5), b"other\n\n")

    def test_session_rejects_nul_and_continues(self):
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "note<1").touch()
            for mode in ("-s", "-zs", "-es"):
                with self.subTest(mode=mode):
                    result = subprocess.run([hay, mode], input=b"\0\nnote\n", cwd=tmp,
                                            capture_output=True, timeout=5, check=True)
                    self.assertEqual(result.stdout, b"\nnote<1\n\n")
                    self.assertIn(b"NUL", result.stderr)

    def test_session_pages_and_errors(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / ".gitignore").write_text("*.log\n")
            (root / ".hidden.log").touch()
            for i in range(175):
                (root / f"item{i}").touch()
            data = b"item\r\n" + b"x" * 65 + b"\na b c d e f g h i\n" + b" " * 1025 + b"\n" + b"x" * 20000 + b"\nhidden\n"
            result = subprocess.run([hay, "--hidden", "--session", "-z", "--no-ignore"], cwd=root,
                                    input=data, capture_output=True, timeout=5, check=True)
            page, rest = result.stdout.split(b"\n\n", 1)
            paths = page.splitlines()
            self.assertEqual(len(paths), 128)
            self.assertEqual(len(set(paths)), 128)
            self.assertTrue(all(path.startswith(b"item") for path in paths))
            self.assertEqual(rest, b"\n\n\n\n.hidden.log\n\n")
            self.assertEqual(len(result.stderr.splitlines()), 4)
            self.assertIn(b"1024", result.stderr)

    def test_directory_modes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "-project"
            root.mkdir()
            for name in ("main.zig", "m-a-i-n.zig", "other"):
                (root / name).write_bytes(b"content")
            cases = [
                (["-g", "./-project", "-z", "main"], b"./-project/main.zig\n./-project/m-a-i-n.zig\n"),
                (["--glob=./-project/", "main"], b"./-project/main.zig\n"),
                (["-i", "-g", "./-project", "MaIn"], b"./-project/main.zig\n"),
                (["-g", root, "main"], os.fsencode(root / "main.zig") + b"\n"),
                (["-g", root, "content"], b""),
                (["-g", root, "absent"], b""),
            ]
            for args, expected in cases:
                with self.subTest(args=args):
                    result = subprocess.run([hay, "--files", *args], input=b"main\ncontent\n", cwd=tmp, capture_output=True, timeout=5)
                    self.assertEqual(result.returncode, 0 if expected else 1, result.stderr)
                    self.assertEqual(result.stdout, expected)
            for args in (["-g", root / "main.zig" / "subdir"], ["-g", "missing", "main"], ["-g", "missing"]):
                with self.subTest(args=args):
                    result = subprocess.run([hay, *args], input=b"main\n", cwd=tmp, capture_output=True, timeout=5)
                    self.assertEqual(result.returncode, 2)
                    self.assertIn(b"cannot open", result.stderr)
                    self.assertNotIn(b"FileNotFound", result.stderr)
                    self.assertEqual(result.stdout, b"")

    def test_bare_query_prints_matching_lines(self):
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "main.zig").write_text("no hit here\n")
            (root / "main").mkdir()
            (root / "main" / "notes").write_text("MAIN\nm-a-i-n\n  main here\n")
            result = subprocess.run([hay, "main"], cwd=tmp, stdin=slave, capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, b"main/notes:3:3:  main here\n")
            self.assertEqual(result.stderr, b"")

    def test_picker_without_query_searches_file_contents(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "notes").write_text("first\n  main here\n")
            self.start("-p", cwd=tmp, terminal_stdin=True, env=color_env(NO_COLOR="1"))
            self.wait_for(b"notes:1  ")
            self.accept(b"main", b"notes:2:3:  main here\n")

    def test_query_is_never_a_search_root(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "main.zig").touch()
            (root / "main").mkdir()
            (root / "main" / "child").touch()
            (root / "m-a-i-n").touch()
            for query, matches in [("main", [b"main.zig", b"main/child"]), ("main.zig", [b"main.zig"])]:
                with self.subTest(query=query):
                    out = subprocess.check_output([hay, query, "--files"], cwd=tmp, timeout=5)
                    self.assertCountEqual(out.splitlines(), matches)
                    out = subprocess.check_output([hay, query], input=b"from stdin main.zig\n", cwd=tmp, timeout=5)
                    self.assertEqual(out, b"from stdin main.zig\n")

    def test_explicit_target_errors(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "notes").touch()
            for args, hint in [(["-f", "-g", "notes"], b"directory"), (["-g", ".", "-g", "notes"], b"query"),
                               (["-g", "."], b"query"), (["-g", "notes"], b"query"),
                               (["-g", "missing"], b"no such file or directory")]:
                with self.subTest(args=args):
                    result = subprocess.run([hay, *args], cwd=tmp, capture_output=True, timeout=5)
                    self.assertEqual(result.returncode, 2)
                    self.assertEqual(result.stdout, b"")
                    self.assertIn(hint, result.stderr)

    def test_unreadable_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            locked = Path(tmp, "locked")
            locked.write_text("needle\n")
            locked.chmod(0)
            if os.access(locked, os.R_OK):
                self.skipTest("current user can read files without read permissions")
            for args in (["needle"], ["-e", "needle"], ["-z", "needle"], ["-s"]):
                with self.subTest(args=args):
                    result = subprocess.run([hay, "-g", "locked", *args], cwd=tmp, capture_output=True,
                                            input=b'{"id":1,"query":"needle"}\n', timeout=5)
                    self.assertEqual(result.returncode, 2)
                    self.assertEqual(result.stdout, b"")
                    self.assertIn(b"locked", result.stderr)
                    self.assertIn(b"permission denied", result.stderr)
            Path(tmp, "readable").write_text("needle\n")
            out = subprocess.check_output([hay, "-g", ".", "needle"], cwd=tmp, timeout=5)
            self.assertEqual(out, b"readable:1:1:needle\n")

    def test_discovery(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / ".git").mkdir()
            (root / ".gitignore").write_bytes(
                b"# ignore\n*.log\r\n!keep.log\n/build/\n**/cache/\nsrc/*.bin\n"
                b"temp?\n\\#literal\n\\!bang\nlogs/[ab].txt\n"
            )
            visible = {"keep.log", "src/a.txt", "src/build/ok", "src/sub/x.bin", "src/ok.log", "logs/c.txt", "temp"}
            hidden = {".gitignore", ".env", ".config/app", "src/.gitignore"}
            ignored = {"build/out", "src/cache/junk", "cache/file", "a.log", "src/n.bin", "src/drop.log",
                       "temp1", "#literal", "!bang", "logs/a.txt", "src/drop.txt"}
            for name in visible | hidden | ignored | {".private.log", "bad\nname", "dir\nname/skip"}:
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()
            (root / "src/.gitignore").write_text("!ok.log\ndrop.txt\n")
            (root / "src/loop").symlink_to(root)
            (root / "link").symlink_to(root / "temp")
            os.mkfifo(root / "fifo")
            for flags, expected in [
                ([], visible), (["--hidden"], visible | hidden), (["--no-ignore"], visible | ignored),
                (["--hidden", "--no-ignore"], visible | hidden | ignored | {".private.log"}),
            ]:
                with self.subTest(flags=flags):
                    out = subprocess.check_output([hay, "-g", ".", "--files", *flags], cwd=root, input=b"unrelated\n", timeout=5)
                    self.assertCountEqual(out.decode().splitlines(), expected)
            out = subprocess.check_output([hay, "-g", "src", "--files"], cwd=root, timeout=5)
            self.assertCountEqual(out.decode().splitlines(), [s for s in visible if s.startswith("src/")])

    def test_ignore_precedence(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / ".git/info").mkdir(parents=True)
            (root / ".git/info/exclude").write_text("*.tmp\n/only-here.txt\n")
            (root / ".gitignore").write_text("!keep.tmp\n")
            (root / "sub").mkdir()
            (root / "sub/.gitignore").write_text("!other.tmp\n")
            for name in ("only-here.txt", "sub/only-here.txt", "sub/other.tmp", "sub/keep.tmp", "sub/drop.tmp"):
                (root / name).touch()
            expected = ["sub/only-here.txt", "sub/other.tmp", "sub/keep.tmp"]
            for arg in (".", "sub"):
                out = subprocess.check_output([hay, "-g", arg, "--files"], cwd=root, timeout=5)
                self.assertCountEqual(out.decode().splitlines(), expected)

    def test_global_ignore_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp, "home")
            root = Path(tmp, "work")
            repo = root / "repo"
            (home / ".config/git").mkdir(parents=True)
            (home / "xdg/git").mkdir(parents=True)
            (repo / ".git/info").mkdir(parents=True)
            (repo / "sub").mkdir()
            names = ["one", "two", "three", "sub/one", "sub/two", "sub/three"]
            for name in names:
                (repo / name).write_text("needle\n")
            (root / "one").write_text("needle\n")

            def check(expected, *args, cwd=repo, **env):
                with self.subTest(args=args, env=env, expected=expected):
                    env = {**os.environ, "HOME": str(home), "XDG_CONFIG_HOME": "", **env}
                    out = subprocess.check_output([hay, "-f", *args], cwd=cwd, env=env, timeout=5, text=True)
                    self.assertCountEqual(out.split(), expected)

            check(names)
            (home / "rules").write_text("/one\n")
            (home / ".config/git/ignore").symlink_to(home / "rules")
            check(names[1:])
            check(["one", *("repo/" + name for name in names[1:])], cwd=root)
            check(["sub/one", "sub/two", "sub/three"], "-g", "sub")
            check(names, "-I")
            check(names, HOME="")
            (home / "xdg/git/ignore").write_text("two\n")
            check(["one", "three", "sub/one", "sub/three"], XDG_CONFIG_HOME=str(home / "xdg"))
            (repo / ".git/info/exclude").write_text("!/one\n")
            check(names)
            (repo / ".git/info/exclude").unlink()
            (repo / ".gitignore").write_text("!one\n")
            check(names)
            (repo / ".gitignore").unlink()
            (home / ".config/git/config").write_text("[core]\nexcludesFile = ~/other rules\n")
            (home / "other rules").write_text("three\n")
            check(["one", "two", "sub/one", "sub/two"])
            env = {**os.environ, "HOME": str(home), "XDG_CONFIG_HOME": ""}
            out = subprocess.check_output([hay, "-g", ".", "needle"], cwd=repo, env=env, timeout=5, text=True)
            self.assertCountEqual([line.split(":")[0] for line in out.splitlines()], ["one", "two", "sub/one", "sub/two"])
            (home / ".gitconfig").write_text("[core]\nexcludesFile =\n")
            check(names)

    def test_select_files_by_path_or_glob(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp, "work")
            files = ["a.zig", "a.c", "src/b.zig", "src/cli/c.zig", "src/cli/c.c", "lib/src/d.md", "lib/mysrc.c", "app/[id]/e.c"]
            for name in [*files, "build/out.c", ".github/ci.yml", ".env", "../other/f.zig", "../other/deep/g.c"]:
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                (root / name).write_text("needle\n")
            (root / ".gitignore").write_text("build/\n")
            src = ["src/b.zig", "src/cli/c.zig", "src/cli/c.c"]
            for values, expected in [
                (["src"], src), (["src/"], src), (["./src"], ["./" + name for name in src]),
                (["src/b.zig"], ["src/b.zig"]),
                (["*.zig"], ["a.zig", "src/b.zig", "src/cli/c.zig"]),
                (["src/*.zig"], ["src/b.zig", "src/cli/c.zig"]),
                (["src/cli/c.?"], ["src/cli/c.c"]),
                (["*src*"], [*src, "lib/src/d.md", "lib/mysrc.c"]),
                (["*.[cm]*"], ["a.c", "src/cli/c.c", "lib/src/d.md", "lib/mysrc.c", "app/[id]/e.c"]),
                (["a.*"], ["a.zig", "a.c"]),
                (["**/[ac].*"], ["a.zig", "a.c", "src/cli/c.zig", "src/cli/c.c"]),
                (["*"], files), ([".", "*.zig"], files),
                (["src", "*.zig"], [*src, "a.zig"]),
                (["src", "src/cli"], src),
                (["a.c", "a.zig", "src/cli/c.c"], ["a.c", "a.zig", "src/cli/c.c"]),
                (["src/cli", "lib/*.c"], ["src/cli/c.zig", "src/cli/c.c", "lib/mysrc.c"]),
                (["app/[id]"], ["app/[id]/e.c"]), (["app/[id]/*.c", "a.c"], ["app/[id]/e.c", "a.c"]),
                (["build"], ["build/out.c"]), (["build", "a.c"], ["build/out.c", "a.c"]),
                (["build/out.c", "a.c"], ["build/out.c", "a.c"]), (["build/*.c", "a.c"], ["build/out.c", "a.c"]),
                ([".github", ".env"], [".github/ci.yml", ".env"]), ([".e*"], []),
                (["../other"], ["../other/f.zig", "../other/deep/g.c"]),
                (["../other/*.c"], ["../other/deep/g.c"]),
                (["../other/deep", "../other/f.zig"], ["../other/deep/g.c", "../other/f.zig"]),
                ([f"{root}/src/*.c"], [f"{root}/src/cli/c.c"]),
                (["*.none"], []),
            ]:
                flags = [flag for value in values for flag in ("-g", value)]
                for args in (["needle"], ["-e", "need.e"], ["-z", "needle"], ["-f"]):
                    if args == ["-f"] and values == ["src/b.zig"]:
                        continue
                    with self.subTest(values=values, args=args):
                        result = subprocess.run([hay, *args, *flags], cwd=root, input=b"needle\n", capture_output=True, timeout=5)
                        self.assertEqual((result.returncode, result.stderr), (0 if expected else 1, b""))
                        self.assertCountEqual([line.split(":")[0] for line in result.stdout.decode().splitlines()], expected)
            with self.session("-sj", "-g", "src", "-g", "*.md", cwd=root) as child:
                hits = self.session_pages(child, 1, "needle", mode="grep")[-1]["results"]
                self.assertCountEqual([hit["path"] for hit in hits], [*src, "lib/src/d.md"])
            (root / "link").symlink_to("src")
            out = subprocess.check_output([hay, "-f", "-g", "link"], cwd=root, timeout=5, text=True)
            self.assertCountEqual(out.split(), [name.replace("src", "link", 1) for name in src])
            for values, hint in [
                (["scr"], b"'scr': no such file"), (["src", "scr"], b"'scr': no such file"), (["scr/*.c"], b"no such file"),
                (["scr/*.c", "src"], b"'scr': no such file"), (["a.c/*"], b"not a directory"), (["a.c/*", "src"], b"not a directory"),
                (["a.c/b", "src"], b"cannot open 'a.c/b'"), (["app/[id]/no.c"], b"no such file"), (["*.{c,zig}"], b"braces"), (["link", "src"], b"symbolic link"),
                (["src", "../other"], b"same folder tree"), (["src", "/"], b"same folder tree"),
            ]:
                with self.subTest(values=values):
                    flags = [flag for value in values for flag in ("-g", value)]
                    result = subprocess.run([hay, "needle", *flags], cwd=root, capture_output=True, timeout=5)
                    self.assertEqual((result.returncode, result.stdout), (2, b""))
                    self.assertIn(hint, result.stderr)

    def test_globs_leave_other_files_unopened(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "src").mkdir()
            (root / "src/a.c").write_text("needle\n")
            (root / "large").write_bytes(b"x" * (2 << 20))
            (root / "locked").write_text("needle\n")
            (root / "locked").chmod(0)
            (root / "folder").mkdir()
            (root / "folder").chmod(0)
            self.addCleanup(lambda: (root / "folder").chmod(0o700) if (root / "folder").exists() else None)
            for values in (["src/*.c"], ["src/a.c", "src"]):
                flags = [flag for value in values for flag in ("-g", value)]
                result = subprocess.run([hay, "needle", *flags], cwd=root, capture_output=True, timeout=5)
                self.assertEqual((result.returncode, result.stdout, result.stderr), (0, b"src/a.c:1:1:needle\n", b""))
            (root / "folder").chmod(0o700)

    def test_ignore_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "sub/deep").mkdir(parents=True)
            names = [folder + name for folder in ("", "sub/", "sub/deep/") for name in ("one", "two", "three")]
            for name in names:
                (root / name).touch()
            (root / "rules").write_text("one\n")
            (root / ".ignore").symlink_to("rules")
            (root / "sub/.ignore").write_text("!one\n/two\n")

            def check(expected, *args):
                with self.subTest(args=args, expected=expected):
                    out = subprocess.check_output([hay, "-f", *args], cwd=root, timeout=5, text=True)
                    self.assertCountEqual(out.split(), expected)

            kept = [name for name in names if name not in ("one", "sub/two")]
            check([*kept, "rules"])
            check([name for name in kept if name.startswith("sub/deep/")], "-g", "sub/deep")
            check([*names, "rules"], "-I")
            (root / "sub/.git").mkdir()
            (root / "sub/.gitignore").write_text("one\n")
            (root / "sub/deep/.gitignore").write_text("three\n!two\n")
            kept.remove("sub/deep/three")
            check([*kept, "rules"])
            check([name for name in kept if name.startswith("sub/")], "-g", "sub")
            check([name for name in kept if name.startswith("sub/deep/")], "-g", "sub/deep")

    def test_linked_worktree_excludes(self):
        with tempfile.TemporaryDirectory() as tmp:
            common = Path(tmp, "main repo", ".git")
            admin = common / "worktrees" / "linked"
            admin.mkdir(parents=True)
            (admin / "commondir").write_text("../..\n")
            (common / "info").mkdir()
            (common / "info/exclude").write_text("/src/*.tmp\n")
            root = Path(tmp, "linked")
            (root / "src").mkdir(parents=True)
            (root / ".gitignore").write_text("!keep.tmp\n")
            for name in ("keep.tmp", "skip.tmp"):
                (root / "src" / name).write_text("needle\n")
            for path in (admin, os.path.relpath(admin, root)):
                with self.subTest(path=path):
                    (root / ".git").write_text(f"gitdir: {path}\n")
                    out = subprocess.check_output([hay, "-f"], cwd=root, timeout=5)
                    self.assertEqual(out, b"src/keep.tmp\n")
                    out = subprocess.check_output([hay, "-g", "src", "needle"], cwd=root, timeout=5)
                    self.assertEqual(out, b"src/keep.tmp:1:1:needle\n")
            out = subprocess.check_output([hay, "-fI"], cwd=root, timeout=5)
            self.assertCountEqual(out.splitlines(), [b"src/keep.tmp", b"src/skip.tmp"])

    def test_large_directory(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            paths = [f"file{i:04}.zig" for i in range(1100)]
            for name in paths:
                (root / name).touch()
            (root / ".gitignore").write_text("file*7.zig\n")
            out = subprocess.check_output([hay, "-g", ".", "--files", "file"], cwd=root, timeout=5)
            self.assertCountEqual(out.decode().splitlines(), [s for s in paths if not s.endswith("7.zig")])

    def test_parallel_discovery(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            paths = {f"d{i}/s{j}/file{k:04}.zig" for i in range(6) for j in range(2) for k in range(128)}
            for name in paths:
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()
            for args in ([".zig"], ["-z", "flzg"], ["-e", "^.{0,300}zig$"], []):
                out = subprocess.check_output([hay, "-g", ".", "--files", *args], cwd=root, timeout=5)
                self.assertCountEqual(out.decode().splitlines(), paths)

    def terminal_output(self, args, data, cwd=None, **env):
        master, slave = pty.openpty()
        try:
            tty.setraw(slave)
            subprocess.run([hay, *args], input=data, stdout=slave, cwd=cwd, env=color_env(**env), timeout=5, check=True)
            self.assertTrue(select.select([master], [], [], 5)[0])
            return os.read(master, 4096)
        finally:
            os.close(slave)
            os.close(master)

    def test_terminal_grep_locations(self):
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "target").write_bytes(b"skip\nxx ab!\n")
            colored = b"target:\x1b[36m2\x1b[39m:\x1b[33m4\x1b[39m:xx \x1b[32mab\x1b[39m!\n"
            plain = b"target:2:4:xx ab!\n"
            for query in (["ab"], ["-e", "a[b]"], ["-z", "ab"]):
                args = ["-g", "target", *query]
                with self.subTest(query=query):
                    self.assertEqual(self.terminal_output(args, b"", cwd=tmp), colored)
                    self.assertEqual(self.terminal_output(args, b"", cwd=tmp, NO_COLOR="1"), plain)
                    self.assertEqual(self.terminal_output(args, b"", cwd=tmp, TERM="dumb"), plain)
                    self.assertEqual(subprocess.check_output([hay, *args], cwd=tmp, env=color_env(), timeout=5), plain)

    def test_terminal_matches(self):
        cases = [
            (["-e", "a+"], b"skip\nxaa!a\n", b"x\x1b[32maa\x1b[39m!a\n"),
            (["-e", "$"], b"end\n", b"end\n"),
            (["main"], b"skip\ndomain main\n", b"do\x1b[32mmain\x1b[39m \x1b[32mmain\x1b[39m\n"),
            (["aba"], b"ababa", b"\x1b[32mababa\x1b[39m\n"),
            (["-i", "aba"], b"AbAbA abA", b"\x1b[32mAbAbA\x1b[39m \x1b[32mabA\x1b[39m\n"),
            (["-z", "ab"], b"a-b\nab\n", b"\x1b[32mab\x1b[39m\n\x1b[32ma\x1b[39m-\x1b[32mb\x1b[39m\n"),
            (["-z", "cd ab bc"], b"xabcdy\n", b"x\x1b[32mabcd\x1b[39my\n"),
            (["-z", "éx"], "aé x\n".encode(), "a\x1b[32mé\x1b[39m \x1b[32mx\x1b[39m\n".encode()),
            ([""], b"plain\n", b"plain\n"),
            (["-z", " "], b"plain\n", b"plain\n"),
        ]
        for args, data, expected in cases:
            with self.subTest(args=args):
                self.assertEqual(self.terminal_output(args, data), expected)

    def test_parallel_terminal_output_can_expand_and_keep_piece_order(self):
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        tty.setraw(slave)
        piece = 256 << 10
        with tempfile.TemporaryFile() as source:
            source.write(b"a\n" * 32000)
            source.write(b"x" * (piece - source.tell() - 3) + b"\nzaaa!\n")
            source.write(b"skip\n" * 1700000 + b"zz aa")
            expected = b"\x1b[32ma\x1b[39m\n" * 32000 + b"z\x1b[32maaa\x1b[39m!\nzz \x1b[32maa\x1b[39m\n"
            for args in (["-e", "a+"], ["a"]):
                source.seek(0)
                data = bytearray()
                with subprocess.Popen([hay, *args], stdin=source, stdout=slave, env=color_env()) as child:
                    while len(data) < len(expected):
                        self.assertTrue(select.select([master], [], [], 5)[0])
                        data.extend(os.read(master, 65536))
                    self.assertEqual(child.wait(timeout=5), 0)
                    self.assertEqual(data, expected)

    def test_plain_output(self):
        data = b"before main after\n"
        for args in (["main"], ["-i", "MAIN"], ["-z", "main"]):
            with self.subTest(args=args):
                self.assertEqual(self.terminal_output(args, data, NO_COLOR="1"), data)
                self.assertEqual(self.terminal_output(args, data, TERM="dumb"), data)
                self.assertEqual(subprocess.check_output([hay, *args], input=data, env=color_env(), timeout=5), data)
                with tempfile.TemporaryFile() as output:
                    subprocess.run([hay, *args], input=data, stdout=output, env=color_env(), timeout=5, check=True)
                    output.seek(0)
                    self.assertEqual(output.read(), data)

    def test_ranked_file_output_keeps_columns_and_order_when_a_batch_overflows(self):
        with tempfile.TemporaryDirectory() as root:
            lines = [b"ab-", b"xx ab", b"a-b", b"prefix ab " + b"x" * (550 << 10)]
            rows = lines[:3] * 5000 + [lines[-1]]
            path = Path(root, "large")
            path.write_bytes(b"\n".join(rows))
            args = ["-z", "-g", path.name, "ab"]
            serial = subprocess.check_output([hay, "--threads", "1", *args], cwd=root, timeout=15)
            parallel = subprocess.check_output([hay, "--threads", "4", *args], cwd=root, timeout=15)
            self.assertTrue(parallel == serial)
            output = parallel.splitlines()
            self.assertEqual(len(output), len(rows))
            for record in output:
                name, number, column, body = record.split(b":", 3)
                self.assertEqual(name, b"large")
                self.assertEqual(body, rows[int(number) - 1])
                self.assertEqual(int(column), body.index(b"a") + 1)

    def test_ranked_output_across_buffer_boundaries(self):
        sizes = (65535, 65536, 65537, 131073)
        lines = [b"main" + b"x" * (size - 4) for size in sizes]
        data = b"\n".join(reversed(lines))
        result = subprocess.check_output([hay, "-z", "main"], input=data, timeout=5)
        self.assertEqual(result, b"\n".join(lines) + b"\n")

    def test_picker_without_color(self):
        self.start("-zp", "ab", env=color_env(NO_COLOR="1"))
        self.feed(b"a-b\n")
        screen = self.wait_for(b"a-b")
        self.assertNotRegex(screen, rb"\x1b\[3[0-9]m")
        self.accept(b"", b"a-b\n")

    def test_regex_search(self):
        cases = [
            (["-e", r"^(foo|bar)\d+$"], b"foo123\nfoo5\nbar\nfoo\nbar0", b"foo123\nfoo5\nbar0\n"),
            (["--regex=a.b"], "a.b\nacb\na猫b\na-b\nab\n".encode(), "a.b\nacb\na猫b\na-b\n".encode()),
            (["-ei=^ab?c+$"], b"aCc\nAbc\nACDC\nabc\n", b"aCc\nAbc\nabc\n"),
            (["-e", r"\bfoo\b"], b"foobar\nfoo!\na foo\n", b"foo!\na foo\n"),
            (["-e", r"^[^0-9]+$"], b"a\n42\n!\n", b"a\n!\n"),
            (["-e", "^$"], b"\nalpha\n\n", b"\n\n"),
            (["-e", "$"], b"a\n\nb", b"a\n\nb\n"),
            (["-e", ""], b"a\n\nb", b"a\n\nb\n"),
            (["-e", "^c"], b"ab\n", b""),
            (["-e", "--", "-a+"], b"-aaa\nb\n", b"-aaa\n"),
            (["-e", "a.*b"], b"a\nb\n", b""),
            (["-e", r"^(?:ab|cd){2,3}$"], b"ab\nabcd\nababcd\nabcdabcd\n", b"abcd\nababcd\n"),
            (["-e", r"(?i)^foo(?-i:Bar)$"], b"FOOBar\nfooBAR\n", b"FOOBar\n"),
            (["-ie", r"^(?-i:Id)\x3a[[:xdigit:]]{2}$"], b"ID:ff\nId:Ab\nId:g0\n", b"Id:Ab\n"),
            (["-e", r"^\x{732b}{2,}$"], "猫\n猫猫\n".encode(), "猫猫\n".encode()),
            (["-e", r"(?x)^ msg = [[:alpha:]]+ $"], b"msg=ok\nmsg=9\n", b"msg=ok\n"),
            (["-e", r"(?R)^ok$"], b"ok\r\nok\n", b"ok\r\nok\n"),
            (["-e", "x" * 1024], b"x" * 1024, b"x" * 1024 + b"\n"),
        ]
        for args, data, expected in cases:
            with self.subTest(args=args):
                result = subprocess.run([hay, *args], input=data, capture_output=True, timeout=5)
                self.assertEqual(result.returncode, 0 if expected else 1, result.stderr)
                self.assertEqual(result.stdout, expected)

    def test_regex_grep_print(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "source").write_text("é readConfig()\r\nskip\nreadFile()")
            for args in (["-e", "-g", ".", r"read(Config|File)\(\)$"], ["-g", "source", "--regex", r"read\w+\("]):
                out = subprocess.check_output([hay, *args], input=b"", cwd=tmp, timeout=5)
                self.assertEqual(out, "source:1:4:é readConfig()\nsource:3:1:readFile()\n".encode())
            out = subprocess.check_output([hay, "-g", "source", "-e", "$"], input=b"", cwd=tmp, timeout=5)
            self.assertEqual(out.splitlines()[1], b"source:2:5:skip")

    def test_regex_prefilter_keeps_lines_columns_and_order(self):
        pattern = r"svc-(0[0-9]|1[0-5]).*ms=[89][0-9]{2}"
        miss = b"svc-01 ms=100\n"
        first = "é svc-12 ms=900".encode()
        second = b"svc-01 ms=801 ms=990"
        data = (miss * 16384 + first + b"\n" + b"ms=900 svc-02\n" +
                b"svc-10 " + b"a" * 65536 + b" ms=100\n" + second)
        out = subprocess.check_output([hay, "-e", pattern], input=data, timeout=5)
        self.assertEqual(out, first + b"\n" + second + b"\n")
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "log").write_bytes(data)
            out = subprocess.check_output([hay, "-g", "log", "-e", pattern], cwd=tmp, timeout=5)
            self.assertEqual(out, b"log:16385:4:" + first + b"\nlog:16388:1:" + second + b"\n")
            for budget in (256, 0):
                with self.session("-g", "log", "-es", "-m", str(budget), cwd=tmp) as child:
                    hits = self.session_pages(child, 1, pattern)[-1]["results"]
                    self.assertEqual([(h["line"], h["column"]) for h in hits], [(16385, 4), (16388, 1)])
                    self.assertEqual(hits[1]["matches"], list(range(len(second))))

    def test_regex_alternatives_of_different_lengths(self):
        pattern = r"x=[89]|ms=[12]7"
        data = (b"trace=17\nms=37\n" * 8192 + b"trace=27 x=8 ms=17\n" +
                b"m0007\n" * 16384 + b"ms=27\nx=9")
        out = subprocess.check_output([hay, "-e", pattern], input=data, timeout=5)
        self.assertEqual(out, b"trace=27 x=8 ms=17\nms=27\nx=9\n")
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "log").write_bytes(data)
            out = subprocess.check_output([hay, "-g", "log", "-e", pattern], cwd=tmp, timeout=5)
            self.assertEqual(out, b"log:16385:10:trace=27 x=8 ms=17\nlog:32770:1:ms=27\nlog:32771:1:x=9\n")

    def test_print_large_files_without_mixing_their_lines(self):
        with tempfile.TemporaryDirectory() as root:
            counts = {"large.log": 120000, **{f"{i}.log": 9000 for i in range(12)}}
            for name, count in counts.items():
                lines = "".join(f"{'-' * (i % 40)} level=x ms={i} {'pad' * 8}\n" for i in range(count))
                Path(root, name).write_text(lines)
            result = subprocess.run(
                [hay, "-e", "-g", ".", "[a-z]+=[0-9]+ "], cwd=root,
                stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            groups = [(name, list(lines)) for name, lines in groupby(result.stdout.splitlines(), lambda line: line.split(":", 1)[0])]
            self.assertEqual(sorted(name for name, _ in groups), sorted(counts))
            for name, lines in groups:
                expected = [f"{name}:{i + 1}:{i % 40 + 10}:{'-' * (i % 40)} level=x ms={i} {'pad' * 8}" for i in range(counts[name])]
                self.assertTrue(lines == expected, name)

    def test_print_large_explicit_file(self):
        piece = 256 << 10
        with tempfile.TemporaryDirectory() as root:
            path = Path(root, "large.log")
            data = bytearray(b"hit-0\n")
            expected = bytearray(b"large.log:1:1:hit-0\n")
            for i in range(1, 35):
                data.extend(b"x" * ((16 << 10) + i * piece - i % 6 - len(data)))
                data.extend("\U0001f34e\r\n".encode())
                data.extend(b"\n\xc3\xa9 hit-%d\r\n" % i)
                expected.extend(b"large.log:%d:4:\xc3\xa9 hit-%d\n" % (3 * i + 1, i))
            data.extend(b"x" * (3 * piece) + b"\r\nhit-35")
            expected.extend(b"large.log:105:1:hit-35\n")
            path.write_bytes(data)
            for args in (["hit-"], ["-e", r"hit-\d+$"], ["--threads", "1", "-i", "HIT-"],
                         ["--threads", "3", "-e", r"[a-z]+-\d+$", "-S", str(len(data))]):
                with self.subTest(args=args):
                    out = subprocess.check_output([hay, "-g", path.name, *args], cwd=root, timeout=15)
                    self.assertEqual(out, expected)
            result = subprocess.run([hay, "-g", path.name, "hit-", "-S", str(len(data) - 1)],
                                    cwd=root, capture_output=True, timeout=10)
            self.assertEqual((result.returncode, result.stdout, result.stderr), (1, b"", b""))
            path.write_bytes(data + b"\0")
            out = subprocess.check_output([hay, "-g", path.name, "hit-"], cwd=root, timeout=10)
            self.assertEqual(out, expected.removesuffix(b"large.log:105:1:hit-35\n"))

    def test_one_thread_streams_matches_across_long_lines(self):
        rows = [b"%06d caf\xc3\xa9 %s%s" % (i, b"rare" if i % 30000 == 9 else b"common", b"\r" if i % 3 else b"") for i in range(260000)]
        long = rows[:100000] + [b"x" * (3 << 20) + b" common"] + rows[100000:]
        with tempfile.TemporaryDirectory() as root:
            path = Path(root, "log")
            for name, lines in [("short", rows), ("long", long)]:
                data = b"\n".join(lines + [b"common rare"])
                expected = {pattern: b"".join(b"log:%d:%d:%s\n" % (number, hit.start() + 1, line)
                                              for number, line in enumerate(data.replace(b"\r\n", b"\n").split(b"\n"), 1)
                                              if (hit := re.search(pattern.encode(), line)))
                            for pattern in ("rare", "common", r"caf\S+ rare$")}
                for pattern, output in expected.items():
                    with self.subTest(name=name, pattern=pattern):
                        command = [hay, "--threads", "1", "-g", path.name, "-e", pattern]
                        path.write_bytes(data)
                        self.assertTrue(subprocess.check_output(command, cwd=root, timeout=10) == output)
                        path.write_bytes(data + b"\n\0")
                        result = subprocess.run(command, cwd=root, capture_output=True, timeout=10)
                        self.assertEqual((result.returncode, result.stderr), (0, b""))
                        self.assertTrue(result.stdout == output)

    def test_split_large_files_found_in_a_directory(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "logs").mkdir()
            line = b"%07d caf\xc3\xa9 level=info %s\n"
            data = b"".join(line % (i, b"needle" if i % 50000 == 7 else b"other!") for i in range(620000))
            files = {"first": data, "crlf": data.replace(b"\n", b"\r\n"), "latin1": data.replace(b"\xc3\xa9", b"\xe9e"), "small": data[:30000]}
            for name, content in {**files, "binary": data[:500] + b"\0" + data}.items():
                (root / "logs" / name).write_bytes(content)
            self.assertGreater(len(data), 16 << 20)
            for args in (["needle"], ["-e", r"level=\w+ needle$"], ["-e", r"^\d+5\d{4}7 \S+ \S+ n"], ["info other!"]):
                expected = [subprocess.run([hay, *args, "-g", f"logs/{name}"], cwd=root, capture_output=True, timeout=20).stdout
                            for name in files]
                self.assertTrue(all(expected[:3]))
                for threads in ([], ["--threads", "1"], ["--threads", "3"]):
                    with self.subTest(args=args, threads=threads):
                        result = subprocess.run([hay, *args, *threads, "-g", "logs"], cwd=root, capture_output=True, timeout=20)
                        self.assertEqual((result.returncode, result.stderr), (0, b""))
                        groups = {name: b"".join(rows) for name, rows in
                                  groupby(result.stdout.splitlines(keepends=True), lambda row: row.split(b":", 1)[0].decode())}
                        self.assertEqual(sum(map(len, groups.values())), len(result.stdout))
                        self.assertTrue(groups == {f"logs/{name}": rows for name, rows in zip(files, expected) if rows})

    def test_directory_search_keeps_matches_of_medium_files_together(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            filler = b"some other line\n" * 100000
            files = {f"rare{i}": b"needle\n" + filler + b"caf\xc3\xa9 needle\r\n" for i in range(12)}
            files |= {f"common{i}": b"".join(b"%06d needle %s\n" % (n, b"x" * 40) for n in range(110000)) for i in range(3)}
            files |= {"latin1": b"\xe9 needle\n" + filler, "late": b"needle\n" + filler + b"\0", "early": b"needle\0" + filler}
            files |= {f"small{i}": b"needle\n" for i in range(40)}
            for name, data in files.items():
                (root / name).write_bytes(data)
            expected = {}
            for name, data in files.items():
                rows = [b"%s:%d:%d:%s\n" % (name.encode(), n, line.find(b"needle") + 1, line.removesuffix(b"\r"))
                        for n, line in enumerate(data.split(b"\n"), 1) if b"needle" in line]
                if b"\0" not in data[:16 << 10]:
                    expected[name] = b"".join(rows)
            for threads in ([], ["--threads", "1"], ["--threads", "4"], ["--threads", "12"]) * 3:
                with self.subTest(threads=threads):
                    result = subprocess.run([hay, *threads, "needle", "-g", "."], cwd=root, capture_output=True, timeout=10)
                    self.assertEqual((result.returncode, result.stderr), (0, b""))
                    groups = [(name.decode(), b"".join(rows)) for name, rows in
                              groupby(result.stdout.splitlines(keepends=True), lambda row: row.split(b":", 1)[0])]
                    self.assertEqual(sorted(name for name, _ in groups), sorted(expected))
                    self.assertTrue(dict(groups) == expected)

    def test_directory_search_survives_a_growing_log(self):
        grow = "import sys\nwhile True: sys.stdout.write('more\\n'); sys.stdout.flush()"
        for size in (2 << 20, 17 << 20):
            with self.subTest(size=size), tempfile.TemporaryDirectory() as tmp:
                path = Path(tmp, "log")
                path.write_bytes(b"first needle\n" + b"other line\n" * (size // 11 + 1))
                self.assertGreater(path.stat().st_size, size)
                with path.open("ab") as log, subprocess.Popen([sys.executable, "-c", grow], stdout=log) as writer:
                    try:
                        for args in ([], ["--threads", "1"]) * 5:
                            result = subprocess.run([hay, *args, "needle", "-g", "."], cwd=tmp, capture_output=True, timeout=20)
                            self.assertEqual((result.returncode, result.stdout, result.stderr), (0, b"log:1:7:first needle\n", b""))
                    finally:
                        writer.kill()

    def test_file_search_streams_sparse_and_dense_pieces(self):
        piece = 256 << 10
        with tempfile.TemporaryDirectory() as root:
            path = Path(root, "sparse")
            data = bytearray(b"skip\n" * 1000)
            for i in range(1, 25):
                data.extend(b"x" * ((16 << 10) + i * piece - len(data) - 5))
                data.extend(b"\r\n" + "é".encode() + b"Needle!\r\n")
                if i % 4 == 1:
                    data.extend(b"Needle!\n" * 90)
                if i % 4 == 2:
                    data.extend(b"z" * 12000 + b"Needle!\n")
            data.extend(b"y" * (piece * 2) + b"\nNeedle!\r")
            expected = bytearray()
            rows = data.split(b"\n")
            for number, line in enumerate(rows, 1):
                if b"Needle" in line:
                    if number != len(rows) and line.endswith(b"\r"):
                        line = line[:-1]
                    expected.extend(b"sparse:%d:%d:%s\n" % (number, line.index(b"Needle") + 1, line))
            for args in (["-i", "needle"], ["-e", "Nee(d|z)le"], ["--threads", "1", "Needle"]):
                with self.subTest(args=args):
                    path.write_bytes(data)
                    out = subprocess.check_output([hay, "-g", path.name, *args], cwd=root, timeout=10)
                    self.assertTrue(out == expected)
                    with path.open("ab") as f:
                        f.write(b"\x00")
                    proc = subprocess.run([hay, "-g", path.name, *args], cwd=root, capture_output=True, timeout=10)
                    self.assertEqual(proc.returncode, 0)
                    self.assertTrue(proc.stdout == expected.removesuffix(b"sparse:%d:1:Needle!\r\n" % len(rows)))

    def test_thread_limit(self):
        with tempfile.TemporaryDirectory() as root:
            for i in range(40):
                folder = Path(root, "tree", str(i % 8))
                folder.mkdir(parents=True, exist_ok=True)
                Path(folder, f"{i}.log").write_text("".join(f"level=x ms={j} {'pad' * 8}\n" for j in range(4000)))
            large = Path(root, "large.log")
            large.write_text("".join(f"level=x ms={j} {'pad' * 40}\n" for j in range(80000)))
            for args in (["ms="], ["-e", "[a-z]+=[0-9]+ "], ["-g", "tree", "ms="], ["-e", "-g", "tree", "[a-z]+=[0-9]+ "],
                         ["-g", "large.log", "ms="], ["-z", "-g", "tree", "lvl"], ["-z", "lvl"],
                         ["--files", "-g", "tree"], ["--files", "-z", "-g", "tree", "log"]):
                with self.subTest(args=args):
                    def search(*extra):
                        with large.open("rb") as stdin:
                            result = subprocess.run([hay, *extra, *args], cwd=root, stdin=stdin, capture_output=True, timeout=30)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        return result.stdout if large.name in args else sorted(result.stdout.splitlines())

                    expected = search()
                    for limit in (1, 2, 3):
                        self.assertTrue(search("--threads", str(limit)) == expected, limit)
            for args in (["ms="], ["-e", "[a-z]+=[0-9]+ "], ["-g", "tree", "ms="], ["-e", "-g", "tree", "[a-z]+=[0-9]+ "],
                         ["-g", "large.log", "ms="], ["-z", "-g", "tree", "lvl"], ["-z", "lvl"]):
                for limit in (1, 2, 3):
                    with self.subTest(args=args, limit=limit), large.open("rb") as stdin:
                        with subprocess.Popen([hay, f"--threads={limit}", *args], cwd=root, stdin=stdin, stdout=subprocess.PIPE) as child:
                            self.assertTrue(select.select([child.stdout], [], [], 10)[0])
                            time.sleep(0.05)
                            self.assertLessEqual(count_threads(child.pid), limit)
                            child.stdout.close()
        for value in ("0", "-1", "x", ""):
            result = subprocess.run([hay, "--threads", value, "x"], stdin=subprocess.DEVNULL, capture_output=True, text=True)
            self.assertEqual(result.returncode, 2)
            self.assertEqual(result.stderr, "hay: --threads needs a positive integer\n")

    def test_print_large_stdin_file_in_order(self):
        size = 1 << 20
        filler = (b"x" * 127 + b"\n") * (size // 128 - 1)
        with tempfile.TemporaryFile() as source:
            expected = []
            for i in range(26):
                line = f"hit-{i:02} ".encode() + b"x" * 120 + b"\n"
                source.write(filler + line)
                expected.append(line)
            source.write(b"skip\nhit-26 last")
            expected.append(b"hit-26 last\n")
            end = source.tell()
            for args, offset, lines in (
                (["-e", r"^hit-\d\d "], 0, expected),
                (["-i", "HIT-"], 0, expected),
                (["hit-"], size, expected[1:]),
                (["-e", "^missing"], 0, []),
            ):
                with self.subTest(args=args):
                    source.seek(offset)
                    result = subprocess.run([hay, *args], stdin=source, capture_output=True, timeout=10)
                    self.assertEqual(result.returncode, 0 if lines else 1, result.stderr)
                    self.assertEqual(result.stdout, b"".join(lines))
                    self.assertEqual(source.tell(), end)

    def test_print_large_stdin_file_with_long_lines(self):
        line = b"hit-" + b"y" * (3 << 20) + b"\n"
        data = (b"hit-first\n" + b"x" * 65535 + b"\n") * 96 + line + b"hit-last"
        with tempfile.TemporaryFile() as source:
            source.write(data)
            for args in (["-e", "^hit-"], ["hit-"]):
                with self.subTest(args=args):
                    source.seek(0)
                    out = subprocess.check_output([hay, *args], stdin=source, timeout=10)
                    self.assertEqual(out, b"hit-first\n" * 96 + line + b"hit-last\n")

    def test_print_lines_across_piece_boundaries(self):
        piece = 256 << 10
        lines = [b"start-%06d-%s-end\n" % (i, b"x" * (i * 7919 % 211)) for i in range(80000)]
        data = b"".join(lines)
        self.assertGreater(len(data), 8 << 20)
        for shift in (0, 1, 2, piece - 1, piece, piece + 1):
            first = b"x" * shift + b"\n" if shift else b""
            rest = piece - (len(data) + len(first)) % piece
            last = b"start-" + b"y" * (rest - 10) + b"-end"
            for final in (last, last + b"\n", b""):
                with self.subTest(shift=shift, final=len(final)), tempfile.TemporaryFile() as source:
                    source.write(first + data + final)
                    end = source.tell()
                    expected = data + (last + b"\n" if final else b"")
                    for args in (["-e", "^start-.*-end$"], ["start-"]):
                        source.seek(0)
                        self.assertEqual(subprocess.check_output([hay, *args], stdin=source, timeout=10), expected)
                        self.assertEqual(source.tell(), end)

    def test_print_dense_regex_blocks(self):
        block = b"abc5\n" * 17000
        data = (block + b"skip\n" + block) * 52
        with tempfile.TemporaryFile() as source:
            source.write(data)
            for extra in ([], ["--threads", "1"]):
                source.seek(0)
                out = subprocess.check_output([hay, *extra, "-e", "[a-z]+[0-9]"], stdin=source, timeout=15)
                self.assertEqual(out, data.replace(b"skip\n", b""))

    def test_print_large_stdin_file_stops_with_its_reader(self):
        with tempfile.TemporaryFile() as source:
            source.write(b"main\n" * (4 << 20))
            source.seek(0)
            with subprocess.Popen([hay, "main"], stdin=source, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE) as child:
                self.assertEqual(child.stdout.readline(), b"main\n")
                child.stdout.close()
                self.assertEqual(child.wait(timeout=10), 0)
                self.assertEqual(child.stderr.read(), b"")

    def test_print_stops_reading_a_truncated_file(self):
        with tempfile.TemporaryFile() as source:
            block = (b"x" * 1023 + b"\n") * 1024
            for _ in range(32):
                source.write(block)
            source.write(b"x last line\n")
            source.seek(0)
            with subprocess.Popen([hay, "x"], stdin=source, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE) as child:
                self.assertTrue(select.select([child.stdout], [], [], 10)[0])
                self.assertEqual(os.read(child.stdout.fileno(), 1), b"x")
                os.ftruncate(source.fileno(), 0)
                out, err = child.communicate(timeout=10)
                self.assertNotIn(b"x last line", out)
                if child.returncode != 0:
                    self.assertEqual(child.returncode, 2, err)
                    self.assertIn(b"cut short", err)

    def test_regex_pipe_waits_for_more_input_before_starting_workers(self):
        self.start("-e", "^[a-z]+[0-9]$")
        block = (b"x" * 63 + b"\n") * (1 << 14)
        self.feed(block + b"hit1\n")
        self.assertTrue(select.select([self.child.stdout], [], [], 5)[0])
        self.assertEqual(self.child.stdout.readline(), b"hit1\n")
        self.assertEqual(count_threads(self.child.pid), 1)
        self.feed(block + b"hit2\n" + block + b"hit3")
        self.child.stdin.close()
        self.assertEqual(self.child.stdout.read(), b"hit2\nhit3\n")
        self.assertEqual(self.child.wait(timeout=5), 0)

    def test_regex_streams_before_eof(self):
        self.start("-e", "^x+y$")
        self.feed(b"xxy\nx")
        self.assertTrue(select.select([self.child.stdout], [], [], 5)[0])
        self.assertEqual(os.read(self.child.stdout.fileno(), 1024), b"xxy\n")
        self.feed(b"x" * 65536 + b"y")
        self.child.stdin.close()
        self.assertEqual(self.child.stdout.read(), b"x" * 65537 + b"y\n")
        self.assertEqual(self.child.wait(timeout=5), 0)

    def test_literal_search(self):
        cases = [
            (["main"], b"src/main.zig\nMAIN\nm-a-i-n\nmain main\nmain\nmain", b"src/main.zig\nmain main\nmain\nmain\n"),
            (["a.b c"], b"a-b c\nc a.b\na.b  c\na.b c\r\n", b"a.b c\r\n"),
            (["  "], b"\n \na  b\n", b"a  b\n"),
            (["x"], b"\n\xff\0x\nX\n", b"\xff\0x\n"),
            (["é"], "É\nàΩ\ncafé".encode(), "café\n".encode()),
            (["version"], b"skip\nversion info\nversions\n", b"version info\nversions\n"),
            (["--", "--version"], b"version\nhay --version\n", b"hay --version\n"),
            (["--", "-f"], b"-f\n-fx\n", b"-f\n-fx\n"),
            (["x=y"], b"before x=y after\n", b"before x=y after\n"),
            (["abc"], b"ABC\na b c\na\nbc", b""),
            (["abc"], b"", b""),
            (["-i", "MaIn"], b"src/MAIN.zig\nmain\nm-a-i-n\nmaIn MAIN", b"src/MAIN.zig\nmain\nmaIn MAIN\n"),
            (["a.b c", "--ignore-case"], b"a-b C\nA.B  C\nA.b C\r\n", b"A.b C\r\n"),
            (["-i=x"], b"\xff\0X\nx\nY\n", b"\xff\0X\nx\n"),
            (["-i", "éX"], "Éx\néx\nÉX".encode(), "éx\n".encode()),
            (["--ignore-case", "ab"], b"a-b\nA\nB\n", b""),
            (["--", "-i"], b"-I\n-i\n", b"-i\n"),
        ]
        for args, data, expected in cases:
            with self.subTest(args=args, data=data):
                result = subprocess.run([hay, *args], input=data, capture_output=True, timeout=5)
                self.assertEqual(result.returncode, 0 if expected else 1, result.stderr)
                self.assertEqual(result.stdout, expected)

    def test_fuzzy_print_and_picker(self):
        data = b"m-a-i-n\nmain\n"
        result = subprocess.run([hay, "-z", "main"], input=data, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, b"main\nm-a-i-n\n")
        self.start("-zp", "main", env=color_env())
        self.feed(b"m-a-i-n\nother\n")
        screen = self.wait_for(b"\x1b[32mm\x1b[39m-")
        self.assertIn(b"1/2", screen)
        self.accept(b"", b"m-a-i-n\n")

    def test_literal_streams_complete_lines(self):
        self.start("hello")
        self.feed(b"skip\nhello one\ntwo hel")
        self.assertTrue(select.select([self.child.stdout], [], [], 5)[0])
        self.assertEqual(os.read(self.child.stdout.fileno(), 1024), b"hello one\n")
        self.feed(b"lo\nunmatched")
        self.child.stdin.close()
        self.assertEqual(self.child.wait(timeout=5), 0)
        self.assertEqual(self.child.stdout.read(), b"two hello\n")

    def test_long_literal_and_lines(self):
        text = b"a b c d e f g h i " + b"x" * 2048
        line = b"z" * 65530 + text + b"z" * 131072
        data = line + b"\n" + b"y" * 131072 + b"\n" + line
        for args in ([text], ["-i", text.upper()]):
            result = subprocess.run([hay, *args], input=data, capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, (line + b"\n") * 2)

    def test_invalid_arguments(self):
        for args in (
            ["a", "b"], ["--"], ["--unknown"], ["-g"], ["--glob="], ["-g", ""], ["--hidden=x"], ["--no-ignore="],
            ["-g", "src", "-g", "."], ["-sj", "."], ["-g", "a\nb"], ["-rS", "42"],
            ["--query=main"], ["-lp", "a"], ["-g", ""], ["-g", "*.{c,h}", "a"], ["-gS", "1", "a"], ["-g", "*.c"],
            ["--session", "a"], ["-p", "x", "--session"], ["-sp"], ["--session=1"],
            ["--json"], ["-fj"], ["-pj", "x"], ["-sj=bad"],
            ["--picker=a", "b"], ["--picker=a", "--regex=b"], ["--fuzzy=a", "--session"],
            ["-i", "a\nb"], ["--ignore-case=x", "a"], ["-i", "a", "-p", "b"],
            ["-ezp", "ab"], ["--fuzzy", "--regex", "abc"], ["-ep", "["], ["-ep", "a" * 1025],
            ["--regex", "-p", "a\nb"], ["-ep", "(a)\\1"], ["-ep", "(?=x)"],
            ["-ep", "a{2,1}"], ["-ep", "(abc){999999999}"], ["-ep", "(?q)"],
            ["-ep", r"\x{D800}"], ["-ep", "[[:unknown:]]"],
            ["--filter=a"], ["-z", "-e", "a"],
            ["-g", ".", "--history", "a"], ["--max-file-size=10"], ["-S", "-1"],
            ["--grep-memory", "1", "--session"], ["--grep-memory=1"],
            ["-"], ["-Zf", "test"], ["-fhZ"], ["-HI=1"], ["-s=1"], ["-V=1"],
            ["-Sm", "5"], ["-m", "1"], ["-sS=10"], ["-pr=0"], ["-S=-1"], ["-jsm=bad"],
        ):
            with self.subTest(args=args):
                result = subprocess.run([hay, *args], input=b"a\nb\n", capture_output=True, timeout=5)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stdout, b"")
                self.assertTrue(result.stderr)

    def test_empty_query(self):
        for args in ([""], ["-i", ""], [], ["-z", ""], ["-z", "   "]):
            for data in (b"", b"\n", b"a\n\n", b"a\0\xff\r", b"x" * 65536, b"y" * 1048577):
                result = subprocess.run([hay, *args], input=data, capture_output=True, timeout=10)
                self.assertEqual(result.returncode, 0 if data else 1)
                self.assertEqual(result.stdout, data + (b"\n" if data and not data.endswith(b"\n") else b""))

    def test_empty_query_streams_before_eof(self):
        with subprocess.Popen([hay, ""], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
            try:
                child.stdin.write(b"first\n")
                child.stdin.flush()
                self.assertTrue(select.select([child.stdout], [], [], 5)[0])
                self.assertEqual(os.read(child.stdout.fileno(), 6), b"first\n")
                child.stdin.close()
                self.assertEqual(child.wait(timeout=5), 0)
            finally:
                if child.poll() is None:
                    child.kill()

    def test_limits(self):
        result = subprocess.run([hay, "-p", b"a\xffb"], input=b"ab\n", capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 2)
        self.assertIn(b"UTF-8", result.stderr)
        for flag in ("-zp", "-z"):
            for query in ("a b c d e f g h i", "x" * 65, "x" * 63 + "é"):
                result = subprocess.run([hay, flag, query], input=b"abcdefgh\n", capture_output=True, timeout=5)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stdout, b"")
                self.assertIn(b"term", result.stderr)
        result = subprocess.run([hay, "-p", " " * 1025], input=b"line\n", capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 2)
        self.assertIn(b"1024", result.stderr)

    def test_install(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            dest = directory / "hay"
            dest.write_bytes(b"old")
            env = dict(os.environ, HAY_INSTALL_DIR=tmp, HAY_CPU="baseline")
            script = '''
            curl() {
                case "$4" in
                    */SHA256SUMS) printf '%s  %s\n' "$HASH" "$archive" > "$3" ;;
                    *) cp "$HAY_INSTALL_DIR/build.tar.gz" "$3" ;;
                esac
            }
            . ./install.sh
            '''
            fixture = directory / "build.tar.gz"
            for mode, valid in ((0o755, False), (0o644, True), (0o755, True)):
                with tarfile.open(fixture, "w:gz", compresslevel=1) as archive:
                    info = archive.gettarinfo(str(hay), "hay")
                    info.mode = mode
                    with hay.open("rb") as f:
                        archive.addfile(info, f)
                env["HASH"] = hashlib.sha256(fixture.read_bytes()).hexdigest() if valid else "bad"
                proc = subprocess.run(["sh", "-c", script], env=env, capture_output=True, timeout=10)
                success = valid and mode == 0o755
                self.assertEqual(proc.returncode, 0 if success else 1, proc.stderr)
                self.assertEqual(dest.read_bytes(), hay.read_bytes() if success else b"old")
                self.assertFalse(list(directory.glob(".hay.*")))

            env["HAY_CPU"] = "x86_64_v3"
            script = 'uname() { case "$1" in -m) echo x86_64 ;; -s) echo Linux ;; esac; }\n' + script
            for supported in (False, True):
                dest.write_bytes(b"old")
                with tarfile.open(fixture, "w:gz", compresslevel=1) as archive:
                    archive.add(hay, arcname="hay")
                    probe = tarfile.TarInfo("hay-check-cpu")
                    body = b"#!/bin/sh\nexit %d\n" % (0 if supported else 1)
                    probe.size = len(body)
                    probe.mode = 0o755
                    archive.addfile(probe, io.BytesIO(body))
                env["HASH"] = hashlib.sha256(fixture.read_bytes()).hexdigest()
                proc = subprocess.run(["sh", "-c", script], env=env, capture_output=True, timeout=10)
                self.assertIn(b"hay-x86_64_v3-linux.tar.gz", proc.stdout)
                self.assertEqual(proc.returncode, 0 if supported else 1, proc.stderr)
                self.assertEqual(dest.read_bytes(), hay.read_bytes() if supported else b"old")
                self.assertFalse(list(directory.glob(".hay.*")))


if __name__ == "__main__":
    unittest.main()
