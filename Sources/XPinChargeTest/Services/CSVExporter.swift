import Foundation
import AppKit
import UniformTypeIdentifiers

enum CSVExportError: LocalizedError {
    case cancelled
    case noData
    case duplicateDestination

    var errorDescription: String? {
        switch self {
        case .cancelled: return "已取消导出"
        case .duplicateDestination: return "该文件已用于本批次的其他设备，已停止导出以避免覆盖。请另选文件名。"
        case .noData: return "没有可导出的数据"
        }
    }
}

/// 待导出的数据载荷：只包含数据，不触碰 UI，可在任意线程准备
struct CSVExportPayload {
    let session: TestSession
    var fileName: String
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

    /// 取消任一保存面板即结束本批次。只有写入成功的设备才会更新导出记录。
    @MainActor
    func exportDevices(_ session: TestSession,
                       destination: ((CSVExportPayload) -> URL?)? = nil,
                       writing: (String?) -> Void,
                       saved: (Int, Int, String, URL) -> Void) async throws {
        let grouped = await Task.detached(priority: .userInitiated) {
            Dictionary(grouping: session.samples, by: \.deviceID)
        }.value
        let ids = session.deviceIDs.filter { grouped[$0] != nil }
            + grouped.keys.filter { !session.deviceIDs.contains($0) }.sorted()
        guard !ids.isEmpty else { throw CSVExportError.noData }
        let choose = destination ?? runSavePanel
        var names = Set<String>()
        var destinations = Set<String>()
        for (index, id) in ids.enumerated() {
            var payload = try await Task.detached(priority: .userInitiated) { [self] in
                try devicePayload(session, deviceID: id, groupedSamples: grouped[id]).get()
            }.value
            let stem = (payload.fileName as NSString).deletingPathExtension
            var suffix = 2
            while !names.insert(payload.fileName.lowercased()).inserted {
                payload.fileName = "\(stem)_\(suffix).csv"
                suffix += 1
            }
            // 给前一个保存面板留出关闭动画时间。
            if index > 0 { try await Task.sleep(nanoseconds: 350_000_000) }
            try Task.checkCancellation()
            guard let url = choose(payload) else { throw CSVExportError.cancelled }
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
            guard destinations.insert(path).inserted else { throw CSVExportError.duplicateDestination }
            names.insert(url.lastPathComponent.lowercased())
            let name = grouped[id]?.first?.deviceName ?? id
            writing("正在导出 \(index + 1)/\(ids.count)：\(name)")
            defer { writing(nil) }
            try await writeAsync(payload, to: url)
            saved(index, ids.count, name, url)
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
