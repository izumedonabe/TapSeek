#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
node Harness/reference.mjs > .cache/reference.jsonl
diff -u Tests/AgentCoreTests/reference.jsonl .cache/reference.jsonl
python3 scripts/serve-runtime.py > .cache/test-server.log &
server=$!
trap 'kill "$server" 2>/dev/null || true' EXIT
for n in 1 2 3 4 5 6 7 8 9 10; do
  if grep -q '127.0.0.1' .cache/test-server.log; then break; fi
  sleep 0.2
done
kill -0 "$server"
IUA_HTTP_TEST=1 swift test
