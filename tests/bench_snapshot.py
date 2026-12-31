import argparse
import os
from pathlib import Path
from statistics import median
import subprocess
import tempfile
from time import perf_counter_ns


KERNEL = [
    ("F", "PM_RESUME"),
    ("E", "[A-Z]+_RESUME"),
    ("E", r"\bPM_RESUME\b"),
    ("E", "ERR_SYS|PME_TURN_OFF|LINK_REQ_RST|CFG_BME_EVT"),
    ("E", r"\w{5}\s+\w{5}\s+\w{5}\s+\w{5}\s+\w{5}"),
]
OPENSSL = [
    ("E", "FIXME|TODO"),
    ("E", "char|int|long|size_t|void"),
    ("E", r"ssl-?3(\.[0-9]+)?"),
]


def request(child, query):
    data = bytearray()
    child.stdin.write(query)
    child.stdin.flush()
    while True:
        chunk = os.read(child.stdout.fileno(), 256 << 10)
        if not chunk:
            raise RuntimeError("Snapshot process exited before completing the request")
        data.extend(chunk)
        if chunk.endswith(b"\n") and b"\0" in data[-32:]:
            return data


def measure(child, command):
    start = perf_counter_ns()
    if isinstance(command, bytes):
        data = request(child, command)
        elapsed = perf_counter_ns() - start
        output, size = data.rsplit(b"\0", 1)
        return elapsed / 1e6, output, int(size)
    result = subprocess.run(command, stdout=subprocess.PIPE, check=True)
    return (perf_counter_ns() - start) / 1e6, result.stdout, None


def compare(child, options, tree, kind, pattern):
    commands = [
        [options.hay, "-HI", "--in", tree, *([] if kind == "F" else ["-e"]), pattern],
        [options.rg, "--no-config", "--no-unicode", "--encoding=none", "--color=never",
         "-uuu", "--no-heading", "--column", "-Hn", *(["-F"] if kind == "F" else []), pattern, tree],
        f"s{kind}{pattern}\n".encode(),
        f"i{kind}{pattern}\n".encode(),
    ]
    warmup = [measure(child, cmd) for cmd in commands]
    expected = sorted(warmup[0][1].split(b"\n"))
    for cmd, (_, output, _) in zip(commands[1:], warmup[1:]):
        if sorted(output.split(b"\n")) != expected:
            raise RuntimeError(f"Different output for {cmd!r}")
    samples = [[] for _ in commands]
    for i in range(options.runs):
        order = range(len(commands))
        for j in reversed(order) if i % 2 else order:
            elapsed, output, size = measure(child, commands[j])
            if len(output) != len(warmup[j][1]) or size != warmup[j][2]:
                raise RuntimeError(f"Output size or scan size changed for {commands[j]!r}")
            samples[j].append(elapsed)
    print(f"{len(expected)-1:8d} {warmup[3][2]/1e6:9.3f}",
          *(f"{median(times):9.3f}" for times in samples), pattern, flush=True)


def benchmark(snapshot, options, tree, cases):
    kind, pattern = cases[0]
    query = f"i{kind}{pattern}\n".encode()
    startups = []
    for i in range(options.runs + 1):
        start = perf_counter_ns()
        with subprocess.Popen([snapshot, tree], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
            loaded, built, size = map(int, child.stdout.readline().split())
            request(child, query)
            if i:
                startups.append((loaded, built, perf_counter_ns() - start, size))
            if i == options.runs:
                load, build, first, memory = map(median, zip(*startups))
                print(f"{tree} launch through first reply for {pattern} took {first/1e6:.2f} ms "
                      f"including load {load/1e6:.2f} ms and index build {build/1e6:.2f} ms. "
                      f"Index size {memory/2**20:.2f} MiB.")
                print("Median times in ms. Read MB counts text searched with the index.")
                print("   Lines   Read MB Fresh Hay  Fresh rg  RAM scan RAM index Query", flush=True)
                for mode, text in cases:
                    compare(child, options, tree, mode, text)
            child.stdin.close()
            if child.wait() != 0:
                raise RuntimeError("Snapshot process failed")


def main():
    parser = argparse.ArgumentParser(
        description="Compare fresh commands with a single-threaded scan of the same snapshot with and without the block index. Use the prepared trees from BENCHMARK.md.")
    parser.add_argument("hay", type=Path)
    parser.add_argument("kernel", type=Path)
    parser.add_argument("openssl", type=Path)
    parser.add_argument("--rg", default="rg")
    parser.add_argument("--runs", type=int, default=9)
    options = parser.parse_args()
    if options.runs < 1:
        parser.error("--runs must be positive")
    options.hay = options.hay.resolve()
    os.environ["LC_ALL"] = "C"
    os.environ["NO_COLOR"] = "1"
    root = Path(__file__).resolve().parents[1]
    with tempfile.TemporaryDirectory() as tmp:
        snapshot = Path(tmp, "snapshot")
        subprocess.run(["zig", "build-exe", "-O", "ReleaseFast", "--dep", "hay",
                        "-Mroot=tests/bench_snapshot.zig", "-O", "ReleaseFast",
                        "-Mhay=src/libhay/root.zig", f"-femit-bin={snapshot}"], cwd=root, check=True)
        benchmark(snapshot, options, options.kernel, KERNEL)
        benchmark(snapshot, options, options.openssl, OPENSSL)


if __name__ == "__main__":
    main()
