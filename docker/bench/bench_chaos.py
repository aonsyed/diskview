#!/usr/bin/env python3
"""Runs the scanner race over the chaos fixture, unprivileged.

Everything runs as `nobody`, wrapped in `timeout`: a scanner that hangs
on a symlink loop or a permission wall loses on time. The timings are
the secondary result here — the primary is survival, and for this fork
also what it counted: entries seen, unreadable folders marked, the
Unicode names intact, and the hardlink splits holding.
"""

import json
import os
import re
import statistics
import subprocess
import sys
import time
import urllib.request

FIXTURE = sys.argv[1]
RUNS = 3
TIMEOUT = 90


def as_nobody(command):
    """The command line that runs `command` as the unprivileged user,
    killed at the timeout."""
    inner = " ".join("'" + part.replace("'", "'\\''") + "'" for part in command)
    return ["timeout", str(TIMEOUT), "runuser", "-u", "nobody", "--", "sh", "-c", inner]


def time_command(command):
    times = []

    for _ in range(RUNS):
        started = time.perf_counter()
        outcome = subprocess.run(as_nobody(command), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        times.append(time.perf_counter() - started)

        if outcome.returncode not in (0, 1):
            # `du` answers 1 when it met unreadable folders, which here is
            # survival, not failure. Anything else - a timeout's 124, a
            # crash's 101 - is a loss.
            print(f"    !! exited {outcome.returncode}")

    return times


def time_diskview(binary, port, label):
    times = []

    for run in range(RUNS):
        started = time.perf_counter()
        process = subprocess.Popen(
            as_nobody([binary, "--root", FIXTURE, "--port", str(port)]),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )

        try:
            deadline = started + TIMEOUT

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
                print(f"    !! {label} never finished")
                times.append(TIMEOUT)
        finally:
            process.kill()
            process.wait()
            time.sleep(0.3)

    return times


def diskview_report(binary):
    """The fork's own count of the chaos fixture, from --runonce=json:
    ground truth straight from the scan, not the browser's pruned view."""
    document_path = "/tmp/chaos-report.json"

    subprocess.run(
        as_nobody([binary, "--runonce=json", "--root", FIXTURE]),
        stdout=open(document_path, "w"),
        stderr=subprocess.DEVNULL,
        check=True,
        timeout=TIMEOUT,
    )

    with open(document_path) as handle:
        document = json.load(handle)

    # Files below a megabyte merge into one nameless node, so an emoji
    # FILE never reaches the largest-files list; an emoji DIRECTORY keeps
    # its name. The subfolder scan answers whether the names round-trip.
    weird_doc = subprocess.run(
        as_nobody([binary, "--runonce=json", "--root", os.path.join(FIXTURE, "weird")]),
        capture_output=True, text=True, timeout=TIMEOUT,
    )
    weird_names = []
    if weird_doc.returncode == 0:
        weird_document = json.loads(weird_doc.stdout)
        weird_names = [child["name"] for child in weird_document.get("children", [])]

    emoji_dirs = [name for name in weird_names if any(ord(ch) > 0x1F000 for ch in name)]

    return {
        "entries": document.get("entries"),
        "bytes": document.get("bytes"),
        "unreadable": document.get("unreadable"),
        "emoji_dirs": emoji_dirs,
    }


def main():
    ours = sys.argv[2]
    upstream = sys.argv[3]
    disktree_cli = sys.argv[4]

    print(f"chaos fixture: {FIXTURE} (run as nobody, timeout {TIMEOUT}s)")
    print(f"runs per tool: {RUNS}, warm page cache, median reported\n")

    results = []

    results.append(("diskview (upstream v0.1.0)", time_diskview(upstream, 18701, "upstream")))
    results.append(("diskview (ours, 10 threads)", time_diskview(ours, 18700, "ours")))
    results.append(("du -sm", time_command(["du", "-sm", FIXTURE])))
    results.append(("disktree-cli --no-cache", time_command([disktree_cli, "--no-cache", FIXTURE])))
    results.append(("diskus", time_command(["diskus", FIXTURE])))

    # ── Totals across tools, as nobody ──
    du_out = subprocess.run(as_nobody(["du", "-sB1", FIXTURE]), capture_output=True, text=True)
    du_bytes = int(du_out.stdout.split("\t")[0])

    ours_doc = subprocess.run(
        as_nobody([ours, "--runonce=json", "--root", FIXTURE]),
        capture_output=True, text=True,
    )
    ours_bytes = json.loads(ours_doc.stdout)["bytes"] if ours_doc.returncode == 0 else None
    ours_unreadable = json.loads(ours_doc.stdout).get("unreadable") if ours_doc.returncode == 0 else None

    diskus_out = subprocess.run(as_nobody(["diskus", FIXTURE]), capture_output=True, text=True)
    diskus_physical = re.findall(r"\(([\d, ]+) bytes\)", diskus_out.stdout)
    if not diskus_physical and diskus_out.stdout.strip().isdigit():
        diskus_physical = [diskus_out.stdout.strip()]

    print("== chaos totals (physical bytes, as nobody) ==")
    print(f"  du -sB1: {du_bytes:,}")
    if diskus_physical:
        print(f"  diskus:  {int(diskus_physical[-1].replace(',', '').replace(' ', '')):,}")
    if ours_bytes is not None:
        print(f"  ours:    {ours_bytes:,}")
    print(f"  ours unreadable folders: {ours_unreadable}")

    print()
    print(f"{'tool':<32} {'median':>10} {'min':>10} {'max':>10}")
    print("-" * 66)
    for name, times in results:
        print(f"{name:<32} {statistics.median(times):>9.2f}s {min(times):>9.2f}s {max(times):>9.2f}s")

    print()
    report = diskview_report(ours)

    print(f"ours counted: {report['entries']} entries, {report['bytes']} bytes")
    print(f"unreadable folders counted: {report['unreadable']} (the fixture seals 20)")
    print(f"emoji names survived the JSON round trip: {report['emoji_dirs'] or '(none)'}")

    if report["unreadable"] != 20:
        print("    !! expected exactly 20 unreadable folders")
        sys.exit(1)

    if not report["emoji_dirs"]:
        print("    !! the emoji directory name did not survive")
        sys.exit(1)


if __name__ == "__main__":
    main()
