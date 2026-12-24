# 版本与关键迭代记录

本文件基于项目开发日志（`.workbuddy/memory/2026-12-22.md`）整理，按对外版本与关键节点归纳。

## v0.0.7 (Build 13)

- 测试中或暂停时关闭窗口可保留任务，支持从菜单栏查看电量、暂停、继续或结束测试。空闲时关闭窗口退出。
- 按需启动 ADB 和 HDC，退出时取消扫描并释放本应用的 iPhone 采集通道，保留共享服务。
- 优化充电图标底部的线条。

## v0.0.6 (Build 12)

- 侧栏分为「设备」和「记录」，同一台 Mac 的当前用户可在充电版和性能版之间共享已知设备。
- 支持搜索和筛选全部历史记录，点击后直接在右侧查看电量曲线，查看历史时可继续采集。
- 优化多设备曲线切换、手动连接和删除确认，适配系统液态玻璃控件。

## v0.0.5 (Build 11)

- 统一侧栏导出和删除按钮，隐藏历史设备与测试记录列表的常驻滚动条。
- 删除失败时保留记录并提示原因，删除当前已结束的测试后清空对应样本显示。
- 更新内置 XPinCore 至 v0.0.4，补充 DMG 首次打开说明。

## v0.0.4 (Build 10)

- 修复主窗口提示与更新弹窗冲突，下载并校验完成后可正常确认重启安装，选择「稍后」后可再次点击「安装」。
- 如果旧版点击「安装」没有反应，请结束测试并退出应用，用 v0.0.4 的 DMG 手动覆盖安装一次。

## v0.0.3 (Build 9)

- 新增只读设备连接诊断，按 USB 与网络、Android、iPhone 和 Harmony 分组，支持复制脱敏报告。
- 点击左下角版本号可查看应用和 XPinCore 版本及核心提交号，检查应用更新。
- 优化侧栏更新提示、主题颜色及诊断窗口滚动布局。

## v0.0.2 (Build 8)

- 使用 XPinCore 共享侧边栏，合并同一设备的 USB 和 Wi-Fi 入口。点击监控中的设备可定位电量面板。
- 保留无线连接验证和拔线检查。

## v0.0.1 (Build 7)

- 将应用和 iOS 采集助手的版本号统一调整为 0.0.1，延续构建编号。
- 保留原有测试记录，侧栏显示设备名称。

## v1.0.3 (Build 6)

- iPhone 和 iPad 复用无线会话，通道中断后重新连接。
- 已信任设备可通过「查找无线 iPhone」手动加入监控，启动时仍不自动连接。

## v1.0.2 (Build 5)

- 整理 Sources、Resources、ios、Tests、scripts 和 dist，保留 Xcode 工程。
- 新增 DMG、签名更新包、双渠道更新、离线升级和失败回滚。
- 使用面向 macOS 13 的 Rust 电量助手，保留原有会话、配对和 CSV 格式。

## v1.0.1 (Build 4)

- 采用 XPinPerfTest 的侧栏、连接引导和深浅色外观。工具路径、诊断和外观位于侧栏底部。
- 每台设备的基本信息、最近八条读数和当前电量合并到同一张卡片。历史导出与删除移至侧栏「测试记录」。

## v1.0.1 (Build 3)

- 统一工程、应用、资源与分发包名称为 XPinChargeTest，应用标识符改为 `com.xpin.chargetest`。
- 首次启动时尝试复制旧版测试记录与草稿，并沿用已有工具路径和导出目录。新版可能需要重新授权本地网络访问。
- 自动测试环境变量统一使用 `XPINCHARGETEST_` 前缀。

## v1.0.1 (Build 2) — 2026-12-22 18:26

- **修复外发后无法配对、监测不到设备且无报错**：v1.0.0 的 App Bundle 签名不完整导致他机内置 adb/hdc/libimobiledevice 子进程被 Gatekeeper 拦截；统一 `codesign --force --deep --sign -` 并验证 `codesign --verify --deep --strict`。
- 新增 `ToolDiagnostics`：记录工具启动失败、超时、信号终止、非零退出码；配对弹窗步骤 1 无设备时红色显示错误与 `xattr -cr` 指引，失败文案补充本地网络权限排查。
- 分发包 `XPinChargeTest_v1.0.1.zip`（含 `XPinChargeTest.app` 与 `README.txt`），删除 v1.0.0 zip；`README.txt` 避免中文文件名在 zip 中乱码。

## v1.0.0 (Build 1) — 2026-12-22 17:23

- 版本号机制：`Info.plist` 的 `CFBundleShortVersionString` / `CFBundleVersion`，UI 显示 `v1.0.0 (1)`，确立每次迭代递增规则。
- 测试期间防息屏：`ProcessInfo.beginActivity` 仅在 `running` 状态持有；控制条显示橙色「屏幕常亮」。
- 首次对外分发包。

## v1.0.0 之前的关键功能迭代（同日）

1. **初版 iOS**：参考 AirBattery 读写 `data.json`，随后按用户要求完全移除 AirBattery 与模拟数据，改为内嵌 `libimobiledevice`（`idevice_id` / `ideviceinfo` + 6 个 dylib，附 GPL-2.0 `COPYING`）。
2. **iOS 仅 WiFi 采集**：定位 `idevice_id -l` 与 `-n` 并发阻塞 `usbmuxd`，改为 `-n` 专用；USB 仅配对；修复采样间隔追赶补采；添加本地网络权限说明。
3. **图标与应用命名**：生成 2048² 图标 → iconset → `XPinChargeTest.icns`，显示名「XPinChargeTest」。
4. **Android / 鸿蒙适配**：内置 `adb`（universal）与 `hdc`（arm64）+ `libusb_shared.dylib`；多平台混合采集；`ToolRunner` 路径优先级。
5. **左右分栏与 UI 演进**：固定 330pt 侧栏 + 自适应数据区；蓝色扫描按钮；三列各自独立纵向、机型等分分块、固定排序；平台一级色 + 二级绿点 + iPhone 蓝色 WiFi 标记；电量分级色（<80 蓝 / 80–99 橙 / 100 绿）；呼吸灯；侧栏两大顶级分区视觉强化。
6. **连接语义与状态准确性**：仅无线地址读取电量；充电状态以供电字段为准，读取失败不沿用旧充电状态、不可靠则不显示；状态栏统一设备数口径。
7. **每次启动强制 USB → WiFi 配对**：`SessionPairingStore` 纯内存登记；`PairingWizardView` 主页 sheet（760×540）、两步流程、红色拔线警告、取消即时响应；iOS 信任授权等待与 `IOSUsbAccess` 互斥；hdc/adb 冷启动多轮重试。
8. **数据安全与响应性**：四类二次确认（`AlertRoute`）、`draft.json` 每 10 秒原子保存与启动恢复、双锁拆分消除主线程转圈、loading toast。
9. **CSV 新规范**：两列无表头 `yyyy/M/d HH:mm,batteryLevel`；`25℃_机型_电量.csv`；UTF-8 BOM + CRLF；多设备按设备依次导出（延迟 180ms / 350ms 修复偶发卡住）。
10. **自动化验证**：`AutoTest.swift` 仅环境变量生效，进程内按键 + `NSApp.stopModal(withCode: .OK)` 自动确认保存面板，完成多次"配对→采样→导出"回归。
