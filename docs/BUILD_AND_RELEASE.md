# 构建、验证与发布

目标为 Apple Silicon、macOS 13 及以上。开发机需要 Xcode 或 Command Line Tools、Rust stable（支持 edition 2024）、Cargo。构建 HDC 还需 Perl、Make 与网络，脚本固定源归档摘要并缓存构建结果。签名使用 OpenSSL 3。最终用户无需安装这些工具。

日常开发在应用和核心库的 `dev` 上完成。使用 `./scripts/build-app.sh --sync-dev` 安装本机开发版并保留现有发布产物。只有明确要求正式发布时，才将已验证的改动合入 `main`。正式构建在干净的 `main` 上执行，同级 XPinCore 的 Git 标签须与 VERSION 一致且工作区干净。打包还会核对应用及核心库的构建提交号。

```bash
./scripts/build-app.sh
./scripts/test.sh
./scripts/package-release.sh
./scripts/check-update.sh
./scripts/publish-gitee.sh 0.0.11 --check
```

- `./scripts/build-app.sh --dev` 构建调试版并自动同步到 `/Applications/XPin ChargeTest.app`，同时保留 `dist/` 中的应用和调试符号。同步失败时命令返回错误，已有同名正式版时会停止。应用正在运行时，完成测试后重新打开即可。
- `../XPinCore/update-dev.sh` 依次更新性能版和充电版。正式打包前需重新运行无参数构建，该构建不会自动安装。命令行构建是发布入口。Xcode 工程保留，Embed helpers 阶段调用同一套资源与助手构建脚本。
- `test.sh --smoke` 额外启动一次性测试应用，验证正常替换与回滚。测试标识和更新目录独立。
- `package-release.sh` 只生成本地文件。它会创建并只读挂载 DMG，验证 ZIP 摘要、更新签名、正式渠道、POWER-Z 助手和两份应用的一致性。DMG 用于首次安装，ZIP 与 .zip.sig、.zip.sha256 用于更新。调试符号不随更新包分发。
- `check-update.sh` 在独立临时目录验证真实 ZIP 的解包与验签，并确认错误签名会被拒绝。

## 版本与密钥

版本在 `Sources/XPinChargeTest/Info.plist` 和 `ios/Cargo.toml` 中同步递增，随后更新 Cargo.lock。更新比较短版本号，单独增加 Build 不触发升级。公钥固定在 Updater.swift。独立私钥保存在本机 `~/.config/xpinchargetest/update-signing-key.pem`，可通过 `XPINCHARGE_UPDATE_SIGNING_KEY` 指定同一密钥的其他位置。请加密备份并保持私密。不要直接换钥，否则已安装的客户端无法验证新版本。更新包签名与 Apple Developer ID 签名、公证是不同的步骤。

## 发布渠道

默认项目为 GitHub 与 Gitee 的 `xbwsh/XPinChargeTest`。可在 Updater.swift、Gitee.swift 与 publish-github.sh 中同步修改。默认直连，可显式配置 `~/Library/Application Support/XPinChargeTest/update-mirrors.txt`。没有公开 Release 时检查更新可能显示 404。

以下命令会对外发布，只在准备好发布时执行。GitHub 需要 gh 登录且远端已有对应标签。Gitee 使用独立的 GITEE_TOKEN 或 ~/.config/xpinchargetest/gitee-token。

```bash
./scripts/publish-github.sh 0.0.11 --publish "充电测试更新说明"
./scripts/publish-gitee.sh 0.0.11 "充电测试更新说明" --attach
```

正式发布标签必须指向当前 `main`。双平台发布时先用 `./scripts/publish-github.sh <版本> --publish "<更新说明>"` 发布 GitHub，再用 Gitee 脚本上传附件。发布脚本不会替换本机应用。完成后运行 `git xpin dev` 回到开发分支，需要更新本机应用时再执行 `git xpin install`。

正式分发前请核对随包许可与源码提供安排，并在独立 Mac 上试装。当前应用使用本地 ad-hoc 签名，未做 Apple 公证。

## POWER-Z 真表测试

在没有其他程序占用 KM003C 时运行 `./scripts/test-powerz.sh dist/XPinChargeTest.app`。连接一只表，测量端接入实际负载。测试约 8 秒，在 `.build` 目录保存结果，不改动用户记录。

## iPhone 真机测试

运行 `cargo test --release --manifest-path ios/Cargo.toml --locked device::tests::paired_bonjour -- --ignored --exact` 可验证已信任的 iPhone 无线发现。系统列表缺少设备时，可仅为这次测试设置 `XPIN_TEST_IOS_UDID` 指定一台已信任的 iPhone。程序仍需通过 Bonjour 找到并核实手机。请勿把设备标识写入仓库。

只在有一台可用无线 iPhone 或 iPad 时运行 `./scripts/test-ios-live.sh 60`。它按每秒一轮的目标使用正式应用的 iOS 助手，验证读数时间戳并统计耗时。先拔掉 Mac 数据线。测试不保存会话，不写 CSV。
