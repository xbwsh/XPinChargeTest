#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh
[[ $(uname -m) == arm64 ]] || { echo "需要 Apple Silicon Mac"; exit 1; }
case "${1:-}" in
    --dev|--sync-dev) flags=(-Onone -D DEBUG); channel=development ;;
    "") flags=(-O); channel=release ;;
    *) echo "用法：$0 [--dev|--sync-dev]" >&2; exit 1 ;;
esac
mkdir -p dist .build/module-cache
work=$(mktemp -d "$PWD/dist/.xpin-build.XXXXXXXX")
app="$work/XPinChargeTest.app"
dest=dist/XPinChargeTest.app
cleanup() {
    if [[ -d "$work/previous.app" && ! -e "$dest" ]]; then
        mv "$work/previous.app" "$dest" || return 1
    fi
    rm -rf "$work"
}
trap cleanup EXIT
mkdir -p "$app/Contents/MacOS"
plist="$app/Contents/Info.plist"
sed -e 's/$(PRODUCT_BUNDLE_IDENTIFIER)/com.xpin.chargetest/' -e 's/$(PRODUCT_NAME)/XPinChargeTest/' Sources/XPinChargeTest/Info.plist > "$plist"
plutil -insert CFBundleExecutable -string XPinChargeTest "$plist"
plutil -insert XPinBuildChannel -string "$channel" "$plist"
./scripts/embed.sh "$app"
source ../XPinCore/link.sh
xcrun swiftc "${core_flags[@]}" "${flags[@]}" -swift-version 5 -parse-as-library -target arm64-apple-macosx13.0 \
  -module-cache-path "$PWD/.build/module-cache" -module-name XPinChargeTest -g \
  Sources/XPinChargeTest/*.swift Sources/XPinChargeTest/*/*.swift -o "$app/Contents/MacOS/XPinChargeTest"
mv "$app/Contents/MacOS/XPinChargeTest.dSYM" "$work/XPinChargeTest.app.dSYM"
strip -S "$app/Contents/MacOS/XPinChargeTest"
codesign --force --sign - "$app"
codesign --verify --strict --deep "$app"
# After publishing, install from staging and keep the release bundle and symbols intact.
if [[ "${1:-}" == --sync-dev ]]; then
    xcrun swift "$core_dir/install-dev.swift" "$app"
    exit 0
fi
if [[ -d "$dest" ]]; then mv "$dest" "$work/previous.app"; fi
mv "$app" "$dest"
if [[ -d "$dest.dSYM" ]]; then mv "$dest.dSYM" "$work/previous.dSYM"; fi
mv "$work/XPinChargeTest.app.dSYM" "$dest.dSYM"
if [[ "$channel" == development ]]; then
    xcrun swift "$core_dir/install-dev.swift" "$dest"
fi
echo "$dest"
