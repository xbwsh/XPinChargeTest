import Foundation
import AppKit
import UniformTypeIdentifiers

enum CSVExportError: LocalizedError {
    case cancelled
    case noData

    var errorDescription: String? {
        switch self {
        case .cancelled: return "已取消导出"
        case .noData: return "没有可导出的数据"
        }
    }
}

/// 待导出的数据载荷：只包含数据，不触碰 UI，可在任意线程准备
struct CSVExportPayload {
    let session: TestSession
    let fileName: String
    let message: String
}

final class CSVExporter {
    static let shared = CSVExporter()
    private init() {}

    /// 按设备准备导出载荷（文件名与提示中带电量百分比），不弹面板
    func devicePayload(_ session: TestSession, deviceID: String, groupedSamples: [BatterySample]? = nil) -> Result<CSVExportPayload, Error> {
        let samples = groupedSamples ?? session.samples.filter { $0.deviceID == deviceID }
        guard !samples.isEmpty else { return .failure(CSVExportError.noData) }

        // 兼容曾把缓存当作有效值的旧记录。只跳过同一设备重复的采集时间戳。
        var previous: Date?
        let valid = samples.filter { sample in
            guard sample.hasValidLevel else { return false }
            guard let update = sample.deviceLastUpdate else { return true }
            defer { previous = update }
            return previous != update
        }
        let startLevel = valid.first?.batteryLevel
        let endLevel = valid.last?.batteryLevel
        let deviceName = samples.first?.deviceName ?? deviceID

        let percentHint: String
        if let start = startLevel, let end = endLevel {
            percentHint = start == end ? "\(start)%" : "\(start)% → \(end)%"
        } else {
            percentHint = "无有效电量"
        }

        let safeName = deviceName
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\n", with: "_")
        // 命名规则：25℃_机型_电量.csv（电量为最后一个有效电量百分比；无有效读数时记 NA）
        let levelPart = endLevel.map(String.init) ?? "NA"
        let fileName = "25℃_\(safeName)_\(levelPart).csv"
        let message = "设备：\(deviceName)　电量：\(percentHint)　有效样本：\(valid.count) 条"

        let deviceSession = TestSession(
            id: session.id,
            startedAt: session.startedAt,
            endedAt: session.endedAt,
            durationSeconds: session.durationSeconds,
            sourceID: session.sourceID,
            deviceIDs: [deviceID],
            samples: valid
        )
        return .success(CSVExportPayload(session: deviceSession, fileName: fileName, message: message))
    }

    /// 在主线程弹出保存面板、在后台线程写文件。
    /// - 主动激活 App，避免面板被其他窗口遮挡而看起来"卡住"；
    /// - 写文件放在 detached 任务中，大会话也不会阻塞主线程；
    /// - 调用方在连续导出多个设备时，应在两次调用之间留出间隔（delayNanoseconds）。
    @MainActor
    func exportInteractive(_ payload: CSVExportPayload, delayNanoseconds: UInt64 = 0) async -> Result<URL, Error> {
        if delayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: delayNanoseconds)
        }
        guard let url = runSavePanel(for: payload) else {
            return .failure(CSVExportError.cancelled)
        }
        do {
            try await writeAsync(payload, to: url)
            return .success(url)
        } catch {
            return .failure(error)
        }
    }

    /// 后台计算 CSV 文本并写入磁盘
    func writeAsync(_ payload: CSVExportPayload, to url: URL) async throws {
        let csv = await Task.detached(priority: .userInitiated) { [self] in
            "\u{FEFF}" + csvText(for: payload.session)
        }.value
        try await Task.detached(priority: .userInitiated) {
            try csv.write(to: url, atomically: true, encoding: .utf8)
        }.value
    }

    @MainActor
    private func runSavePanel(for payload: CSVExportPayload) -> URL? {
        let panel = NSSavePanel()
        panel.title = "导出充电测试数据"
        panel.nameFieldStringValue = payload.fileName
        panel.allowedContentTypes = [UTType.commaSeparatedText]
        panel.canCreateDirectories = true
        panel.showsTagField = false
        panel.message = payload.message

        if let lastDir = UserDefaults.standard.string(forKey: "lastExportDirectory"),
           !lastDir.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: lastDir)
        }

        // 确保面板出现在最前，避免 runModal 等待一个被遮挡的窗口
        NSApp.activate(ignoringOtherApps: true)
        // 自动验证模式：在模态循环内自动确认保存面板（正常运行时为空操作）
#if DEBUG
        AutoTest.schedulePanelConfirm(panel)
#endif
        // 应用级模态，避免 SwiftUI 窗口持有方式差异导致 sheet 无法弹出
        let response = panel.runModal()
#if DEBUG
        if AutoTest.isEnabled { panel.orderOut(nil) }
#endif
        guard response == .OK, let url = panel.url else { return nil }

        UserDefaults.standard.set(url.deletingLastPathComponent().path, forKey: "lastExportDirectory")
        return url
    }

    /// 导出格式：第一列时间（yyyy/M/d HH:mm:ss），第二列电量百分比（整数），无表头。
    /// 设备离线产生的无效读数（电量 -1）不写入，避免污染电量列。
    func csvText(for session: TestSession) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy/M/d HH:mm:ss"

        let rows = session.samples.compactMap { sample -> String? in
            guard sample.hasValidLevel else { return nil }
            return "\(formatter.string(from: sample.timestamp)),\(sample.batteryLevel)"
        }
        return rows.isEmpty ? "" : rows.joined(separator: "\r\n") + "\r\n"
    }
}
