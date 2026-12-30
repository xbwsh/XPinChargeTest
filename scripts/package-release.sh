#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

app="dist/XPinChargeTest.app"
bash ../XPinCore/check-release.sh "$PWD" --package "$app"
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
core_version=$(plutil -extract Version raw "$app/Contents/Resources/XPinCoreVersion.plist")
if [[ "$core_version" != "v$(cat ../XPinCore/VERSION)" ]]; then
    echo "应用使用的核心版本为 ${core_version}，请使用对应正式版本的 XPinCore 重新构建。" >&2
    exit 1
fi
arch=$(uname -m)
codesign --verify --strict "$app"
/usr/bin/lipo "$app/Contents/MacOS/XPinChargeTest" -verify_arch "$arch"
resources="$app/Contents/Resources"
/usr/bin/lipo "$resources/hdc" -verify_arch "$arch"
/usr/bin/lipo "$resources/libusb-1.0.0.dylib" -verify_arch "$arch"
meter="$app/Contents/Helpers/XPinChargeTestPowerZ"
[[ -x "$meter" && ! -L "$meter" ]] || { echo "缺少可执行的 POWER-Z 采集助手" >&2; exit 1; }
/usr/bin/lipo "$meter" -verify_arch "$arch"
codesign --verify --strict "$meter"
otool -L "$meter" | grep -Fq '@loader_path/../Resources/libusb-1.0.0.dylib'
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

/usr/bin/ditto "$app" "$work/image/XPin ChargeTest.app"
install -m 644 LICENSE-XPinPerfTest.txt "$work/image/LICENSE.txt"
cat > "$work/image/使用说明.txt" <<TXT
XPin ChargeTest ${version}（${arch}，macOS 13 及以上）

安装与首次打开
本应用使用本地签名，未经 Apple 公证。请确认安装包来自以下项目的发布页：
https://github.com/xbwsh/XPinChargeTest/releases
https://gitee.com/xbwsh/XPinChargeTest/releases

1. 将 XPin ChargeTest 拖到「应用程序」文件夹，双击安装后的应用。
   如果安装在默认位置，也可以在「终端」复制执行以下命令启动：
   open "/Applications/XPin ChargeTest.app"
2. 如果 macOS 提示无法验证开发者，且你已核实来源并信任此版本，请打开「系统设置」→「隐私与安全性」，向下滚动到「安全性」。
   也可以在「终端」执行以下命令打开设置页：
   open "x-apple.systempreferences:com.apple.preference.security"
3. 核对被阻止的应用名称为 XPin ChargeTest，点击「仍要打开」，再按系统提示确认「打开」。

如果系统提示应用「已损坏」或「将损坏你的电脑」，请停止安装，从项目发布页重新下载并核实文件。不要关闭系统安全保护。
Apple 说明：https://support.apple.com/zh-cn/102445

请允许本地网络访问。手机与 Mac 要连接同一可互访的 Wi-Fi。

充电测试
1. 点击「查找设备」。Android 和鸿蒙需开启 USB 调试并授权。iPhone 和 iPad 请先在 Finder 中信任设备并启用 Wi-Fi 同步。
   「手动连接」支持 Android 配对码、Android 和鸿蒙连接地址。
2. 已有 Wi-Fi 通道的设备点击「无线连接」，USB 设备点击「转无线」。验证成功后，拔掉连接 Mac 的数据线，接入待测充电器。
3. 如需测量 USB 输入功率，将 POWER-Z KM003C 串在充电器与手机之间，表的数据口接 Mac。在设备卡片中绑定对应的表。重新插拔后需再次绑定。
4. 开始测试，结束后逐台导出 CSV。默认每秒尝试采集一次，缺测不补值。带表的 CSV 将电量与功率按实测时间分行保存，取消勾选明细可导出原有两列电量格式。历史记录保存在本机。

更新
可在侧栏检查更新，或选择与 .zip.sig 放在同一目录的新版 ZIP。更新前请结束测试并完成导出。
TXT
ln -s /Applications "$work/image/Applications"
/usr/bin/hdiutil create -volname "XPin ChargeTest" -srcfolder "$work/image" -ov -format UDZO "$dmg" >/dev/null
checker="$PWD/scripts/publish-gitee.sh"
( cd "$work" && "$checker" "$version" --arch "$arch" --check )

# Do not disturb any existing build until all new artifacts validate.
for path in "$zip.sha256" "$zip.sig" "$dmg" "$zip"; do
    target="${path#"$work/"}"
    mv -f "$path" "$target"
    printf '%s\n' "$target"
done
