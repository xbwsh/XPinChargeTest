#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
version=$(plutil -extract CFBundleShortVersionString raw dist/XPinChargeTest.app/Contents/Info.plist)
# Keep all update staging outside the user's real session and update directories.
sed 's/FileManager.default.homeDirectoryForCurrentUser/URL(fileURLWithPath: ProcessInfo.processInfo.environment["TEST_HOME"]!)/' Sources/XPinChargeTest/UpdateTransaction.swift > "$work/UpdateTransaction.swift"
source ../XPinCore/link.sh
xcrun swiftc "${core_flags[@]}" -swift-version 5 -target arm64-apple-macosx13.0 -module-cache-path "$PWD/.build/module-cache" \
  Sources/XPinChargeTest/{Updater,Subprocess,AppSettings}.swift "$work/UpdateTransaction.swift" Tests/LocalUpdate.swift -o "$work/check"
TEST_HOME="$work" "$work/check" "$PWD/dist/XPinChargeTest-$version-arm64.zip" "$version"
