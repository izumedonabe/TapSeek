#!/bin/sh
# Local-only driver regression. Uses the pinned dependencies already in .cache.
set -eu
cd "$(dirname "$0")/.."
cache="$PWD/.cache"
export PATH="$cache/go/bin:$cache/rust-local/bin:$PATH"
export GOPATH="$cache/gopath" GOCACHE="$cache/gocache" GOTOOLCHAIN=local GOPROXY=off
export CARGO_HOME="$cache/rust-local/cargo" CARGO_TARGET_DIR="$cache/cd-target"
archive="$cache/libIUALocalPeer.a"
rustlib="$CARGO_TARGET_DIR/aarch64-apple-ios/release/libiua_coredevice.a"
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
(
  cd Experiments/LocalPeer
  go test -race -timeout 90s .
  export GOOS=ios GOARCH=arm64 CGO_ENABLED=1
  export CC="$(xcrun --sdk iphoneos --find clang)"
  export CGO_CFLAGS="-isysroot $sdk -arch arm64 -miphoneos-version-min=17.0"
  export CGO_LDFLAGS="$CGO_CFLAGS"
  go build -trimpath -buildmode=c-archive -o "$archive" .
)
cargo build --offline --locked --manifest-path Experiments/CoreDeviceBridge/Cargo.toml \
  --target aarch64-apple-ios --release
swift test --filter WireGuardBridgeTests
xcodebuild -project ios/IUA.xcodeproj -scheme IUA -configuration Debug \
  -destination 'generic/platform=iOS' -derivedDataPath "$cache/bridge-review/driver-build" \
  CODE_SIGNING_ALLOWED=NO 'OTHER_SWIFT_FLAGS=$(inherited) -D IUA_WG_TEST -D IUA_CD_TEST' \
  "OTHER_LDFLAGS=\$(inherited) $archive $rustlib -framework Security -framework CoreFoundation -framework SystemConfiguration -lresolv" build
