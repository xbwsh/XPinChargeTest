#!/bin/bash
# Reuse the pinned, redistributable libusb already embedded for HDC.
set -euo pipefail
cd "$(dirname "$0")/.."
resources=$1
helper=$2
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
library=libusb-1.0.0.dylib
archive="$resources/HDC-Licenses/libusb-1.0.30.tar.bz2"
tar -xOf "$archive" libusb-1.0.30/libusb/libusb.h > "$work/libusb.h"
clang++ -std=c++17 -Wall -Wextra -O2 -mmacosx-version-min=13.0 -I"$work" \
    -Wl,-headerpad_max_install_names powerz/reader.cpp "$resources/$library" -o "$helper"
install_name_tool -change "@loader_path/$library" "@loader_path/../Resources/$library" "$helper"
codesign --force --sign - "$helper"
codesign --verify --strict "$helper"
otool -L "$helper" | grep -Fq "@loader_path/../Resources/$library"
