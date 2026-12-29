import Foundation
import XPinCore

extension HistoryEntry {
    var analysisRecord: AnalysisRecord {
        AnalysisRecord(id: id, name: deviceNames, date: startedAt, subtitle: subtitle,
                       duration: durationSeconds, revision: String(sampleCount)) {
            let session = try await SessionStore.shared.load(id)
            return try await session.analysisRuns(thermal: SessionStore.shared.thermal(id))
        }
    }
}

extension TestSession {
    /// Use the same edit mapping and continuity tests as the saved chart and
    /// power integrator. No requirement that a meter and battery share a tick.
    nonisolated func analysisRuns(thermal: ThermalRecord? = nil) async throws -> [AnalysisRun] {
        try Task.checkCancellation()
        let curves = BatteryCurve.curves(for: self)
        let meters = Dictionary(grouping: retainedPower, by: \.deviceID)
        let ids = curves.map(\.id) + meters.keys.filter { id in !curves.contains { $0.id == id } }.sorted()
        var output: [AnalysisRun] = []
        for id in ids {
            try Task.checkCancellation()
            let curve = curves.first { $0.id == id }
            var level = AnalysisTrace(.level), watts = AnalysisTrace(.usbPower)
            var volts = AnalysisTrace(.voltage), amps = AnalysisTrace(.current)
            var segment: Int?
            for point in curve?.readings ?? [] {
                level.append(Double(point.sample.batteryLevel), at: point.sample.elapsedSeconds,
                             split: point.segment != segment)
                segment = point.segment
            }
            var prior: PowerZSample?
            for p in meters[id] ?? [] {
                let split = prior.map { !p.contiguous(after: $0) } ?? true
                let limit = p.intervalMS == 1_000 ? 1.5 : 0.18
                watts.append(p.reading.watts, at: p.elapsedSeconds, split: split, maxGap: limit)
                volts.append(p.reading.volts, at: p.elapsedSeconds, split: split, maxGap: limit)
                amps.append(p.reading.amps, at: p.elapsedSeconds, split: split, maxGap: limit)
                prior = p
            }
            guard !level.points.isEmpty || !watts.points.isEmpty else { continue }
            var notes: [String] = []
            if level.points.isEmpty { notes.append("无电量读数") }
            if watts.points.isEmpty { notes.append("无 USB 功率读数") }
            if timeline.duration(durationSeconds, for: id) < durationSeconds { notes.append("已剪辑") }
            let source = curve?.readings.first?.sample.sourceID ?? ""
            let platform = ["adb":"Android", "hdc":"鸿蒙", "libimobiledevice":"iOS"][source]
            let port = meters[id]?.first?.port
            let title = curve?.name ?? port.map { "KM003C · USB \($0)" } ?? "未知设备"
            let detail = [platform, port.map { "POWER-Z · USB \($0)" },
                          startedAt.formatted(date: .numeric, time: .standard)].compactMap { $0 }.joined(separator: " · ")
            output.append(try AnalysisRun(kind: .charging, title: title, detail: detail, duration: duration(for: id),
                                          traces: [level, watts, volts, amps], notes: notes))
        }
        if let thermal {
            // One camera track per test, irrespective of how many phones were monitored.
            let title = "充电测试 · " + startedAt.formatted(date: .abbreviated, time: .standard)
            output += try await thermal.analysisRuns(kind: .charging, duration: durationSeconds, name: title)
        }
        guard !output.isEmpty else { throw AnalysisError("此记录没有有效电量或 USB 读数") }
        return output
    }
}
