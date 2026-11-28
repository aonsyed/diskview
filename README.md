# diskview

A treemap UI for `du`, about 10x faster.

diskview scans a disk on all cores and shows what is using the space in your
browser. It is one small (~167 KiB) static binary for Linux. It runs on
macOS too.

![diskview showing /home/calvin](docs/screenshot.png)

## Build and run it

You need [Zig](https://ziglang.org/) 0.16.

```sh
zig build release
zig-out/bin/diskview
```

Open <http://127.0.0.1:8093/>.

The first scan of a whole disk takes about ten seconds. diskview caches the
last scan in `~/.cache/diskview`. The next start shows that scan at once while
a new scan runs. Every folder then shows how much it grew or shrank.

diskview scans `/` by default. To scan one folder or use another port, run
`zig-out/bin/diskview --root ~/code --port 8094`. `--help` lists every flag.

diskview reads with the permissions of the user who starts it. Folders it
can't read have red stripes, and every folder above says how many it holds.
Run it with `sudo` to read everything.

## Run it on a server

The binary runs on any x86-64 Linux. Copy it to the server and run it
through SSH.

```sh
scp zig-out/bin/diskview root@your-server:
ssh -t -L 8093:127.0.0.1:8093 root@your-server ./diskview
```

Open <http://127.0.0.1:8093/> on your own machine. Ctrl-C stops diskview.

With Tailscale, run `tailscale serve --bg 8093` on the server and open
`https://<host>.<tailnet>.ts.net/`.

## Run it on a Mac

`zig build release` builds diskview on a Mac too. On Linux,
`zig build release -Dtarget=aarch64-macos` builds it for Apple silicon
Macs, and `-Dtarget=x86_64-macos` for Intel Macs.

On macOS, diskview differs in a few ways:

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

## Using it

Big boxes are big folders. Double-click a box to open the folder. Backspace or
the path at the top goes back up. Your browser's Back and Forward buttons work
too. The list on the right shows the folder's contents, largest first. Each
item shows its share of the folder and of the whole scan.

| Key        | What it does                                               |
| ---------- | ---------------------------------------------------------- |
| `C`        | Copy the selected path                                     |
| `Shift C`  | Copy the selected path, shell-quoted                       |
| `-`, `+`   | Show fewer or more levels, like **Detail** in the toolbar  |
| `V`        | Switch to the icicle view, with rows as in a flame graph   |
| `R`        | Rescan the selected folder, for example after a delete     |
| `F`        | List the largest files below the folder                    |
| `/`        | Filter by name                                             |
| `?`        | Show all shortcuts                                         |

Right-click opens a menu. Items too small to name merge into one "N smaller"
box. The list still shows each of them, up to 400 per folder.

## What it counts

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
