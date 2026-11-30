# The safety model

Everything in this fork that can remove data passes through three
layers, and each one fails closed. This is the map: what refuses what,
in which order, and what the layers cannot protect against.

```
┌──────────────────────────────────────────────────────┐
│ 1. Hard refusals — the guard and the never-touch list │
│    hardcoded; no file, flag or policy reaches them     │
│  ┌────────────────────────────────────────────────┐  │
│  │ 2. Policy — allow and deny rules                │  │
│  │    deny always wins; the admin floor wins more  │  │
│  │  ┌──────────────────────────────────────────┐  │  │
│  │  │ 3. Checks at the moment of removal        │  │  │
│  │  │    the disk, the process table, re-read   │  │  │
│  │  └──────────────────────────────────────────┘  │  │
│  └────────────────────────────────────────────────┘  │
└──────────────────────────────────────────────────────┘
```

`diskview explain PATH` prints each layer's verdict on one path, in
this order. It is the fastest way to see the model work.

## Layer 1 — hardcoded refusals

In `removal.zig` (the guard) and `classify.zig` (the never-touch list).
Checked first, checked again at the moment of removal, and unreachable
by any policy, config file or command-line flag:

- **The filesystem root** — `/` on Linux and macOS, a bare drive on
  Windows — and everything holding it.
- **Your home directory** and everything holding it. `diskview rm ~`
  refuses.
- **The scanned root**, in the browser's removal, so a scan can never
  erase itself.
- **System trees, in both directions**: deleting inside one *and*
  deleting a folder that holds one. `/bin`, `/sbin`, `/boot`, `/dev`,
  `/etc`, `/lib*`, `/proc`, `/run`, `/sys`, `/usr`, `/snap`, `/var/lib`,
  `/nix/store`, Homebrew's cellar, `/System`, `/Library`,
  `/private/etc`, `/Volumes` on Linux and macOS; `C:\Windows`,
  `Program Files`, `ProgramData` on Windows.
- **Anything a disk or bind mount is mounted inside.** A mount point
  goes to the trash; what the mount holds does not.
- **Dirty paths**: anything containing `..` or `.`, an empty component
  (repeated or trailing separators), a path that isn't absolute. Paths
  are canonicalized and re-identified on the disk before anything moves.
- **Stores nobody should clean, whatever their kind**: `~/.ssh`,
  `~/.gnupg`, keychains, `~/.ollama` and the other model-weight stores
  (`~/.cache/huggingface`, `~/.cache/lm-studio`), the browser databases
  that hold sessions (`Cookies`, `Login Data`, Service Worker storage),
  Telegram's `tdata`, and diskview's own config, policy and snapshot
  folders. A rule that says `allow path ~/.ssh/**` produces a refusal,
  not a deletion — that is the point.

The never-touch list is also consulted *below* a candidate: `clean`
never takes a folder whole when a protected store sits beneath it. It
opens the folder instead and passes the store over.

## Layer 2 — policy

The policy file can narrow layer 1 to nothing; it can never widen it.
Within the layer, precedence is: the admin floor, then deny, then
allow, then the built-in default. The grammar is in
[CONFIG.md](CONFIG.md); the choices that matter here:

- **Fail closed.** A policy that does not parse stops `clean` and `rm`
  outright. A settings file with a bad value falls back to defaults
  entirely, not half-applied. A missing policy file means the narrow
  default — the `cache` and `build` kinds — never everything; an empty
  one allows nothing.
- **No environment expansion.** Policy paths expand `~` and nothing
  else, so no hijacked variable can bend a rule toward a protected
  path.
- **Deny wins.** Over every allow rule, in every file.
- **The admin floor** (`/etc/diskview/policy.deny`) holds deny rules
  only and layers under every user's policy, for `clean`, `rm` and
  `explain` alike. What it denies, no user rule reaches. Any other
  directive in it refuses every removal command on the machine, so the
  floor can never become a backdoor.
- **Policy files are checked too.** One writable by group or others
  isn't this user's policy: it warns by default, and refuses under
  `[security] require-safe-policy-perms`. The floor gets the same
  check.
- **Only four kinds are ever candidates**: cache, build, logs, deps.
  `allow tag models` changes nothing.
- **Generically named build folders need proof.** `build`, `target`,
  `dist`, `_build` count as build output only beside a project
  manifest. A folder that merely shares the name stays.
- **The reviewed plan is a limit.** `--execute plan.json` runs only what
  `--plan-out` wrote, only while the policy file still hashes the same,
  and skips any plan path that no longer evaluates as a candidate. A
  plan never overrides a refusal.
- **Blast radius.** A plan that would take more than `[clean]
  max-fraction` (25%) of a tree of 1 GiB or more refuses. Trees under
  1 GiB are exempt; `--allow-fraction` is a per-run decision, not a
  file setting.
- **Permanent, unattended, needs proof.** `--permanent --yes` with no
  terminal takes `mode permanent` in the policy or the config, or
  `--force-permanent` on the line. A terminal still asks.
- **`rm` is deny-only.** Naming a path is its own allow — a human named
  it — but deny rules and the floor still stop it, the guard still
  stops it, and without `--yes` on a non-terminal it still refuses.

## Layer 3 — checks at the moment of removal

What was true when the scan ran is not what is true now. Per
candidate, as `clean` executes and as the browser's removal runs:

- **Re-stat and re-identify.** The path on the disk must still be the
  same file or folder the scan measured — device and inode on Unix,
  file id on Windows — or the candidate is skipped.
- **The owner probe.** For caches with a known owner (the Chromium
  browsers, Firefox, VS Code, Discord, Slack, Signal and others), the
  process table is walked and the owner's lock files are tested:
  Chromium's `SingletonLock` is read for the pid it carries, Firefox's
  `parent.lock` is tried. If the app is running, or the probe cannot
  complete, the candidate is skipped. *Unknown is never safe.*
- **The policy, again.** Deny rules are matched once more against the
  canonical path right before it moves.
- **The enumeration budget.** Permanent deletion counts before it
  deletes: a candidate whose entries can't all be listed within a
  million, or that holds an unreadable folder, is kept whole. Deleting
  what a walk happened to see before it stopped is how partial
  deletions happen.
- **The guard, again.** Every recursive removal re-checks each entry
  against layer 1 as it walks. Symlinks are unlinked, never followed;
  nothing is passed through a shell.

Trash is the default on every path: `~/.Trash` on macOS, the XDG trash
with a `.trashinfo` record on Linux, the Recycle Bin on Windows. Space
comes back when the trash is emptied.

## Shapes that are opened, not taken

A cache folder that holds other folders — `~/.cache` itself, a
browser's `Caches` — is a shelf of separate tools' caches. `clean`
judges each on the shelf by its own age and owner and leaves the shelf
where the tools expect it. The same opening happens for any candidate
with a protected store beneath it. The effect: one recent cache holds
back its neighbours not at all, and a model store inside `~/.cache` is
never swept up with the rest.

## Concurrency

Two clean runs cannot interleave: the first takes a lock file in the
state folder, carrying its pid. If a run dies mid-flight the lock
survives, and the next run takes it over — but only after reading the
pid and confirming that process is really gone. A lock file that cannot
be read as a pid counts as live, and the run refuses.

## The browser path

The page's removal flow adds two mechanisms of its own. Removal requests
need a per-launch token sent in a header, which a cross-site form cannot
set. And the server answers only Host names a website cannot claim — an
IP address, `localhost`, a name without dots, a `*.ts.net` name — so
DNS rebinding cannot read your directory names and CSRF cannot start a
scan or a removal. The page's marked list is a request; the server
re-checks every path against layers 1 and 3. `--read-only` removes the
endpoints entirely, and makes `clean` and `rm` refuse.

## The audit log is a chain

Every history line carries a hash of the line before it, and
`diskview history verify` names the first line that doesn't follow —
an edited or inserted line shows. Each cleanup's event line records the
mode, the count and the bytes freed.

## Incremental scans

An incremental full scan reuses a folder's measured subtree only when
the folder's device, inode and write time all match the last snapshot,
and only when the write time is at least two seconds older than the
snapshot: write times have one-second resolution, and a folder written
in the snapshot's own second compares equal while holding different
contents. Anything younger is read. Reuse affects what is *measured*;
every removal still re-stats its path on the disk before it moves.

## What this does not protect against

- **You are still root.** The guard refuses the paths it knows; a root
  user running `rm -rf` by hand has no guard. The layers protect
  against diskview doing harm, not against the shell.
- **Policy files are user-owned.** Anyone who can edit your
  `policy.conf` can widen what `clean` takes, within the hardcoded
  refusals. The permission check makes a careless `chmod` visible; it
  doesn't make the file yours alone.
- **Trash is not deletion, somewhere else.** A trashed file sits in
  the trash until it is emptied; the permanent mode is permanent.
- **The probes are good, not prophetic.** A process that starts *while*
  a clean runs may race a candidate its probe passed a moment earlier.
  Caches are the candidates precisely because the worst case there is
  a rebuild, not a loss.
- **The chain can't see truncation.** Cutting the tail off the history
  log leaves a shorter, intact chain.
- **The Windows port has never run on Windows.** It compiles for both
  Windows targets and its guards handle drive-letter paths, but no
  removal path has been exercised on a real Windows machine. Treat it
  as new.
- **The macOS paths are exercised only through the Docker suite's
  Linux build.** The platform layer compiles for macOS and its
  syscalls are the ones the reader already uses; the cleanup commands
  have not been run on a Mac.

## Testing the dangerous parts

The removal tests delete real files, so they only run inside a
throwaway container:

```sh
make test    # docker: unit tests, then the removal flow end to end
```

Nothing in the test suite deletes anything on the machine that runs
it. The end-to-end suite checks on the disk what survived: the caches
gone, the shelves and the model stores — including one hidden inside a
cache folder — still there.
