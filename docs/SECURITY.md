# The safety model

Everything in this fork that can remove data passes through three
concentric layers, and each one fails closed. This document is the map
of them: what refuses what, in which order, and what the layers cannot
protect against.

    ┌─────────────────────────────────────────────┐
    │ 1. Hard refusals — the guard               │
    │    non-overridable, no file reaches them    │
    │  ┌───────────────────────────────────────┐  │
    │  │ 2. Policy — allow/deny rules          │  │
    │  │    deny wins; missing file = narrow   │  │
    │  │  ┌─────────────────────────────────┐  │  │
    │  │  │ 3. Runtime probes               │  │  │
    │  │  │  the disk, checked again now    │  │  │
    │  │  └─────────────────────────────────┘  │  │
    │  └───────────────────────────────────────┘  │
    └─────────────────────────────────────────────┘

## Layer 1 — the guard (removal.zig)

Checked first, checked again at the moment of removal, and unreachable
by any policy, config, or command-line flag:

- the filesystem root — `/` on POSIX, a bare drive (`C:`) on Windows —
  and everything holding it
- your home directory and everything holding it
- the scanned root (browser removal), so a scan can never erase itself
- system trees, in both directions (deleting inside one *or* deleting
  a folder that holds one): `/proc`, `/sys`, `/dev`, `/usr`, `/etc`,
  `/nix/store`, `/snap`, Homebrew's cellar on Linux and macOS;
  `C:\Windows`, `Program Files`, `ProgramData` on Windows
- any path a disk or bind mount is mounted inside — a mount point goes
  to the trash, what the mount holds does not
- dirty paths: anything containing `..` or `.`, or an empty component
  (repeated or trailing separators), in either separator shape; paths
  are canonicalized and re-identified on the disk before anything moves

Above the path guards sits the data layer in classify.zig
(`neverTouch`): stores that are *yours*, not the system's, but that no
cleanup may select even inside an allowed tag — `~/.ssh`,
`~/.gnupg`, `~/.ollama` and the other model stores, the browser's
`Cookies` and `Login Data` databases, Telegram's `tdata`, keychains,
and diskview's own config folder. A rule that says `allow path
~/.ssh/**` produces a refusal, not a deletion; that is the point.

## Layer 2 — policy (config.zig)

The policy file can narrow this to nothing; it can never widen it past
the guard. Precedence inside the layer: a deny rule beats an allow
rule beats a default. The file grammar lives in CONFIG.md; the design
choices that matter here:

- **Fail closed.** A policy that does not parse stops `clean` outright.
  A config file with a bad value falls back to defaults entirely, not
  half-applied. An unreadable policy file means *no policy* — which
  means the narrow default (cache and build tags), never everything.
- **No environment expansion.** Policy paths expand `~` and nothing
  else, so no hijacked variable can bend a rule toward a protected
  path.
- **`rm` is deny-only.** An explicit `diskview rm PATH` is its own
  allow — a human named the path — but deny rules still stop it, and
  the guard still stops it, and without `--yes` on a non-terminal it
  still refuses.
- **The admin floor.** `/etc/diskview/policy.deny` holds deny rules
  only and layers under every user's policy, for `clean`, `rm` and
  `explain` alike. What it denies, no user rule reaches. Any `allow`
  in it refuses every removal command, so the floor can never become a
  backdoor.
- **The policy file is checked too.** One writable by group or others
  isn't this user's policy: it warns by default, and refuses under
  `[security] require-safe-policy-perms`.
- **The reviewed plan is a limit.** `--execute plan.json` runs only
  what a `--plan-out` wrote, only while the policy file still hashes
  the same, and skips any plan path that no longer evaluates as a
  candidate. A plan never overrides a refusal.
- **Blast radius.** A plan that would take more than `[clean]
  max-fraction` of a tree of 1 GiB or more refuses — a policy that
  matched too much is not a cleanup. `--allow-fraction` is a per-run
  decision, not a file setting.
- **Permanent, unattended.** `--permanent --yes` with no terminal
  needs `[clean] mode = permanent` in the file or `--force-permanent`
  on the line. A terminal still asks.

## Layer 3 — runtime probes

What was true when the scan ran is not what is true now. At execution
time, per candidate:

- **re-stat and re-identify** — the path on the disk must still be the
  same file or folder the scan measured (device and inode on Unix,
  file id on Windows), or the candidate is skipped;
- **owner probe** — for caches with a known owner (browsers, editors,
  chat apps), the process table is walked and the app's lock files are
  probed — Chromium's `SingletonLock` is read for the pid it carries,
  Firefox's `parent.lock` is tested; if the app is running or the
  probe cannot complete, the candidate is skipped, because *unknown is
  never safe*;
- **policy re-check** — the deny rules are matched again against the
  canonical path right before it moves;
- **the enumeration budget** — permanent deletion counts before it
  deletes: a candidate whose entries can't all be listed within a
  million, or that holds an unreadable folder, is kept whole. Deleting
  what a walk happened to see before it stopped is how partial
  deletions happen;
- **the guard, again** — every recursive removal re-checks each entry
  against layer 1 as it walks, and symlinks are unlinked, never
  followed.

## Classification is checked, not assumed

A folder named `build`, `target`, `dist` or `_build` is build output
only beside a project manifest; one that merely shares the name stays.
A `CACHEDIR.TAG` file marks a cache whatever the folder is called — the
one way a name diskview doesn't know can still be cleaned, and the
marker is a deliberate act by the tool that writes it.

## The audit log is a chain

Every history line carries a hash of the line before it, and
`diskview history verify` names the first line that doesn't follow —
an edited or inserted line shows. Truncating the tail is the one edit
it cannot see.

## Incremental scans and correctness

An incremental full scan reuses a folder's measured subtree only when
the folder's device, inode and write time all match the last snapshot,
and only when the write time is at least two seconds older than the
snapshot: write times have one-second resolution, and a folder written
in the snapshot's own second compares equal while holding different
contents. Anything younger is read. Reuse affects what is *measured*;
every removal still re-stats its path on the disk before it moves.

## Concurrency

Two clean runs cannot interleave: the first takes a lock file in the
state folder, carrying its pid. If a run dies mid-flight the lock
survives, and the next run takes it over — but only after reading the
pid and confirming that process is really gone. A lock file that
cannot be read as a pid counts as live, and the run refuses.

## The browser path

The page's removal flow adds two mechanisms of its own: removal
requests need a per-launch token sent in a header (which a cross-site
form cannot set), and the server answers only Host names a website
cannot claim — an IP address, `localhost`, a name without dots, a
`*.ts.net` name — so DNS rebinding cannot read your directory names
and CSRF cannot start a scan. The page's marked list is a request;
the server re-checks every path against layers 1 and 3. `--read-only`
removes the endpoints entirely.

## What this does not protect against

Honesty, because a safety document that oversells is a hazard:

- **You are still root.** The guard refuses the paths it knows; a
  root user running `rm -rf` by hand has no guard. The layers protect
  against diskview doing harm, not against the shell.
- **Policy files are user-owned.** Anyone who can edit your
  `policy.conf` can widen what clean takes. That is why the hard
  refusals are hardcoded: the worst a tampered policy can do is reach
  data the guard and never-touch list do not protect, which is still a
  great deal less than the shell above it.
- **Trash is not deletion, somewhere else is.** A trashed file sits in
  the trash until it is emptied; the permanent mode is permanent.
- **The probes are good, not prophetic.** A process that starts *while*
  a clean runs may race a candidate that its probe passed a moment
  earlier. Caches are chosen for regenerability precisely because the
  worst case there is a rebuild, not a loss.
- **The Windows port is compile-verified, not field-tested.** The
  guards accept drive-letter paths and refuse the Windows system trees,
  and every platform file builds clean — but this fork has not yet run
  its removal paths on a real Windows machine. Treat the Windows
  removal story as new until it has been exercised there.

## Testing the dangerous parts

The removal and cleanup tests delete real files, so they only run
inside a throwaway container, gated behind environment variables the
host does not set:

    make test    # docker only; guard refusals, trash, permanent, e2e over HTTP

Nothing in the test suite deletes anything on the machine that runs it.
