#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh
mkdir -p .build/module-cache
source ../XPinCore/link.sh
xcrun swiftc "${core_flags[@]}" -swift-version 5 -target arm64-apple-macosx13.0 -module-cache-path "$PWD/.build/module-cache" \
    Sources/XPinChargeTest/{Models,Sources,Services}/*.swift Sources/XPinChargeTest/{AppSettings,Subprocess,Updater,UpdateTransaction}.swift \
    Tests/IOSLive.swift -o .build/ios-live
XPIN_ADB="$PWD/Resources/adb" XPIN_HDC="$PWD/dist/XPinChargeTest.app/Contents/Resources/hdc" .build/ios-live "$PWD/dist/XPinChargeTest.app/Contents/Helpers" "${1:-30}"
