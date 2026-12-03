#!/usr/bin/env bash
# The whole lock cross-test, in one command:
#
#   1. the workspace's tests (golden vectors from zwave-js, the simulated lock, the bridge over
#      a real MQTT broker), and that the vector file is what zwave-js generates today;
#   2. the lock scenarios in all four pairings of controller side and device side:
#        zwave-js driver  x zwave-js mock lock     zwave-js driver  x Rust simulator
#        zwave-bridge     x Rust simulator         zwave-bridge     x zwave-js mock lock
#   3. with GO_CLIENT_BACKEND set (the Go module folder of a downstream client that has lock
#      drivers): the Go lock
#      drivers' conformance suite, each driver against both device sides.
#
# Needs cargo, node 22, mosquitto (MOSQUITTO or PATH) and, for step 3, go. Run it in the
# container with ./run-in-container.sh, which brings all of them.
#
#   PORT_BASE (default 47030) + 1..9 are the 127.0.0.1 ports used.
#   SKIP_CARGO_TESTS=1 skips step 1's cargo test.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
JS="$ROOT/tools/zwave-js"
BASE="${PORT_BASE:-47030}"
SERIAL=$((BASE + 1)); CONTROL=$((BASE + 2)); WS=$((BASE + 3)); MQTT=$((BASE + 5))
export MOSQUITTO="${MOSQUITTO:-mosquitto}"
TARGET="${CARGO_TARGET_DIR:-$ROOT/target}"
export ZWAVE_BRIDGE="$TARGET/release/zwave-bridge" ZWAVE_SIM="$TARGET/release/zwave-sim"
OUT="$JS/.cache/cross-test"; rm -rf "$OUT"; mkdir -p "$OUT"
RESULTS="$OUT/results.txt"; : >"$RESULTS"
FAILED=0
STACK_PID=""

note() { printf '\n== %s\n' "$*"; }
record() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >>"$RESULTS"; [ "$3" = PASS ] || FAILED=1; }
stop_stack() {
	[ -n "$STACK_PID" ] && kill -TERM "$STACK_PID" 2>/dev/null && wait "$STACK_PID" 2>/dev/null
	STACK_PID=""
	sleep 1
}
trap stop_stack EXIT
start_stack() { # logfile command...
	local log="$1"; shift
	"$@" >"$log" 2>&1 &
	STACK_PID=$!
	for _ in $(seq 1 120); do
		grep -q '^READY' "$log" && return 0
		kill -0 "$STACK_PID" 2>/dev/null || break
		sleep 0.5
	done
	echo "stack did not start:"; cat "$log"; return 1
}
# Runs a scenario script, records one line per scenario, prints the lock's node id on fd 3.
scenarios() { # pairing command...
	local pairing="$1"; shift
	local log="$OUT/$pairing.scenarios.txt"
	timeout 600 "$@" >"$log" 2>&1
	local code=$?
	cat "$log"
	while read -r verdict name rest; do
		case "$verdict" in PASS | FAIL) record "$pairing" "$name" "$verdict" ;; esac
	done <"$log"
	[ $code -eq 0 ] || record "$pairing" "(scenario run)" "FAIL"
	NODE="$(sed -n 's/^NODE //p' "$log" | tail -1)"
}
# Runs the downstream Go conformance suite for one driver against the running stack.
go_suite() { # pairing test env...
	[ -n "${GO_CLIENT_BACKEND:-}" ] || return 0
	local pairing="$1" test="$2"; shift 2
	local log="$OUT/$pairing.go.txt"
	(cd "$GO_CLIENT_BACKEND" && env "$@" LOCK_CONFORMANCE_NODE="$NODE" \
		go test -tags lockconformance -count=1 -v -run "^$test\$" ./internal/device/lock/conformance/) >"$log" 2>&1
	local code=$?
	grep -E '^\s*--- (PASS|FAIL|SKIP)|^(ok|FAIL|PASS)\b' "$log"
	while read -r _ verdict name _; do
		case "$name" in */*) record "$pairing" "${name#*/}" "${verdict%:}" ;; esac
	done < <(grep -E '^\s+--- (PASS|FAIL)' "$log")
	[ $code -eq 0 ] || { record "$pairing" "(go test)" "FAIL"; tail -40 "$log"; }
}

cd "$ROOT"
note "build"
cargo build --release -p zwave-bridge -p zwave-sim || exit 1
(cd "$JS" && npm ci --no-audit --no-fund >/dev/null) || exit 1

note "golden vectors are what zwave-js generates"
# Everything but the Node version the fixture was written with must be the same.
same_vectors() {
	node -e '
		const fs = require("node:fs");
		const [a, b] = process.argv.slice(1).map((f) => JSON.parse(fs.readFileSync(f, "utf8")));
		delete a.generator.node; delete b.generator.node;
		process.exit(JSON.stringify(a) === JSON.stringify(b) ? 0 : 1);
	' "$1" "$2"
}
if (cd "$JS" && node gen-vectors.mjs "$OUT/vectors.json" >/dev/null) &&
	same_vectors "$OUT/vectors.json" "$ROOT/crates/zwave-cc/tests/fixtures/zwave_js_vectors.json"; then
	record vectors "fixture matches zwave-js" PASS
else
	record vectors "fixture matches zwave-js" FAIL
fi

if [ "${SKIP_CARGO_TESTS:-0}" != 1 ]; then
	note "cargo test --workspace"
	if ZWAVE_BRIDGE_REQUIRE_MQTT=1 cargo test --workspace >"$OUT/cargo-test.txt" 2>&1; then
		record rust "cargo test --workspace ($(grep -c '\.\.\. ok$' "$OUT/cargo-test.txt") tests)" PASS
	else
		record rust "cargo test --workspace" FAIL
		grep -E 'FAILED|panicked' -A6 "$OUT/cargo-test.txt" | head -60
	fi
fi

note "zwave-js driver x zwave-js mock lock"
if start_stack "$OUT/js-mock.stack.txt" env MOCK_S2=1 MOCK_RF_NOTIFY=1 "$JS/run-mock-stack.sh" "$SERIAL" "$WS" "$CONTROL"; then
	sleep 5
	scenarios zwavejs_x_mock node "$JS/ws-scenarios.mjs" mock "$WS" "$CONTROL"
	go_suite go_zwavejs_x_mock TestLcfZwaveJs LOCK_CONFORMANCE_ZWAVEJS_URL="ws://127.0.0.1:$WS" \
		LOCK_CONFORMANCE_MOCK_CONTROL="http://127.0.0.1:$CONTROL"
else record zwavejs_x_mock "(stack)" FAIL; fi
stop_stack

note "zwave-js driver x Rust simulator"
if start_stack "$OUT/js-sim.stack.txt" "$JS/run-rust-sim-stack.sh" "$SERIAL" "$WS"; then
	scenarios zwavejs_x_sim node "$JS/ws-scenarios.mjs" sim "$WS" "$JS/.cache/sim-$SERIAL"
	go_suite go_zwavejs_x_sim TestLcfZwaveJs LOCK_CONFORMANCE_ZWAVEJS_URL="ws://127.0.0.1:$WS" \
		LOCK_CONFORMANCE_SIM_FIFO="$JS/.cache/sim-$SERIAL/in"
else record zwavejs_x_sim "(stack)" FAIL; fi
stop_stack

note "zwave-bridge x Rust simulator"
if start_stack "$OUT/bridge-sim.stack.txt" "$JS/run-bridge-stack.sh" sim "$SERIAL" "$MQTT"; then
	scenarios zwbridge_x_sim node "$JS/mqtt-scenarios.mjs" sim "$MQTT" "$JS/.cache/bridge-$SERIAL"
	go_suite go_zwbridge_x_sim TestLcfZwaveBridge LOCK_CONFORMANCE_ZWBRIDGE_BROKER="tcp://127.0.0.1:$MQTT" \
		LOCK_CONFORMANCE_SIM_FIFO="$JS/.cache/bridge-$SERIAL/in"
	if grep -qE '2468|135790' "$JS/.cache/bridge-$SERIAL/bridge.log"; then
		record zwbridge_x_sim "no code in the bridge's debug log" FAIL
	else
		record zwbridge_x_sim "no code in the bridge's debug log" PASS
	fi
else record zwbridge_x_sim "(stack)" FAIL; fi
stop_stack

note "zwave-bridge x zwave-js mock lock"
if start_stack "$OUT/bridge-mock.stack.txt" env MOCK_RF_NOTIFY=1 "$JS/run-bridge-stack.sh" mock "$SERIAL" "$MQTT" "$CONTROL"; then
	sleep 3
	scenarios zwbridge_x_mock node "$JS/mqtt-scenarios.mjs" mock "$MQTT" "$CONTROL"
	go_suite go_zwbridge_x_mock TestLcfZwaveBridge LOCK_CONFORMANCE_ZWBRIDGE_BROKER="tcp://127.0.0.1:$MQTT" \
		LOCK_CONFORMANCE_MOCK_CONTROL="http://127.0.0.1:$CONTROL"
else record zwbridge_x_mock "(stack)" FAIL; fi
stop_stack

note "results"
column -t -s "$(printf '\t')" "$RESULTS" 2>/dev/null || cat "$RESULTS"
echo
echo "$(grep -c 'PASS$' "$RESULTS") passed, $(grep -vc 'PASS$' "$RESULTS") failed (logs: $OUT)"
exit $FAILED
