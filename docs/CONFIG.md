# Configuration and policy

Two files, both optional, both line-based, both yours — nothing writes
them but you.

    ~/.config/diskview/config.conf    settings: how every part behaves
    ~/.config/diskview/policy.conf    policy:   what clean may touch

Where they live:

| | Linux, macOS | Windows |
| --- | --- | --- |
| settings, policy | `$XDG_CONFIG_HOME/diskview` (default `~/.config/diskview`) | `%APPDATA%\diskview` |
| snapshots | `$XDG_CACHE_HOME/diskview` (default `~/.cache/diskview`) | `%LOCALAPPDATA%\diskview` |
| history, lock | `$XDG_STATE_HOME/diskview` (default `~/.local/state/diskview`) | `%LOCALAPPDATA%\diskview` |
| admin floor | `/etc/diskview/policy.deny` | `%PROGRAMDATA%\diskview\policy.deny` |

`diskview config` prints where they landed on your machine and what is
in effect; `diskview config --check` names every settings key the parser
would ignore, so a typo'd `rotaton-mb` stops being silent.

## One rule

**A flag beats the file; the file beats the built-in default.** Every
scan and server flag has a config key with the same meaning.

## Both files' shape

`#` and `;` start comments. The settings file uses `[section]` headers
and `key = value`; the policy file uses one directive per line. In the
settings file, a malformed value fails the *whole* file — defaults
apply and the reason goes to stderr — because a typo should never
half-apply. A policy file that doesn't parse stops `clean` and `rm`
outright.

---

## config.conf, every key

```conf
[scan]
root = /var                     # what a bare `diskview`, report, clean scan
threads = 8                     # scanner threads; unset = one per logical CPU
skip = /var/lib/docker/**       # folders shown but never read
skip = /proc/**                 # repeatable
max-depth = 64                  # deeper folders are shown, not read; 0 = no limit
incremental = true              # reuse unchanged subtrees on a full scan

[server]
port = 8093
read-only = false               # removal off everywhere while true
allow-host = disk.example.com   # repeatable; see Remote access in --help

[clean]
mode = trash                    # trash | permanent
min-age = 7d                    # the general age gate, in days
max-fraction = 25               # refuse a plan taking more than this % of a tree ≥ 1 GiB; 0 disables

[ages]                          # per-kind age gates; a set one overrides min-age
cache = 30d
logs = 14d
deps = 90d

[classify]                      # tag folder names by hand; repeatable
cache = mycache, scratch
build = out

[history]
enabled = true
rotation-mb = 5                 # the log rotates to history.jsonl.1 past this

[security]
require-safe-policy-perms = false   # true: refuse a policy file others can write
```

### [scan]

| key | default | |
| --- | --- | --- |
| `root` | the platform's root | what `diskview`, `report` and `clean` scan when `--root` is absent |
| `threads` | one per logical CPU | scanner threads |
| `skip` | none | path globs for folders to prune; repeatable. Shown in the treemap as "on the skip list, not scanned" |
| `max-depth` | no limit | levels below the root to read; deeper folders are shown as skipped |
| `incremental` | off | a full scan reuses the measured subtree of any folder whose identity and write time match the last snapshot |
| `io-uring` | — | accepted and ignored; the ring reader was removed (see the README) |

`incremental` is what makes a nightly scan of an unchanged disk take
seconds. It never reuses a folder written in the same second as the
snapshot was taken — write times have one-second resolution — so nothing
is reused on a stale guess.

### [server]

| key | default | |
| --- | --- | --- |
| `port` | 8093 | listened on at 127.0.0.1 only |
| `read-only` | off | the page can look, never delete; `clean` and `rm` refuse |
| `allow-host` | none | extra host names to answer to; repeatable |

### [clean]

| key | default | |
| --- | --- | --- |
| `mode` | `trash` | `trash` or `permanent` |
| `min-age` | 0 | the general age gate for candidates, in days |
| `max-fraction` | 25 | the blast-radius bar, as a percent of the scanned tree; applies to trees of 1 GiB and up |

### [ages]

One key per kind — `cache`, `build`, `logs`, `deps`, `trash`, `models`,
`code`, `docs`, `media`, `git`, `other` — with an age in days. A gate
of 0 (or no entry) falls back to `[clean] min-age`.

**The age gate for a candidate, in order:** `--min-age` on the command
line; `min-age` in the policy file; the kind's `[ages]` entry; `[clean]
min-age`. A candidate whose *newest* write anywhere inside is younger
than its gate stays — one recent file keeps its whole folder — and a
folder with no date at all is not provably old, so it stays too.

### [classify]

Tags exact folder names by hand: the key is a kind, the value a
comma-separated list of names. A user tag wins over the built-in
tables. Unknown kinds fail the file.

Two conventions work without any configuration: a folder carrying a
`CACHEDIR.TAG` file is a cache whatever its name, and a folder named
`build`, `target`, `dist` or `_build` is build output only beside a
project manifest (`Cargo.toml`, `package.json`, `go.mod`, `Makefile`,
`CMakeLists.txt`, …). The full table of kinds is in
[USAGE.md](USAGE.md#report-where-the-space-is-by-kind).

### [history]

| key | default | |
| --- | --- | --- |
| `enabled` | true | append a line per scan and per cleanup |
| `rotation-mb` | 5 | soft limit; the log moves to `history.jsonl.1` past it |

### [security]

| key | default | |
| --- | --- | --- |
| `require-safe-policy-perms` | false | refuse to run when the policy file is writable by group or others; off, it warns |

---

## policy.conf

One directive per line:

```conf
# What an unattended clean may take.
allow tag cache,build

# Folders a human decided are fair game.
allow path ~/scratch/tmp/**

# Refusals. Deny wins over allow, always, everywhere.
deny path ~/.ollama/**
deny tag models

# Only take things nobody has written to for at least a week.
min-age 7d

# How to remove.
mode trash
```

| directive | |
| --- | --- |
| `allow tag A,B` | candidates of these kinds |
| `allow path GLOB` | candidates whose path matches |
| `deny tag A` | never these kinds |
| `deny path GLOB` | never these paths |
| `min-age Nd` | the age gate for every candidate |
| `mode trash\|permanent` | how `clean` removes |

### Rules

- **Kinds** are the ten from `report`. `cache`, `build`, `logs` and
  `deps` are the only ones `clean` can ever take; `allow tag models`
  changes nothing, because the other kinds are never candidates — and
  the stores that matter most, model weights among them, are on the
  hardcoded never-touch list besides.
- **Globs** match the whole path: `*` stays within one folder, `**`
  crosses folders, `?` is one character. `dir/**` also matches `dir`
  itself, and never `dir2`.
- **`~` expands** to the home directory. Nothing else does: policy
  files never read environment variables, so no hijacked `SOME_HOME`
  can bend a rule toward a protected path.
- **Deny wins.** Over every allow rule, in both files.
- **No policy file** means the built-in default, `allow tag cache,build`.
  An *empty* file allows nothing.
- **`mode permanent`** in a policy file counts as the deliberate line
  that unattended `--permanent --yes` requires.

`min-age` and `mode` may appear in the policy or in the config; the
policy's are the ones a reviewed plan carries.

### Checking a policy

```sh
$ diskview policy validate
~/.config/diskview/policy.conf: OK — 2 allow tags, 0 allow paths, 0 deny tags, 1 deny paths, mode trash, min age 7d
```

`policy validate FILE` checks any other file the same way. Exit 0
parses; exit 1 refuses — and while the real policy file doesn't parse,
so does every removal command on the machine.

---

## The admin floor

`/etc/diskview/policy.deny` is an administrator's file, readable by
everyone and writable only by root, holding **deny rules only**:

```conf
deny path /var/lib/docker/**
deny path /etc/**
deny tag models
```

It layers under every user's policy, for `clean`, `rm` and `explain`
alike: what the floor denies, no user rule can reach. Any `allow` line
in it — or any other directive — refuses every removal command on the
machine, so the floor can never become a backdoor. `diskview config`
reports when a floor is present and how many rules it holds.

Without the file, nothing changes: there is no floor unless an
administrator writes one.

## rm and the policy

`diskview rm PATH...` doesn't need an allow — naming a path is its own
— but `deny` rules and the floor still stop it, as do the hardcoded
refusals. `min-age` and `mode` in the policy apply to `clean` only;
`rm` takes `--permanent` or `--trash` on the line and `[clean] mode`
otherwise.
