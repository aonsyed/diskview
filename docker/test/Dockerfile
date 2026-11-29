# The image the test suite runs in: Debian plus a Zig toolchain, nothing
# else. `scripts/test-docker.sh` builds it and runs the tests inside, so the
# removal tests delete files in the container's own scratch folders and the
# host's disks are never touched.

FROM debian:bookworm-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl xz-utils \
    && rm -rf /var/lib/apt/lists/*

ARG ZIG_URL
RUN curl -fsSL "$ZIG_URL" -o /tmp/zig.tar.xz \
    && tar xf /tmp/zig.tar.xz -C /opt \
    && mv /opt/zig-* /opt/zig \
    && rm /tmp/zig.tar.xz

ENV PATH="/opt/zig:${PATH}"

WORKDIR /work
