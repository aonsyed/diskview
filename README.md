# diskview

A treemap for `du`, about 10× faster — and one that can also free what it
finds, from the browser or the command line. Scan a disk on every core,
see what is using the space, know what is safe to take back, and take it
back under a policy you wrote.

![diskview showing a home directory as a treemap](docs/screenshot.png)

```sh
diskview                          # scan, then draw it at http://127.0.0.1:8093/
diskview report                   # where the space is, by kind
diskview clean --dry-run          # the plan; nothing removed
diskview clean --yes              # the plan, executed
```

## Where this comes from

This is a fork of [calvinalkan/diskview](https://github.com/calvinalkan/diskview)
by Calvin Alkan, and nearly everything good in the room is his: the
parallel scanner and its bulk-syscall platform layer, the browser UI, the
snapshot cache, the bind-mount and hardlink accounting, and the HTTP
server with its DNS-rebinding and CSRF hardening. The fork keeps his
design and builds on it. If you want the small, read-only original, use
his — it is excellent.

The removal workflow and its guard discipline follow
[disktree](https://github.com/tobi/disktree) by Tobi Lütke: the mark →
review → commit flow, the rules in his `removal.rs`, and the idea of
colouring by kind of data from his `classify.rs`. The cleanup ideas of
[Mole](https://github.com/tw93/Mole) by tw93 were studied for what
folders tools really fill; no code or data was taken from it. The
parallel scan follows [dust](https://github.com/bootandy/dust), as
upstream's does. diskview, disktree and dust are MIT, like this fork;
the borrowings are theirs.

## What it does

**See it.** A scan uses every core and reads each folder's entries in
bulk, so a disk of ten million entries takes about 46 seconds cold and
seconds warm. The treemap shows every folder's share; the page answers
from the snapshot of the last scan the moment it starts.

**Understand it.** Every folder is classified — code, media, documents,
git, caches, build output, logs, dependency stores, model weights — and
coloured by kind, so reclaimable space is visible at a glance. In the
terminal, `diskview report` totals the tree by kind and
`diskview explain PATH` says why a path is or isn't a cleanup candidate.

**Free it, carefully.** `diskview clean` removes what a policy allows
and an age gate passes. Three layers stand between `--yes` and your
files: hardcoded refusals no file can override, your policy where deny
always wins, and checks on the disk at the moment of removal. `diskview
rm` removes paths you name, through the same guards. Trash is the
default everywhere.

**Remember it.** Every scan and every cleanup appends one line to a
hash-chained log; `diskview history` draws size over time, and
`history verify` says if anyone edited it.

**Run it anywhere.** One static binary for Linux, macOS and Windows,
with no runtime. Everything the flags do, a config file can do too, for
a cron job or a systemd timer: what to scan, what to skip, how deep,
what to clean and how old it must be. An administrator can set a floor
of deny rules that no user's policy can reach.

### The command line

| command | does |
| --- | --- |
| `diskview` | scan and serve the treemap |
| `diskview --runonce[=json\|cache,json]` | scan, print, exit |
| `diskview report` | byte totals by kind, from one scan |
| `diskview explain PATH...` | every layer's verdict on a path |
| `diskview clean` | policy-driven cleanup: plan, ask, or `--yes` |
| `diskview rm PATH...` | remove named paths, through the guards |
| `diskview history` | size over time; `--spark`, `--csv`, `--json`, `verify` |
| `diskview config` | where the files are and what is set |
| `diskview policy validate` | check a policy file parses |

The guide to all of it, with worked examples, is
[docs/USAGE.md](docs/USAGE.md).

## In the browser

Run the binary and open <http://127.0.0.1:8093/>. Each box is a folder
or file, sized by what it uses on disk; double-click to open a folder,
right-click for more. Press `?` for every shortcut.

| key | does |
| --- | --- |
| `x` / space | mark or unmark what the pointer rests on |
| `m` | review what is marked, then trash or delete |
| `d` | disk usage, or apparent size |
| `a` | colour by the last write |
| `w` | widen the scan to the folder above, keeping what is measured |
| `/` | filter by name |
| `f` | the largest files below this folder |
| `v` | treemap, or icicle |
| `j` `k` / `←` `→` | select, open, go up |

The rest is upstream's tool: the first scan of a whole disk takes under
a minute; the last scan is cached and shown at once on the next start,
with how much each folder grew or shrank; `--root` scans one folder,
`--port` chooses another port; `sudo` reads what your user can't, and
folders that stayed unreadable are marked.

## Benchmarks

### A real server

A live Ubuntu server — 8 cores, two 447 GB SSDs in RAID, a `/` of
**10.55 million entries and 379 GB**. Measured 30 November 2026 through
`--runonce`, with the page cache dropped for the cold runs and the
median of three for the warm ones.

| scanning `/` as root | cold | warm |
| --- | --- | --- |
| diskview | 46.4 s | 12.4 s |
| diskview `--incremental` | **2.3 s** | **1.9 s** |
| diskview `--runonce=cache` | — | 0.57 s |
| du `-sx` | 293 s | 38 s |
| diskus 0.9.0 | 58 s | 31 s |
| disktree-cli 1.5.0 | 187 s | 26 s |

The server was under load (10 to 25 on 8 cores) during the warm runs;
the day before, quiet, the same fresh scan took 8.3 s warm and 48.5 s
cold, against upstream diskview's 8.7 s and 48.5 s.

`--incremental` is the whole point of the snapshot: it reuses the
measured subtree of every folder whose identity and write time haven't
changed, so an unchanged disk reads about 1,200 entries instead of 10.5
million. On a 431,586-entry `/home` the same day: 2.5 s cold and 0.62 s
warm fresh, **0.08 s cold and 0.039 s warm incremental**.

Totals, not just speed: with a `du` bracketed between two scans of the
same disk, `du` landed inside the bracket both times — within
0.0001% on `/` and 0.000006% on `/home`.

### A generated fixture

Raced in Docker on a fixture of 1.33M entries and 18.5 GB shaped like a
developer's disk — 600 checkouts with `.git` and `node_modules`,
thousands of cache folders, photos, a 40-level-deep chain. Deterministic,
so reruns compare fairly. Measured 29 November 2026, before the cleanup
platform was added; the scanner's read path is the same code.

**Totals first, because fast and wrong is worthless.** `du`, `diskus`
and this fork agree on physical bytes with a **0.00% spread**
(18,547,146,752 each).

| tool | cold | warm (median of 3) |
| --- | --- | --- |
| diskview (this fork) | **0.39 s** | **0.26 s** |
| diskus | 0.47 s | 0.47 s |
| du `-sm` | 1.80 s | 1.82 s |
| disktree-cli `--no-cache` | 2.32 s | 2.28 s |
| diskview upstream v0.1.0 | 2.36 s | 0.35 s |

From the snapshot, `--runonce=cache` answers in 0.02 s.

A second, adversarial fixture — Unicode and newline-containing names,
permission walls, dangling and looping symlinks, FIFOs, sparse files,
hardlinks with a sealed second name, a 20,000-entry folder, a
250-level chain — is scanned correctly by every tool; this fork alone
also counts exactly the 20 unreadable folders.

Reproduce with `sh scripts/bench-docker.sh` and
`sh scripts/bench-chaos-docker.sh`. Upstream is timed through its
server, its only front end; this fork through `--runonce`, the same
engine without a server.

## Building

From source — the fork doesn't cut binaries yet:

```sh
git clone https://github.com/aonsyed/diskview
cd diskview
zig build release        # zig-out/bin/diskview — Zig 0.16
```

One binary and nothing to install: 351 KiB on aarch64 Linux, 383 KiB on
x86-64. `-Dtarget=x86_64-windows`, `-Dtarget=aarch64-macos` and the
like build for another system. For the original read-only tool with
prebuilt binaries and a Homebrew formula, see
[upstream's releases](https://github.com/calvinalkan/diskview/releases).

`make build`, `make release`, `make test` and `make size` wrap the
rest; `make size` is what to run before the binary's size limit moves.

## Safety

The scan is read-only and always was. What this fork adds is a removal
path, and its safety is the part that matters:

- Nothing is removed until a plan names it and you confirm — in the
  browser's review, at the terminal's `[y/N]`, or by passing `--yes`
  for a policy you wrote. On a non-terminal, nothing executes without
  `--yes`.
- Three layers: hardcoded refusals (the root, your home, system trees,
  mount points, and stores like `~/.ssh` and model weights) that no
  file can override; your policy, where deny always wins; and checks on
  the disk at the moment of removal — the same file, the owning app not
  running, the policy re-applied.
- Trash is the default. `--permanent` asks; unattended, it needs a
  deliberate line in the config file.
- A plan that would take more than a quarter of a large tree refuses.
- Two clean runs never interleave; a run killed mid-flight doesn't
  block the next.
- The browser's removal needs a per-launch token and answers only to
  host names a website can't claim, so neither DNS rebinding nor CSRF
  can reach it. `--read-only` turns removal off everywhere.

What this does not protect against is in
[docs/SECURITY.md](docs/SECURITY.md), as is the honest note that the
Windows port has never run on a Windows machine.

## Tests

```sh
make test    # docker: unit tests, then the removal flow end to end
```

The tests delete real files, so they only run inside a container whose
scratch folders are its own. The end-to-end suite drives a server over
HTTP — token refusals, a trash with its `.trashinfo` record, a
scanned-root refusal, a permanent deletion — and the command line:
`clean` taking exactly the caches a fixture holds while the model store
hidden among them survives, `rm` refusing without `--yes`, the history
log recording it all.

## The docs

- [Usage guide](docs/USAGE.md) — every command, with examples
- [Configuration and policy](docs/CONFIG.md) — both files, every key
- [On a server](docs/SERVER.md) — cron, systemd, monitoring, the reviewed plan
- [The safety model](docs/SECURITY.md) — the layers, and their limits
- [The Windows MFT fast path](docs/WINDOWS-MFT.md) — designed, not built

## License

MIT, as upstream's is.
