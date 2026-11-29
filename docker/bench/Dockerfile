# The benchmark image: the same Debian base the tests run on, plus the two
# competitors' toolchains. Zig builds diskview and its upstream; Rust builds
# disktree's own command-line scanner, which is disktree without the
# desktop, so the scan engines can meet on the same fixture.

FROM debian:bookworm-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates curl xz-utils python3 git bc gcc libc6-dev \
    && rm -rf /var/lib/apt/lists/*

# Zig, for both diskviews.
ARG ZIG_URL
RUN curl -fsSL "$ZIG_URL" -o /tmp/zig.tar.xz \
    && tar xf /tmp/zig.tar.xz -C /opt \
    && mv /opt/zig-* /opt/zig \
    && rm /tmp/zig.tar.xz

ENV PATH="/opt/zig:${PATH}"

# Rust, for disktree-cli. The toolchain version comes from the clone's own
# rust-toolchain.toml on first build.
ENV RUSTUP_HOME=/opt/rustup CARGO_HOME=/opt/cargo PATH="/opt/cargo/bin:${PATH}"
RUN curl -fsSL https://sh.rustup.rs -o /tmp/rustup.sh \
    && sh /tmp/rustup.sh -y --profile minimal --default-toolchain stable \
    && rm /tmp/rustup.sh \
    && cargo install diskus

WORKDIR /work
