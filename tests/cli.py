import fcntl
import hashlib
import os
from pathlib import Path
import pty
import select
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


def attach_terminal():
    os.setsid()
    fcntl.ioctl(2, termios.TIOCSCTTY, 0)


def color_env(**overrides):
    env = dict(os.environ, TERM="xterm-256color")
    env.pop("NO_COLOR", None)
    env.update(overrides)
    return env


class Cli(unittest.TestCase):
    def start(self, *args, rows=12, env=None):
        self.master, slave = pty.openpty()
        self.resize(rows)
        try:
            self.child = subprocess.Popen(
                [hay, *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=slave, preexec_fn=attach_terminal, env=env,
            )
        finally:
            os.close(slave)
        self.addCleanup(self.stop)

    def resize(self, rows):
        fcntl.ioctl(self.master, termios.TIOCSWINSZ, struct.pack("HHHH", rows, 80, 0, 0))

    def stop(self):
        if self.child.poll() is None:
            self.child.kill()
        os.close(self.master)
        self.child.wait(timeout=5)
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
        self.start()
        self.feed(b"a\nab\n")
        self.wait_for(b"2/2")
        self.accept(b"a\tb", b"a\n")

    def test_resize(self):
        self.start("--height", "5", rows=4)
        self.feed(b"".join(b"line%d\n" % i for i in range(50)))
        self.wait_for(b"line2")
        self.resize(30)
        self.wait_for(b"line3")
        self.accept(b"\x1b[6~", b"line4\n")

    def test_blocked_output(self):
        self.start()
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

    def test_terminal_stdin(self):
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        for args in ([], ["hello"], [""], ["-q", "hello"], ["-f", "hello"], ["-f", ""]):
            with self.subTest(args=args):
                result = subprocess.run([hay, *args], stdin=slave, capture_output=True, timeout=5)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stdout, b"")
                self.assertEqual(result.stderr, b"hay: no input. See 'hay --help'.\n")
        for flag in ("--help", "--version"):
            result = subprocess.run([hay, flag], stdin=slave, capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(result.stdout)
            self.assertEqual(result.stderr, b"")

    def terminal_output(self, args, data, **env):
        master, slave = pty.openpty()
        try:
            tty.setraw(slave)
            subprocess.run([hay, *args], input=data, stdout=slave, env=color_env(**env), timeout=5, check=True)
            self.assertTrue(select.select([master], [], [], 5)[0])
            return os.read(master, 4096)
        finally:
            os.close(slave)
            os.close(master)

    def test_terminal_matches(self):
        cases = [
            (["main"], b"skip\ndomain main\n", b"do\x1b[32mmain\x1b[39m \x1b[32mmain\x1b[39m\n"),
            (["aba"], b"ababa", b"\x1b[32mababa\x1b[39m\n"),
            (["-f", "ab"], b"a-b\nab\n", b"\x1b[32mab\x1b[39m\n\x1b[32ma\x1b[39m-\x1b[32mb\x1b[39m\n"),
            (["-f", "cd ab bc"], b"xabcdy\n", b"x\x1b[32mabcd\x1b[39my\n"),
            (["-f", "éx"], "aé x\n".encode(), "a\x1b[32mé\x1b[39m \x1b[32mx\x1b[39m\n".encode()),
            ([""], b"plain\n", b"plain\n"),
            (["-f", " "], b"plain\n", b"plain\n"),
        ]
        for args, data, expected in cases:
            with self.subTest(args=args):
                self.assertEqual(self.terminal_output(args, data), expected)

    def test_plain_output(self):
        data = b"before main after\n"
        for args in (["main"], ["-f", "main"]):
            with self.subTest(args=args):
                self.assertEqual(self.terminal_output(args, data, NO_COLOR="1"), data)
                self.assertEqual(self.terminal_output(args, data, TERM="dumb"), data)
                self.assertEqual(subprocess.check_output([hay, *args], input=data, env=color_env(), timeout=5), data)
                with tempfile.TemporaryFile() as output:
                    subprocess.run([hay, *args], input=data, stdout=output, env=color_env(), timeout=5, check=True)
                    output.seek(0)
                    self.assertEqual(output.read(), data)

    def test_picker_without_color(self):
        self.start("-q", "ab", env=color_env(NO_COLOR="1"))
        self.feed(b"a-b\n")
        screen = self.wait_for(b"a-b")
        self.assertNotRegex(screen, rb"\x1b\[3[0-9]m")
        self.accept(b"", b"a-b\n")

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
        ]
        for args, data, expected in cases:
            with self.subTest(args=args, data=data):
                result = subprocess.run([hay, *args], input=data, capture_output=True, timeout=5)
                self.assertEqual(result.returncode, 0 if expected else 1, result.stderr)
                self.assertEqual(result.stdout, expected)

    def test_filter_and_query_remain_fuzzy(self):
        data = b"m-a-i-n\nmain\n"
        result = subprocess.run([hay, "-f", "main"], input=data, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, b"main\nm-a-i-n\n")
        self.start("-q", "main", env=color_env())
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
        result = subprocess.run([hay, text], input=data, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, (line + b"\n") * 2)

    def test_literal_arguments(self):
        for args in (["a", "b"], ["--"], ["--unknown"], ["a", "-f", "b"], ["-q", "a", "b"], ["a\nb"]):
            with self.subTest(args=args):
                result = subprocess.run([hay, *args], input=b"a\nb\n", capture_output=True, timeout=5)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stdout, b"")
                self.assertTrue(result.stderr)

    def test_empty_filter(self):
        for args in ([""], ["-f", ""], ["-f", "   "]):
            for data in (b"", b"\n", b"a\n\n", b"a\0\xff\r", b"x" * 65536, b"y" * 1048577):
                result = subprocess.run([hay, *args], input=data, capture_output=True, timeout=10)
                self.assertEqual(result.returncode, 0 if data else 1)
                self.assertEqual(result.stdout, data + (b"\n" if data and not data.endswith(b"\n") else b""))

    def test_empty_filter_streams_before_eof(self):
        with subprocess.Popen([hay, "-f", ""], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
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
        for flag in ("-f", "-q"):
            for query in ("a b c d e f g h i", "x" * 65, "x" * 63 + "é"):
                result = subprocess.run([hay, flag, query], input=b"abcdefgh\n", capture_output=True, timeout=5)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stdout, b"")
                self.assertIn(b"term", result.stderr)
        result = subprocess.run([hay, "-q", " " * 1025], input=b"line\n", capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 2)
        self.assertIn(b"1024", result.stderr)

    def test_install(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            dest = directory / "hay"
            dest.write_bytes(b"old")
            env = dict(os.environ, HAY_INSTALL_DIR=tmp)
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


if __name__ == "__main__":
    unittest.main()
