#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

app="dist/XPinChargeTest.app"
source scripts/env.sh
if [ ! -d "$app" ]; then
    echo "先运行 ./scripts/build-app.sh 构建应用" >&2
    exit 1
fi

version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$app/Contents/Info.plist")
if [[ "$(plutil -extract XPinBuildChannel raw "$app/Contents/Info.plist")" != release ]]; then
    echo "开发版不能发布，请先用 ./scripts/build-app.sh 构建正式版" >&2
    exit 1
fi
arch=$(uname -m)
codesign --verify --strict "$app"
/usr/bin/lipo "$app/Contents/MacOS/XPinChargeTest" -verify_arch "$arch"
resources="$app/Contents/Resources"
/usr/bin/lipo "$resources/hdc" -verify_arch "$arch"
/usr/bin/lipo "$resources/libusb-1.0.0.dylib" -verify_arch "$arch"
test -s "$resources/HDC-Licenses/NOTICE.txt"
cmp LICENSE-XPinPerfTest.txt "$resources/LICENSE.txt"
env -i PATH=/usr/bin:/bin "$resources/hdc" -v
"$app/Contents/Helpers/XPinChargeTestIOS" check | grep -Fx "$version"
base="XPinChargeTest-${version}-${arch}"
work=$(mktemp -d "$PWD/dist/.xpin-package.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/dist" "$work/image"
zip="$work/dist/${base}.zip"
dmg="$work/dist/${base}.dmg"

openssl_bin="${XPIN_OPENSSL:-}"
if [ -z "$openssl_bin" ]; then
    if [ -x /opt/homebrew/bin/openssl ]; then openssl_bin=/opt/homebrew/bin/openssl; else openssl_bin=$(command -v openssl); fi
fi
key="${XPINCHARGE_UPDATE_SIGNING_KEY:-}"
if [ -z "$key" ]; then
    key="$HOME/.config/xpinchargetest/update-signing-key.pem"
fi
if [ ! -f "$key" ]; then
    echo "缺少更新签名私钥：$key" >&2
    echo "可用以下命令生成：$openssl_bin genpkey -algorithm ED25519 -out \"$key\"" >&2
    exit 1
fi
signed_archive() {
    /usr/bin/ditto -c -k --keepParent "$1" "$2"
    /usr/bin/shasum -a 256 < "$2" | awk '{print $1}' > "$2.sha256"
    "$openssl_bin" pkeyutl -sign -inkey "$key" -rawin -in "$2" -out "$2.sig"
}
signed_archive "$app" "$zip"

/usr/bin/ditto "$app" "$work/image/XPinChargeTest.app"
install -m 644 LICENSE-XPinPerfTest.txt "$work/image/LICENSE.txt"
cat > "$work/image/使用说明.txt" <<TXT
XPinChargeTest ${version}（${arch}，macOS 13 及以上）

安装
将 XPinChargeTest 拖到「应用程序」并从那里打开。此版本为本地签名，未做 Apple 公证。
请允许本地网络访问。手机与 Mac 要连接同一可互访的 Wi-Fi。

充电测试
1. 点击「查找设备」。Android 和鸿蒙需开启 USB 调试并授权。iPhone 和 iPad 请先在 Finder 中信任设备并启用 Wi-Fi 同步。
   已信任且启用 Wi-Fi 同步的 iPhone / iPad 也可直接点击「查找设备」，选中设备后点击「连接」。
   「手动连接」支持 Android 配对码、Android 和鸿蒙连接地址。
2. 点击「转无线」切换至 Wi-Fi 并验证成功后，拔掉连接 Mac 的数据线，接入待测充电器。
3. 开始测试，结束后逐台导出 CSV。历史记录保存在本机。

更新
可在侧栏检查更新，或选择与 .zip.sig 放在同一目录的新版 ZIP。更新前请结束测试并完成导出。
TXT
ln -s /Applications "$work/image/Applications"
/usr/bin/hdiutil create -volname "XPinChargeTest" -srcfolder "$work/image" -ov -format UDZO "$dmg" >/dev/null
checker="$PWD/scripts/publish-gitee.sh"
( cd "$work" && "$checker" "$version" --arch "$arch" --check )

# Do not disturb any existing build until all new artifacts validate.
for path in "$zip.sha256" "$zip.sig" "$dmg" "$zip"; do
    target="${path#"$work/"}"
    mv -f "$path" "$target"
    printf '%s\n' "$target"
done
