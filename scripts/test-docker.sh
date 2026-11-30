#!/bin/sh
# Runs the whole test suite inside a Linux container.
#
# The removal tests delete real files — guard refusals, trash moves, a
# permanent tree deletion — so they run here, in a container whose scratch
# folders are its own. The host mounts the repository read-write for the
# build outputs, but the tests are pointed at /tmp inside the container and
# never at anything the host keeps.
#
#     sh scripts/test-docker.sh          # the unit tests, then the e2e test
#
# Needs docker.

set -eu

cd "$(dirname "$0")/.."

case "$(uname -m)" in
    arm64 | aarch64) zig_arch="aarch64" ;;
    x86_64) zig_arch="x86_64" ;;
    *)
        echo "test-docker: no Zig tarball known for $(uname -m)" >&2
        exit 1
        ;;
esac

zig_version="0.16.0"
zig_url="https://ziglang.org/download/${zig_version}/zig-${zig_arch}-linux-${zig_version}.tar.xz"

echo "test-docker: building the image (Zig ${zig_version}, ${zig_arch})" >&2
docker build -f docker/test/Dockerfile --build-arg "ZIG_URL=${zig_url}" -t diskview-test docker/test

echo "test-docker: running the tests" >&2
exec docker run --rm -t \
    -v "$(pwd)":/work \
    -w /work \
    -e "DISKVIEW_TEST_ALLOW_DELETE=1" \
    -e "DISKVIEW_TEST_ROOT=/tmp/diskview-test-root" \
    diskview-test sh -c '
        set -eu
        rm -rf /tmp/diskview-test-root
        mkdir -p /tmp/diskview-test-root

        # The e2e test runs the binary, so the container builds its own
        # Linux binary rather than running whatever the host left in
        # zig-out, which would not exec here.
        zig build --prefix /tmp/diskview-bin --cache-dir /tmp/zig-cache --global-cache-dir /tmp/zig-global
        DISKVIEW_TEST_BIN=/tmp/diskview-bin/bin/diskview \
            zig build test --summary all --cache-dir /tmp/zig-cache --global-cache-dir /tmp/zig-global
        echo "── removal e2e over HTTP ──"
        DISKVIEW_TEST_BIN=/tmp/diskview-bin/bin/diskview sh scripts/test-removal-e2e.sh
        echo "all tests passed"
    '
