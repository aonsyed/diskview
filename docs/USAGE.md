# Using diskview

Everything the binary does, in the order you're likely to want it:
look, understand, free, and keep it running. Every example below is the
tool's real output on a small made-up home folder, with the sizes that
folder happened to have.

All paths in examples start at `~`. diskview writes three things of its
own — run `diskview config` to see where on your machine:

    ~/.cache/diskview/          snapshots of the last scan, one per root
    ~/.config/diskview/         config.conf and policy.conf, if you write them
    ~/.local/state/diskview/    history.jsonl and clean.lock

(On Windows: `%LOCALAPPDATA%\diskview` for snapshots, history and the
lock; `%APPDATA%\diskview` for the two files. The XDG variables are
honoured on Linux and macOS.)

---

## Look

### In the browser

```sh
diskview
```

Scans the default root — `/` on Linux, the data volume on macOS — and
serves the treemap at <http://127.0.0.1:8093/>. The first scan of a
whole disk takes under a minute; the next start shows the last scan at
once while it rescans.

```sh
diskview --root ~/projects        # one folder
diskview --port 9000              # another port
sudo diskview                     # include what your user can't read
diskview --read-only              # look, never delete
```

Click into folders, press `?` for every shortcut. The ones this fork
adds:

| key | does |
| --- | --- |
| `x` or space | mark what the pointer rests on |
| `m` | review the marks, then trash or delete |
| `d` | disk usage, or apparent size |
| `a` | colour by the last write |
| `w` | widen the scan to the folder above |
| `v` | treemap, or icicle |

To look at another machine, forward the port and run it there with
`--read-only`:

```sh
ssh -L 8093:127.0.0.1:8093 server
ssh server ./diskview --read-only
```

### Once, in the terminal

```sh
$ diskview --runonce --root ~
~: 348.0 KiB in 71 files (87 entries, 2 ms, 10 threads)

  104.0 KiB   29.9%  projects/  (22 files)
   76.0 KiB   21.8%  .cache/  (16 files)
   40.0 KiB   11.5%  scratch/  (8 files)
   40.0 KiB   11.5%  Documents/  (8 files)
   ...
```

The folders at the top, largest first, then the biggest files anywhere
below with their full paths. A fresh run writes a snapshot for the next
time and one line in the history log; nothing else.

`--runonce=json` prints one document instead — totals, the children,
the largest files, and a `tags` array with the byte totals by kind —
for `jq`:

```sh
$ diskview --runonce=json --root ~ | jq '.tags[] | select(.auto_cleanable)'
{"tag":"cache","bytes":73728,"apparent":59493,"files":17,"auto_cleanable":true}
{"tag":"build","bytes":4096,"apparent":4096,"files":0,"auto_cleanable":true}
...
```

Three shortcuts on the same flag:

| | |
| --- | --- |
| `--runonce=cache` | answer from the last scan's snapshot, in milliseconds |
| `--runonce=cache,json` | the same, as JSON |
| `--noui` | another name for `--runonce` |

`--incremental` makes a fresh scan cheap when little has changed: it
reuses the measured subtree of every folder whose identity and write
time match the last snapshot. An unchanged disk of ten million entries
reads about a thousand. On the server it was measured on, `/` went from
46 s cold to 2.3 s. It never reuses a folder written in the same second
as the snapshot, so nothing is reused on a stale guess.

```sh
diskview --incremental --runonce --root ~
```

### Skip what you never want counted

A folder you'll never act on — a container image store, a filesystem
snapshot tree — can be pruned from the scan. It still shows in the
treemap, marked "on the skip list, not scanned", but costs no reads.

```sh
diskview --skip '/var/lib/docker/**' --skip '/proc/**' --root /
```

`**` crosses folders, `*` stays inside one. The same list can live in
the config file as `[scan] skip`, one pattern per line.

### Report: where the space is, by kind

`report` scans once and totals the tree by what each folder *is*:

```sh
$ diskview report --root ~
disk usage by kind — ~
  scan: 2 ms, 348.0 KiB in 71 files

  76.0 KiB   21.8%  cache   auto-cleanable
  76.0 KiB   21.8%  docs    report only
  56.0 KiB   16.1%  other   report only
  44.0 KiB   12.6%  code    report only
  36.0 KiB   10.3%  deps    auto-cleanable
  36.0 KiB   10.3%  models  report only
  24.0 KiB    6.9%  build   auto-cleanable

  reclaimable (cache, build, logs, deps): 136.0 KiB
  see the plan: diskview clean --json
```

Every byte lands in exactly one row: the kind of its nearest tagged
folder, so a `Caches` folder inside a code checkout counts as cache.
`auto-cleanable` is what `clean` may take (if the policy and the age
gate say so); `report only` is what it never takes on its own. The ten
kinds:

| kind | auto-cleanable | examples |
| --- | --- | --- |
| `cache` | yes | `~/.cache/npm`, `~/Library/Caches/*`, anything with a `CACHEDIR.TAG` |
| `build` | yes | `target/`, `build/`, `dist/`, `.turbo`, `DerivedData` |
| `logs` | yes | `logs/`, `Crashpad`, `*.log` |
| `deps` | yes | `node_modules/`, `vendor/`, `.venv` |
| `trash` | no | `~/.Trash`, the Recycle Bin |
| `models` | no | `~/.ollama`, `~/.cache/huggingface` |
| `code` | no | `src/`, `projects/` |
| `docs` | no | `Documents`, `Downloads`, `Desktop` |
| `media` | no | `Pictures`, `Music`, `Movies` |
| `git` | no | `.git` |
| `other` | no | everything else |

`report --json` gives the same rows as a document, with `apparent` and
`files` per kind. It records a line in the history log like any scan.

### Explain: why a path is or isn't a candidate

`explain` answers the question you ask when a plan surprises you. It
scans nothing and changes nothing; it looks at the path, the policy
files and the process table:

```sh
$ diskview explain ~/.cache/npm ~/.ollama ~/projects/app/build
~/.cache/npm
  on disk:    folder (its contents aren't measured: explain doesn't scan)
  tag:        cache (named by ".cache"), auto-cleanable
  never-touch: no
  guard:      no objection
  policy:     allowed (tag cache is in the allow rules)
  owner:      no known app owns this path
  age gate:   7d for cache — not checked here; explain doesn't measure the folder's newest write
  verdict:    a candidate for clean — it goes when the age gate (if any) is met and the plan is confirmed

~/.ollama
  on disk:    folder (its contents aren't measured: explain doesn't scan)
  tag:        models (named by ".ollama")
  never-touch: YES — no policy reaches this store
  guard:      no objection
  policy:     DENIED (a deny rule matches)
  owner:      no known app owns this path
  verdict:    clean would leave it alone

~/projects/app/build
  on disk:    folder (its contents aren't measured: explain doesn't scan)
  tag:        build (named by "build"), auto-cleanable
  never-touch: no
  guard:      no objection
  policy:     allowed (tag build is in the allow rules)
  manifest:   a project manifest sits beside it
  owner:      no known app owns this path
  age gate:   7d for build — not checked here; explain doesn't measure the folder's newest write
  verdict:    a candidate for clean — it goes when the age gate (if any) is met and the plan is confirmed
```

Each line is one layer of the safety model, in the order `clean`
applies them; [SECURITY.md](SECURITY.md) says what each refuses.

### History: size over time

Every scan — the server's, `--runonce`, `report`, `clean` — appends one
line to `history.jsonl`, and every cleanup appends an event line. Each
line carries a hash of the line before it.

```sh
$ diskview history ~
  when (UTC)          size        delta      files  note
2026-11-30 14:36  384.0 KiB                        79
2026-11-30 14:36  408.0 KiB  24.0 KiB up            81

  removals:
  2026-11-30 14:36  trash of 1 path · 36.0 KiB freed (~)
```

| flag | |
| --- | --- |
| `--spark` | add a sparkline of size over time |
| `--last N` | the last N scans only |
| `--since 7d` | scans inside a window (`12h`, `30m` too) |
| `--csv` | one row per scan and per event, for a spreadsheet |
| `--json` | the raw lines, each a JSON object |
| `verify` | check the hash chain |

```sh
$ diskview history --spark --last 20 ~
  when (UTC)          size        delta      files  note
2026-11-30 14:36  384.0 KiB                        79
2026-11-30 14:36  408.0 KiB  24.0 KiB up            81

  removals:
  2026-11-30 14:36  trash of 1 path · 36.0 KiB freed (~)

  size over time:  ▁█

$ diskview history --csv ~
kind,ts,root,bytes,apparent,files,elapsed_ms
scan,1796049412,~,393216,315585,79,2
scan,1796049412,~,417792,317646,81,2
event,1796049412,~,36864,0,0,0

$ diskview history verify
diskview: ~/.local/state/diskview/history.jsonl: 3 lines, chain intact
```

`verify` exits 1 and names the first line that doesn't follow from the
one before it. It can see an edit or an insertion; it cannot see the
tail of the log being cut off.

The log rotates to `history.jsonl.1` past 5 MiB (`[history]
rotation-mb`).

---

## Free

Two commands remove things, and they share one safety model: `clean`,
which finds candidates itself under a policy, and `rm`, which takes
paths you name. Both trash by default, both ask before acting on a
terminal, and both refuse without `--yes` when standard input is not a
terminal — so a script can never remove by accident.

### clean, the first time

Start with the plan. Nothing is removed by any of these:

```sh
$ diskview clean --dry-run --root ~
clean ~
  scan: 3 ms

  mode: trash

  36.0 KiB  [cache] ~/.cache/npm

  1 candidate, 36.0 KiB reclaimable

  dry run — nothing was removed

$ diskview clean --json --root ~
{"root":"~","elapsed_ms":3,"candidates":[{"path":"~/.cache/npm","bytes":36864,"tag":"cache","owner_busy":false,"rule":"tag:cache"}]}
```

With no policy file, `clean` allows the `cache` and `build` kinds and
nothing else. The example home has more caches than that one — the
`.cache` folder also holds `pip`'s cache, two days old — and a build
folder; the plan names one path because this home has a policy file
with `min-age 7d`. Everything else was held back, for a reason you can
ask for:

```sh
diskview explain ~/.cache/pip      # "age gate: 7d for cache"
```

When the plan is what you want, run it. On a terminal, `clean` asks
`Proceed? [y/N]`; on a script, pass `--yes`:

```sh
$ diskview clean --yes --root ~
diskview: ~/.cache/npm trashed
diskview: trashed 1 path, 36.0 KiB freed
```

A path whose owning app is running is skipped and listed as such; a
path the guard refuses is reported, and `clean` exits 1 if anything
failed.

### What clean considers a candidate

A folder becomes a candidate when all of these hold:

1. **Its kind is auto-cleanable** — cache, build, logs or deps.
2. **The policy allows it** — an `allow` rule matches its path or kind,
   and no `deny` rule does. Deny always wins.
3. **It is old enough** — nothing inside it was written within the age
   gate. One recent file keeps its whole folder.
4. **It's provably what its name says.** A folder named `build`,
   `target`, `dist` or `_build` counts as build output only beside a
   project manifest (`Cargo.toml`, `package.json`, `go.mod`, `Makefile`,
   …). A folder carrying a `CACHEDIR.TAG` file counts as a cache
   whatever its name.
5. **Its owner isn't running** — for caches with a known owner (the
   Chromium browsers, Firefox, VS Code, Discord…), the process table is
   walked and its lock files tested. If the probe can't tell, the
   candidate is skipped: unknown is never safe.

And two shapes are opened rather than taken. A cache folder that holds
other folders — `~/.cache` itself, a browser's `Caches` — is a shelf of
separate tools' caches: each is judged on its own, and the shelf stays
where the tools expect it. Any candidate with a protected store beneath
it (`~/.cache/huggingface`, `~/.ssh`, diskview's own files) is opened
too, so the store is passed over while its neighbours go.

The age gate comes from, in order: `--min-age` on the command line;
`min-age` in the policy file; the kind's `[ages]` entry in the config
file; `[clean] min-age`. Days, written `7d` or `30d`.

### clean, in two phases

For anything permanent, or for a server: review the plan, then run
exactly that.

```sh
$ diskview clean --plan-out ~/plan.json --root ~
diskview: plan with 1 candidate written to ~/plan.json
diskview: review it, then run: diskview clean --execute ~/plan.json --yes

$ cat ~/plan.json
{"root":"~","ts":1796049006,"policy_hash":"7cbb009635ff29ae","mode":"trash","candidates":[{"bytes":36864,"tag":"cache","path":"~/.cache/npm"}]}

$ diskview clean --execute ~/plan.json --yes --root ~
diskview: plan ~/plan.json: 1 path, 1 still candidates, 0 dropped (changed, aged, or refused since)
diskview: ~/.cache/npm trashed
diskview: trashed 1 path, 36.0 KiB freed
```

The plan is a limit, never an override. `--execute` refuses if the
policy file changed since the plan was written (the plan carries its
hash) or if the root differs, and it drops any path that is no longer a
candidate — aged in, removed, newly denied. Nothing runs that wasn't in
the plan.

### clean's flags

| flag | |
| --- | --- |
| `--root DIR` | what to scan; default `~`, or `[scan] root` |
| `--policy FILE` | a policy file other than the default |
| `--tags cache,logs` | only these kinds, this run |
| `--min-age 30d` | the age gate for this run, over every other |
| `--dry-run` | the plan, and exit 0; asks nothing |
| `--json` | the plan as one JSON document; removes nothing |
| `--yes` | don't ask |
| `--permanent` | delete instead of trash |
| `--force-permanent` | `--permanent --yes` unattended, without the config line |
| `--allow-fraction N` | let this run take up to N% of a large tree |
| `--plan-out FILE` | write the plan for review, and stop |
| `--execute FILE` | run a reviewed plan |

Two refusals a plan can earn, both on purpose:

- **Blast radius.** A plan that would take more than 25% of a tree of
  1 GiB or more refuses: a policy that matched too much is not a
  cleanup. `[clean] max-fraction` sets the bar, `--allow-fraction`
  raises it for one run. Small trees are exempt.
- **Permanent, unattended.** `--permanent --yes` with no terminal takes
  a deliberate `[clean] mode = permanent` in the config file, or
  `--force-permanent`. A terminal still asks.

### rm: paths you name

```sh
$ diskview rm --yes ~/scratch ~/file.txt
2 paths, 2 B:
  ~/scratch  (folder)
  ~/file.txt  (2 B)
  mode: trash
diskview: ~/scratch trashed
diskview: ~/file.txt trashed
diskview: trashed 2 paths, 4.0 KiB freed

$ diskview rm ~/scratch                          # no terminal, no --yes
diskview: refusing to delete without --yes when standard input is not a terminal
1 path:
  ~/scratch  (folder)
  mode: trash

$ diskview rm --yes ~
diskview: refusing ~: it is, or holds, your home folder
diskview: nothing to delete
```

Naming a path is its own allow — `rm` doesn't need a policy to permit
it — but everything else still applies: the hardcoded refusals, the
`deny` rules, the admin floor, and the prompt. `--permanent` deletes
instead of trashing; `--trash` says the default out loud. `rm` doesn't
scan, so a folder is shown as a folder, not sized.

Trash is `~/.Trash` on macOS, the XDG trash with a `.trashinfo` record
on Linux, the Recycle Bin on Windows. Space comes back when the trash
is emptied.

---

## Configure

Two files, both optional. With neither, `diskview` scans `/`,
`clean` allows the `cache` and `build` kinds with no age gate, and
everything asks before it acts.

```sh
$ diskview config
home:        ~
cache:       ~/.cache/diskview  (snapshots)
config:      ~/.config/diskview  (config.conf, policy.conf)
state:       ~/.local/state/diskview  (history.jsonl, clean.lock)

[scan]
  root:        (command line, or the platform default)
  threads:     (platform default)
  skip:        (none — the scan reads everything on the mount)

[server]
  port:        8093

[clean]
  mode:        trash
  min-age:     0d
  max-fraction: 25% of the tree per run (0 disables)
  [ages]       (none — the general min-age applies to every tag)

[history]
  enabled:     true
  rotation:    5 MiB
policy:      ~/.config/diskview/policy.conf — 2 allow tags, 0 allow paths, 0 deny tags, 1 deny paths
```

A settings file, `~/.config/diskview/config.conf`, holds what the flags
do — one rule everywhere: **a flag beats the file, the file beats the
default.** A policy file, `~/.config/diskview/policy.conf`, holds what
`clean` may take. The example home's policy:

```conf
# What an unattended clean may take.
allow tag cache,build

# Model weights are expensive to fetch back.
deny path ~/.ollama/**

# Only take things nobody has written to for a week.
min-age 7d
```

`diskview config --check` names every settings key it would ignore, and
`diskview policy validate` says whether a policy file parses:

```sh
$ diskview config --check
diskview: ~/.config/diskview/config.conf — 1 unknown key(s), each is ignored:
  clean.rotaton-mb

$ diskview policy validate
~/.config/diskview/policy.conf: OK — 2 allow tags, 0 allow paths, 0 deny tags, 1 deny paths, mode trash, min age 7d
```

A policy that fails to parse stops `clean` and `rm` outright. Both
files, every key, the glob rules and the admin floor are in
[CONFIG.md](CONFIG.md).

---

## Keep it running

On a server, the same commands run from cron or a systemd timer:

```cron
17 4 * * * you /usr/local/bin/diskview clean --yes --json --root /home/you >> /var/log/diskview.log 2>&1
```

With `[scan] incremental = true` in the config, the nightly scan of an
unchanged disk takes seconds. A long-running `diskview` answers
`/metrics` for Prometheus, rescans on `SIGHUP`, and tells systemd when
it's ready. All of that, and the reviewed-plan workflow for a shared
machine, is in [SERVER.md](SERVER.md).

---

## Exit codes

| | |
| --- | --- |
| 0 | done — the scan, the report, the removal |
| 1 | refused or failed; the reason is on stderr — a refused path, an invalid policy, another `clean` already running, a broken history chain, unknown keys from `config --check` |
| 2 | a bad command line, or `clean`/`rm` without `--yes` when standard input is not a terminal |
| 128+n | stopped by signal n (130 for Ctrl-C) |

## Recipes

**The biggest thing under a folder, now.** `diskview --runonce --root DIR`

**How much could I get back?** `diskview report --root DIR`

**Why wasn't X cleaned?** `diskview explain X`

**Would this policy do what I think?** `diskview clean --dry-run --policy FILE --root DIR`

**Free space from caches only, nothing younger than a month.**
`diskview clean --yes --tags cache --min-age 30d --root ~`

**Never look inside the container store.** `--skip '/var/lib/docker/**'`, or `[scan] skip`.

**A week of growth.** `diskview history --since 7d --spark ~`

**Check a path is protected before trusting a cron with it.**
`diskview explain PATH` — look for `never-touch: YES` or `guard: REFUSED`.

**Something to paste in a ticket.** `diskview clean --plan-out plan.json`, then attach it.

**Back out of everything.** `diskview --read-only`: the page can look,
and `clean` and `rm` refuse while it's set.
