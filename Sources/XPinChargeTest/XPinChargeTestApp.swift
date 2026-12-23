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
        Window("XPinChargeTest", id: "dashboard") {
            ContentView()
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 828)
    }
}

/// 退出前确认：测试进行中退出会中断采集（草稿保留可恢复），需用户确认
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// 由 ContentView 注入"当前是否处于测试中"
    static var isTesting: (() -> Bool)?

    static var cleanup: (@MainActor () async -> Void)?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let testing = AppDelegate.isTesting?() ?? false
        guard testing else { return finish(sender) }
        let alert = NSAlert()
        alert.messageText = "测试仍在进行"
        alert.informativeText = "退出将中断当前测试。已采集的数据会作为草稿保留，下次启动时可以恢复。\n确定要退出吗？"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "退出")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn ? finish(sender) : .terminateCancel
    }

    private func finish(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let cleanup = Self.cleanup else { return .terminateNow }
        Task { @MainActor in
            await cleanup()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
