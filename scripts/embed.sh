#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh
app=${1:?App path required}
res="$app/Contents/Resources"
mkdir -p "$res" "$app/Contents/Helpers" .build/module-cache
cp Resources/{XPinChargeTest.icns,adb,adb-NOTICE.txt} "$res/"
cp LICENSE-XPinPerfTest.txt "$res/LICENSE.txt"
./scripts/build-hdc.sh "$res"
bash scripts/build-powerz.sh "$res" "$app/Contents/Helpers/XPinChargeTestPowerZ"
./scripts/build-ios.sh "$app"
bash ../XPinCore/version-resource.sh "$app"
xcrun swiftc -swift-version 5 -parse-as-library -O -target arm64-apple-macosx13.0 \
  -module-cache-path "$PWD/.build/module-cache" Sources/XPinChargeTest/UpdateTransaction.swift \
  Sources/XPinChargeTestUpdate/main.swift -o "$app/Contents/Helpers/XPinChargeTestUpdate"
codesign --force --sign - "$app/Contents/Helpers/XPinChargeTestUpdate"
