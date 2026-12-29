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
    var session: TestSession
    var fileName: String
    let message: String
}

final class CSVExporter {
    static let shared = CSVExporter()
    private init() {}

    /// 按设备准备导出载荷（文件名与提示中带电量百分比），不弹面板
    func devicePayload(_ session: TestSession, deviceID: String, groupedSamples: [BatterySample]? = nil,
                       groupedPower: [PowerZSample]? = nil) -> Result<CSVExportPayload, Error> {
        let samples = groupedSamples ?? session.retainedSamples.filter { $0.deviceID == deviceID }
        let power = groupedPower ?? session.retainedPower.filter { $0.deviceID == deviceID }

        // 兼容曾把缓存当作有效值的旧记录。只跳过同一设备重复的采集时间戳。
        var previous: Date?
        let valid = samples.filter { sample in
            guard sample.hasValidLevel else { return false }
            guard let update = sample.deviceLastUpdate else { return true }
            defer { previous = update }
            return previous != update
        }
        guard !valid.isEmpty || !power.isEmpty else { return .failure(CSVExportError.noData) }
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
        var message = "设备：\(deviceName)　电量：\(percentHint)　有效样本：\(valid.count) 条"

        if !power.isEmpty { message += "　POWER-Z：\(power.count) 条" }
        let deviceSession = TestSession(
            id: session.id,
            startedAt: session.startedAt,
            endedAt: session.endedAt,
            durationSeconds: session.duration(for: deviceID),
            sourceID: session.sourceID,
            deviceIDs: [deviceID],
            samples: valid, powerZ: power.isEmpty ? nil : power
        )
        return .success(CSVExportPayload(session: deviceSession, fileName: fileName, message: message))
    }

    /// 取消任一保存面板即结束本批次。只有写入成功的设备才会更新导出记录。
    /// 返回没有有效电量或电表数据、已跳过的设备名。
    @MainActor
    @discardableResult
    func exportDevices(_ session: TestSession,
                       destination: ((CSVExportPayload) -> URL?)? = nil,
                       writing: (String?) -> Void,
                       saved: (Int, Int, String, URL) -> Void) async throws -> [String] {
        let (grouped, metered, ids, skipped) = await Task.detached(priority: .userInitiated) {
            let grouped = Dictionary(grouping: session.retainedSamples, by: \.deviceID)
            let metered = Dictionary(grouping: session.retainedPower, by: \.deviceID)
            let recorded = Set(grouped.keys).union(metered.keys)
            let ordered = session.deviceIDs + recorded.subtracting(session.deviceIDs).sorted()
            var ids: [String] = [], skipped: [String] = []
            for id in ordered {
                if metered[id] != nil || grouped[id]?.contains(where: \.hasValidLevel) == true {
                    ids.append(id)
                } else {
                    skipped.append(grouped[id]?.first?.deviceName ?? id)
                }
            }
            return (grouped, metered, ids, skipped)
        }.value
        guard !ids.isEmpty else { throw CSVExportError.noData }
        var names = Set<String>()
        var destinations = Set<String>()
        for (index, id) in ids.enumerated() {
            var payload = try await Task.detached(priority: .userInitiated) { [self] in
                try devicePayload(session, deviceID: id, groupedSamples: grouped[id] ?? [],
                                  groupedPower: metered[id] ?? []).get()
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
            let selected: URL?
            if let destination { selected = destination(payload) }
            else { selected = runSavePanel(&payload) }
            guard let url = selected else { throw CSVExportError.cancelled }
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
            guard destinations.insert(path).inserted else { throw CSVExportError.duplicateDestination }
            names.insert(url.lastPathComponent.lowercased())
            let name = grouped[id]?.first?.deviceName ?? id
            writing("正在导出 \(index + 1)/\(ids.count)：\(name)")
            defer { writing(nil) }
            try await writeAsync(payload, to: url)
            saved(index, ids.count, name, url)
        }
        return skipped
    }

    /// 后台计算 CSV 文本并写入磁盘
    func writeAsync(_ payload: CSVExportPayload, to url: URL) async throws {
        try await Task.detached(priority: .userInitiated) { [self] in
            let csv = csvText(for: payload.session)
            guard !csv.isEmpty else { throw CSVExportError.noData }
            try ("\u{FEFF}" + csv).write(to: url, atomically: true, encoding: .utf8)
        }.value
    }

    @MainActor
    private func runSavePanel(_ payload: inout CSVExportPayload) -> URL? {
        let panel = NSSavePanel()
        panel.title = "导出充电测试数据"
        panel.nameFieldStringValue = payload.fileName
        panel.allowedContentTypes = [UTType.commaSeparatedText]
        panel.canCreateDirectories = true
        panel.showsTagField = false
        panel.message = payload.message
        let includeMeter = NSButton(checkboxWithTitle: "包含 POWER-Z 明细（带表头，按实测时间分行）", target: nil, action: nil)
        if payload.session.hasPowerZ {
            includeMeter.state = .on
            includeMeter.isEnabled = !payload.session.samples.isEmpty
            includeMeter.sizeToFit()
            panel.accessoryView = includeMeter
        }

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

        if payload.session.hasPowerZ && includeMeter.state == .off { payload.session.powerZ = nil }
        UserDefaults.standard.set(url.deletingLastPathComponent().path, forKey: "lastExportDirectory")
        return url
    }

    /// 未绑定表或取消勾选时保留原始两列格式。第一列时间（yyyy/M/d HH:mm:ss），第二列电量百分比（整数），无表头。
    /// 设备离线产生的无效读数（电量 -1）不写入，避免污染电量列。
    func csvText(for session: TestSession) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let power = session.retainedPower
        if !power.isEmpty {
            // Both sources run independently. Preserve each actual capture
            // time, including legacy 10 Hz data, without filling gaps.
            formatter.dateFormat = "yyyy/M/d HH:mm:ss.SSS"
            let locale = Locale(identifier: "en_US_POSIX")
            func number(_ value: Double) -> String { String(format: "%.6f", locale: locale, value) }
            var result = "时间,测试用时_s,电量_%,USB电压_V,USB电流_A,USB功率_W,仪表平均电压_V,仪表平均电流_A,原上位机功率_W,采样段,USB端口\r\n"
            var index = 0
            var previous: PowerZSample?
            var segment = 0
            func emit(_ item: PowerZSample) {
                // Export actual integration boundaries, including missed
                // legacy 10 Hz ticks within a single recorded segment.
                if previous.map({ item.contiguous(after: $0) }) != true { segment += 1 }
                previous = item
                let r = item.reading
                result += [formatter.string(from: item.timestamp), number(item.elapsedSeconds), "",
                           number(r.volts), number(r.amps), number(r.watts),
                           number(Double(r.averageMicrovolts) / 1e6), number(Double(r.averageMicroamps) / 1e6),
                           number(r.meterWatts), String(segment), "USB " + item.port]
                    .joined(separator: ",") + "\r\n"
            }
            for sample in session.retainedSamples where sample.hasValidLevel {
                while index < power.count && power[index].elapsedSeconds <= sample.elapsedSeconds {
                    emit(power[index])
                    index += 1
                }
                result += "\(formatter.string(from: sample.timestamp)),\(number(sample.elapsedSeconds)),\(sample.batteryLevel),,,,,,,,\r\n"
            }
            for row in power[index...] { emit(row) }
            return result
        }
        formatter.dateFormat = "yyyy/M/d HH:mm:ss"

        let rows = session.retainedSamples.compactMap { sample -> String? in
            guard sample.hasValidLevel else { return nil }
            return "\(formatter.string(from: sample.timestamp)),\(sample.batteryLevel)"
        }
        return rows.isEmpty ? "" : rows.joined(separator: "\r\n") + "\r\n"
    }
}
