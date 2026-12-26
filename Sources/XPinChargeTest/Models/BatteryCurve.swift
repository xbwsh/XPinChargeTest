import Foundation

struct BatteryCurve: Identifiable {
    struct Point: Identifiable {
        let sample: BatterySample
        let segment: Int
        var id: UUID { sample.id }
    }

    let id: String
    let name: String
    let readings: [Point]
    let plotted: [Point]
    let duration: Double

    static func curves(for session: TestSession) -> [BatteryCurve] {
        Dictionary(grouping: session.samples, by: \.deviceID).map { key, rows in
            BatteryCurve(id: key, rows: rows, duration: session.durationSeconds)
        }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    private init(id: String, rows: [BatterySample], duration: Double) {
        self.id = id
        name = rows.first { !$0.deviceName.isEmpty && $0.deviceName != id }?.deviceName ?? "未知设备"
        self.duration = max(1, duration, rows.last?.elapsedSeconds ?? 0)
        var points: [Point] = []
        var visible: [Point] = []
        var segment = 0
        var previousUpdate: Date?
        for row in rows {
            // 旧版本可能在断线时重复使用同一个设备时间戳。
            guard row.hasValidLevel, row.deviceLastUpdate == nil || row.deviceLastUpdate != previousUpdate else {
                if points.last?.segment == segment { segment += 1 }
                continue
            }
            if let last = points.last, last.segment == segment,
               row.elapsedSeconds - last.sample.elapsedSeconds > 1.5 {
                segment += 1
            }
            previousUpdate = row.deviceLastUpdate
            let point = Point(sample: row, segment: segment)
            points.append(point)
            // 水平线只需首尾两个点，悬停时仍查询原始读数。
            if visible.count >= 2, visible[visible.count - 2].segment == segment,
               visible[visible.count - 2].sample.batteryLevel == row.batteryLevel,
               visible.last?.sample.batteryLevel == row.batteryLevel {
                visible.removeLast()
            }
            visible.append(point)
        }
        readings = points
        plotted = visible
    }

    func nearest(to time: Double) -> BatterySample? {
        var left = 0, right = readings.count
        while left < right {
            let mid = (left + right) / 2
            if readings[mid].sample.elapsedSeconds < time { left = mid + 1 } else { right = mid }
        }
        if left < readings.count, readings[left].sample.elapsedSeconds - time <= 0.1 { return readings[left].sample }
        if left > 0, time - readings[left - 1].sample.elapsedSeconds <= 0.1 { return readings[left - 1].sample }
        guard left > 0, left < readings.count, readings[left-1].segment == readings[left].segment else { return nil }
        let before = readings[left-1].sample, after = readings[left].sample
        return time - before.elapsedSeconds < after.elapsedSeconds - time ? before : after
    }
}

/// 分图和同图都使用整场测试的坐标范围，避免缩放差异造成误判。
struct BatteryCurveScale {
    let duration: Double
    let ticks: [Int]

    init(_ curves: [BatteryCurve]) {
        duration = curves.map(\.duration).max() ?? 1
        let levels = curves.lazy.flatMap(\.plotted).map(\.sample.batteryLevel)
        let low = levels.min() ?? 0
        let high = levels.max() ?? 100
        let step = [1, 2, 5, 10, 15, 20, 25].first { $0 * 4 >= high - low + 2 } ?? 25
        let centered = Int((Double(low + high) / Double(2 * step)).rounded()) * step - 2 * step
        let base = min(100 - 4 * step, low, max(0, high - 4 * step, centered))
        ticks = (0...4).map { base + $0 * step }
    }

    var timeTicks: [Double] {
        let intervals: [Double] = [1, 2, 5, 10, 15, 20, 30, 45, 60, 90, 120, 180, 300, 600, 900,
                                   1200, 1800, 2700, 3600, 5400, 7200, 10800, 14400, 21600, 43200]
        let step = intervals.first { $0 * 6 >= duration } ?? ceil(duration / 21600) * 3600
        return Array(stride(from: 0.0, through: duration, by: step))
    }
}
