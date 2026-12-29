import argparse
import json
from pathlib import Path
import re
from statistics import median
import subprocess
from time import perf_counter_ns


def run(command, cwd, capture=False):
    start = perf_counter_ns()
    result = subprocess.run(command, cwd=cwd, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE if capture else subprocess.DEVNULL)
    if result.returncode not in (0, 1):
        raise RuntimeError(f"{command[0]} exited with status {result.returncode}")
    return result.stdout, (perf_counter_ns() - start) / 1e6


def matches(output):
    found = set()
    for row in output.split(b"\n"):
        if row:
            path, number, _ = row.split(b":", 2)
            found.add((path.removeprefix(b"./").decode(), int(number)))
    return found


def request(child, seq, query, limit):
    start = perf_counter_ns()
    child.stdin.write(json.dumps(dict(id=seq, query=query, limit=limit)).encode() + b"\n")
    child.stdin.flush()
    while True:
        page = json.loads(child.stdout.readline())
        if page["id"] != seq or "error" in page:
            raise RuntimeError(page.get("error", "unexpected id"))
        if page["done"]:
            return page["results"], (perf_counter_ns() - start) / 1e6


def session(hay, root, query, limit, reference):
    start = perf_counter_ns()
    with subprocess.Popen([hay, "-g", "--session", "."], cwd=root,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
        try:
            request(child, 1, "", limit)
            load = (perf_counter_ns() - start) / 1e6
            request(child, 2, query[:-1], limit)
            page, narrowed = request(child, 3, query, limit)
            repeat, cached = request(child, 4, query, limit)
            if repeat != page or len(page) != min(limit, len(reference)):
                raise RuntimeError("unexpected page length or cached results")
            if any((hit["path"], hit["line"]) not in reference for hit in page):
                raise RuntimeError("session and CLI disagree")
            child.stdin.close()
            if child.wait(timeout=60) != 0:
                raise RuntimeError("hay session failed")
        finally:
            if child.poll() is None:
                child.kill()
    return load, narrowed, cached


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("hay", type=Path)
    parser.add_argument("directory", type=Path)
    parser.add_argument("queries", nargs="+")
    parser.add_argument("--runs", type=int, default=9)
    parser.add_argument("--limit", type=int, default=128)
    args = parser.parse_args()
    hay, root = args.hay.resolve(), args.directory.resolve()
    if args.runs < 1 or not 1 <= args.limit <= 128:
        parser.error("use positive runs and a limit of 1 to 128")
    print(f"Median ms over {args.runs} runs, complete CLI output and session pages of up to {args.limit}")
    print(f"{'Query':<22} {'Hits':>7} {'rg':>9} {'Hay CLI':>9} {'Load':>9} {'Last key':>9} {'Repeat':>9}")
    for query in args.queries:
        if not re.fullmatch("[a-z0-9_]{2,64}", query):
            parser.error("use single lowercase ASCII words of 2 to 64 characters")
        rg = ["rg", "--no-config", "--no-require-git", "--max-filesize", "1048576", "--no-unicode",
              "-i", "-n", "-H", "--no-heading", "--color=never", ".*".join(query), "."]
        cli = [hay, "-g", "-f", query, "."]
        reference = matches(run(rg, root, True)[0])
        actual = matches(run(cli, root, True)[0])
        if actual != reference:
            raise RuntimeError(f"{len(reference ^ actual)} differing matches. Use a UTF-8 source tree with matching ignore rules.")
        session(hay, root, query, args.limit, reference)
        samples = []
        for i in range(args.runs):
            commands = (rg, cli) if i % 2 == 0 else (cli, rg)
            times = [run(cmd, root)[1] for cmd in commands]
            if i % 2:
                times.reverse()
            samples.append((*times, *session(hay, root, query, args.limit, reference)))
        print(f"{query:<22} {len(reference):7}", *(f"{median(col):9.3f}" for col in zip(*samples)), flush=True)


if __name__ == "__main__":
    main()
