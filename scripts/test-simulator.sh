#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
device=${1:?Pass the UDID of an iOS Simulator}
python3 scripts/serve-runtime.py --once > .cache/test-server.log &
server=$!
trap 'kill "$server" 2>/dev/null || true' EXIT
sleep 1
kill -0 "$server"
xcodebuild -project ios/IUA.xcodeproj -scheme IUA -configuration Debug \
  -destination "platform=iOS Simulator,id=$device" -derivedDataPath .cache/build \
  -parallel-testing-enabled NO ARCHS=arm64 ONLY_ACTIVE_ARCH=YES test
