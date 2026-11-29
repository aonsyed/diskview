#!/usr/bin/env python3
"""Times the scanners over one fixture and prints the table.

What is measured is a whole-scan: for the two diskviews, the wall time
from process start until the server answers and the background scan of
the fixture has landed in the tree (they show a cached or empty view
sooner, but a scan that isn't finished isn't a benchmark); for `du` and
disktree-cli, the wall time of the process. Every tool runs three times,
warm page cache, and the median stands.
"""

import json
import os
import statistics
import subprocess
import sys
import time
import urllib.request

FIXTURE = sys.argv[1]
RUNS = 3


def curl_status(port):
    url = f"http://127.0.0.1:{port}/api/tree"
    with urllib.request.urlopen(url, timeout=5) as response:
        return json.loads(response.read())


def time_diskview(binary, port, label):
    """Wall time from process start to finished scan, polled off the API."""
    times = []

    for run in range(RUNS):
        started = time.perf_counter()
        process = subprocess.Popen(
            [binary, "--root", FIXTURE, "--port", str(port)],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )

        try:
            deadline = started + 300

            while time.perf_counter() < deadline:
                try:
                    status = curl_status(port)
                except Exception:
                    time.sleep(0.02)
                    continue

                scan_live = status.get("scan") is not None
                # The first scan is done when the live marker is gone and
                # the last report carries this run's numbers.
                if not scan_live and status.get("full"):
                    report = status["full"]
                    times.append(time.perf_counter() - started)
                    print(f"  {label}: {report.get('entries')} entries, "
                          f"scan elapsed {report.get('elapsed_ms')} ms")
                    break
                time.sleep(0.02)
            else:
                raise RuntimeError(f"{label}: scan never finished")
        finally:
            process.kill()
            process.wait()

        # Let the port free itself before the next run.
        time.sleep(0.3)

    return times


def time_command(command):
    """Wall time of a whole process, three runs."""
    times = []

    for _ in range(RUNS):
        started = time.perf_counter()
        subprocess.run(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
        times.append(time.perf_counter() - started)

    return times


def main():
    ours = sys.argv[2]
    upstream = sys.argv[3]
    disktree_cli = sys.argv[4]

    print(f"fixture: {FIXTURE}")
    print(f"runs per tool: {RUNS}, warm page cache, median reported\n")

    results = []

    # Upstream runs first this round: whichever tool goes first eats the
    # coldest run, and the last round showed that order bias clearly.
    results.append((
        "diskview (upstream v0.1.0)",
        time_diskview(upstream, 18601, "upstream"),
    ))
    results.append((
        f"diskview (ours, {label_threads(ours)})",
        time_diskview(ours, 18600, "ours"),
    ))

    results.append((
        "du -sm",
        time_command(["du", "-sm", FIXTURE]),
    ))

    results.append((
        "disktree-cli --no-cache",
        time_command([disktree_cli, "--no-cache", FIXTURE]),
    ))

    results.append((
        "diskus",
        time_command(["diskus", FIXTURE]),
    ))

    print(f"{'tool':<32} {'median':>10} {'min':>10} {'max':>10}")
    print("-" * 66)
    for name, times in results:
        print(f"{name:<32} {statistics.median(times):>9.2f}s {min(times):>9.2f}s {max(times):>9.2f}s")

    print()
    subprocess.run(["du", "-sm", FIXTURE])


def label_threads(binary):
    """How many workers the machine offers, for the table."""
    try:
        count = os.cpu_count()
        return f"{count} threads"
    except Exception:
        return "default threads"


if __name__ == "__main__":
    main()
