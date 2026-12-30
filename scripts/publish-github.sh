#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
version=${1:?用法：publish-github.sh 版本 --check 或 --publish 更新说明}
version=${version#v}
case "${2:---check}" in
    --check) exec ./scripts/publish-gitee.sh "$version" --arch arm64 --check ;;
    --publish) notes=${3:?需要更新说明} ;;
    *) echo "使用 --check 或 --publish"; exit 1 ;;
esac
bash ../XPinCore/check-release.sh "$PWD" --publish "$version"
./scripts/publish-gitee.sh "$version" --arch arm64 --check
base="dist/XPinChargeTest-$version-arm64"
gh release create "v$version" --repo xbwsh/XPinChargeTest --verify-tag \
  --title "XPin ChargeTest $version" --notes "$notes" \
  "$base.dmg" "$base.zip" "$base.zip.sha256" "$base.zip.sig"
