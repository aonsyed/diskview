#!/bin/sh
# Runs scripts/size-report.sh inside the test image, building the image
# first when it isn't there. `make size` calls this.

set -eu

cd "$(dirname "$0")/.."

if ! docker image inspect diskview-test >/dev/null 2>&1; then
    case "$(uname -m)" in
        arm64 | aarch64) zig_arch="aarch64" ;;
        x86_64) zig_arch="x86_64" ;;
        *)
            echo "size-docker: no Zig tarball known for $(uname -m)" >&2
            exit 1
            ;;
    esac

    zig_version="0.16.0"
    zig_url="https://ziglang.org/download/${zig_version}/zig-${zig_arch}-linux-${zig_version}.tar.xz"

    echo "size-docker: building the image (Zig ${zig_version}, ${zig_arch})" >&2
    docker build -f docker/test/Dockerfile --build-arg "ZIG_URL=${zig_url}" -t diskview-test docker/test
fi

exec docker run --rm -t \
    -v "$(pwd)":/work \
    -w /work \
    diskview-test sh scripts/size-report.sh
