#!/bin/sh
# The scanner race, inside a container: diskview as it stands now, diskview
# as upstream shipped it, GNU du, and disktree's own command-line scanner
# — all over the same generated fixture, same warm cache, three runs each.
#
#     sh scripts/bench-docker.sh
#
# The fixture takes a few minutes to create the first time and lives in a
# named volume afterwards; everything else rebuilds from the mounted repo.

set -eu

cd "$(dirname "$0")/.."

case "$(uname -m)" in
    arm64 | aarch64) zig_arch="aarch64" ;;
    x86_64) zig_arch="x86_64" ;;
    *)
        echo "bench-docker: no Zig tarball known for $(uname -m)" >&2
        exit 1
        ;;
esac

zig_version="0.16.0"
zig_url="https://ziglang.org/download/${zig_version}/zig-${zig_arch}-linux-${zig_version}.tar.xz"

echo "bench-docker: building the image (Zig + Rust)" >&2
docker build -f docker/bench/Dockerfile --build-arg "ZIG_URL=${zig_url}" -t diskview-bench docker/bench

echo "bench-docker: fixture volume + builds + runs" >&2
exec docker run --rm -t \
    -v "$(pwd)":/work \
    -v diskview-bench-fixture:/fixture \
    -v diskview-bench-out:/out \
    -w /work \
    diskview-bench sh -c '
        set -eu

        # ── The fixture, once ──
        if [ ! -d /fixture/code ]; then
            echo "── generating fixture (a few minutes, once per volume) ──"
            python3 docker/bench/generate_fixture.py /fixture
            sync
        else
            echo "── fixture exists ──"
        fi

        # ── Ours, in release ──
        zig build release --prefix /out/ours --cache-dir /tmp/zig-cache --global-cache-dir /tmp/zig-global

        # ── Upstream, as shipped, in release ──
        if [ ! -x /out/upstream/diskview ]; then
            git clone --quiet --depth 1 https://github.com/calvinalkan/diskview /tmp/upstream
            cd /tmp/upstream
            zig build release --prefix /out/upstream --cache-dir /tmp/zig-cache --global-cache-dir /tmp/zig-global
            cd /work
        fi

        # ── disktree-cli, the scanner without the desktop ──
        if [ ! -x /out/disktree-cli ]; then
            git clone --quiet --depth 1 https://github.com/tobi/disktree /tmp/disktree
            cd /tmp/disktree
            cargo build --quiet --release -p disktree-cli
            mkdir -p /out
            cp target/release/disktree-cli /out/disktree-cli
            cd /work
        fi

        # ── The race ──
        python3 docker/bench/bench.py /fixture /out/ours/bin/diskview /out/upstream/bin/diskview /out/disktree-cli
    '
