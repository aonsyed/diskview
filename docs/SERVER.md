# diskview on a server

A server is where the fork earns its keep: a scan on a schedule, a
policy that says what may go, a log that says what happened, and a
monitoring stack that can see all three. Everything here runs
unattended, which is exactly why the safety layers exist — read
[SECURITY.md](SECURITY.md) before the first `--yes`.

## The short version

One binary, one cron line, one policy file:

```cron
# /etc/cron.d/diskview — a dry run by mail until the policy is trusted
17 4 * * *  you  /usr/local/bin/diskview clean --dry-run --root /home/you
```

Read a week of those mails. When the plan is the plan you want, drop
`--dry-run` for `--yes --json`, and add `--incremental` so the nightly
scan of an unchanged disk takes seconds.

## The pieces

| command | what a server asks of it |
| --- | --- |
| `diskview clean --yes --json` | the cleanup, unattended; the JSON is the plan as executed |
| `diskview clean --plan-out` / `--execute` | review first, then run exactly that |
| `diskview report --json` | per-kind byte totals, for a monitoring check |
| `diskview --incremental --runonce=json` | a cheap nightly measurement; feeds the history log |
| `diskview history --csv --since 7d` | a week of scans for a graph |
| `diskview history verify` | is the log intact |
| `diskview explain PATH` | why a path is or isn't a candidate |
| `diskview config` | where the files are and what's set |

## Make repeat scans nearly free

```conf
# ~/.config/diskview/config.conf
[scan]
incremental = true
skip = /var/lib/docker/**
```

`incremental` reuses the measured subtree of any folder whose identity
and write time match the last snapshot. On the server this was measured
on — `/` of 10.55 million entries — a fresh scan took 46 s cold and
12 s warm; incremental took **2.3 s cold and 1.9 s warm**, reading
about 1,200 entries. `skip` prunes folders you never want counted (a
container store is often most of a server's entries); they show as
skipped and cost no reads.

Give the snapshot somewhere to live. A cron job under a service account
writes it to that account's `~/.cache/diskview`; set `XDG_CACHE_HOME`
in the crontab if that isn't where you want it.

## The nightly job

Cron's environment is bare: give it the absolute path to the binary,
and remember the policy is read from the *account that runs the cron*.

```cron
# /etc/cron.d/diskview-clean   (example; adjust paths and schedule)
17 4 * * *  you  /usr/local/bin/diskview clean --yes --json --root /home/you >> /var/log/diskview.log 2>&1
```

Or a systemd timer, which logs to the journal and catches up after a
reboot that missed a slot:

```ini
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
```

`systemctl enable --now diskview-clean.timer`, and `journalctl -u
diskview-clean.service` reads like a cleanup diary. Exit code 1 in the
journal means something was refused or failed; the reason is on the
line before.

## The reviewed plan

For anything permanent, or on a machine more than one person has a
policy on: review on Monday, execute nightly.

```sh
diskview clean --plan-out /var/lib/diskview/plan.json --root /home/you
# a human reads plan.json — or a script checks it against a change ticket
diskview clean --execute /var/lib/diskview/plan.json --yes --root /home/you
```

The plan carries a hash of the policy file that produced it.
`--execute` refuses if the policy has changed since, and skips any plan
path that is no longer a candidate — aged in, removed, newly denied.
Nothing runs that wasn't reviewed, and the plan never overrides a
refusal.

## Policy is law — write it narrow

Under `--yes`, whatever the policy allows happens, unattended. That is
the point and the risk. A starting policy:

```conf
# ~/.config/diskview/policy.conf
allow tag cache
min-age 7d
```

Add kinds one at a time, a week of dry runs between. Per-kind ages go
in the config (`[ages] logs = 14d`, `deps = 90d`); see
[CONFIG.md](CONFIG.md). Two refusals guard the rest: a plan taking more
than 25% of a large tree stops (raise it for one run with
`--allow-fraction`, never in a file), and `--permanent --yes` needs a
deliberate `mode permanent` in a file someone reviewed.

## The admin floor

On a shared server, the administrator writes
`/etc/diskview/policy.deny`, owned by root and not writable by anyone
else, with deny rules only:

```conf
deny path /var/lib/docker/**
deny path /etc/**
deny tag models
```

No user's policy, no `rm --yes`, reaches what it names — for every
account on the machine. An `allow` line in it refuses every removal
command on the machine, so the floor can never become a backdoor; a
floor writable by others warns, or refuses under `[security]
require-safe-policy-perms`.

## Overlap

Two clean runs never interleave: the first takes a lock file in the
state folder, carrying its pid. A run killed mid-scan leaves the lock
behind, and the next run takes it over after confirming the pid is
really gone. A lock that can't be read as a pid is treated as live, and
the run refuses.

## Monitoring

**A number for a check script:**

```sh
diskview report --json --root /var | jq '.tags[] | select(.tag == "cache") | .bytes'
```

**A week of growth:** `diskview history --csv --since 7d /var` (the
root is the first argument, not a flag).

**Prometheus.** A long-running server exposes `GET /metrics`:

```
# TYPE diskview_root_bytes gauge
diskview_root_bytes 45056
# TYPE diskview_root_apparent_bytes gauge
diskview_root_apparent_bytes 472
# TYPE diskview_root_files gauge
diskview_root_files 3
# TYPE diskview_unreadable_folders gauge
diskview_unreadable_folders 0
# TYPE diskview_entries_scanned gauge
diskview_entries_scanned 10
# TYPE diskview_scan_live gauge
diskview_scan_live 0
```

(a three-file folder; a server's numbers are larger)

**The page's data, for anything else.** `GET /api/history[?path=P&last=N]`
answers one root's scans and clean events as a document; `GET /api/tree`
is the treemap; `POST /api/rescan` asks for a folder; `POST
/api/remove` is the page's removal route, which needs the per-launch
token and is off under `--read-only`.

**Daemon conventions.** `SIGHUP` asks a running server for a rescan of
the root. A systemd unit of `Type=notify` hears `READY=1` once the port
is taken:

```ini
# /etc/systemd/system/diskview.service — the read-only dashboard form
[Unit]
Description=diskview treemap

[Service]
Type=notify
User=you
ExecStart=/usr/local/bin/diskview --read-only --root /var
Restart=on-failure

[Install]
WantedBy=multi-user.target
```

The port is 127.0.0.1 only. To look at it from your machine, forward it:

```sh
ssh -L 8093:127.0.0.1:8093 server     # then open http://127.0.0.1:8093/
```

With Tailscale, `tailscale serve --bg 8093` on the host works too.

## The history log as evidence

Every scan and every cleanup appends a line to `history.jsonl`, each
carrying a hash of the line before it. `diskview history verify` names
the first line that doesn't follow. The log is the before-and-after
record of every cleanup the cron ran; it rotates to
`history.jsonl.1` past 5 MiB, so logrotate doesn't need to know about
it, but a `logrotate` rule for the cron's stdout file is still worth
having.
