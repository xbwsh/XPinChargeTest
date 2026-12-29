# XPinChargeTest 0.0.11 工程结构

| 位置 | 职责 |
|---|---|
| Sources/XPinChargeTest | SwiftUI 主应用。单次测试内同时监控多台设备 |
| Sources/XPinChargeTest/Sources | 平台数据源。保留旧版 iOS 来源 ID，兼容历史记录和设备名称缓存 |
| Sources/XPinChargeTest/Services | PairingSession 并行发现、独立无线 ADB 服务、HDC 身份验证、采样引擎、草稿和历史会话、按设备导出 CSV |
| Sources/XPinChargeTest/Models/ChargeAnalysis.swift | 将电量、POWER-Z 和热像记录整理成可对比的曲线 |
| Sources/XPinChargeTest/Views | 设备连接、实时数据、分析、热像、外观和更新入口 |
| Sources/XPinChargeTestUpdate | 独立安装助手，与主程序共用 UpdateTransaction.swift |
| ios | Rust 原生助手。通过系统 usbmuxd 和已知设备的 Bonjour 广播查询设备，按 UDID 和连接类型选择设备，通过 Lockdown 读取电量 |
| powerz | C++ 采集助手，使用随包 libusb 读取 KM003C 的 ADC 报告 |
| Resources、Assets | 随包资源与原始图标设计 |
| scripts、Tests | 构建、打包、回归测试、发布校验和手动发布 |
| dist | 主应用、调试符号、DMG、更新 ZIP 和校验文件 |

## 采样边界

保留用户手动配对、拔线后加入监控的流程。手机 USB 调试只用于发现、授权与切换。正式采集时，Android 和鸿蒙拒绝 USB 序列号，iOS 助手只选 Network 或经信任验证的局域网直连，无线断开不回退 USB。XPinChargeTestIOS 使用系统已有的信任记录，首次连接请在 Finder 完成授权并启用 Wi-Fi 同步。不采集应用列表、帧率或开发者跟踪数据，因此无需性能项目的 Android 应用目录组件或 iOS 开发者映像。

会话与草稿仍在 `~/Library/Application Support/XPinChargeTest/sessions/`。更新暂存位于同级 `Updates/`。用户偏好和应用标识继续使用 `com.xpin.chargetest`。

## 电量和功率

鸿蒙通过 XPinCore 复用已核实的连接。采集中按手机电池服务的采样时刻接收数据，独立核对身份、时间和电量。设备不支持连续读取时回退到逐次查询。

每只 KM003C 按本次 USB 连接绑定一台手机，重新插拔需要重新绑定。PowerZMonitor 按秒读取，独立于手机电量。两路原始样本分别写入同一份草稿和会话。ChargeTimeline 按设备同步投影剪辑，保留原始时间和读数。输入电能由连续样本积分，断线、暂停、换表和剪辑前后的数据分段计算。

## iOS 长连接

手动搜索枚举 USB 和无线设备，选择后才启动每台设备独立的 XPinChargeTestIOS 进程。首次建立 Lockdown 会话时核对设备 ID，随后 Swift 采样循环每轮发送一个 B 字节，助手返回一条以 NUL 结束的新读数。首轮最多等待 13 秒（含 Bonjour 回退），复用会话时最多等待 1 秒。失效连接会丢弃整条管道并尝试一次重连，失败时保留上一次成功读数的时间戳。移出设备时立即关闭通道，闲置 15 秒后助手也会自行退出。

## 更新边界

启动时检查 Gitee 与 GitHub，选择版本较高的一方，同版且附件完整时优先 Gitee。网络更新检查 SHA-256、Ed25519 签名和应用内容。本地文件更新需要 ZIP 与同名 .zip.sig。安装前复查应用标识、版本、CPU 架构、最低系统及代码签名。完成采集与导出、确认重启后，独立助手等待原进程退出，在同一卷交换应用。新版启动失败时交换回旧版并记录错误。

更新和部分构建脚本改自 XPinPerfTest，相关许可文本保存在 LICENSE-XPinPerfTest.txt。
