#!/usr/bin/env python3
"""Generates the fixture the scanners race over, deterministically.

The tree imitates a developer's disk rather than a synthetic wall of
identical files: checkouts with their `.git` object stores and
`node_modules`, a cache of many tiny files, photos, albums of medium
files, a few big files, and one deep chain. Sizes and counts are fixed by
seed so every scanner sees the same disk and reruns compare fairly.
"""

import os
import sys

ROOT = sys.argv[1] if len(sys.argv) > 1 else "/fixture"


def write_bytes(path, size):
    with open(path, "wb") as handle:
        # One page per file keeps the metadata path honest; bigger files
        # write their whole content so `du`'s block counts are real.
        written = 0
        chunk = b"\0" * (1024 * 1024)
        while written + len(chunk) <= size:
            handle.write(chunk)
            written += len(chunk)
        if written < size:
            handle.write(b"\0" * (size - written))


def file_maker(parent, name, size):
    path = os.path.join(parent, name)
    write_bytes(path, size)
    return path


def main():
    os.makedirs(ROOT, exist_ok=True)
    files = 0
    bytes_total = 0

    # ── Checkouts ──
    # 120 repos: sources nested a few levels, a `.git` with fan-out object
    # directories, and a `node_modules` of small packages.
    for repo_index in range(600):
        repo = os.path.join(ROOT, "code", f"repo_{repo_index:03d}")
        os.makedirs(os.path.join(repo, ".git", "objects", "pack"), exist_ok=True)

        for level in range(4):
            folder = os.path.join(repo, "src", *[f"pkg{level}" for _ in range(level + 1)])
            os.makedirs(folder, exist_ok=True)
            for file_index in range(20):
                file_maker(folder, f"mod_{file_index}.rs", 600 + (file_index * 137) % 4000)
                files += 1

        for object_index in range(150):
            fan = f"{object_index % 64:02x}"
            folder = os.path.join(repo, ".git", "objects", fan)
            os.makedirs(folder, exist_ok=True)
            file_maker(folder, f"{object_index:03x}c0ffee", 300 + object_index % 900)
            files += 1

        for package_index in range(60):
            folder = os.path.join(repo, "node_modules", f"pkg_{package_index}")
            os.makedirs(folder, exist_ok=True)
            for file_index in range(25):
                file_maker(folder, f"lib_{file_index}.js", 200 + (file_index * 311) % 2500)
                files += 1

        file_maker(repo, "package.json", 480)
        file_maker(os.path.join(repo, ".git"), "HEAD", 41)
        files += 2

    # ── Cache ──
    # 2,000 folders of tiny regenerable files: the junk a cache folder
    # really holds, where metadata cost dominates.
    for cache_index in range(6000):
        folder = os.path.join(ROOT, "cache", f"entry_{cache_index:04d}")
        os.makedirs(folder, exist_ok=True)
        for file_index in range(30):
            file_maker(folder, f"blob_{file_index}", 64 + (file_index * 7) % 500)
            files += 1

    # ── Photos ──
    # 4,000 medium files, one per file: the throughput-and-metadata mix.
    photo_folder = os.path.join(ROOT, "photos")
    os.makedirs(photo_folder, exist_ok=True)
    for photo_index in range(16000):
        size = (150 * 1024) + (photo_index * 911) % (900 * 1024)
        write_bytes(os.path.join(photo_folder, f"img_{photo_index:04d}.jpg"), size)
        files += 1
        bytes_total += size

    # ── Albums ──
    # 100 folders of a dozen 1–2 MB files.
    for album_index in range(100):
        album = os.path.join(ROOT, "media", f"album_{album_index:03d}")
        os.makedirs(album, exist_ok=True)
        for track_index in range(12):
            size = (1024 * 1024) + (track_index * 77 * 1024)
            file_maker(album, f"track_{track_index:02d}.dat", size)
            files += 1
            bytes_total += size

    # ── Big files ──
    big_folder = os.path.join(ROOT, "big")
    os.makedirs(big_folder, exist_ok=True)
    for big_index in range(16):
        size = 96 * 1024 * 1024
        write_bytes(os.path.join(big_folder, f"asset_{big_index:02d}.bin"), size)
        files += 1
        bytes_total += size

    # ── One deep chain ──
    folder = ROOT
    for level in range(40):
        folder = os.path.join(folder, f"d{level:02d}")
        os.makedirs(folder, exist_ok=True)
        file_maker(folder, "leaf.txt", 120)
        files += 1
        bytes_total += 120

    print(f"fixture: {files} files, ~{bytes_total / (1024 * 1024):.0f} MiB of content")


if __name__ == "__main__":
    main()
