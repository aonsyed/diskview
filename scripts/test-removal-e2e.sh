#!/bin/sh
# The removal flow, end to end, inside this container: start diskview on a
# scratch root, refuse a tokenless request, trash a folder, refuse the
# scanned root, delete another folder permanently, and check on the disk
# what survived. Everything here happens inside the container; there is
# nothing on any host for this to touch.

set -eu

root="/tmp/diskview-e2e"
port="18093"
bin="${DISKVIEW_TEST_BIN:-./zig-out/bin/diskview}"
base="http://127.0.0.1:${port}"

rm -rf "$root"
mkdir -p "$root/victim/deep" "$root/keeper" "$root/doomed"
echo data > "$root/victim/deep/file.bin"
echo data > "$root/victim/other.bin"
echo keep > "$root/keeper/keep.txt"
echo gone > "$root/doomed/x.txt"

# ── The Headless Modes ──
#
# `--runonce` and `--runonce=json` scan, answer on stdout, and exit
# without ever serving or removing. They run before the server-based
# checks, on the same fixture.

if ! "$bin" --runonce --root "$root" | grep -q "victim/"; then
    echo "e2e: --runonce did not name the victim folder" >&2
    exit 1
fi

# The image keeps no python, so the document's shape is checked with the
# greps its fixed layout makes exact.
runonce_json="$("$bin" --runonce=json --root "$root")"

if ! echo "$runonce_json" | grep -q '"bytes":[1-9]' ||    ! echo "$runonce_json" | grep -q '"name":"victim"'; then
    echo "e2e: --runonce=json did not produce a valid document" >&2
    exit 1
fi

# A shell in a container may have no HOME, and with no home there is no
# trash: the guard refuses rather than guess. The test gives the server a
# home of its own to trash into, before the server starts.
export HOME=/tmp/diskview-e2e-home
mkdir -p "$HOME"

"$bin" --root "$root" --port "$port" > /tmp/diskview-e2e.log 2>&1 &
server=$!
trap 'kill "$server" 2>/dev/null || true' EXIT

# ── Wait For The First Answer ──

tries=0
while : ; do
    if curl -fsS "${base}/api/tree" -o /tmp/e2e-status.json 2>/dev/null; then
        break
    fi

    tries=$((tries + 1))
    if [ "$tries" -gt 100 ]; then
        echo "e2e: the server did not start; log:" >&2
        cat /tmp/diskview-e2e.log >&2
        exit 1
    fi

    sleep 0.1
done

token=$(grep -o '"removal_token":"[0-9a-f]*"' /tmp/e2e-status.json | head -1 | cut -d'"' -f4)
if [ -z "$token" ]; then
    echo "e2e: no removal token in the status" >&2
    exit 1
fi

# ── The Config And History Subcommands ──
#
# The server's initial scan recorded a history line under the test HOME;
# `history --json` reads it back, `config` prints resolved paths, and
# `policy validate` accepts a good file and refuses a bad one.

expected_json="\"root\":\"$root\""
if ! "$bin" history --json "$root" | grep -qF -- "$expected_json"; then
    echo "e2e: history --json did not record the fixture root" >&2
    exit 1
fi

history_count=$("$bin" history --json "$root" | wc -l | tr -d ' ')
if [ "$history_count" -lt 1 ]; then
    echo "e2e: history is empty after a server scan" >&2
    exit 1
fi

if ! "$bin" config | grep -q "history.jsonl"; then
    echo "e2e: config does not mention the history file" >&2
    exit 1
fi

printf 'allow tag cache\ndeny path ~/.ollama/**\n' > "$HOME/policy-good.conf"
if ! "$bin" policy validate "$HOME/policy-good.conf" | grep -q "OK"; then
    echo "e2e: a valid policy failed validation" >&2
    exit 1
fi

printf 'allow nonsense\n' > "$HOME/policy-bad.conf"
if "$bin" policy validate "$HOME/policy-bad.conf" > /dev/null 2>&1; then
    echo "e2e: an invalid policy passed validation" >&2
    exit 1
fi

# ── rm: The CLI Delete Command ──
#
# trash by default, --permanent for real deletion, --yes to skip the
# prompt (mandatory when stdin is not a terminal), guards and policy
# denies applied before anything moves.

rm_target="$root/cli-rm"; mkdir -p "$rm_target"; echo bye > "$rm_target/data.txt"
rm_keep="$root/cli-keep"; mkdir -p "$rm_keep"; echo stay > "$rm_keep/keep.txt"

# Non-interactive without --yes must refuse.
if printf '' | "$bin" rm "$rm_target" > /dev/null 2>&1; then
    echo "e2e: rm without --yes on non-tty should refuse" >&2
    exit 1
fi

# Guards: the home directory is never rm-able.
if "$bin" rm --yes "$HOME" > /dev/null 2>&1; then
    echo "e2e: rm of the home folder should refuse" >&2
    exit 1
fi

# A deny rule wins even over rm --yes.
mkdir -p "$HOME/.config/diskview"
printf 'deny path %s/**\n' "$rm_keep" > "$HOME/.config/diskview/policy.conf"
if "$bin" rm --yes "$rm_keep" > /dev/null 2>&1; then
    echo "e2e: rm of a policy-denied path should refuse" >&2
    exit 1
fi
rm -f "$HOME/.config/diskview/policy.conf"

# The real thing: trash by default.
if ! "$bin" rm --yes "$rm_target" > /dev/null 2>&1; then
    echo "e2e: rm --yes failed" >&2
    exit 1
fi
if [ -e "$rm_target" ]; then
    echo "e2e: rm --yes left the target in place" >&2
    exit 1
fi

# And permanent deletion.
if ! "$bin" rm --yes --permanent "$rm_keep" > /dev/null 2>&1; then
    echo "e2e: rm --permanent failed" >&2
    exit 1
fi
if [ -e "$rm_keep" ]; then
    echo "e2e: rm --permanent left the target in place" >&2
    exit 1
fi

# ── clean: The Policy-Driven Cleanup ──

# clean without --yes on non-tty refuses.
if "$bin" clean --root /tmp/dv-clean-fixture > /dev/null 2>&1; then
    echo "e2e: clean without --yes on non-tty should refuse" >&2
    exit 1
fi

# clean --yes with default policy (cache/build tags): the fixture has a
# directory named Caches which gets the cache tag. The .ollama directory
# is a model store and never cleanable. src is code, not auto-cleanable.
dv_clean_fixture="/tmp/dv-clean-fixture"
rm -rf "$dv_clean_fixture"
mkdir -p "$dv_clean_fixture/Caches/Chrome" "$dv_clean_fixture/.ollama/models" "$dv_clean_fixture/src" "$dv_clean_fixture/keep"
echo cache > "$dv_clean_fixture/Caches/Chrome/data"
echo model > "$dv_clean_fixture/.ollama/models/llm"
echo code > "$dv_clean_fixture/src/main.rs"
echo keep > "$dv_clean_fixture/keep/important"

# Dry-run (default without --yes on tty would ask; use --json to check)
clean_json=$("$bin" clean --json --root "$dv_clean_fixture" 2>/dev/null | grep -c '"path"')
if [ "$clean_json" -lt 1 ]; then
    echo "e2e: clean --json should have at least one candidate" >&2
    exit 1
fi

# With --yes: Caches is cleaned, .ollama/src/keep are not.
if ! "$bin" clean --yes --root "$dv_clean_fixture" > /dev/null 2>&1; then
    echo "e2e: clean --yes failed" >&2
    exit 1
fi

if [ -e "$dv_clean_fixture/Caches" ]; then
    echo "e2e: clean should have removed Caches" >&2
    exit 1
fi

if [ ! -e "$dv_clean_fixture/.ollama/models/llm" ]; then
    echo "e2e: clean must not remove model stores" >&2
    exit 1
fi

if [ ! -e "$dv_clean_fixture/src/main.rs" ]; then
    echo "e2e: clean must not remove source code" >&2
    exit 1
fi

if [ ! -e "$dv_clean_fixture/keep/important" ]; then
    echo "e2e: clean must not remove non-tagged dirs" >&2
    exit 1
fi

# History has a clean event.
if ! "$bin" history --json "$dv_clean_fixture" | grep -q '"event":"clean"'; then
    echo "e2e: clean should have recorded an audit event" >&2
    exit 1
fi

rm -rf "$dv_clean_fixture"

# ── A Request Without The Token Refuses ──

code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "${base}/api/remove" \
    -H 'content-type: application/json' \
    -d '{"mode":"trash","paths":[]}')
if [ "$code" != "403" ]; then
    echo "e2e: a request without a token answered $code, not 403" >&2
    exit 1
fi

# ── A Wrong Token Refuses ──

code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "${base}/api/remove" \
    -H 'content-type: application/json' \
    -H 'x-diskview-token: 00000000000000000000000000000000' \
    -d '{"mode":"trash","paths":[]}')
if [ "$code" != "403" ]; then
    echo "e2e: a wrong token answered $code, not 403" >&2
    exit 1
fi

# ── Trash The Victim ──

curl -fsS -X POST "${base}/api/remove" \
    -H 'content-type: application/json' \
    -H "x-diskview-token: ${token}" \
    -d "{\"mode\":\"trash\",\"paths\":[\"${root}/victim\"]}" > /dev/null

# ── The Scanned Root And The Guarded Root Refuse ──

curl -fsS -X POST "${base}/api/remove" \
    -H 'content-type: application/json' \
    -H "x-diskview-token: ${token}" \
    -d "{\"mode\":\"permanent\",\"paths\":[\"${root}\"]}" > /dev/null

# ── Delete The Doomed Folder Permanently ──

curl -fsS -X POST "${base}/api/remove" \
    -H 'content-type: application/json' \
    -H "x-diskview-token: ${token}" \
    -d "{\"mode\":\"permanent\",\"paths\":[\"${root}/doomed\"]}" > /dev/null

# ── Wait For The Last Report, Then Check The Disk ──

tries=0
while : ; do
    curl -fsS "${base}/api/tree" -o /tmp/e2e-status.json
    entries=$(grep -o '"removal":{[^}]*"entries":\[.*' /tmp/e2e-status.json | head -1 || true)

    # Three batches were sent; the report shows the latest one. The last
    # batch has one entry (doomed); wait until a report with exactly that
    # shape appears.
    if echo "$entries" | grep -q "${root}/doomed"; then
        break
    fi

    tries=$((tries + 1))
    if [ "$tries" -gt 200 ]; then
        echo "e2e: no removal report for the doomed folder; statuses:" >&2
        cat /tmp/e2e-status.json >&2
        exit 1
    fi

    sleep 0.1
done

if grep -q '"path":"'"${root}"'","ok":true' /tmp/e2e-status.json; then
    echo "e2e: the scanned root was removed, and must not be" >&2
    exit 1
fi

if [ -e "$root/doomed" ]; then
    echo "e2e: the doomed folder survived a permanent deletion" >&2
    exit 1
fi

if [ ! -e "$root/keeper/keep.txt" ]; then
    echo "e2e: the keeper folder did not survive" >&2
    exit 1
fi

if [ -e "$root/victim" ]; then
    echo "e2e: the victim folder is still in place after trash" >&2
    exit 1
fi

trash_home="${HOME}"
found=0
for candidate in \
    "${trash_home}/.local/share/Trash/files/victim" \
    "${trash_home}/.local/share/Trash/files/victim (2)" \
    "${trash_home}/.local/share/Trash/files/victim (3)"
do
    if [ -e "$candidate" ]; then
        found=1
        break
    fi
done

if [ "$found" != "1" ]; then
    echo "e2e: the trashed folder is nowhere in the trash" >&2
    exit 1
fi

if [ ! -e "${trash_home}/.local/share/Trash/info/"$(basename "$candidate")".trashinfo" ]; then
    echo "e2e: the trashed folder has no .trashinfo record" >&2
    exit 1
fi

echo "e2e: trash, refusal and permanent deletion all behaved"
