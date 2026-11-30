# Configuration and policy

Two files teach diskview what to clean and how. Both are line-based,
both are hand-parsed (the binary carries no TOML/JSON parser — it is
half a megabyte and stays that way), and both are yours: nothing writes
them but you.

    ~/.config/diskview/config.conf    settings — how clean behaves
    ~/.config/diskview/policy.conf    policy   — what clean may touch

On Windows the folders move to `%APPDATA%\diskview` (config and policy)
and `%LOCALAPPDATA%\diskview` (history and locks); on Linux and macOS
the XDG variables (`XDG_CONFIG_HOME`, `XDG_STATE_HOME`, `XDG_CACHE_HOME`)
are honored when set. `diskview config` prints where everything landed
on your machine — run it first and you are never guessing.

## config.conf

    [clean]
    mode = trash          # or: permanent
    min-age = 7d          # days, like 7 or 30; 0 disables the age gate
    [history]
    enabled = true
    rotation-mb = 5       # the log rotates to history.jsonl.1 past this

`#` and `;` start comments. Unknown keys and sections are ignored —
forward compatibility, not a license to typo the important ones. A
malformed *value* fails the whole file: defaults apply and the reason
goes to stderr, because a typo should never half-apply. The one thing a
config file cannot do is widen the policy — see SECURITY.md.

## policy.conf — the grammar

One directive per line, `#` comments:

    # What an unattended clean may take: caches and build output.
    allow tag cache,build

    # Ad-hoc folders a human decided are fair game.
    allow path ~/scratch/tmp/**

    # Refusals. Deny wins over allow, always, everywhere.
    deny path ~/.cache/huggingface/**
    deny tag models

    # Only take things nobody has written for at least a week.
    min-age 7d

    # How to remove: trash (default) or permanent.
    mode trash

### Rules

- **`allow tag` / `deny tag`** match classification tags: `cache`,
  `build`, `logs`, `deps` are auto-cleanable; `models`, `code`, `docs`,
  `media`, `git`, `trash`, `other` are report-only — clean never takes
  them on its own. Tags come from the scan itself; see
  `diskview clean --json` on your own tree to see what got tagged what.
- **`allow path` / `deny path`** match the full path against a glob:
  `*` is any run of characters within one folder, `**` crosses folders,
  `?` is one character. A pattern matches the whole path, so
  `~/.cache/**` allows everything under the cache and nothing beside
  it. `dir/**` also matches `dir` itself.
- **`~` expands** to the home directory. Nothing else expands — policy
  files never read environment variables, so a hijacked `SOME_HOME`
  cannot point a rule at a protected path.
- **Deny wins.** A deny rule vetoes a path or tag no matter what the
  allow rules say, and the hard refusals in the removal guard sit above
  every file — see SECURITY.md.
- **With no policy file at all**, clean defaults to `allow tag
  cache,build`. That default can be narrowed by a policy file, never
  widened past what the guard refuses.

### One-off restrictions

The command line narrows a run without touching the file:

    diskview clean --tags cache,logs       # this run: only these tags
    diskview clean --min-age 30d           # this run: older than a month
    diskview clean --policy /path/policy.conf

`--min-age` on the command line wins over the config file's `min-age`.
A candidate whose newest write anywhere inside is younger than the gate
stays — one recent file keeps its whole folder — and a folder with no
date at all is not provably old, so it stays too.

## Checking a policy before you trust it

    $ diskview policy validate ~/.config/diskview/policy.conf
    /home/you/.config/diskview/policy.conf: OK — 2 allow tags, 1 allow paths, 2 deny tags, 0 deny paths, mode trash, min age 7d

Validation exit codes: 0 parses, 1 refuses (missing file or bad
grammar). A policy that fails to parse makes `clean` refuse to run
entirely — fail closed. A half-understood file never half-executes.

## Trying it without trusting it

    diskview clean --json                  # the plan as JSON, changes nothing
    diskview clean                         # the plan, asks [y/N] on a terminal
    diskview clean --yes                   # executes (refuses on non-tty without it)
    diskview clean --yes --dry-run         # plan only, however far the flags go

The `--json` plan names every candidate with its path, size, tag,
whether its owning app is running, and the rule that selected it — the
same document a cron run should parse. `rm` takes `--permanent` for
real deletion and `--trash` to say the default out loud.
