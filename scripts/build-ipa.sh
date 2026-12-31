#!/bin/sh
# Build unsigned Release IPA (with on-device CoreDevice driver & bundled verified dsh-runtime.js) for sideloading.
# Outputs into dist/:
#   - dist/TapSeek-Full.ipa     (Includes Live Activity & TapSeek Keyboard extensions; SideStore lets users keep/choose/remove extensions)
#   - dist/dsh.js               (SHA-256 pinned runtime matching RuntimePin)
#   - dist/SHA256SUMS.txt
set -eu

cd "$(dirname "$0")/.."
root="$PWD"
cache="$root/.cache"
dist="$root/dist"

dsh_url=""
rebuild_libs=0
bundle_runtime=1

usage() {
  cat <<'EOF'
Usage: scripts/build-ipa.sh [--dsh-url <https://...>] [--no-bundle-runtime] [--rebuild-libs]

Options:
  --dsh-url <url>      Optional default HTTPS RuntimeURL embedded into Info.plist.
  --no-bundle-runtime  Skip embedding dsh-runtime.js inside the sideload IPA (require download on first launch).
  --rebuild-libs       Force rebuilding Go (LocalPeer) and Rust (CoreDeviceBridge) static libs.
  -h, --help           Show this help.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dsh-url)
      [ "$#" -ge 2 ] || { echo "error: --dsh-url requires a value" >&2; exit 2; }
      dsh_url="$2"
      shift 2
      ;;
    --no-bundle-runtime)
      bundle_runtime=0
      shift
      ;;
    --rebuild-libs)
      rebuild_libs=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ -n "$dsh_url" ]; then
  case "$dsh_url" in
    https://*)
      ;;
    *)
      echo "error: --dsh-url must start with https://" >&2
      exit 2
      ;;
  esac
  authority=$(printf '%s' "$dsh_url" | sed -E 's|^https://([^/]+).*$|\1|')
  case "$authority" in
    *@*)
      echo "error: --dsh-url must not contain embedded credentials" >&2
      exit 2
      ;;
  esac
fi

if [ ! -f "$cache/dsh.js" ]; then
  echo "error: missing $cache/dsh.js (run scripts/build-runtime.sh first)" >&2
  exit 1
fi

# Prefer local project caches when present; fall back seamlessly to system toolchains on clean checkouts.
if [ -d "$cache/go/bin" ]; then
  export PATH="$cache/go/bin:$PATH"
  export GOPATH="$cache/gopath" GOCACHE="$cache/gocache" GOTOOLCHAIN=local GOPROXY=off
fi
cargo_offline_flags=""
if [ -d "$cache/rust-local/bin" ]; then
  export PATH="$cache/rust-local/bin:$PATH"
  export CARGO_HOME="$cache/rust-local/cargo"
  cargo_offline_flags="--offline"
fi
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$cache/cd-target}"

archive="$cache/libIUALocalPeer.a"
rustlib="$CARGO_TARGET_DIR/aarch64-apple-ios/release/libiua_coredevice.a"

if [ "$rebuild_libs" -eq 1 ] || [ ! -f "$archive" ]; then
  echo "==> Building LocalPeer (Go arm64 iOS static archive)"
  sdk=$(xcrun --sdk iphoneos --show-sdk-path)
  (
    cd Experiments/LocalPeer
    export GOOS=ios GOARCH=arm64 CGO_ENABLED=1
    export CC="$(xcrun --sdk iphoneos --find clang)"
    export CGO_CFLAGS="-isysroot $sdk -arch arm64 -miphoneos-version-min=17.0 -fdebug-prefix-map=$root=/src -fmacro-prefix-map=$root=/src"
    export CGO_LDFLAGS="$CGO_CFLAGS"
    go build -trimpath -ldflags="-s -w" -buildmode=c-archive -o "$archive" .
  )
fi

if [ "$rebuild_libs" -eq 1 ] || [ ! -f "$rustlib" ]; then
  echo "==> Building CoreDeviceBridge (Rust aarch64-apple-ios release staticlib)"
  cargo_home_remap="${CARGO_HOME:-$HOME/.cargo}"
  RUSTFLAGS="--remap-path-prefix=$root=/src --remap-path-prefix=$cargo_home_remap=/cargo --remap-path-prefix=$HOME=/home" \
    cargo build $cargo_offline_flags --locked --manifest-path Experiments/CoreDeviceBridge/Cargo.toml \
      --target aarch64-apple-ios --release
fi

test -f "$archive"
test -f "$rustlib"

expected_pin=$(shasum -a 256 "$cache/dsh.js" | cut -d' ' -f1)

derived="$cache/ipa-build"
echo "==> Building unsigned Release TapSeek.app with IUA_COREDEVICE_DRIVER (path-remapped)"
xcodebuild \
  -project ios/IUA.xcodeproj \
  -scheme IUA \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$derived" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY= \
  PROVISIONING_PROFILE_SPECIFIER= \
  DEBUG_INFORMATION_FORMAT=dwarf \
  GCC_GENERATE_DEBUGGING_SYMBOLS=NO \
  DSH_HOST= \
  "DSH_URL=$dsh_url" \
  "OTHER_SWIFT_FLAGS=\$(inherited) -D IUA_COREDEVICE_DRIVER -file-prefix-map $root=/src -debug-prefix-map $root=/src -debug-prefix-map $HOME=/home" \
  "OTHER_CFLAGS=\$(inherited) -fdebug-prefix-map=$root=/src -fmacro-prefix-map=$root=/src -fdebug-prefix-map=$HOME=/home" \
  "OTHER_LDFLAGS=\$(inherited) $archive $rustlib -framework Security -framework CoreFoundation -framework SystemConfiguration -lresolv" \
  build

app="$derived/Build/Products/Release-iphoneos/IUA.app"
test -x "$app/IUA"

echo "==> Verifying Release app invariants"
if find "$app" -type f \( -iname '*.js' -o -iname '*.mjs' -o -iname '*.ts' \) | grep -q .; then
  echo "error: unexpected JS/TS runtime file inside $app" >&2
  exit 1
fi
if grep -ral 'globalThis.runProbe = run' "$app" | grep -q .; then
  echo "error: unexpected embedded JavaScript inside app binary" >&2
  exit 1
fi

actual_pin=$(plutil -extract RuntimePin raw -o - "$app/Info.plist")
if [ "$expected_pin" != "$actual_pin" ]; then
  echo "error: RuntimePin ($actual_pin) does not match .cache/dsh.js ($expected_pin)" >&2
  exit 1
fi

actual_host=$(plutil -extract RuntimeHost raw -o - "$app/Info.plist" 2>/dev/null || true)
if [ -n "$actual_host" ]; then
  echo "error: RuntimeHost leaked into release bundle: $actual_host" >&2
  exit 1
fi

actual_url=$(plutil -extract RuntimeURL raw -o - "$app/Info.plist" 2>/dev/null || true)
if [ "$actual_url" != "$dsh_url" ]; then
  echo "error: RuntimeURL ($actual_url) does not match expected ($dsh_url)" >&2
  exit 1
fi

if ! nm -gU "$app/IUA" | grep -q '_iua_cd_session_open'; then
  echo "error: CoreDevice driver symbol _iua_cd_session_open missing" >&2
  exit 1
fi
if ! nm -gU "$app/IUA" | grep -q '_IUALocalBridgeRoute'; then
  echo "error: LocalPeer driver symbol _IUALocalBridgeRoute missing" >&2
  exit 1
fi

test -d "$app/PlugIns/IUALiveActivityExtension.appex"
test -d "$app/PlugIns/IUAKeyboard.appex"

mkdir -p "$dist"
stage=$(mktemp -d "${TMPDIR:-/tmp}/tapseek-ipa.XXXXXX")
trap 'rm -rf "$stage"' EXIT

pack_ipa() {
  variant_dir="$1"
  out_ipa="$2"
  embed_app_group="$3"
  if [ "$bundle_runtime" -eq 1 ]; then
    cp "$cache/dsh.js" "$variant_dir/Payload/IUA.app/dsh-runtime.js"
  fi
  # Bundle project license & complete third-party legal notices inside the distributable IPA.
  cp "$root/LICENSE" "$variant_dir/Payload/IUA.app/LICENSE"
  cp "$root/THIRD_PARTY_NOTICES.md" "$variant_dir/Payload/IUA.app/THIRD_PARTY_NOTICES.md"

  # Strip local debug symbols (including N_OSO local build paths) before ad-hoc signing.
  strip -x "$variant_dir/Payload/IUA.app/IUA"
  if [ -f "$variant_dir/Payload/IUA.app/PlugIns/IUALiveActivityExtension.appex/IUALiveActivityExtension" ]; then
    strip -x "$variant_dir/Payload/IUA.app/PlugIns/IUALiveActivityExtension.appex/IUALiveActivityExtension"
  fi
  if [ -f "$variant_dir/Payload/IUA.app/PlugIns/IUAKeyboard.appex/IUAKeyboard" ]; then
    strip -x "$variant_dir/Payload/IUA.app/PlugIns/IUAKeyboard.appex/IUAKeyboard"
  fi

  if [ "$embed_app_group" -eq 1 ]; then
    # Ad-hoc sign inside-out with Keyboard.entitlements so SideStore / AltStore / Sideloadly
    # read com.apple.security.application-groups from the Mach-O and provision the shared App Group.
    if [ -d "$variant_dir/Payload/IUA.app/PlugIns/IUALiveActivityExtension.appex" ]; then
      codesign --force --sign - "$variant_dir/Payload/IUA.app/PlugIns/IUALiveActivityExtension.appex"
    fi
    if [ -d "$variant_dir/Payload/IUA.app/PlugIns/IUAKeyboard.appex" ]; then
      codesign --force --sign - \
        --entitlements "$root/ios/Shared/Keyboard.entitlements" \
        "$variant_dir/Payload/IUA.app/PlugIns/IUAKeyboard.appex"
    fi
    codesign --force --sign - \
      --entitlements "$root/ios/Shared/Keyboard.entitlements" \
      "$variant_dir/Payload/IUA.app"
  fi
  rm -f "$out_ipa"
  (
    cd "$variant_dir"
    zip -qr -9 "$out_ipa" Payload
  )
}

echo "==> Packaging dist/TapSeek-Full.ipa (Recommended · 3 App IDs: host + Live Activity + Keyboard)"
full_dir="$stage/full"
mkdir -p "$full_dir/Payload"
ditto "$app" "$full_dir/Payload/IUA.app"
rm -rf "$full_dir/Payload/IUA.app/_CodeSignature" "$full_dir/Payload/IUA.app/embedded.mobileprovision"
rm -rf "$full_dir/Payload/IUA.app/PlugIns/"*.appex/_CodeSignature "$full_dir/Payload/IUA.app/PlugIns/"*.appex/embedded.mobileprovision
pack_ipa "$full_dir" "$dist/TapSeek-Full.ipa" 1

cp "$cache/dsh.js" "$dist/dsh.js"
(
  cd "$dist"
  shasum -a 256 TapSeek-Full.ipa dsh.js > SHA256SUMS.txt
)

echo "==> Post-packaging verification of final IPA artifacts"
python3 - "$dist" "$expected_pin" "$bundle_runtime" <<'PY'
import hashlib, plistlib, sys, zipfile
from pathlib import Path

dist = Path(sys.argv[1])
expected_pin = sys.argv[2]
bundle_runtime = sys.argv[3] == "1"

def verify_ipa(name, expected_appex, expect_live_activities):
    path = dist / name
    with zipfile.ZipFile(path) as z:
        names = z.namelist()
        info = plistlib.loads(z.read("Payload/IUA.app/Info.plist"))
        assert info.get("CFBundleName") == "TapSeek", (name, info.get("CFBundleName"))
        assert info.get("CFBundleDisplayName") == "TapSeek", (name, info.get("CFBundleDisplayName"))
        assert info.get("RuntimePin") == expected_pin, (name, info.get("RuntimePin"))
        assert info.get("RuntimeVersion"), (name, "missing RuntimeVersion")
        assert not info.get("RuntimeHost"), (name, "leaked RuntimeHost")
        assert "Payload/IUA.app/LICENSE" in names, (name, "missing bundled LICENSE")
        assert "Payload/IUA.app/THIRD_PARTY_NOTICES.md" in names, (name, "missing bundled THIRD_PARTY_NOTICES.md")
        appex = sorted({n.split("/")[3] for n in names if n.startswith("Payload/IUA.app/PlugIns/") and ".appex/" in n})
        assert appex == expected_appex, (name, appex, expected_appex)
        assert (info.get("NSSupportsLiveActivities") is True) == expect_live_activities, (name, info.get("NSSupportsLiveActivities"))
        if bundle_runtime:
            js = z.read("Payload/IUA.app/dsh-runtime.js")
            assert hashlib.sha256(js).hexdigest() == expected_pin, (name, "bundled dsh-runtime.js pin mismatch")
        else:
            assert "Payload/IUA.app/dsh-runtime.js" not in names, (name, "unexpected bundled runtime")
    print(f"VERIFIED {name}: appex={expected_appex}, runtime_bundled={bundle_runtime}, notices=True, pin={expected_pin[:12]}...")

verify_ipa("TapSeek-Full.ipa", ["IUAKeyboard.appex", "IUALiveActivityExtension.appex"], True)
PY

echo "==> Verifying embedded App Group entitlements & zero personal host paths in TapSeek-Full.ipa"
ent_check="$stage/ent-check"
mkdir -p "$ent_check"
unzip -q "$dist/TapSeek-Full.ipa" -d "$ent_check"
codesign -d --entitlements :- "$ent_check/Payload/IUA.app/IUA" 2>/dev/null | grep -q 'group.site.izumedonabe.IUA.dev.shared'
codesign -d --entitlements :- "$ent_check/Payload/IUA.app/PlugIns/IUAKeyboard.appex/IUAKeyboard" 2>/dev/null | grep -q 'group.site.izumedonabe.IUA.dev.shared'
echo "VERIFIED TapSeek-Full.ipa Mach-O entitlements: com.apple.security.application-groups present in host + IUAKeyboard"

for bin in \
  "$ent_check/Payload/IUA.app/IUA" \
  "$ent_check/Payload/IUA.app/PlugIns/IUAKeyboard.appex/IUAKeyboard" \
  "$ent_check/Payload/IUA.app/PlugIns/IUALiveActivityExtension.appex/IUALiveActivityExtension"
do
  if strings "$bin" | grep -q "/Users/"; then
    echo "error: personal /Users/ build path leaked into $bin:" >&2
    strings "$bin" | grep "/Users/" | head -n 10 >&2
    exit 1
  fi
done
echo "VERIFIED TapSeek-Full.ipa binaries: zero /Users/ personal paths"

echo "==> Done! Release artifacts in $dist:"
cat "$dist/SHA256SUMS.txt"
