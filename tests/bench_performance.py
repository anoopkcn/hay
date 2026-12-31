import argparse
import hashlib
import json
from pathlib import Path
import resource
from statistics import median
import subprocess
import tempfile
from time import perf_counter_ns, sleep


def cpu_time():
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return usage.ru_utime + usage.ru_stime


def run(binary, args, source, pipe, output):
    before = cpu_time()
    start = perf_counter_ns()
    with source.open("rb") as stream:
        if pipe:
            with subprocess.Popen(["cat"], stdin=stream, stdout=subprocess.PIPE) as producer:
                try:
                    result = subprocess.run([binary, *args], stdin=producer.stdout, stdout=output)
                finally:
                    producer.stdout.close()
                if producer.wait() != 0:
                    raise RuntimeError("cat failed")
        else:
            result = subprocess.run([binary, *args], stdin=stream, stdout=output)
    wall = (perf_counter_ns() - start) / 1e6
    cpu = (cpu_time() - before) * 1000
    if result.returncode not in (0, 1):
        result.check_returncode()
    return wall, cpu, result.returncode


def measure(options, name, args, source=Path("/dev/null"), pipe=False):
    binaries = (options.before, options.after)
    checks = []
    for binary in binaries:
        with tempfile.TemporaryFile() as output:
            _, _, status = run(binary, args, source, pipe, output)
            output.seek(0)
            checks.append((status, hashlib.file_digest(output, "sha256").digest()))
        run(binary, args, source, pipe, subprocess.DEVNULL)
    if checks[0] != checks[1]:
        raise RuntimeError(f"Different output or exit status for {name}")
    samples = [[], []]
    for i in range(options.runs):
        for j in (i % 2, 1 - i % 2):
            wall, cpu, status = run(binaries[j], args, source, pipe, subprocess.DEVNULL)
            if status != checks[j][0]:
                raise RuntimeError(f"Inconsistent exit status for {name}")
            samples[j].append((wall, cpu))
    values = [median(row[k] for row in group) for k in range(2) for group in samples]
    values.extend(sorted(group)[(9 * options.runs - 1) // 10][0] for group in samples)
    print(f"{name:28}", " ".join(f"{value:8.2f}" for value in values), flush=True)


def session(binary, path, budget, queries, pause):
    command = [binary, "-sj", "--in", path, "-S", str(path.stat().st_size), "-m", str(budget)]
    times = []
    replies = []
    start = perf_counter_ns()
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
        for i, query in enumerate(queries):
            data = json.dumps(dict(id=i, mode="grep", query=query, limit=32, literal=True)).encode()
            if i:
                if pause:
                    sleep(pause)
                start = perf_counter_ns()
            child.stdin.write(data + b"\n")
            child.stdin.flush()
            while True:
                result = json.loads(child.stdout.readline())
                if "error" in result or result["id"] != i:
                    raise RuntimeError(result)
                if result["done"]:
                    break
            times.append((perf_counter_ns() - start) / 1e6)
            replies.append(result)
        child.stdin.close()
        if child.wait(timeout=10) != 0:
            raise RuntimeError("session failed")
    return times, replies


def sessions(options):
    print(f"{'Session milliseconds':28}   before    after")
    for label, budget, pause, queries in [
        ("cached", 256, 0, ["", "NEEDLE_A", "NEEDLE_B", "level", "zxyzzy"]),
        ("idle", 256, 0.06, ["", "NEEDLE_A", "zxyzzy"]),
        ("uncached", 0, 0, ["NEEDLE_A", "NEEDLE_B", "level"]),
    ]:
        binaries = options.before, options.after
        samples = [[], []]
        for i in range(options.runs):
            replies = [None, None]
            for j in (i % 2, 1 - i % 2):
                times, replies[j] = session(binaries[j], options.log, budget, queries, pause)
                samples[j].append(times)
            if replies[0] != replies[1]:
                raise RuntimeError(f"Different completed replies for {label} session")
        for i, query in enumerate(queries):
            name = label + " " + (query or "load")
            values = [median(row[i] for row in group) for group in samples]
            print(f"{name:28} {values[0]:8.3f} {values[1]:8.3f}", flush=True)


def main():
    parser = argparse.ArgumentParser(description="Compare two Hay builds on the README log and path inputs.")
    for name in ("before", "after", "log", "paths"):
        parser.add_argument(name, type=Path)
    parser.add_argument("--runs", type=int, default=11)
    selection = parser.add_mutually_exclusive_group()
    selection.add_argument("--pipes-only", action="store_true")
    selection.add_argument("--sessions-only", action="store_true")
    options = parser.parse_args()
    if options.runs < 1:
        parser.error("--runs must be positive")
    options.before = options.before.resolve()
    options.after = options.after.resolve()
    with options.log.open("rb") as log:
        sample = log.read(65536)
    if b"host=" not in sample or b"NEEDLE_A" not in sample or b"\n" not in sample or b"\r" in sample:
        parser.error("use the LF log from the README input generator")
    if options.sessions_only:
        return sessions(options)
    if not options.paths.stat().st_size:
        parser.error("paths must contain the README path input")
    print(f"{'Milliseconds':28}  wall old wall new  CPU old  CPU new  p90 old  p90 new")
    regex = "svc-(0[0-9]|1[0-5]).*ms=[89][0-9]{2}"
    if not options.pipes_only:
        with tempfile.TemporaryDirectory() as root:
            data = options.log.read_bytes()
            mixed = Path(root, "mixed")
            mixed.write_bytes(data.replace(b"host=", "höt=".encode()))
            crlf = Path(root, "crlf")
            crlf.write_bytes(data.replace(b"\n", b"\r\n"))
            repeated = Path(root, "repeated")
            repeated.write_bytes((b"a" * 99 + b"\n") * 140000 + b"aaaaaaaaZaaaaaaa")
            del data
            measure(options, "repeated endpoints", ["--in", repeated, "aaaaaaaZaaaaaaa"])
            for label, path in (("ASCII", options.log), ("UTF-8", mixed), ("CRLF", crlf)):
                args = ["--in", path, "NEEDLE_A"]
                measure(options, f"{label} literal", args)
                measure(options, f"{label} literal one thread", ["--threads", "1", *args])
                measure(options, f"{label} fuzzy", ["-z", "-S", str(path.stat().st_size), *args])
            measure(options, "dense file fuzzy", ["-z", "--in", options.log, "-S", str(options.log.stat().st_size), "level"])
            measure(options, "file fuzzy miss", ["-z", "--in", options.log, "-S", str(options.log.stat().st_size), "NEEDLE_B"])
            measure(options, "file regex", ["-e", "--in", options.log, regex])
            measure(options, "redirected regex", ["-e", regex], options.log)
            measure(options, "redirected fuzzy", ["-z", "main"], options.paths)
    with tempfile.TemporaryDirectory() as root:
        short = Path(root, "short")
        with options.log.open("rb") as log:
            short.write_bytes(log.read(1 << 20))
        measure(options, "1 MiB pipe regex", ["-e", regex], short, True)
    measure(options, "pipe regex", ["-e", regex], options.log, True)
    measure(options, "pipe regex no prefix", ["-e", "[a-z]+=[0-9]{7}"], options.log, True)
    measure(options, "pipe regex anchors", ["-e", r"^\d{4}[-0-9T:]+Z.*(INFO|WARN).*\b\w+\b$"], options.log, True)
    measure(options, "pipe fuzzy", ["-z", "main"], options.paths, True)
    measure(options, "pipe fuzzy two threads", ["--threads", "2", "-z", "main"], options.paths, True)
    measure(options, "pipe fuzzy sparse", ["-z", "cmpnt9zig"], options.paths, True)
    if not options.pipes_only:
        sessions(options)


if __name__ == "__main__":
    main()
