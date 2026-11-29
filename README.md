# diskview

A treemap UI for `du`, about 10x faster — and in this fork, one that can
also free what it finds, from the browser or straight from the command
line.

![diskview showing a home directory as a treemap](docs/screenshot.png)

## Where this comes from

This is a fork of [calvinalkan/diskview](https://github.com/calvinalkan/diskview)
by Calvin Alkan, and nearly everything good in the room is his: the
parallel scanner and its bulk-syscall platform layer, the browser UI, the
snapshot cache, the bind-mount and hardlink accounting, and the HTTP
server with its DNS-rebinding and CSRF hardening. The fork keeps his
design and builds on it. If you want the small, read-only original, use
his — it is excellent.

The removal workflow and its guard discipline follow
[disktree](https://github.com/tobi/disktree) by Tobi Lütke — the
mark → review → commit flow, the rules in his `removal.rs`, and the idea
of colouring by kind of data from his `classify.rs`. The parallel scan
follows [dust](https://github.com/bootandy/dust), as upstream's does.
All three projects are MIT, like this fork; the borrowings are theirs.

## What the fork adds

- **Removal.** Press `x` (or Space) to mark what should go, `m` to review
  the list, then **Move to trash** — or **Delete permanently**, which
  always asks first. Nothing happens until the review's commit, and the
  server checks every path again on its side. The guards refuse the
  scanned root, the filesystem root, your home folder and everything
  holding it, system trees (`/usr`, `/nix/store`, Homebrew, …), and
  anything a disk is mounted inside. Symlinks are unlinked, never
  followed; nothing is passed through a shell; missing information
  refuses. Trash by default: `~/.Trash` on macOS, the XDG trash with a
  `.trashinfo` record on Linux, the Recycle Bin through the shell on
  Windows. Removal requests need a per-launch token the page sends as a
  header, which a cross-site form cannot set. `--read-only` turns the
  removal endpoints off entirely.
- **Apparent size and age.** Every node carries what `ls -l` shows next
  to the disk usage `du` counts, and its newest write. `D` switches what
  size means; `A` colours by the last write — this week, this month,
  this year, older — while area stays size.
- **Kinds of data.** Colour means code, agent scratch, toolchains, synced
  folders, git, media, documents, caches; a diagonal hatch marks space
  that can plausibly be had back. The legend strip names the largest
  reclaimable folders in view. The classification runs in the page, on
  the names the tree already carries.
- **Widening.** `W` scans the folder above the tree's own root, grafting
  the measured tree into the wider one read for nothing — widening from
  `~` to `/` costs only what `/` holds beyond `~`.
- **io_uring on Linux.** When the kernel offers a ring, a scan thread
  reads a folder's statuses in batched submissions instead of a statx per
  entry, and falls back to the plain path whenever the ring isn't
  offered, with nothing lost.
- **A command line.** `--runonce` scans once, prints a ranked summary or
  a JSON document, and exits — no browser needed. See *Without a
  browser* below.
- **Windows.** The scan walks with `GetFileInformationByHandleEx`, which
  hands each entry's name, file id, allocation, shown size and last write
  over in one call; trash is the Recycle Bin; junctions stay out of the
  scan like any other mount. Cross-compiles with
  `zig build -Dtarget=x86_64-windows`. Still ahead: the NTFS
  master-file-table fast path an administrator's whole-drive scan can
  take, as WizTree does.

## Benchmarks

Raced in Docker over a generated fixture of **1.33M entries and 17.7
GiB**, shaped like a developer's disk (600 checkouts with `.git` and
`node_modules`, thousands of cache folders, photos, albums, big files, a
40-level-deep chain), warm page cache, median of three, 10 threads:

| tool | median | min |
|---|---|---|
| diskview (this fork) | **0.25s** | 0.25s |
| diskview (upstream v0.1.0) | 0.30s | 0.26s |
| diskus | 0.42s | 0.41s |
| disktree-cli --no-cache | 1.16s | 1.14s |
| du -sm | 1.70s | 1.69s |

The fork holds parity with upstream on the small fixture and pulls ahead
at scale — while building the full tree the browser renders, splitting
hardlinks, tracking apparent size and newest write per node, and
versioning snapshots, where upstream tracks one number. `diskus` prints a
grand total and nothing else, and is still 1.7× behind. Reproduce with
`sh scripts/bench-docker.sh`; the generator is deterministic, so reruns
compare fairly.

## Build

Build from source — the fork doesn't cut binaries yet:

```sh
git clone https://github.com/aonsyed/diskview
cd diskview
zig build release        # zig-out/bin/diskview, Zig 0.16
```

`-Dtarget=x86_64-windows`, `-Dtarget=aarch64-windows` and the like build
for another system. For the original read-only tool with prebuilt
binaries and a Homebrew formula, see
[upstream's releases](https://github.com/calvinalkan/diskview/releases).

## Without a browser

`--runonce` scans once, prints a ranked summary to stdout, and exits —
no server, no port, nothing removed, nothing cached:

```sh
$ diskview --runonce --root ~/projects
/home/you/projects: 41.4 GiB in 512119 files (589184 entries, 2742 ms, 6 threads)

   15.9 GiB   38.5%  project-a/  (34116 files)
    6.3 GiB   15.1%  project-b/  (64574 files)
    4.1 GiB    9.9%  assets/     (1204 files)
    ...

Largest files:
    2.1 GiB  /home/you/projects/project-a/build/output.pack
```

`--runonce=json` emits the same scan as one JSON document — totals, the
folder's children with bytes, apparent size and file counts, unreadable
folders, and the largest files with paths — for `jq` and friends.
`--noui` is an alias. A fresh run saves its snapshot, so
`--runonce=cache` answers the same folder from the last scan in
milliseconds; the answer says it came from the cache. `--io-uring` asks
the Linux scan threads to read statuses through an io_uring ring —
experimental, off by default.

## In the browser

Run the binary and open <http://127.0.0.1:8093/>. Double-click a box to
open its folder, right-click it for more, and press `?` for every
shortcut. The keys this fork adds:

| key | does |
| --- | --- |
| `x` / space | mark or unmark what the pointer rests on |
| `m` | review what is marked, then trash or delete |
| `d` | disk usage, or apparent size |
| `a` | colour by the last write |
| `w` | widen the scan to the folder above, keeping what is measured |

The rest is upstream's tool: the first scan of a whole disk takes about
ten seconds; the last scan is cached in `~/.cache/diskview` and shows at
once on the next start, with how much each folder grew or shrank;
`--root` scans one folder, `--port` chooses another port; `sudo` reads
what your user can't, and folders that stayed unreadable are marked.

### On a server

A server needs only the binary and an SSH tunnel — upstream's
deployment story, carried forward:

```sh
ssh -L 8093:127.0.0.1:8093 root@your-server   # log in, port forwarded
./diskview --read-only                        # look, don't touch
```

Then open <http://127.0.0.1:8093/> on your machine. With Tailscale,
`tailscale serve --bg 8093` works too.

## How disk usage is calculated

Upstream's accounting, carried forward:

- **Hard links.** A file with several names is split evenly across them.
  Names in folders you can't read leave their share to a name diskview
  does see — for example, snapd keeps a second name of every snap that
  only root can read.
- **Mounts.** The scan stays on the mount you scan. Other disks and bind
  mounts inside it show as mount points and are not scanned, so their
  files count once, where they really are — which `du -x` gets wrong for
  bind mounts. Telling bind mounts apart needs Linux 5.8 or newer.
- **Shared blocks.** Reflink copies and btrfs or ZFS snapshots each count
  in full; `df` counts shared blocks once.
- **Apparent size.** What `ls -l` shows, holes included, added with the
  same hardlink splitting as disk usage.
- **On macOS**, the scan starts at `/System/Volumes/Data`, uses at most
  six threads (APFS folder locks make more slower), needs Full Disk
  Access for the folders macOS protects, and never downloads iCloud-only
  files. On Windows, allocation comes from NTFS and hidden means a dot or
  the hidden attribute.

## Safety

The scan is read-only and always was. What this fork adds is a removal
path, and its safety is the part that matters:

- Nothing is removed until a review you opened names it and you commit;
  the permanent path asks again in the browser.
- The server re-checks every path itself, from its own tree and the disk,
  at removal time. The page's list is a request, never an instruction.
- The guards refuse more than permissions allow, because packages and the
  system own folders a root user could delete; see the list under *What
  the fork adds*.
- Trash is the default; permanent delete is the one that asks twice.
- Removal requests carry a per-launch token in a header a cross-site form
  cannot set, and the server still answers only Host names other websites
  can't have — an IP address, `localhost`, a name without dots, a
  `*.ts.net` name — so a website can neither read your folder names
  through DNS rebinding nor start scans or removals through CSRF.
- `--runonce` never removes at all: it is a scan and a print, nothing
  more.
- `--read-only` turns removal off entirely, and then this is upstream's
  tool again: the only file it writes is its last scan in
  `~/.cache/diskview`, listening on 127.0.0.1 only. `--allow-host` names
  a proxy, as upstream's does.

## Tests

The removal tests delete real files, so they only run inside a container,
never on the host:

```sh
make test    # docker; guard rules, trash, permanent deletion, e2e over HTTP
```

A Debian-plus-Zig image runs the unit tests against a scratch root, then
drives the whole removal flow over HTTP — token refusals, a trash with
its `.trashinfo` record, a scanned-root refusal, a permanent tree
deletion — and checks on the disk what survived. The headless modes are
exercised on the same fixture.

## License

MIT, as upstream's is.
