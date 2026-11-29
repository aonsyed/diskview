#!/bin/sh
# The scanner race, inside a container: diskview as it stands now, diskview
# as upstream shipped it, GNU du, disktree's own command-line scanner, and
# diskus — over the same generated fixture, with totals cross-checked, a
# cold round after the page cache is dropped, warm medians, and a
# scanner-cache round.
#
#     sh scripts/bench-docker.sh
#
# The fixture takes a few minutes to create the first time and lives in a
# named volume afterwards. The diskviews are expected as host-built
# aarch64-linux binaries under docker/bench/prebuilt/ — compiling inside
# the container reads the source through virtiofs, which has been seen to
# hang the Zig compiler when the host touched the files seconds earlier.
# Without prebuilts the container builds as before. The container runs
# privileged: dropping the page cache needs /proc/sys/vm/drop_caches, and
# the same flag unblocks io_uring for the fork's fast path.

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

echo "bench-docker: building the image (Zig + Rust + diskus)" >&2
docker build -f docker/bench/Dockerfile --build-arg "ZIG_URL=${zig_url}" -t diskview-bench docker/bench

echo "bench-docker: fixture volume + builds + runs" >&2
exec docker run --rm -t --privileged \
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

        # ── Binaries ──
        # Prefer the host cross-compiled diskviews; fall back to building
        # in the container when they are missing.
        OURS_BIN=/work/docker/bench/prebuilt/ours/bin/diskview
        UPSTREAM_BIN=/work/docker/bench/prebuilt/upstream/bin/diskview

        if [ ! -x "$OURS_BIN" ]; then
            zig build release --prefix /out/ours --cache-dir /tmp/zig-cache --global-cache-dir /tmp/zig-global
            OURS_BIN=/out/ours/bin/diskview
        fi

        if [ ! -x "$UPSTREAM_BIN" ]; then
            git clone --quiet --depth 1 https://github.com/calvinalkan/diskview /tmp/upstream
            cd /tmp/upstream
            zig build release --prefix /out/upstream --cache-dir /tmp/zig-cache --global-cache-dir /tmp/zig-global
            cd /work
            UPSTREAM_BIN=/out/upstream/bin/diskview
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
        python3 docker/bench/bench.py /fixture "$OURS_BIN" "$UPSTREAM_BIN" /out/disktree-cli
    '
