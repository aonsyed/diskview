#!/bin/sh
# The chaos race: the same five scanners over a fixture where nothing is
# normal - Unicode and metacharacter names, permission walls, dangling
# and looping symlinks, FIFOs, sparse files, hardlinks with sealed
# names, a twenty-thousand-entry folder, a 250-level chain. Everything
# runs as the unprivileged user `nobody`, under a timeout: a scanner
# that hangs, crashes, or follows what it should not loses here, where
# on the polite fixture it would only lose on the clock.
#
#     sh scripts/bench-chaos-docker.sh

set -eu

cd "$(dirname "$0")/.."

case "$(uname -m)" in
    arm64 | aarch64) zig_arch="aarch64" ;;
    x86_64) zig_arch="x86_64" ;;
    *)
        echo "bench-chaos-docker: no Zig tarball known for $(uname -m)" >&2
        exit 1
        ;;
esac

zig_version="0.16.0"
zig_url="https://ziglang.org/download/${zig_version}/zig-${zig_arch}-linux-${zig_version}.tar.xz"

echo "bench-chaos-docker: building the image" >&2
docker build -f docker/bench/Dockerfile --build-arg "ZIG_URL=${zig_url}" -t diskview-bench docker/bench

echo "bench-chaos-docker: chaos fixture + builds + runs" >&2
exec docker run --rm -t \
    -v "$(pwd)":/work \
    -v diskview-chaos-fixture:/fixture-chaos \
    -v diskview-bench-out:/out \
    -w /work \
    diskview-bench sh -c '
        set -eu

        if [ ! -f /fixture-chaos/.chaos-complete ]; then
            echo "── generating chaos fixture ──"
            python3 docker/bench/generate_chaos.py /fixture-chaos
            sync
        else
            echo "── chaos fixture exists ──"
        fi

        zig build release --prefix /out/ours --cache-dir /tmp/zig-cache --global-cache-dir /tmp/zig-global

        if [ ! -x /out/upstream/bin/diskview ]; then
            git clone --quiet --depth 1 https://github.com/calvinalkan/diskview /tmp/upstream
            cd /tmp/upstream
            zig build release --prefix /out/upstream --cache-dir /tmp/zig-cache --global-cache-dir /tmp/zig-global
            cd /work
        fi

        if [ ! -x /out/disktree-cli ]; then
            git clone --quiet --depth 1 https://github.com/tobi/disktree /tmp/disktree
            cd /tmp/disktree
            cargo build --quiet --release -p disktree-cli
            mkdir -p /out
            cp target/release/disktree-cli /out/disktree-cli
            cd /work
        fi

        python3 docker/bench/bench_chaos.py /fixture-chaos /out/ours/bin/diskview /out/upstream/bin/diskview /out/disktree-cli
    '
