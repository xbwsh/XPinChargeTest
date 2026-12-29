#if DEBUG
import AppKit

/// 端到端自动验证（仅当环境变量 XPINCHARGETEST_AUTOTEST=1 时启用）。
///
/// 通过应用内键盘事件触发真实按钮（扫描 → 开始 → 采样 → 结束 → 导出），
/// 并在保存面板的模态循环内自动确认每一个 NSSavePanel，用于验证导出流程不会卡住。
/// 正常启动时不执行任何操作。
@MainActor
final class AutoTest {
    static let shared = AutoTest()

    nonisolated private static let logURL = URL(fileURLWithPath: "/tmp/xpinchargetest_autotest.log")
    nonisolated private static let exportDir = URL(fileURLWithPath: "/tmp/xpinchargetest_export")
    nonisolated private static let logLock = NSLock()

    nonisolated static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["XPINCHARGETEST_AUTOTEST"] == "1"
    }

    /// 线程安全日志（主线程与模态定时器都可能调用）；非自动验证模式下不写任何文件
    nonisolated static func log(_ text: String) {
        guard isEnabled else { return }
        let line = "[\(Date().formatted(date: .omitted, time: .standard))] \(text)\n"
        guard let data = line.data(using: .utf8) else { return }
        logLock.lock()
        defer { logLock.unlock() }
        if FileManager.default.fileExists(atPath: logURL.path),
           let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: logURL)
        }
    }

    nonisolated static func csvFiles() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: exportDir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension.lowercased() == "csv" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// 在保存面板的模态循环内安排自动确认（仅在自动验证模式下生效）。
    /// 使用 RunLoop 定时器而非 Task，因为 runModal 期间主线程处于模态循环，
    /// Swift Concurrency 的 MainActor 任务无法得到调度。
    nonisolated static func schedulePanelConfirm(_ panel: NSSavePanel) {
        guard isEnabled else { return }
        // NSSavePanel 在 macOS 13+ 由独立进程渲染，进程内辅助功能树也拿不到按钮；
        // 但 panel.url 在 runModal 之前已由 directoryURL + 文件名组合好，
        // 因此用 NSApp.stopModal(withCode: .OK) 结束模态循环即可模拟点击“存储”。
        let timer = Timer(timeInterval: 1.0, repeats: false) { _ in
            log("auto-confirm: stopModal(.OK) url=\(panel.url?.path ?? "nil")")
            NSApp.stopModal(withCode: .OK)
        }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
    }

    func startIfNeeded() {
        guard Self.isEnabled else { return }
        Task { @MainActor in await self.run() }
    }

    // MARK: - 键盘事件

    private func sendKey(_ chars: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.title.contains("XPin ChargeTest") })
                ?? NSApp.windows.first(where: { $0.isVisible }) else {
            Self.log("sendKey: 找不到窗口")
            return
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let timestamp = ProcessInfo.processInfo.systemUptime
        for type in [NSEvent.EventType.keyDown, NSEvent.EventType.keyUp] {
            if let event = NSEvent.keyEvent(
                with: type,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: timestamp,
                windowNumber: window.windowNumber,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false,
                keyCode: keyCode
            ) {
                NSApp.sendEvent(event)
            }
        }
    }

    // MARK: - 主流程

    private func run() async {
        try? FileManager.default.removeItem(at: Self.logURL)
        Self.log("AUTOTEST begin")

        // 等待首次扫描完成
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        Self.logWindows("initial")

        // ⌘R 扫描
        sendKey("r", keyCode: 15, modifiers: .command)
        Self.log("sent Cmd+R")
        try? await Task.sleep(nanoseconds: 4_000_000_000)

        // 手动连接：自动验证模式下由 ContentView 程序化触发 connectDevice（与「连接」按钮同一路径）
        if ProcessInfo.processInfo.environment["XPINCHARGETEST_AUTOTEST_CONNECT"] == "1" {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
        }

        // ⌘↩ 开始
        sendKey("\r", keyCode: 36, modifiers: .command)
        Self.log("sent Cmd+Return")
        let sampleSeconds = Double(ProcessInfo.processInfo.environment["XPINCHARGETEST_AUTOTEST_SECONDS"] ?? "12") ?? 12
        try? await Task.sleep(nanoseconds: UInt64(sampleSeconds * 1_000_000_000))
        Self.log("sampling wait \(Int(sampleSeconds))s done")

        // 结束只保存历史记录，导出由另一个快捷键触发。
        sendKey("\r", keyCode: 36, modifiers: [.command, .shift])
        Self.log("sent Cmd+Shift+Return")
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let before = Self.csvFiles().count
        sendKey("e", keyCode: 14, modifiers: .command)
        Self.log("sent Cmd+E")

        // 轮询导出结果：每个设备一个保存面板，自动确认后写入一个 CSV
        var lastCount = before
        var stableSince = Date()
        let deadline = Date().addingTimeInterval(45)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 500_000_000)
            let count = Self.csvFiles().count
            if count != lastCount {
                lastCount = count
                stableSince = Date()
                Self.log("csv count -> \(count): \(Self.csvFiles().map(\.lastPathComponent))")
            } else if count > before, Date().timeIntervalSince(stableSince) > 4.0 {
                break
            }
        }
        Self.log("AUTOTEST done exported=\(lastCount - before) files=\(Self.csvFiles().map(\.lastPathComponent))")
    }

    private static func logWindows(_ tag: String) {
        let info = NSApp.windows.map { w -> String in
            "\(type(of: w))|title=\(w.title)|visible=\(w.isVisible)|modal=\(w.isModalPanel)"
        }.joined(separator: " ; ")
        log("windows[\(tag)]: \(info)")
    }
}

#endif
