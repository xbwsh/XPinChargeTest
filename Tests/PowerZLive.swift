import Foundation

// Manual, opt-in smoke test. No phones, user records or settings are touched.
// Only a single explicitly attached KM003C is eligible.
@main struct PowerZLiveCheck {
    @MainActor static func main() async {
        do {
            guard (2...3).contains(CommandLine.arguments.count) else {
                throw CommandError.failed("用法：powerz-live <采集助手路径> [输出目录]")
            }
            try await run()
        } catch {
            FileHandle.standardError.write(Data("POWER-Z 检查失败：\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    @MainActor private static func run() async throws {
        let helper = URL(fileURLWithPath: CommandLine.arguments[1])
        let meter = PowerZMonitor(helper: helper)
        let listed = try await meter.discover()
        guard listed.count == 1, let selected = listed.first else {
            throw CommandError.failed("此测试需要且只能连接一只 KM003C。")
        }
        defer { meter.retain([]) }
        let id = "KM003C"
        try meter.bind(selected, to: id)
        try await Task.sleep(for: .milliseconds(1250))
        guard let first = meter.live[id]?.reading, meter.samples.isEmpty, meter.live[id]?.preview.count == 2 else {
            throw CommandError.failed(meter.live[id]?.issue ?? "未读到预览")
        }
        print("Preview", selected.title, first.volts, "V", first.amps, "A", first.watts, "W")
        let start = Date()
        meter.record(since: start, elapsed: 0)
        try await Task.sleep(for: .milliseconds(3350))
        meter.suspend(paused: true)
        let recorded = meter.samples.count
        let duration = Date().timeIntervalSince(start)
        try await Task.sleep(for: .milliseconds(350))
        guard meter.samples.count == recorded, meter.live[id]?.reading == nil, recorded == 4 else {
            throw CommandError.failed(meter.live[id]?.issue ?? "连续读取或暂停异常")
        }
        meter.record(since: Date(), elapsed: duration)
        try await Task.sleep(for: .milliseconds(2850))
        meter.suspend(paused: false)
        let rows = meter.samples
        let trace = PowerZTrace(rows)
        let live = meter.trace(for: id)
        let intervals = zip(rows, rows.dropFirst()).compactMap { a, b in
            a.segment == b.segment ? b.timestamp.timeIntervalSince(a.timestamp) : nil
        }
        guard rows.count == recorded + 3, live.rows == rows, intervals.count == 5,
              Set(rows.map { Int($0.elapsedSeconds) }).count == rows.count,
              intervals.allSatisfy({ (0.85...1.15).contains($0) }),
              live.summary.count == trace.summary.count, live.summary.wattHours == trace.summary.wattHours,
              !rows[recorded].contiguous(after: rows[recorded-1]), let mean = trace.summary.averageWatts,
              let peak = trace.summary.peak, let wh = trace.summary.wattHours else {
            throw CommandError.failed("恢复采样、断点或统计异常")
        }
        let session = TestSession(id: UUID(), startedAt: start, endedAt: Date(), durationSeconds: duration + 2.85,
                                  sourceID: "KM003C", deviceIDs: [id], samples: [], powerZ: rows)
        let payload = try CSVExporter.shared.devicePayload(session, deviceID: id).get()
        let text = CSVExporter.shared.csvText(for: payload.session)
        guard text.split(whereSeparator: \.isNewline).count == rows.count + 1 else {
            throw CommandError.failed("USB CSV 导出数量不一致")
        }
        if CommandLine.arguments.count == 3 {
            let folder = URL(fileURLWithPath: CommandLine.arguments[2])
            try await CSVExporter.shared.writeAsync(payload, to: folder.appendingPathComponent("KM003C.csv"))
            try JSONEncoder().encode(session).write(to: folder.appendingPathComponent("KM003C.json"))
        }
        print("Intervals (s)", intervals)
        print("PASS", rows.count, "readings · valid seconds", trace.summary.measuredSeconds,
              "mean", mean, "W · max", peak.reading.watts, "W · energy", wh, "Wh")
    }
}
