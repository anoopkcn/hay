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
import unittest


hay = Path(sys.argv.pop(1)).resolve()


def attach_terminal():
    os.setsid()
    fcntl.ioctl(2, termios.TIOCSCTTY, 0)


class Cli(unittest.TestCase):
    def start(self, *args, rows=12):
        self.master, slave = pty.openpty()
        self.resize(rows)
        try:
            self.child = subprocess.Popen(
                [hay, *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=slave, preexec_fn=attach_terminal,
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

    def test_empty_filter(self):
        for query in ("", "   "):
            for data in (b"", b"\n", b"a\n\n", b"a\0\xff\r", b"x" * 65536, b"y" * 1048577):
                result = subprocess.run([hay, "-f", query], input=data, capture_output=True, timeout=10)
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
