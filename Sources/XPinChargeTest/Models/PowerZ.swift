import Foundation

/// The identifier belongs to one USB attachment, never to a phone. Replugging
/// the same port must not silently associate a replacement meter with a test.
struct PowerZMeter: Identifiable, Equatable, Sendable {
    let id: String
    let port: String
    var title: String { "KM003C · USB \(port)" }

    static func devices(from text: String) -> [Self] {
        var seen = Set<String>()
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(separator: "\t")
            guard fields.count == 2, let session = UInt64(fields[0]), session != 0,
                  fields[1].count <= 40, fields[1].allSatisfy({ "0123456789.-".contains($0) }),
                  seen.insert(String(session)).inserted else { return nil }
            return Self(id: String(session), port: String(fields[1]))
        }.sorted { $0.port.localizedStandardCompare($1.port) == .orderedAscending }
    }
}

/// Each pair comes from a single ADC report. Only the instantaneous pair is
/// integrated. The slower Vbus_ori_avg / Ibus_ori_avg pair is for comparison.
struct PowerZReading: Codable, Equatable, Sendable {
    let microvolts, microamps, averageMicrovolts, averageMicroamps: Int32
    var volts: Double { Double(microvolts) / 1e6 }
    var amps: Double { Double(microamps) / 1e6 }
    var watts: Double { volts * amps }
    var meterWatts: Double { Double(averageMicrovolts) * Double(averageMicroamps) / 1e12 }

    init?(_ reply: String) {
        let fields = reply.split(separator: " ")
        guard fields.count == 4, let v = Int32(fields[0]), let i = Int32(fields[1]),
              let av = Int32(fields[2]), let ai = Int32(fields[3]),
              (0...60_000_000).contains(v), (-20_000_000...20_000_000).contains(i),
              (0...60_000_000).contains(av), (-20_000_000...20_000_000).contains(ai) else { return nil }
        (microvolts, microamps, averageMicrovolts, averageMicroamps) = (v, i, av, ai)
    }
}

struct PowerZSample: Codable, Equatable, Sendable {
    let deviceID: String
    let port: String
    var segment: Int
    let timestamp: Date
    var elapsedSeconds: Double
    let reading: PowerZReading

    // Build 15 wrote no interval and sampled at 10 Hz. Keep its 180 ms
    // discontinuity threshold when decoding an old session or journal.
    static let periodMS = 1_000
    var intervalMS: Int? = PowerZSample.periodMS
    // Only set on the edited view. The saved raw stream keeps its original segments.
    var originalSegment: Int? = nil
    var halfInterval: Double { intervalMS == 1_000 ? 0.5 : 0.05 }
    private var gapLimit: Double { intervalMS == 1_000 ? 1.5 : 0.18 }

    func followsCut(after prior: Self) -> Bool {
        guard let originalSegment, originalSegment == prior.originalSegment else { return false }
        let dt = elapsedSeconds - prior.elapsedSeconds
        return deviceID == prior.deviceID && port == prior.port && segment != prior.segment &&
            intervalMS == prior.intervalMS && dt > 0 && dt <= gapLimit && timestamp > prior.timestamp
    }

    func contiguous(after prior: Self) -> Bool {
        let dt = elapsedSeconds - prior.elapsedSeconds
        let wall = timestamp.timeIntervalSince(prior.timestamp)
        return deviceID == prior.deviceID && port == prior.port && segment == prior.segment &&
            intervalMS == prior.intervalMS && dt > 0 && dt <= gapLimit && wall > 0 && wall <= gapLimit
    }
}

struct PowerZSummary {
    private(set) var count = 0
    private(set) var last: PowerZSample?
    private(set) var peak: PowerZSample?
    private(set) var minimumWatts: Double?
    private(set) var measuredSeconds = 0.0
    private var joules = 0.0
    var averageWatts: Double? { measuredSeconds > 0 ? joules / measuredSeconds : nil }
    var wattHours: Double? { measuredSeconds > 0 ? joules / 3600 : nil }

    mutating func append(_ sample: PowerZSample) {
        if let last, sample.contiguous(after: last) {
            let dt = sample.elapsedSeconds - last.elapsedSeconds
            measuredSeconds += dt
            joules += dt * (sample.reading.watts + last.reading.watts) / 2
        }
        if peak == nil || sample.reading.watts > (peak?.reading.watts ?? 0) { peak = sample }
        minimumWatts = min(minimumWatts ?? sample.reading.watts, sample.reading.watts)
        last = sample
        count += 1
    }
}

/// Keep all original samples for statistics, export and hover. The chart
/// retains each time bucket's endpoints and extrema in chronological order.
struct PowerZTrace {
    private(set) var rows: [PowerZSample]
    private(set) var summary: PowerZSummary

    init(_ rows: [PowerZSample] = []) {
        self.rows = rows
        summary = rows.reduce(into: PowerZSummary()) { $0.append($1) }
    }

    mutating func append(_ row: PowerZSample) {
        rows.append(row)
        summary.append(row)
    }

    private func boundary(_ predicate: (Double) -> Bool) -> Int {
        var lo = 0, hi = rows.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if predicate(rows[mid].elapsedSeconds) { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }

    func window(_ range: ClosedRange<Double>) -> ArraySlice<PowerZSample> {
        let start = boundary { $0 >= range.lowerBound }
        let end = boundary { $0 > range.upperBound }
        return rows[start..<end]
    }

    func selection(from a: Double, to b: Double) -> ClosedRange<Double> {
        let range = min(a,b)...max(a,b)
        let epsilon = max(1e-10, range.upperBound.ulp * 8)
        let selected = window((range.lowerBound - epsilon)...(range.upperBound + epsilon))
        guard let first = selected.first, let last = selected.last else { return range }
        return first.elapsedSeconds...last.elapsedSeconds
    }

    func nearest(_ time: Double, in visible: ClosedRange<Double>? = nil) -> PowerZSample? {
        let index = boundary { $0 >= time }
        let left = index > 0 ? rows[index - 1] : nil
        let right = index < rows.count ? rows[index] : nil
        let candidates = [left, right].compactMap { $0 }.filter { visible?.contains($0.elapsedSeconds) != false }
        guard let closest = candidates.min(by: { abs($0.elapsedSeconds - time) < abs($1.elapsedSeconds - time) })
        else { return nil }
        if let left, let right, right.contiguous(after: left), candidates.count == 2 { return closest }
        return abs(closest.elapsedSeconds - time) <= closest.halfInterval ? closest : nil
    }

    struct Point: Identifiable {
        let id: Int
        let line: Int
        let followsCut: Bool
        let time, value: Double
    }

    func points(_ key: KeyPath<PowerZReading, Double>, maxBuckets: Int = 650,
                visible: ClosedRange<Double>? = nil) -> [Point] {
        var output: [Point] = []
        // Include one neighbour on each side so the clipped trace reaches
        // both edges after a zoom. Always downsample the visible window.
        let slice = visible.map(window) ?? rows[...]
        let first = max(0, slice.startIndex - 1)
        let limit = min(rows.count, slice.endIndex + 1)
        let width = max(1, (limit - first) / max(maxBuckets, 1))
        var start = first, line = 0
        while start < limit {
            if start > first && !rows[start].contiguous(after: rows[start - 1]) { line += 1 }
            var end = start + 1, low = start, high = start
            while end < min(limit, start + width), rows[end].contiguous(after: rows[end - 1]) {
                let v = rows[end].reading[keyPath: key]
                if v < rows[low].reading[keyPath: key] { low = end }
                if v > rows[high].reading[keyPath: key] { high = end }
                end += 1
            }
            for i in [start, low, high, end - 1].sorted() where output.last?.id != i {
                let cut = i > first && i == start && rows[i].followsCut(after: rows[i - 1])
                output.append(Point(id: i, line: line, followsCut: cut, time: rows[i].elapsedSeconds,
                                    value: rows[i].reading[keyPath: key]))
            }
            start = end
        }
        return output
    }
}
