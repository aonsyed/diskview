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
  holding it, system trees (`/usr`, `/nix/store`, Homebrew,
  `C:\Windows`, …), and anything a disk is mounted inside. Symlinks are
  unlinked, never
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
  reclaimable folders in view. The classification lives in Zig
  (`classify.zig`): the server tags every tree it serves, the page
  renders those tags, and the page's own tables fill in only for older
  servers that send none.
- **Widening.** `W` scans the folder above the tree's own root, grafting
  the measured tree into the wider one read for nothing — widening from
  `~` to `/` costs only what `/` holds beyond `~`.
- **io_uring on Linux: removed.** The batched ring reader was built and
  measured, and on a real ring it waits forever for completions that
  never arrive — and ignores SIGTERM while it does. It is gone from the
  binary rather than left behind a flag that can wedge a scan; `--io-uring`
  is refused with that explanation, and the plain read is as fast. The
  design is in the git history for whoever understands the hang.
- **A command line.** `--runonce` scans once, prints a ranked summary or
  a JSON document, and exits — no browser needed. The subcommands go
  further: `clean` takes a policy and removes what it allows, `rm`
  deletes named paths through the guards, `history` charts size over
  time from an append-only log. See *The command line* below.
- **A policy, a memory.** Two small files — `config.conf` for settings,
  `policy.conf` for allow/deny rules by tag and path glob, with age
  gates — decide what an unattended cleanup may take, on a laptop or
  under a cron on a server. Deny wins; a policy that fails to parse
  stops the run; policy can narrow the guards, never widen them. Every
  scan and every cleanup appends to one JSONL history log that
  `diskview history` renders as a table or a sparkline.
- **Built for servers.** The config file covers everything the flags
  do — what to scan, what to skip, how deep, per-tag ages, the port —
  with one precedence rule: flag > file > default. `--incremental`
  reuses the measured subtree of any folder whose identity and write
  time are unchanged, so a repeat scan reads one entry per folder
  instead of all of them. `/etc/diskview/policy.deny` is an
  administrator's floor no user rule can reach. A running server
  answers `/metrics` for Prometheus and `/api/history` for the page's
  sparkline, rescans on `SIGHUP`, and tells systemd when it's ready.
- **Windows.** The scan walks with `GetFileInformationByHandleEx`, which
  hands each entry's name, file id, allocation, shown size and last write
  over in one call; trash is the Recycle Bin; junctions stay out of the
  scan like any other mount. Cross-compiles with
  `zig build -Dtarget=x86_64-windows`. Still ahead: the NTFS
  master-file-table fast path an administrator's whole-drive scan can
  take, as WizTree does.

## Benchmarks

Raced in Docker (privileged, so the cold round can drop the page cache)
over a generated fixture of **1.33M entries and 18.5 GB**, shaped like a
developer's disk — 600 checkouts with `.git` and `node_modules`,
thousands of cache folders, photos, albums, big files, a 40-level-deep
chain. The generator is deterministic, so reruns compare fairly.

**Totals first, because fast and wrong is worthless.** On this fixture
`du`, `diskus` and this fork agree on physical bytes with a **0.00%
spread** (18,547,146,752 each). Apparent size differs only in directory
accounting: du 15.05 GB, this fork 14.68 GB.

**Cold — page cache dropped, one run each:**

| tool | cold |
|---|---|
| diskview (this fork, --runonce) | **0.39s** |
| diskus | 0.47s |
| du -sm | 1.80s |
| disktree-cli --no-cache | 2.32s |
| diskview (upstream v0.1.0, server) | 2.36s |

**Warm — median of three:**

| tool | median |
|---|---|
| diskview (this fork, --runonce) | **0.26s** |
| diskview (upstream v0.1.0, server) | 0.35s |
| diskus | 0.47s |
| du -sm | 1.82s |
| disktree-cli --no-cache | 2.28s |

**Scanner cache — same fixture, second ask:**

| tool | fresh | cached |
|---|---|---|
| diskview (this fork, --runonce=cache) | 0.31s | **0.02s** |
| disktree-cli (own cache) | 2.29s | 0.18s |

**Chaos.** A second fixture asks what happens when nothing is normal:
Unicode, emoji and metacharacter names (including a literal newline and
a 245-byte name), permission walls, dangling and looping symlinks,
FIFOs, sparse files, hardlinks with a sealed second name, a
twenty-thousand-entry folder, a 250-level chain — all scanned as an
unprivileged user under a timeout. All five tools survive; `du`,
`diskus` and this fork agree on physical bytes exactly; this fork alone
also counts the 20 unreadable folders (exactly the sealed 20) and
carries an emoji directory name through its JSON round trip.

Reproduce with `sh scripts/bench-docker.sh` and
`sh scripts/bench-chaos-docker.sh`. Methodology: upstream is timed
through its server, which is its only front end; this fork through
`--runonce` — the same engine without a server. No run here used the
ring reader; it is disabled (see above).

### On a live production server

The same race over SSH on a real Ubuntu 24.04 server — 8 cores, two
447 GB SSDs in RAID, and a busy `/` holding **10,525,028 entries across
377.7 GB physical / 349.6 GiB apparent**. Every binary was built
natively on the server into `/tmp` and removed afterwards; nothing was
installed and no config touched. Cold = page cache dropped before each
run; warm = median of three.

| tool | cold `/` | warm `/` | cache hit |
|---|---|---|---|
| **diskview (this fork)** | **48.5s** | **8.3s** | **0.30s** |
| diskview upstream v0.1.0 (server mode) | 48.5s | 8.7s | n/a — no headless cache answer |
| disktree-cli 1.5.0 (`--mode memory`) | 186.5s | 27.2s | breaks on `/`¹ (0.4–0.6s on a 733k-entry home) |
| diskus v0.9.0 | 58.3s | 31.3s | none |
| du -sx | 293.2s | 37.7s | none |

¹ **Finding:** disktree-cli's default redb cache never walked the disk
at this scale — 20+ minutes at 100% single-core having issued 5,741
syscalls while writing 383 MB into its cache DB (`--no-cache` is an
alias for `--max-age 0`, so it still writes). `--mode memory` scans
normally and is what's timed.

Two agreement checks. On physical bytes for `/`, du and this fork
agree to **0.004%** (377,699,246,080 vs 377,684,580,137), upstream
counted the same 10,525,083 entries, and disktree-cli landed 1.0% low
(~265k entries short). And the server contributed real-world chaos for
free: the tree contains a directory literally named `full`, which its
own JSON entry then matched the timing harness's first, naive
completion pattern — every early upstream "0.7s scan" was that false
match, thrown out, and the harness rebuilt on structured keys
(`"scan":{` live, `"full":{"entries"` done) with every accepted run
validated against its own entry count.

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
milliseconds; the answer says it came from the cache. `--incremental`
makes a fresh run reuse the measured subtree of every folder whose
identity and write time match that snapshot — an unchanged tree reads
one entry per folder. `--runonce=cache,json` combines the two formats.

## The command line

Five subcommands turn the scanner into a tool that can be run again:

| command | does |
| --- | --- |
| `clean` | policy-driven cleanup of what classifies as auto-cleanable |
| `rm PATH...` | remove named paths, through the same guards |
| `report` | where the space is, by kind — per-tag byte totals from one scan |
| `explain PATH...` | every layer's verdict on a path, and what `clean` would do |
| `history [ROOT]` | size of a folder over time, from the hash-chained log |
| `config` | where the config, policy, history and snapshots live; `--check` finds typos |
| `policy validate [F]` | check a policy file parses |

`clean` prints its plan and asks `[y/N]` on a terminal; `--yes`
executes and `--json` prints the plan as JSON (the mode a cron run
parses). On a non-terminal, nothing executes without `--yes`. For
servers there are two phases — `--plan-out FILE` writes the plan a
human reviews, `--execute FILE --yes` runs exactly that, and refuses if
the policy changed since. Flags narrow a run — `--tags cache,logs`,
`--min-age 30d`, `--permanent`, `--policy FILE`, `--root DIR` — and the
policy file decides the rest. `rm` trashes by default (`--permanent` for
real deletion), asks unless `--yes`, and refuses without `--yes` on a
non-terminal.

Every scan and every cleanup appends a line to `history.jsonl`, each
carrying a hash of the line before it; the `history` subcommand renders
the timeline (`--spark`, `--csv`, `--json`, `--since 7d`), and
`history verify` names the first line that doesn't follow. The grammar
of both files, the tags, and worked examples are in
[docs/CONFIG.md](docs/CONFIG.md); running it unattended on a server is
the subject of [docs/SERVER.md](docs/SERVER.md); what stands between
`--yes` and your files is [docs/SECURITY.md](docs/SECURITY.md).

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
- The CLI removals (`clean`, `rm`) run the same guards under a policy
  that can only narrow: deny beats allow, a policy that fails to parse
  stops the run, a set of stores (`~/.ssh`, `~/.gnupg`, model stores,
  browser cookie and login databases, keychains) is never selectable no
  matter what a file says, and every candidate is re-identified on the
  disk and re-probed — is the owning app running, does it hold its lock
  — at the moment of removal, with "can't tell" counting as *busy*.
  The full model, and what it does not protect against, is
  [docs/SECURITY.md](docs/SECURITY.md).
- Two clean runs never interleave: the first takes a lock carrying its
  pid; a run killed mid-flight has its lock taken over by the next one
  only after the pid is confirmed gone.
- Trash is the default; permanent delete is the one that asks twice.
- Removal requests carry a per-launch token in a header a cross-site form
  cannot set, and the server still answers only Host names other websites
  can't have — an IP address, `localhost`, a name without dots, a
  `*.ts.net` name — so a website can neither read your folder names
  through DNS rebinding nor start scans or removals through CSRF.
- `--runonce` never removes at all: it is a scan and a print, nothing
  more.
- `--read-only` turns removal off entirely — the page can look, never
  delete, and `clean` and `rm` refuse while it is set — and then this
  is upstream's tool again: the only file it writes is its last scan in
  `~/.cache/diskview`, listening on 127.0.0.1 only. `--allow-host` names
  a proxy, as upstream's does.

## Tests

The removal tests delete real files, so they only run inside a container,
never on the host:

```sh
make test    # docker; guard rules, trash, permanent deletion, e2e over HTTP
```

A Debian-plus-Zig image runs the unit tests against a scratch root, then
drives the whole flow end to end — token refusals, a trash with its
`.trashinfo` record, a scanned-root refusal, a permanent tree deletion —
plus the command line the fork adds: `history` reading back what the
scans wrote, `config` and `policy validate` on good and bad files, `rm`
refusing without `--yes`, refusing the home folder, refusing a
deny-ruled path, then trashing and permanently deleting for real, and
`clean` removing exactly the policy-approved folders of a fixture while
the model store, the source code and the untagged folders survive — and
checking on the disk what survived. The headless modes are exercised on
the same fixture.

## License

MIT, as upstream's is.
