# diskview on a server

A server is where the fork earns its keep: a scan on a schedule, a
policy that says what may go, a log that says what happened. Everything
here runs unattended, which is exactly why the safety layers exist —
read SECURITY.md before the first `--yes`.

## The pieces

- **`diskview --runonce[=json|cache,json]`** — scan, print, exit.
  `=json` for a document (with a per-tag `tags` breakdown),
  `=cache,json` to answer from the last scan's snapshot in
  milliseconds. Nothing is ever removed by these.
- **`diskview report [--json]`** — where the space is, by kind: per-tag
  byte totals, auto-cleanable and report-only side by side. The command
  a monitoring check asks.
- **`diskview explain PATH...`** — every layer's verdict on a path. How
  a policy author debugs.
- **`diskview clean --yes --json`** — the policy-driven cleanup, or
  the two-phase form below. Scans, classifies, matches the policy,
  probes running apps, removes what is left.
- **`diskview history [--spark|--csv|--json] [--since 7d]`** — every
  scan and cleanup appends a line; `history verify` checks the log's
  hash chain.
- **`diskview config [--check]`** — where the files are and what the
  effective settings are. First thing to run after installing.

## Make repeat scans nearly free

    [scan]
    incremental = true
    skip = /var/lib/docker/**

`incremental` reuses the measured subtree of any folder whose identity
and write time match the last snapshot: an unchanged tree reads one
entry per folder instead of all of them. `skip` prunes folders you
never want counted (shown as skipped, never read). Together they turn a
five-minute cron into a five-second one.

## The nightly cron

Cron's environment is bare: give it the absolute path, and remember the
policy is read from the *account that runs the cron*.

    # /etc/cron.d/diskview-clean   (example; adjust paths and schedule)
    17 4 * * *  you  /usr/local/bin/diskview clean --yes --json --root /home/you >> /var/log/diskview.log 2>&1

Or a systemd timer, which logs to the journal and catches up after a
reboot that missed a slot:

    # /etc/systemd/system/diskview-clean.service
    [Unit]
    Description=Policy-driven disk cleanup

    [Service]
    Type=oneshot
    User=you
    ExecStart=/usr/local/bin/diskview clean --yes --json --root /home/you

    # /etc/systemd/system/diskview-clean.timer
    [Unit]
    Description=Nightly disk cleanup

    [Timer]
    OnCalendar=*-*-* 04:17:00
    Persistent=true

    [Install]
    WantedBy=timers.target

`systemctl enable --now diskview-clean.timer`, and `journalctl -u
diskview-clean.service` reads like a cleanup diary.

## The reviewed plan (recommended for anything permanent)

Unattended and careful don't have to be opposites. Review on Monday,
execute nightly:

    diskview clean --plan-out /var/lib/diskview/plan.json --root /home/you
    # a human reads plan.json, or a script checks it against a change ticket
    diskview clean --execute /var/lib/diskview/plan.json --yes --root /home/you

Execution refuses if the policy file changed since the plan was
written, and skips any plan path that is no longer a candidate (aged
in, removed, newly denied). The plan is a limit, never an override.

## Policy is law — and law is narrow

Under `--yes`, whatever the policy allows happens, unattended. Write
policies narrow and let them earn trust:

    allow tag cache
    min-age 7d

Run a week with `--json` and no `--yes` and read the plans first. Then
add `[ages]`: logs at 14 days, caches at 30, dependency stores at 90.
Two refusals guard the rest: a plan taking more than `[clean]
max-fraction` of a large tree stops, and `--permanent --yes` needs a
deliberate `mode = permanent` in the file.

## The admin floor

On a shared server, the administrator writes
`/etc/diskview/policy.deny` with deny rules only. No user's policy,
no `rm --yes`, reaches what it names. An `allow` line in it refuses
every removal on the machine.

## Overlap

Two clean runs never interleave: a lock file in the state folder keeps
the second one out. A run killed mid-scan leaves its lock behind, and
the next run takes it over after confirming the pid inside is really
gone. A lock that can't be read as a pid is treated as live.

## Monitoring

- **`diskview report --json`** — per-tag totals for a check script.
- **`diskview history --csv --since 7d`** — a week of scans for a
  spreadsheet or a graph.
- **`GET /metrics`** — Prometheus text format from a running server:
  root bytes, files, unreadable folders, entries scanned.
- **`GET /api/history`** — the same lines `history` reads, as one
  document; the page draws a sparkline from it.

The long-lived server form takes a few daemon conventions: `SIGHUP`
asks for a rescan of the root now; a systemd unit of `Type=notify`
hears `READY=1` once the port is taken.

## Watching without touching

    ssh -L 8093:127.0.0.1:8093 your-server
    ./diskview --read-only --root /var

`--read-only` turns removal off everywhere: the page can look, never
delete, and `clean` and `rm` refuse while it is set. The treemap
answers from the snapshot cache after the first scan.
