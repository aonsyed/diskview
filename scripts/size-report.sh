#!/bin/sh
# Where the release binary's bytes go. Run it when the size check fails
# or before raising its limit: the last time the limit moved three times
# without it, one stray `std.debug.print` accounted for 142 KiB.
#
#     make size          (inside the test image; see the Makefile)
#     sh scripts/size-report.sh
#
# Prints the release binary's size for this platform and for the other
# Linux one, then code bytes by namespace and the largest functions.
# Function sizes are approximate — instructions and literal pools are
# counted from the compiler's assembly, up to each section directive.

set -eu
cd "$(dirname "$0")/.."

zig=${ZIG:-zig}
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

other=x86_64-linux-gnu
[ "$(zig env | sed -n 's/.*"arch": *"\([a-z0-9]*\)".*/\1/p' | head -1)" = x86_64 ] && other=aarch64-linux-gnu

echo "== release binary =="
"$zig" build release --cache-dir "$scratch/cache" --global-cache-dir "$scratch/global" 2>&1 | grep "release binary"
"$zig" build release -Dtarget="$other" --prefix "$scratch/other" --cache-dir "$scratch/cache" --global-cache-dir "$scratch/global" 2>&1 | grep "release binary" | sed "s/^/on $other: /"

# The page, gzipped, as the build embeds it.
"$zig" build --cache-dir "$scratch/cache" --global-cache-dir "$scratch/global" >/dev/null 2>&1
page=$(find "$scratch/cache" -name index.html.gz | head -1)

"$zig" build-exe -OReleaseSafe -fstrip -fno-unwind-tables -target native-native -mcpu baseline \
    --dep index.html.gz -Mroot=main.zig "-Mindex.html.gz=$page" --name diskview \
    -femit-asm="$scratch/dv.s" --cache-dir "$scratch/cache" --global-cache-dir "$scratch/global" \
    >/dev/null 2>&1

grep '\.type.*@function' "$scratch/dv.s" | awk '{gsub(/[,:]/, " ", $0); print $2}' | sed 's/^\.L//' > "$scratch/fn.txt"
awk -f scripts/codesize.awk "$scratch/fn.txt" "$scratch/dv.s" > "$scratch/all.txt"
total=$(grep TOTAL "$scratch/all.txt" | cut -f1)

echo
echo "== code by namespace ($total bytes, approximate) =="
grep 'NS ' "$scratch/all.txt" | sort -rn | awk -v t="$total" '{printf "%8d  %5.1f%%  %s\n", $1, 100 * $1 / t, $3}'

echo
echo "== 25 largest functions =="
grep -v "NS \|TOTAL" "$scratch/all.txt" | sort -rn | head -25 | awk '{printf "%7d  %s\n", $1, $2}'
