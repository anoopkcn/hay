import argparse
from pathlib import Path
from statistics import median
import subprocess
from time import perf_counter_ns


def start(command):
    return subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE)


def request(child, query):
    child.stdin.write(query + b"\n")
    child.stdin.flush()
    paths = []
    while True:
        line = child.stdout.readline()
        if not line:
            raise RuntimeError("hay closed stdout before finishing a response")
        if line == b"\n":
            return paths
        paths.append(line)


def stop(child):
    child.stdin.close()
    if child.wait(timeout=10) != 0:
        raise RuntimeError("hay exited with an error")
    child.stdout.close()


def measure(command, queries):
    fresh = []
    warm = []
    repeat = []
    session = start(command)
    try:
        request(session, b"")
        for query in queries:
            t = perf_counter_ns()
            paths = request(session, query)
            warm.append(perf_counter_ns() - t)
            t = perf_counter_ns()
            again = request(session, query)
            repeat.append(perf_counter_ns() - t)
            if paths != again:
                raise RuntimeError("identical queries in one session returned different results")
    finally:
        stop(session)
    for query in queries:
        t = perf_counter_ns()
        child = start(command)
        try:
            request(child, query)
            fresh.append(perf_counter_ns() - t)
        finally:
            stop(child)
    return zip(fresh, warm, repeat)


def report(label, samples):
    launch, warm, repeat = (median(column) / 1e6 for column in zip(*samples))
    print(f"{label:<24} {launch:9.3f} {warm:10.3f} {repeat:9.3f}")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("hay", type=Path)
    parser.add_argument("directory", type=Path)
    parser.add_argument("queries", nargs="+")
    parser.add_argument("--runs", type=int, default=15)
    args = parser.parse_args()
    command = [args.hay.resolve(), "-zs", "--in", args.directory.resolve()]
    queries = [q.encode() for q in args.queries]
    if len(set(queries)) != len(queries) or any(b"\n" in q or b"\r" in q for q in queries):
        parser.error("use distinct, single-line queries")
    if args.runs < 1:
        parser.error("--runs must be positive")
    measure(command, queries)
    samples = {query: [] for query in queries}
    for i in range(args.runs):
        offset = i % len(queries)
        order = queries[offset:] + queries[:offset]
        for query, row in zip(order, measure(command, order)):
            samples[query].append(row)
    print("Median milliseconds from launch or query to the end of the response")
    print(f"{'Query':<24} {'Launch':>9} {'In memory':>10} {'Repeat':>9}")
    for query, rows in samples.items():
        report(query.decode(), rows)
    report("All queries", [row for rows in samples.values() for row in rows])


if __name__ == "__main__":
    main()
