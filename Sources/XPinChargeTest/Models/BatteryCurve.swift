import Foundation

struct BatteryCurve: Identifiable {
    struct Point: Identifiable {
        let sample: BatterySample
        let segment: Int
        var id: UUID { sample.id }
    }

    let id: String
    private(set) var name: String
    private(set) var readings = [Point]()
    private(set) var plotted = [Point]()
    private(set) var duration: Double
    private var segment = 0
    private var previousUpdate: Date?

    init(id: String, name: String, duration: Double = 1) {
        self.id = id
        self.name = name
        self.duration = max(1, duration)
    }

    static func curves(for session: TestSession) -> [BatteryCurve] {
        let edits = session.timeline
        return Dictionary(grouping: session.samples, by: \.deviceID).compactMap { key, rows -> BatteryCurve? in
            var curve = BatteryCurve(id: key, name: "未知设备", duration: session.duration(for: key))
            var retained = false
            for row in rows {
                guard let visible = edits.retained(row) else { curve.breakLine(); continue }
                retained = true
                curve.append(visible)
            }
            return retained ? curve : nil
        }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    mutating func breakLine() {
        if readings.last?.segment == segment { segment += 1 }
    }

    // Both live and saved charts consume the same retained measurements.
    // Compress only the drawing, keeping the actual times for inspection.
    mutating func append(_ row: BatterySample) {
        guard row.deviceID == id, row.elapsedSeconds.isFinite else { return }
        if name == "未知设备", !row.deviceName.isEmpty, row.deviceName != id { name = row.deviceName }
        duration = max(duration, row.elapsedSeconds)
        guard row.hasValidLevel, row.deviceLastUpdate == nil || row.deviceLastUpdate != previousUpdate,
              row.elapsedSeconds >= (readings.last?.sample.elapsedSeconds ?? 0) else {
            breakLine()
            return
        }
        if let last = readings.last, row.elapsedSeconds - last.sample.elapsedSeconds > 1.5 { breakLine() }
        previousUpdate = row.deviceLastUpdate
        let point = Point(sample: row, segment: segment)
        readings.append(point)
        if plotted.count >= 2, plotted[plotted.count - 2].segment == segment,
           plotted[plotted.count - 2].sample.batteryLevel == row.batteryLevel,
           plotted.last?.sample.batteryLevel == row.batteryLevel {
            plotted.removeLast()
        }
        plotted.append(point)
    }

    func window(_ range: ClosedRange<Double>) -> ArraySlice<Point> {
        func boundary(_ predicate: (Double) -> Bool) -> Int {
            var lo = 0, hi = readings.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if predicate(readings[mid].sample.elapsedSeconds) { hi = mid } else { lo = mid + 1 }
            }
            return lo
        }
        return readings[boundary { $0 >= range.lowerBound }..<boundary { $0 > range.upperBound }]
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
