import Foundation

/// Match the performance chart's scale and navigation. A USB meter can
/// also report reverse power, so zero may be inside or above the series.
struct PowerChartAxis: Equatable {
    let lower, upper: Double
    let ticks: [Double]

    init(_ summary: PowerZSummary) {
        let low = min(0, summary.minimumWatts ?? 0)
        let high = max(0, summary.peak?.reading.watts ?? 0)
        let range = high > low ? max(high - low, 0.1) : 5
        let unit = pow(10, floor(log10(range / 4)))
        let step = [1.0, 2, 2.5, 5, 10].map { $0 * unit }.first { $0 * 5 >= range } ?? unit * 10
        let bottom = Int(floor(low / step))
        let top = Int(ceil((high > low ? high : range) / step))
        let margin = Double(top - bottom) * step * 0.06
        lower = Double(bottom) * step - (bottom < 0 ? margin : 0)
        upper = Double(top) * step + (top > 0 ? margin : 0)
        ticks = (bottom...top).map { Double($0) * step }
    }

    func plotY(_ watts: Double, height: CGFloat) -> CGFloat {
        height * (upper - watts) / (upper - lower)
    }
}

/// Keep the two grips operable even for a three-second view of an hour-long recording.
struct ChartThumb {
    let left: CGFloat
    let width: CGFloat
    let secondsPerPoint: Double

    init(track: CGFloat, visible: ClosedRange<Double>, duration: Double) {
        guard track > 0, duration > visible.span else {
            left = 0
            width = max(0, track)
            secondsPerPoint = 0
            return
        }
        width = min(track, max(28, track * visible.span / duration))
        let travel = track - width
        left = travel * (visible.lowerBound / (duration - visible.span))
        secondsPerPoint = travel > 0 ? (duration - visible.span) / travel : 0
    }

    func drag(at x: CGFloat) -> ChartViewport.Drag {
        if abs(x - left) <= 9 { return .start }
        if abs(x - left - width) <= 9 { return .end }
        return .pan
    }
}

/// Each device owns its window. A view pinned at the right follows
/// new samples. Panning back to an earlier interval freezes that interval.
struct ChartViewport: Equatable, Sendable {
    private var interval: ClosedRange<Double>?
    private var followsLatest = false
    static let minimumSpan: Double = 3

    func visible(duration: Double) -> ClosedRange<Double> {
        guard let interval, duration > interval.span else { return 0...max(0, duration) }
        if followsLatest || interval.upperBound > duration { return (duration - interval.span)...duration }
        return interval
    }

    mutating func show(start: Double, length: Double, duration: Double) {
        let span = max(Self.minimumSpan, length)
        guard span < duration - 0.0001 else { self = Self(); return }
        let lower = min(max(0, start), duration - span)
        interval = lower...min(duration, lower + span)
        followsLatest = lower + span >= duration - 0.0001
    }

    mutating func zoom(factor: Double, anchor: Double, duration: Double) {
        guard factor.isFinite, factor > 0, duration > Self.minimumSpan else { return }
        let old = visible(duration: duration)
        let length = min(duration, max(Self.minimumSpan, old.span / factor))
        let position = min(1, max(0, anchor))
        show(start: old.lowerBound + (old.span - length) * position, length: length, duration: duration)
    }

    enum Drag: Equatable { case start, end, pan }

    mutating func drag(_ mode: Drag, from original: ClosedRange<Double>, by shift: Double, duration: Double) {
        switch mode {
        case .start:
            let lower = max(0, min(original.upperBound - Self.minimumSpan, original.lowerBound + shift))
            show(start: lower, length: original.upperBound - lower, duration: duration)
        case .end:
            let upper = min(duration, original.upperBound + shift)
            show(start: original.lowerBound, length: upper - original.lowerBound, duration: duration)
        case .pan:
            show(start: original.lowerBound + shift, length: original.span, duration: duration)
        }
    }

    static func ticks(in visible: ClosedRange<Double>) -> [Double] {
        let steps: [Double] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 14400, 28800, 86400]
        let step = steps.first { $0 * 5 >= visible.span } ?? max(86400, ceil(visible.span / 5))
        var result = [visible.lowerBound]
        var value = (floor(visible.lowerBound / step) + 1) * step
        while value < visible.upperBound - 0.0001 {
            result.append(value)
            value += step
        }
        return result
    }
}

extension ClosedRange where Bound == Double {
    var span: Double { upperBound - lowerBound }

    func time(at fraction: Double) -> Double {
        lowerBound + Swift.min(1, Swift.max(0, fraction)) * span
    }

    func fraction(at time: Double) -> Double {
        span > 0 ? (time - lowerBound) / span : 0
    }
}

func elapsedTimeText(_ seconds: Double) -> String {
    let total = max(0, Int(seconds.rounded()))
    let hours = total / 3600
    let minutes = (total % 3600) / 60
    let remainder = total % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, minutes, remainder)
    }
    return String(format: "%02d:%02d", minutes, remainder)
}

/// Pin the duration to the right edge, then fit selection times and regular ticks.
struct ChartTimeLabel {
    enum Kind { case tick, selection, duration }

    let text: String
    let center: CGFloat
    let width: CGFloat
    let kind: Kind

    private static let spacing: CGFloat = 5

    private func overlaps(_ other: Self) -> Bool {
        abs(center - other.center) < (width + other.width) / 2 + Self.spacing
    }

    static func layout(width: CGFloat, duration: Double, ticks: [Double], selection: ClosedRange<Double>?,
                       position: (Double) -> CGFloat?) -> [Self] {
        guard width > 0 else { return [] }
        func label(_ text: String, at x: CGFloat, kind: Kind, limit: CGFloat) -> Self {
            // Monospaced 11 pt time labels, with padding on the colored badges.
            let size = min(limit, CGFloat(text.count) * 7 + (kind == .selection ? 10 : 0))
            let center = min(limit - size / 2, max(size / 2, x))
            return Self(text: text, center: center, width: size, kind: kind)
        }

        let total = label(elapsedTimeText(duration), at: width, kind: .duration, limit: width)
        var labels = [total]
        let first = selection.flatMap { position($0.lowerBound) }
        let last = selection.flatMap { position($0.upperBound) }
        if let selection, let left = first, let right = last {
            // A selection ending at the last displayed second doubles as the
            // duration label. Otherwise keep its badges clear of the duration.
            let endText = elapsedTimeText(selection.upperBound)
            let sharesEnd = endText == total.text
            let limit = sharesEnd ? width : width - total.width - spacing
            guard limit > 0 else { return labels }
            if sharesEnd { labels.removeAll() }
            let start = label(elapsedTimeText(selection.lowerBound), at: left, kind: .selection, limit: limit)
            let end = label(endText, at: sharesEnd ? width : right, kind: .selection, limit: limit)
            if start.overlaps(end) || start.text == end.text {
                let text = start.text == end.text ? start.text : "\(start.text)–\(end.text)"
                labels.append(label(text, at: sharesEnd ? width : (left + right) / 2, kind: .selection, limit: limit))
            } else {
                labels += [start, end]
            }
        } else if let selection, let x = first ?? last {
            // A clipped edge is not a selection endpoint.
            let time = elapsedTimeText(first != nil ? selection.lowerBound : selection.upperBound)
            if time == total.text { labels.removeAll() }
            let limit = labels.isEmpty ? width : width - total.width - spacing
            if limit > 0 { labels.append(label(time, at: x, kind: .selection, limit: limit)) }
        }
        for time in ticks where time < duration {
            let text = elapsedTimeText(time)
            guard !labels.contains(where: { $0.text == text }), let x = position(time) else { continue }
            let tick = label(text, at: x, kind: .tick, limit: width)
            if !labels.contains(where: tick.overlaps) { labels.append(tick) }
        }
        return labels
    }
}
