#!/bin/bash
# Manual opt-in, read one physical KM003C for ~8 seconds. No phone connection.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh
app="${1:-/Applications/XPin ChargeTest.app}"
if [[ -z "${1:-}" && ! -d "$app" ]]; then app=/Applications/XPinChargeTest.app; fi
helper="$app/Contents/Helpers/XPinChargeTestPowerZ"
if [[ ! -x "$helper" ]]; then
    echo "需要包含 XPinChargeTestPowerZ 的测试版应用。" >&2
    exit 1
fi
codesign --verify --strict --deep "$app"
mkdir -p .build/module-cache
source ../XPinCore/link.sh
xcrun swiftc "${core_flags[@]}" -swift-version 5 -target arm64-apple-macosx13.0 -module-cache-path "$PWD/.build/module-cache" \
    Sources/XPinChargeTest/{Models,Services,Sources}/*.swift Sources/XPinChargeTest/{Updater,UpdateTransaction,AppSettings,Subprocess}.swift \
    Tests/PowerZLive.swift -o .build/powerz-live
output=$(mktemp -d "$PWD/.build/powerz-live.XXXXXXXX")
.build/powerz-live "$helper" "$output"
echo "仪表测试数据保存在 $output"
