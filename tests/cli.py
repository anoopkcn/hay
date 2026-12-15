import os
from pathlib import Path
import select
import subprocess
import sys
import unittest


hay = Path(sys.argv.pop(1)).resolve()


class Cli(unittest.TestCase):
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


if __name__ == "__main__":
    unittest.main()
