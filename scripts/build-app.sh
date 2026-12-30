#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ ! -f ../XPinCore/build-output.sh || ! -f ../XPinCore/Sources/XPinCore/DebugHostLauncher.swift ||
      ! -f ../XPinCore/Sources/XPinCore/HarmonyClient.swift || ! -f ../XPinCore/Sources/XPinCore/HarmonyBattery.swift ||
      ! -f ../XPinCore/Sources/XPinCore/AnalysisWorkspace.swift ||
      ! -f ../XPinCore/Sources/XPinCore/Thermal/ThermalSession.swift ]]; then
    echo "需要同级 XPinCore 源码，须包含鸿蒙采集、本地分析和热像模块。请同步更新 XPinCore。" >&2
    exit 1
fi
source scripts/env.sh
[[ $(uname -m) == arm64 ]] || { echo "需要 Apple Silicon Mac"; exit 1; }
case "${1:-}" in
    --dev|--sync-dev|--local-dev) flags=(-Onone -D DEBUG); channel=development ;;
    "") flags=(-O); channel=release ;;
    *) echo "用法：$0 [--dev|--sync-dev|--local-dev]" >&2; exit 1 ;;
esac
if [[ "$channel" == release ]]; then
    bash ../XPinCore/check-release.sh "$PWD"
fi
mkdir -p .build/module-cache
source ../XPinCore/build-output.sh
revision=$(xpin_source_revision)
xpin_prepare_dist
work=$(mktemp -d "$PWD/dist/.xpin-build.XXXXXXXX")
app="$work/XPinChargeTest.app"
dest=dist/XPinChargeTest.app
cleanup() {
    # The staged app is moved last. If it is still here, roll back the symbols too.
    if [[ -d "$app" && -f "$work/publishing" && ! -e "$work/XPinChargeTest.app.dSYM" && -d "$dest.dSYM" ]]; then
        mv "$dest.dSYM" "$work/XPinChargeTest.app.dSYM" || return 1
    fi
    if [[ -d "$work/previous.dSYM" && ! -e "$dest.dSYM" ]]; then
        mv "$work/previous.dSYM" "$dest.dSYM" || return 1
    fi
    if [[ -d "$work/previous.app" && ! -e "$dest" ]]; then
        mv "$work/previous.app" "$dest" || return 1
    fi
    rm -rf "$work"
}
trap cleanup EXIT
mkdir -p "$app/Contents/MacOS"
plist="$app/Contents/Info.plist"
sed -e 's/$(PRODUCT_BUNDLE_IDENTIFIER)/com.xpin.chargetest/' -e 's/$(EXECUTABLE_NAME)/XPinChargeTest/' Sources/XPinChargeTest/Info.plist > "$plist"
plutil -insert XPinBuildChannel -string "$channel" "$plist"
plutil -insert XPinSourceRevision -string "$revision" "$plist"
./scripts/embed.sh "$app"
source ../XPinCore/link.sh
xcrun swiftc "${core_flags[@]}" "${flags[@]}" -swift-version 5 -parse-as-library -target arm64-apple-macosx13.0 \
  -module-cache-path "$PWD/.build/module-cache" -module-name XPinChargeTest -g \
  Sources/XPinChargeTest/*.swift Sources/XPinChargeTest/*/*.swift -o "$app/Contents/MacOS/XPinChargeTest"
mv "$app/Contents/MacOS/XPinChargeTest.dSYM" "$work/XPinChargeTest.app.dSYM"
strip -S "$app/Contents/MacOS/XPinChargeTest"
codesign --force --sign - "$app"
codesign --verify --strict --deep "$app"
# Build an independently testable app without replacing an installed app or release.
if [[ "${1:-}" == --local-dev ]]; then
    mkdir -p "$PWD/.build/Local.noindex"
    xcrun swift "$core_dir/install-dev.swift" "$app" "$PWD/.build/Local.noindex"
    exit 0
fi
# Install from staging, leaving the release bundle and symbols intact.
if [[ "${1:-}" == --sync-dev ]]; then
    xcrun swift "$core_dir/install-dev.swift" "$app"
    exit 0
fi
uuid=$(xcrun dwarfdump --uuid "$app/Contents/MacOS/XPinChargeTest" | awk '/^UUID:/ {print $2}')
symbol_uuid=$(xcrun dwarfdump --uuid "$work/XPinChargeTest.app.dSYM" | awk '/^UUID:/ {print $2}')
[[ -n "$uuid" && "$uuid" == "$symbol_uuid" ]] || { echo "应用与 dSYM UUID 不匹配" >&2; exit 1; }
touch "$work/publishing"
if [[ -d "$dest" ]]; then mv "$dest" "$work/previous.app"; fi
if [[ -d "$dest.dSYM" ]]; then mv "$dest.dSYM" "$work/previous.dSYM"; fi
mv "$work/XPinChargeTest.app.dSYM" "$dest.dSYM"
mv "$app" "$dest"
xpin_check_registration "${dest##*/}" "$work/registry" \
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
if [[ "$channel" == development ]]; then
    xcrun swift "$core_dir/install-dev.swift" "$dest"
fi
echo "$dest"
