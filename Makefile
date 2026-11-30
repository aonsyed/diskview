# diskview's everyday commands. The zig toolchain is whatever `ZIG` names,
# so a machine with several versions pins one:
#
#     make build              a Debug build for working on diskview
#     make release            the stripped ReleaseSafe binary to ship
#     make test               everything, inside a Linux container (docker)
#     make size               where the release binary's bytes go (docker)
#     make clean              build outputs and caches
#
# `make test` is the only way the tests run. The removal tests delete real
# files, so they only run inside a container whose scratch folders are its
# own; see scripts/test-docker.sh and the bottom of removal.zig. On the
# host, `zig build test` runs with the tests skipping themselves.
#
# `make size` is what to run before raising the release size limit in
# build.zig, and the limit is set by the larger of the two Linux builds.

ZIG ?= zig

.PHONY: build release test size clean

build:
	$(ZIG) build

release:
	$(ZIG) build release

test:
	sh scripts/test-docker.sh

size:
	sh scripts/size-docker.sh

clean:
	rm -rf zig-out .zig-cache
