#!/usr/bin/env bash
# Runs the lock cross-test (run.sh) in a container that has Rust, Node, Go and mosquitto, so
# the host needs only podman or docker.
#
#   ./run-in-container.sh [path to the downstream Go module]
#
# The clone is mounted at /work; build output stays under its target/container directory.
# With that module, it is mounted read-only at /goclient and the Go module cache of the host
# (go env GOMODCACHE), if there is one, read-only too.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
ENGINE="${CONTAINER_ENGINE:-$(command -v podman || command -v docker)}"
IMAGE="${IMAGE:-zwave-bridge-cross-test}"
"$ENGINE" build -t "$IMAGE" -f "$ROOT/tools/cross-test/Containerfile" "$ROOT/tools/cross-test"
# label=disable: the mounts are read as they are, without relabelling the host's files.
ARGS=(--rm --network host --security-opt label=disable -v "$ROOT:/work" -e CARGO_TARGET_DIR=/work/target/container
	-e PORT_BASE="${PORT_BASE:-47030}" -e SKIP_CARGO_TESTS="${SKIP_CARGO_TESTS:-0}")
if [ -n "${1:-}" ]; then
	ARGS+=(-v "$(cd "$1" && pwd):/goclient:ro" -e GO_CLIENT_BACKEND=/goclient -e GOCACHE=/tmp/go-build)
	if command -v go >/dev/null && [ -d "$(go env GOMODCACHE)" ]; then
		ARGS+=(-v "$(go env GOMODCACHE):/go/pkg/mod:ro" -e GOMODCACHE=/go/pkg/mod -e GOPROXY=off)
	fi
fi
exec "$ENGINE" run "${ARGS[@]}" "$IMAGE" tools/cross-test/run.sh
