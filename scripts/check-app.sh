#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
config=${1:-Debug}
app=${2:-".cache/build/Build/Products/$config-iphoneos/IUA.app"}
test -x "$app/IUA"
if find "$app" -type f \( -iname '*.js' -o -iname '*.mjs' -o -iname '*.ts' \) | grep -q .; then
  echo "Unexpected runtime in app"
  exit 1
fi
if grep -ral 'globalThis.runProbe = run' "$app" | grep -q .; then
  echo "Unexpected embedded JavaScript in app binary"
  exit 1
fi
test "$(shasum -a 256 .cache/dsh.js | cut -d' ' -f1)" = "$(plutil -extract RuntimePin raw -o - "$app/Info.plist")"
echo "$config: runtime excluded, download pin matches"
