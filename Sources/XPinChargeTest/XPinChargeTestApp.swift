import XPinCore
import SwiftUI
import AppKit

@main
struct XPinChargeTestApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        let defaults = UserDefaults.standard
        let key = "lastExportDirectory"
        if defaults.object(forKey: key) == nil,
           let value = defaults.persistentDomain(forName: "com.chargetest.macos")?[key] as? String {
            defaults.set(value, forKey: key)
        }
    }

    var body: some Scene {
        Window("XPin ChargeTest", id: "dashboard") {
            ContentView().background(CaptureWindowHandler())
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 828)
        CaptureMenu("充电测试", systemImage: "battery.100.bolt")
    }
}

/// 退出前确认：测试进行中退出会中断采集（草稿保留可恢复），需用户确认
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var handlingFiles: (() -> Bool)?
    static var cleanup: (@MainActor () -> Task<Void, Never>)?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        CaptureBackground.shared.phase == .idle
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        !CaptureBackground.shared.reopen()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let background = CaptureBackground.shared
        if Self.handlingFiles?() == true || background.phase == .saving {
            let alert = NSAlert()
            alert.messageText = "请等待保存或导出完成后再退出"
            alert.runModal()
            return .terminateCancel
        }
        if background.phase != .idle && !background.confirmQuit(
            title: "停止充电测试并退出？",
            message: "已采集的数据会作为草稿保留，下次启动时可以恢复。",
            action: "停止测试并退出"
        ) { return .terminateCancel }
        guard let cleanup = Self.cleanup else { return .terminateNow }
        return background.terminate { cleanup() }
    }
}
