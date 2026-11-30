# diskview on a server

A server is where the fork stops being a pretty picture and starts
earning its keep: a scan on a schedule, a policy that says what may go,
a log that says what happened. Everything here runs unattended, which
is exactly why the safety layers exist — read SECURITY.md before the
first `--yes`.

## The pieces

- **`diskview --runonce`** — scan, print a ranked summary, exit.
  `--runonce=json` for a JSON document, `--runonce=cache` to answer
  from the last scan's snapshot in milliseconds. Nothing is ever
  removed by these.
- **`diskview clean --yes --json`** — the policy-driven cleanup. Scans,
  classifies, matches the policy, probes running apps, and removes
  what is left. `--json` prints the plan-as-executed: every candidate,
  what rule chose it, what happened.
- **`diskview history`** — every scan and every cleanup appends a line
  to one JSONL file; `diskview history --spark` charts size over time
  right in the terminal. The before/after record is automatic.
- **`diskview config`** — print where the files landed on this machine.
  First thing to run after installing.

## The nightly cron

Cron's environment is bare — give cron the absolute path to the binary,
and remember the policy is read from the *account that runs the cron*:

    # /etc/cron.d/diskview-clean   (example, adjust paths and schedule)
    17 4 * * *  you  /usr/local/bin/diskview clean --yes --json --root /home/you >> /var/log/diskview.log 2>&1

Or a systemd timer, which logs to the journal and survives reboots that
land on the missed slot:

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

Then `systemctl enable --now diskview-clean.timer`, and
`journalctl -u diskview-clean.service` reads like a cleanup diary.

## Overlap

Two clean runs never interleave: a lock file in the state folder keeps
the second one out. A run that was killed mid-scan leaves its lock
behind, and the next run takes it over after checking the pid inside is
really gone — one bad night does not block every night after. A lock
whose contents cannot be read as a pid is treated as live: refuse, not
guess.

## Policy is law — and law is narrow

Under `--yes`, whatever the policy allows happens, unattended. That is
the point and the risk. Write policies narrow and let them earn trust:

    # a starting policy: caches only, nothing else, nothing risky
    allow tag cache
    min-age 7d

Run a week with `--json` and no `--yes` (the plan-only dry run) and
read the plans before you let it execute. The tag list in CONFIG.md
says which tags are auto-cleanable and which clean refuses to take on
its own, policy or no policy.

## Reading the results

    diskview history                     # table: size, change, files per scan
    diskview history --spark             # bytes over time as a sparkline
    diskview history --json | tail -20   # the raw lines, for scripts

Each cleanup also appends an `event` line — mode, count, bytes freed —
so the freed bytes show up in the same timeline as the growth. The log
rotates at 5 MB (configurable) to `history.jsonl.1`; logrotate does not
need to know about it.

## Watching without touching

For a dashboard that only ever reads, cron `--runonce=json` into
whatever renders it, or forward the port and look at the treemap:

    ssh -L 8093:127.0.0.1:8093 your-server
    ./diskview --read-only --root /var

`--read-only` turns the removal endpoints off entirely: the page can
look, never delete. The treemap answers from the snapshot cache after
the first scan, so a long-lived server shows its disk at once.
