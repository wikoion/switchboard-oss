#!/bin/bash
# Runs the core's live test of SwitchboardCore.currentEvent, the lookup the
# chat's gallery makes before saving or sharing, against a throwaway demo
# backend: a bridge's stand-in looked up, edited into the real video and
# looked up again in the same session, then again with the chat open. Also
# runs the core's unit tests for reading a fetched message.
#
#   app/tool/test-current-event.sh [output-dir]
#
# The demo backend is this run's own (its own Docker names and free ports)
# and is removed at the end. Needs Docker, Go and Rust.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
out=${1:-$(mktemp -d)}
mkdir -p "$out"
out=$(cd "$out" && pwd)
. "$here/rust-path.sh"

demo=$here/demo/demo.sh
export SB_DEMO_DIR=$out/demo SB_DEMO_NAME=sbcurrent-$$
free_port() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
port=$(free_port)
export SB_DEMO_PORT=$port SB_DEMO_HUB_PORT=$(free_port) SB_DEMO_BRIDGE_PORT=$(free_port)
demo_started=
cleanup() {
  status=$?
  if [ -n "$demo_started" ]; then sh "$demo" down || true; fi
  echo "test-current-event: exit $status"
}
trap cleanup EXIT

echo "== Demo backend ($SB_DEMO_NAME on localhost:$port)"
demo_started=1
sh "$demo" up
media_json=$(sh "$demo" media)
room=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["room"])' "$media_json")

cd "$repo/core"
echo "== Unit tests"
cargo test --lib fetched -- --nocapture 2>&1 | tee "$out/unit.log"
echo "== Live test (room $room)"
SB_TEST_SERVER=http://localhost:$port SB_TEST_USER=alex SB_TEST_PASSWORD=$(cat "$SB_DEMO_DIR/secrets/password") \
  SB_TEST_ROOM=$room cargo test --lib -- --ignored live_current_event --nocapture 2>&1 | tee "$out/live.log"
