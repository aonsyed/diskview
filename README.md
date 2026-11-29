# diskview

A treemap UI for `du`, about 10x faster.

diskview scans a disk on all cores and shows what is using the space in your
browser. It is one small (~262 KiB) static binary for Linux and macOS — and
it can free the space it finds, with the same guard discipline as
[disktree](https://github.com/tobi/disktree), whose removal design this fork
follows.

![diskview showing /home/calvin](docs/screenshot.png)

## Removal

Find what is filling a disk, mark what should go, and remove it — with the
volume's free space in view the whole time.

- Press `x` (or Space) to mark or unmark what the pointer rests on, `m` to
  review the list, then **Move to trash** — or **Delete permanently**, which
  always asks first in the browser. Marking is a set in the page; nothing
  happens until the review's commit, and the server checks every path again
  on its side.
- The guard rules follow disktree's `removal.rs`: only paths under the
  scanned root can be removed; the scanned root, the filesystem root, your
  home folder and everything holding it, system trees (`/usr`, `/nix/store`,
  Homebrew, …), and anything a disk is mounted inside refuse. Symlinks are
  unlinked, never followed; nothing is passed through a shell; missing
  information refuses.
- Trash by default: macOS moves to `~/.Trash`, Linux to the XDG trash with a
  `.trashinfo` record. A trash on another volume refuses rather than copy.
- Removal requests need a per-launch token the page gets with the status and
  sends as a header, which a cross-site form cannot set — on top of the Host
  and origin checks the server already made.
- Start with `--read-only` to turn the removal endpoints off entirely.

Colour in the map means a *kind* of data — code, agent scratch, toolchains,
synced folders, git, media, documents, caches — and a diagonal hatch marks
space that can plausibly be had back, independent of colour. The strip under
the toolbar is the legend, and names the largest reclaimable folders in view.
The classification runs in the page, on the names the tree already carries;
its tables follow disktree's `classify.rs`.

## Tests

The removal tests delete real files, so they only run inside a container,
never on the host: `make test` builds a small image (Debian plus Zig), runs
the guard, trash and permanent-deletion unit tests with a scratch root, then
drives the whole removal flow over HTTP — token refusals, a trash with its
`.trashinfo` record, a scanned-root refusal, a permanent tree deletion — and
checks on the disk what survived. Needs docker.

## What the scanner does now

Every node in the tree carries its **apparent size** (what `ls -l` shows)
and its **newest write**, next to the disk usage `du` counts. The page
switches what size means with `D`, and colours by the last write with `A` —
this week, this month, this year, older — while area stays size. The scan
snapshot carries both, and a folder's age is its newest write anywhere
under it, kept as the scan runs rather than worked out afterwards.

A scan **widens with what it has**: widening from `~` to `/` (or any
ancestor — press `W`) grows a fresh tree for the wider folder and grafts
the measured tree into it read for nothing, so the second walk costs only
what the wider folder holds beyond it.

On Linux, when the kernel offers a ring, a scan thread reads a folder's
statuses with **io_uring** — one batched submission per slice of each
directory's entries instead of a statx per entry — and falls back to the
plain statx path whenever the ring isn't offered, with nothing lost.

## Platforms

Windows joins Linux and macOS: the scan walks with `GetFileInformationByHandleEx`,
which hands each entry's name, file id, allocation, shown size and last
write over in one call; trash is the Recycle Bin, through the shell, and
junctions stay out of the scan like any other mount. The Windows build
cross-compiles (`zig build -Dtarget=x86_64-windows`) and runs the same
browser page. Still ahead: the NTFS master-file-table fast path an
administrator's whole-drive scan can take, as WizTree does.

## Installation

On Linux, download the binary for your machine:

```sh
curl -fsSLo diskview https://github.com/calvinalkan/diskview/releases/latest/download/diskview-$(uname -m)-linux
chmod +x diskview
```

On macOS, or with Homebrew on Linux:

```sh
brew tap calvinalkan/diskview https://github.com/calvinalkan/diskview
brew install diskview
```

Each [release](https://github.com/calvinalkan/diskview/releases) also has
the Mac binaries, and `SHA256SUMS`. macOS runs a Mac binary downloaded
with `curl`, but not with a browser, as it isn't notarized.

To build diskview yourself, run `zig build release` with
[Zig](https://ziglang.org/) 0.16. It writes `zig-out/bin/diskview`, and
`-Dtarget=aarch64-macos` and the like build it for another system.

## Usage

Run `./diskview`, or `diskview` from Homebrew, and open
<http://127.0.0.1:8093/>. Double-click a box to open its folder,
right-click it for more, and press `?` for every shortcut.

The first scan of a whole disk takes about ten seconds. diskview caches the
last scan in `~/.cache/diskview`. The next start shows that scan at once while
a new scan runs. Every folder then shows how much it grew or shrank.

diskview scans `/` by default, and `/System/Volumes/Data` on macOS. To scan
one folder or use another port, run `diskview --root ~/code --port 8094`.
`--help` lists every flag.

diskview reads with the permissions of the user who starts it. Folders it
can't read have red stripes, and every folder above says how many it holds.
Run it with `sudo` to read everything.

### On a server

```sh
# Log in, with diskview's port forwarded to your machine.
ssh -L 8093:127.0.0.1:8093 root@your-server

# On the server: download the binary for its CPU, and start it.
curl -fsSLo diskview https://github.com/calvinalkan/diskview/releases/latest/download/diskview-$(uname -m)-linux
chmod +x diskview
./diskview
```

Then open <http://127.0.0.1:8093/> on your machine. Ctrl-C stops diskview.

If you already have the Linux binary for the server, for example because
the server can't reach GitHub, copy it there instead of downloading it:

```sh
# On your machine: copy the binary to the server.
scp diskview root@your-server:

# Log in as above, and start it.
ssh -L 8093:127.0.0.1:8093 root@your-server
./diskview
```

With Tailscale, run `tailscale serve --bg 8093` on the server and open
`https://<host>.<tailnet>.ts.net/`.

## How disk usage is calculated

Each file counts once, by the space it takes on disk.

- **Hard links.** A file with several names is split evenly across them. Some
  names are in folders you can't read or outside the scanned folder. Those
  names leave their share to a name diskview does see. For example, snapd
  keeps a second name of every snap that only root can read.
- **Mounts.** diskview stays on the mount you scan. It shows other disks and
  bind mounts inside that mount as mount points and does not scan them. Their
  files count once, where they really are. `du -x` stops only at other disks,
  so it counts bind-mounted folders again. The chroot jails for SFTP users on
  hosting servers are bind mounts. Telling bind mounts apart needs Linux 5.8
  or newer.
- **Shared blocks.** Reflink copies and btrfs or ZFS snapshots each count in
  full. `df` counts shared blocks once.

### Differences on macOS

- It scans `/System/Volumes/Data` by default. That volume holds everything
  but macOS itself. `/` is the read-only system volume, and folders such
  as `/Users` lead from it into the data volume.
- It starts at most 6 scanning threads. APFS lists folders under locks
  that the whole system shares, so more threads make a scan slower.
- `sudo` doesn't read the folders macOS protects, such as
  `~/Library/Mail`. Give your terminal Full Disk Access in System Settings,
  under Privacy & Security.
- It doesn't download files that are only in iCloud. Folders whose
  contents are only in iCloud show as unreadable.

## Safety

- diskview never changes or deletes files. The only file it writes is its last
  scan in `~/.cache/diskview`, and only you can read that file.
- It listens on 127.0.0.1 only.
- It answers only Host names that other websites can't have. Those are an IP
  address, `localhost`, a name without dots, and a `*.ts.net` name. A website
  open in your browser therefore can't read your folder names through DNS
  rebinding.
- A rescan must come from the diskview page itself, so other websites can't
  start scans through CSRF.
- Behind your own proxy, pass the proxy's name with
  `--allow-host disk.example.com`.
