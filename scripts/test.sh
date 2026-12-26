#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ ! -f ../XPinCore/build-output.sh || ! -f ../XPinCore/Sources/XPinCore/DebugHostLauncher.swift ]]; then
    echo "需要同级 XPinCore 新版源码（含 build-output.sh 和 DebugHostLauncher.swift），v0.0.6 不兼容。" >&2
    exit 1
fi
source scripts/env.sh
mkdir -p .build/module-cache
export CARGO_TARGET_DIR="$PWD/.build/ios"
cargo test --manifest-path ios/Cargo.toml --release --locked
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
swift=(xcrun swiftc -swift-version 5 -target arm64-apple-macosx13.0 -module-cache-path "$PWD/.build/module-cache")
"${swift[@]}" -enable-bare-slash-regex scripts/Release.swift Tests/ReleaseRegression.swift -o "$work/release"
"$work/release" "$work"
source ../XPinCore/link.sh
"${swift[@]}" "${core_flags[@]}" Sources/XPinChargeTest/{Models,Services,Sources}/*.swift \
    Sources/XPinChargeTest/{Updater,UpdateTransaction,AppSettings,Subprocess}.swift Tests/ChargeRegression.swift -o "$work/check"
"$work/check"
if [[ ${1:-} == --smoke ]]; then
    xcrun swift -module-cache-path "$PWD/.build/module-cache" Tests/SmokeUpdate.swift
fi
