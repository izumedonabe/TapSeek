#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
if [ -z "${DSH_ROOT:-}" ]; then
  export DSH_ROOT="$PWD/.cache/dsh"
  if [ ! -d "$DSH_ROOT/.git" ]; then
    repo=$(node -p 'JSON.parse(require("fs").readFileSync("Harness/upstream.lock")).url')
    sha=$(node -p 'JSON.parse(require("fs").readFileSync("Harness/upstream.lock")).commit')
    git init -q "$DSH_ROOT"
    git -C "$DSH_ROOT" fetch --depth 1 "$repo" "$sha"
    git -C "$DSH_ROOT" checkout --detach FETCH_HEAD
  fi
fi
npm ci --prefix Harness --ignore-scripts --no-audit --no-fund
node Harness/build.mjs
node Harness/reference.mjs > .cache/reference.jsonl
diff -u Tests/AgentCoreTests/reference.jsonl .cache/reference.jsonl
