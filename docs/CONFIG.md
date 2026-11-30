# Configuration and policy

Two files teach diskview what to do. Both are line-based, both are
hand-parsed (the binary carries no TOML or JSON parser), and both are
yours: nothing writes them but you.

    ~/.config/diskview/config.conf    settings — how every part behaves
    ~/.config/diskview/policy.conf    policy   — what clean may touch

Linux and macOS honor the XDG variables (`XDG_CONFIG_HOME`,
`XDG_STATE_HOME`, `XDG_CACHE_HOME`). On Windows the files live in
`%APPDATA%\diskview`, with history and locks in `%LOCALAPPDATA%\diskview`.
`diskview config` prints where everything landed on your machine plus
the effective settings; `diskview config --check` names every key the
parser would ignore, so a typo'd `rotaton-mb` stops being silent.

## Precedence

One rule, everywhere: **command line > config file > built-in default.**
A flag always wins over the file; the file always wins over the default.

## config.conf

    [scan]
    root = /var                     # what a bare `diskview` scans
    threads = 8                     # scanner threads; unset = all cores
    skip = /var/lib/docker/**       # folders shown but never read
    skip = /proc/**                 # repeatable
    max-depth = 64                  # deeper folders are shown as skipped
    incremental = true              # reuse unchanged subtrees on a full scan

    [server]
    port = 8093
    read-only = false
    allow-host = disk.example.com   # repeatable; see Remote access

    [clean]
    mode = trash                    # trash | permanent
    min-age = 7d                    # the general age gate
    max-fraction = 25               # refuse a plan taking more than this % of a tree ≥ 1 GiB; 0 disables

    [ages]                          # per-tag gates; min-age is the fallback
    cache = 30d
    logs = 14d
    deps = 90d

    [classify]                      # tag folder names by hand; repeatable
    cache = mycache, scratch
    build = out

    [history]
    enabled = true
    rotation-mb = 5

    [security]
    require-safe-policy-perms = false   # true: refuse a group/world-writable policy

`#` and `;` start comments. `skip`, `allow-host` and every `[classify]`
key are repeatable; every other key may appear once. Unknown keys are
ignored (and named by `config --check`). A malformed *value* fails the
whole file: defaults apply and the reason goes to stderr — a typo
should never half-apply.

### Ages

A candidate whose newest write anywhere inside is younger than its gate
stays — one recent file keeps its whole folder. `--min-age 30d` on the
command line overrides every gate for one run. `[ages]` keys are the
tag names: `cache build logs deps trash models code docs media git`.

### What "incremental" means

A full scan of a folder whose device, inode and write time match the
last scan's snapshot copies the measured subtree instead of reading
it. On an unchanged tree that is one entry per folder. Write times
have one-second resolution, so a folder written in the same second as
the snapshot was taken is always read; nothing is reused on a stale
guess.

## policy.conf — the grammar

One directive per line:

    # What an unattended clean may take.
    allow tag cache,build

    # Folders a human decided are fair game.
    allow path ~/scratch/tmp/**

    # Refusals. Deny wins over allow, always, everywhere.
    deny path ~/.cache/huggingface/**
    deny tag models

    # Only take things nobody has written for at least a week.
    min-age 7d

    # How to remove: trash (default) or permanent.
    mode trash

### Rules

- **`allow tag` / `deny tag`** match classification tags. `cache`,
  `build`, `logs` and `deps` are auto-cleanable; `models`, `code`,
  `docs`, `media`, `git`, `trash` and `other` are report-only — clean
  never takes them on its own. `diskview report` shows what got tagged
  what on your tree.
- **`allow path` / `deny path`** match the whole path against a glob:
  `*` stays within one folder, `**` crosses folders, `?` is one
  character. `dir/**` also matches `dir` itself.
- **`~` expands** to the home directory. Nothing else does — policy
  files never read environment variables, so no hijacked `SOME_HOME`
  can bend a rule toward a protected path.
- **Deny wins.** Always, over every allow rule.
- **No policy file** means the built-in default: `allow tag cache,build`.
  An *empty* file allows nothing.
- **`min-age`** in the policy and `[clean] min-age` do the same job;
  `[ages]` refines it per tag.

### The admin floor

`/etc/diskview/policy.deny` (`%PROGRAMDATA%\diskview\policy.deny` on
Windows) holds **deny rules only**. They layer under every user's
policy for `clean`, `rm` and `explain` alike: what the floor denies, no
user rule can reach. An `allow` in the floor refuses every removal
command on the machine — the floor can never become a backdoor. Only an
administrator can write it; `diskview config` reports when one is
present.

## Checking a policy before you trust it

    $ diskview policy validate ~/.config/diskview/policy.conf
    /home/you/.config/diskview/policy.conf: OK — 2 allow tags, 1 allow paths, 2 deny tags, 0 deny paths, mode trash, min age 7d

Exit 0 parses, 1 refuses. A policy that fails to parse makes `clean`
refuse to run entirely — fail closed.

    $ diskview explain ~/.cache/npm ~/.ollama ~/projects/app/build
    /home/you/.cache/npm
      on disk:    folder, 412.0 MiB
      tag:        cache (named by ".npm"), auto-cleanable
      never-touch: no
      guard:      no objection
      policy:     allowed (tag cache is in the allow rules)
      owner:      no known app owns this path
      verdict:    a candidate — diskview clean --yes would remove it

`explain` is how a policy author debugs: one path, no scan, every
layer's verdict, and what `clean --yes` would do.

## Trying it without trusting it

    diskview clean --json                  # the plan as JSON, changes nothing
    diskview clean                         # the plan, asks [y/N] on a terminal
    diskview clean --yes                   # executes (refuses on non-tty without it)
    diskview clean --yes --dry-run         # plan only, however far the flags go
    diskview clean --plan-out plan.json    # phase one: write the plan
    diskview clean --execute plan.json --yes   # phase two: run exactly that

`--execute` refuses if the policy file changed since the plan was
written (the plan carries its hash) or if the root differs, and skips
any plan path that is no longer a candidate. The plan is a limit, never
an override.

### The two refusals a plan can earn

- **Blast radius.** A plan that would take more than `[clean]
  max-fraction` (default 25%) of a tree of 1 GiB or more refuses. A
  policy that matched too much is not a cleanup. Trees under 1 GiB are
  exempt; `--allow-fraction N` raises the bar for one run.
- **Permanent, unattended.** `--permanent --yes` with no terminal
  takes a deliberate `[clean] mode = permanent` in the file, or this
  run's `--force-permanent`. A terminal still asks.

## rm

`diskview rm PATH...` is its own allow — a human named the path — but
the guard, the deny rules and the admin floor all still stop it, and
without `--yes` on a non-terminal it refuses. Trash by default;
`--permanent` for real deletion, `--trash` to say so out loud.

## Classifying your own folders

`[classify]` tags exact folder names with a tag of the ten above. A
folder carrying a `CACHEDIR.TAG` file is a cleanup candidate whatever
its name. And a generically named build folder — `build`, `target`,
`dist`, `_build` — counts as build output only beside a project
manifest (`Cargo.toml`, `package.json`, `go.mod`, `Makefile`, …); a
folder that merely shares the name stays.
