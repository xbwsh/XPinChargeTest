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
mkdir -p .build/module-cache
export CARGO_TARGET_DIR="$PWD/.build/ios"
cargo test --manifest-path ios/Cargo.toml --release --locked
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
clang++ -std=c++17 -Wall -Wextra -Werror Tests/PowerZProtocol.cpp -o "$work/adc"
"$work/adc"
swift=(xcrun swiftc -swift-version 5 -target arm64-apple-macosx13.0 -module-cache-path "$PWD/.build/module-cache")
"${swift[@]}" -enable-bare-slash-regex scripts/Release.swift Tests/ReleaseRegression.swift -o "$work/release"
"$work/release" "$work"
source ../XPinCore/link.sh
"${swift[@]}" "${core_flags[@]}" Sources/XPinChargeTest/{Models,Services,Sources}/*.swift \
    Sources/XPinChargeTest/{Updater,UpdateTransaction,AppSettings,Subprocess}.swift Tests/{ChargeRegression,PowerZRegression}.swift -o "$work/check"
"$work/check"
if [[ ${1:-} == --smoke ]]; then
    xcrun swift -module-cache-path "$PWD/.build/module-cache" Tests/SmokeUpdate.swift
fi
