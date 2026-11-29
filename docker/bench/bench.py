#!/usr/bin/env python3
"""Times the scanners over one fixture and checks their totals against
each other.

Three sections:

- Totals: what each tool says the folder holds, in bytes, side by side
  with `du`. Apparent size (what `ls -l` shows) and physical size (the
  blocks on disk) are checked separately.
- Cold: one run per tool after the page cache is dropped, which needs a
  privileged container for `/proc/sys/vm/drop_caches`.
- Warm: three runs per tool with everything cached, median reported.

The two diskviews differ in front end: upstream has no headless mode, so
it is timed through its server (start to finished scan); this fork times
`--runonce`, which is the same scan engine without a server. The scanner
cache section times this fork's `--runonce=cache` against a fresh scan,
and disktree-cli's own cache against `--no-cache`.
"""

import json
import re
import statistics
import subprocess
import sys
import time
import urllib.request

FIXTURE = sys.argv[1]
OURS = sys.argv[2]
UPSTREAM = sys.argv[3]
DISKTREE_CLI = sys.argv[4]
RUNS = 3


def run(command, timeout=600):
    return subprocess.run(command, capture_output=True, text=True, timeout=timeout)


def time_command(command, runs=RUNS):
    times = []

    for _ in range(runs):
        started = time.perf_counter()
        subprocess.run(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
        times.append(time.perf_counter() - started)

    return times


def time_upstream_server(port=18701):
    """Upstream has no headless mode: the wall time from process start to
    finished scan, polled off its API."""
    times = []

    for _ in range(RUNS):
        started = time.perf_counter()
        process = subprocess.Popen(
            [UPSTREAM, "--root", FIXTURE, "--port", str(port)],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )

        try:
            deadline = started + 600

            while time.perf_counter() < deadline:
                try:
                    with urllib.request.urlopen(f"http://127.0.0.1:{port}/api/tree", timeout=5) as response:
                        status = json.loads(response.read())
                except Exception:
                    time.sleep(0.02)
                    continue

                if status.get("scan") is None and status.get("full"):
                    times.append(time.perf_counter() - started)
                    break
                time.sleep(0.02)
            else:
                raise RuntimeError("upstream scan never finished")
        finally:
            process.kill()
            process.wait()
            time.sleep(0.3)

    return times


def drop_caches():
    """Drops the page cache; answers whether it worked, which needs a
    privileged container."""
    try:
        with open("/proc/sys/vm/drop_caches", "w") as handle:
            handle.write("3")
        return True
    except OSError:
        return False


def ours_totals():
    output = run([OURS, "--runonce=json", "--root", FIXTURE]).stdout
    return json.loads(output)


def totals():
    """What every tool says the fixture holds. Returns the rows for the
    table; the physical rows are what the warm timings are judged on."""
    rows = []

    du_apparent = run(["du", "-sb", FIXTURE]).stdout.split("\t")[0]
    du_physical = run(["du", "-sB1", FIXTURE]).stdout.split("\t")[0]
    rows.append(("du -sb (apparent)", int(du_apparent)))
    rows.append(("du -sB1 (physical)", int(du_physical)))

    diskus_out = run(["diskus", FIXTURE]).stdout.strip()
    paren = [
        int(group.replace(",", "").replace(" ", ""))
        for group in re.findall(r"\(([\d, ]+) bytes\)", diskus_out)
    ]

    if len(paren) >= 2:
        rows.append(("diskus (apparent)", paren[0]))
        rows.append(("diskus (physical)", paren[1]))
    elif diskus_out.isdigit():
        # A plain number is the physical total.
        rows.append(("diskus (physical)", int(diskus_out)))
    else:
        print(f"  diskus output unparsed: {diskus_out!r}")

    try:
        cli_out = run([DISKTREE_CLI, "--no-cache", "--json", FIXTURE]).stdout
        document = json.loads(cli_out)
        cli_bytes = document.get("bytes") or document.get("total_bytes") or document.get("size") or 0
        rows.append(("disktree-cli", int(cli_bytes)))
    except Exception as error:
        print(f"  disktree-cli totals unreadable ({error})")

    document = ours_totals()
    rows.append(("ours (physical)", document["bytes"]))
    rows.append(("ours (apparent)", document["apparent"]))
    rows.append(("ours unreadable folders", document.get("unreadable", 0)))

    return rows


def main():
    print(f"fixture: {FIXTURE}")
    print(f"runs per tool: {RUNS} warm, 1 cold (when drop_caches works)\n")

    # ── Totals ──
    rows = totals()
    physical = [value for name, value in rows if "physical" in name]

    print("== totals (bytes) ==")
    for name, value in rows:
        print(f"  {name:<28} {value:>15,}")

    if len(physical) >= 2:
        spread = (max(physical) - min(physical)) / max(physical) * 100
        print(f"  physical spread across tools: {spread:.2f}%")

    print()

    # ── Cold ──
    cold_available = drop_caches()
    cold = []

    if cold_available:
        print("== cold (page cache dropped, one run each) ==")
        cold.append(("diskview (upstream, server)", time_upstream_server()[:1]))
        cold.append(("diskview (ours, --runonce)", time_command([OURS, "--runonce", "--root", FIXTURE], runs=1)))
        cold.append(("du -sm", time_command(["du", "-sm", FIXTURE], runs=1)))
        cold.append(("disktree-cli --no-cache", time_command([DISKTREE_CLI, "--no-cache", FIXTURE], runs=1)))
        cold.append(("diskus", time_command(["diskus", FIXTURE], runs=1)))

        for name, times in cold:
            print(f"  {name:<32} {times[0]:>9.2f}s")
    else:
        print("== cold skipped: /proc/sys/vm/drop_caches not writable (run the container privileged) ==")

    print()

    # ── Warm ──
    print("== warm (median of three) ==")
    warm = []

    warm.append(("diskview (upstream, server)", time_upstream_server()))
    warm.append(("diskview (ours, --runonce)", time_command([OURS, "--runonce", "--root", FIXTURE])))
    warm.append(("du -sm", time_command(["du", "-sm", FIXTURE])))
    warm.append(("disktree-cli --no-cache", time_command([DISKTREE_CLI, "--no-cache", FIXTURE])))
    warm.append(("diskus", time_command(["diskus", FIXTURE])))

    print(f"{'tool':<32} {'median':>10} {'min':>10} {'max':>10}")
    print("-" * 66)
    for name, times in warm:
        print(f"{name:<32} {statistics.median(times):>9.2f}s {min(times):>9.2f}s {max(times):>9.2f}s")

    print()

    # ── Scanner cache ──
    print("== scanner cache ==")
    fresh = time_command([OURS, "--runonce", "--root", FIXTURE])
    cached = time_command([OURS, "--runonce=cache", "--root", FIXTURE])
    cli_off = time_command([DISKTREE_CLI, "--no-cache", FIXTURE])
    cli_on = time_command([DISKTREE_CLI, FIXTURE])

    print(f"  ours --runonce (fresh scan)     {statistics.median(fresh):>9.2f}s")
    print(f"  ours --runonce=cache (snapshot) {statistics.median(cached):>9.2f}s")
    print(f"  disktree-cli --no-cache         {statistics.median(cli_off):>9.2f}s")
    print(f"  disktree-cli (own cache)        {statistics.median(cli_on):>9.2f}s")


if __name__ == "__main__":
    main()
