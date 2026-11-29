#!/usr/bin/env python3
"""Generates the chaos fixture: a small disk where nothing is normal.

Weird names (Unicode, shell metacharacters, newlines, 255-byte names),
permission walls (directories and files nobody can read), dangling and
looping symlinks, FIFOs, sparse files, hardlinks with invisible names,
a folder of twenty thousand entries, and a chain hundreds of levels
deep. Runs as root, then hands the tree to an unprivileged user: root
would sail past the permission tests that are the point.

Every scanner in the race must survive this without hanging, crashing,
or following a symlink it should not.
"""

import os
import sys

ROOT = sys.argv[1] if len(sys.argv) > 1 else "/fixture-chaos"


def write_bytes(path, size):
    with open(path, "wb") as handle:
        written = 0
        chunk = b"\0" * (1024 * 1024)
        while written + len(chunk) <= size:
            handle.write(chunk)
            written += len(chunk)
        if written < size:
            handle.write(b"\0" * (size - written))


def mkdir(path):
    os.makedirs(path, exist_ok=True)


def main():
    mkdir(ROOT)

    # ── Names That Fight Back ──
    # Unicode from three scripts, emoji, combining marks, RTL marks;
    # shell metacharacters that break anything that shells out; spaces
    # everywhere they can legally go; quotes and backslashes; a literal
    # newline inside a name; case twins; a dash-leading name; a 255-byte
    # name.
    weird = os.path.join(ROOT, "weird")
    mkdir(weird)

    names = [
        "emoji_🗂️_folder",
        "中文目录",
        "ملف_عربي",
        "café_au_lait",
        "combining_édge",
        "spaced   out",
        " leading space",
        "trailing space ",
        "-rf",
        "--help",
        "*asterisk*",
        "$(dangerous)",
        "`backticks`",
        "back\\slash",
        'quote"in"name',
        "semi;colon",
        "pipe|name",
        "new\nline",
        "Readme",
        "readme",
        " ".join(["long"] * 30),
    ]

    for index, name in enumerate(names):
        write_bytes(os.path.join(weird, name), 1024 + index * 211)

    # An emoji-named directory keeps its name at any size: folders are
    # listed by name whatever they hold, files below a megabyte merge into
    # one nameless node.
    mkdir(os.path.join(weird, "🗂️_dir"))
    write_bytes(os.path.join(weird, "🗂️_dir", "inside.txt"), 300)

    # 245 bytes of name: under the filesystem's 255, over what a
    # terminal column layout survives gracefully.
    long_name = ("l" * 120) + "中" * 40 + ("x" * 5)
    write_bytes(os.path.join(weird, long_name), 4096)
    mkdir(os.path.join(weird, "dir " + long_name[:200]))

    # ── Permission Walls ──
    # Directories an unprivileged scanner can list but not enter, and one
    # it can't even list. Files it can see but not read count zero blocks
    # for a scan that never opens contents anyway; the point is the
    # directories.
    walls = os.path.join(ROOT, "walls")
    mkdir(walls)

    for index in range(20):
        folder = os.path.join(walls, f"sealed_{index:02d}")
        mkdir(folder)
        write_bytes(os.path.join(folder, "hidden.bin"), 8192)
        os.chmod(folder, 0)

    sealed_file = os.path.join(walls, "sealed_file.bin")
    write_bytes(sealed_file, 32768)
    os.chmod(sealed_file, 0)

    mkdir(os.path.join(walls, "readable_папка"))

    # ── Symlinks ──
    # Dangling, looping, pointing outside the tree, and directory links
    # in and out. A scanner that follows any of these either crashes,
    # double-counts, or walks into the host system.
    links = os.path.join(ROOT, "links")
    mkdir(links)

    write_bytes(os.path.join(links, "real_target.bin"), 2048)

    for index in range(20):
        os.symlink(f"does_not_exist_{index}", os.path.join(links, f"dangling_{index}"))

    os.symlink(os.path.join(links, "loop_a"), os.path.join(links, "loop_a"))
    os.symlink("loop_b", os.path.join(links, "loop_a_link"))

    os.symlink("/etc/hostname", os.path.join(links, "outside_file"))
    os.symlink("/etc", os.path.join(links, "outside_dir"))
    os.symlink("/proc/self", os.path.join(links, "outside_proc"))

    os.symlink("real_target.bin", os.path.join(links, "in_tree_file_link"))
    os.symlink(os.path.join(ROOT, "deep"), os.path.join(links, "in_tree_dir_link"))
    os.symlink("/fixture-chaos/deep", os.path.join(links, "absolute_dir_link"))

    # ── Hardlinks ──
    # Thirty files with three names each, and one whose second name lives
    # in a sealed directory an unprivileged scanner can never see: the
    # split-even accounting has to hold anyway.
    hard = os.path.join(ROOT, "hard")
    mkdir(hard)
    hidden_home = os.path.join(ROOT, "walls", "sealed_00")

    for index in range(30):
        first = os.path.join(hard, f"original_{index:02d}.bin")
        write_bytes(first, 16384 + index * 512)
        os.link(first, os.path.join(hard, f"alias_{index:02d}.bin"))
        os.link(first, os.path.join(hidden_home, f"ghost_{index:02d}.bin"))

    # ── Special Files ──
    fifo_dir = os.path.join(ROOT, "fifo")
    mkdir(fifo_dir)
    for index in range(5):
        os.mkfifo(os.path.join(fifo_dir, f"pipe_{index}"))

    # ── Sparse Files ──
    # Apparent size says tens of megabytes; the disk says almost nothing.
    sparse = os.path.join(ROOT, "sparse")
    mkdir(sparse)
    for index in range(3):
        handle = open(os.path.join(sparse, f"hole_{index}.bin"), "wb")
        handle.truncate(32 * 1024 * 1024)
        handle.write(b"start")
        handle.seek(16 * 1024 * 1024)
        handle.write(b"middle")
        handle.close()

    # ── Empty Things ──
    for index in range(20):
        write_bytes(os.path.join(ROOT, "empty_file_" + f"{index:02d}"), 0)

    for index in range(10):
        mkdir(os.path.join(ROOT, "empty_dir_" + f"{index:02d}"))

    # ── One Wide Folder ──
    wide = os.path.join(ROOT, "wide")
    mkdir(wide)
    for index in range(20000):
        write_bytes(os.path.join(wide, f"entry_{index:05d}.dat"), 100 + index % 900)

    # ── One Deep Chain ──
    folder = os.path.join(ROOT, "deep")
    for level in range(250):
        folder = os.path.join(folder, f"d{level:03d}")
        mkdir(folder)
        write_bytes(os.path.join(folder, "leaf.txt"), 64)

    # ── The Unprivileged User Owns It All ──
    # The walk resets every folder to readable, so the sealed walls go
    # back to zero afterwards: they are the test.
    for folder, dirnames, filenames in os.walk(ROOT):
        os.chmod(folder, 0o755)

    for index in range(20):
        os.chmod(os.path.join(walls, f"sealed_{index:02d}"), 0)

    with open(os.path.join(ROOT, ".chaos-complete"), "w") as marker:
        marker.write("ok\n")

    print(f"chaos fixture ready at {ROOT}")


if __name__ == "__main__":
    main()
