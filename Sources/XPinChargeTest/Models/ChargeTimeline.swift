import Foundation

/// Each cut is half-open, expressed in the device's visible elapsed time
/// immediately before that edit. Original timestamps and readings never change.
struct ChargeCut: Codable, Hashable, Sendable {
    let deviceID: String
    let start: Double
    let end: Double
    var length: Double { end - start }

    init?(_ window: ArraySlice<PowerZSample>, in rows: [PowerZSample]) {
        guard let first = window.first, let last = window.last,
              window.startIndex >= 0, window.endIndex <= rows.count else { return nil }
        // Include the entire sampled second, not just the ADC completion
        // instant. The phone may have returned a few milliseconds earlier.
        // Neighbours bound jitter. Keep the full final slot for a phone
        // response that arrives after the ADC but belongs to the same tick.
        let period = first.halfInterval * 2
        let left = floor(first.elapsedSeconds / period + 1e-9) * period
        let right = (floor(last.elapsedSeconds / period + 1e-9) + 1) * period
        let previous = window.startIndex > 0 ? rows[window.startIndex - 1].elapsedSeconds : nil
        let next = window.endIndex < rows.count ? rows[window.endIndex].elapsedSeconds : nil
        let lower = min(first.elapsedSeconds, max(left, previous?.nextUp ?? 0))
        let upper = min(next ?? .infinity, max(last.elapsedSeconds.nextUp, right))
        guard first.deviceID == last.deviceID, lower >= 0, upper > lower, lower.isFinite, upper.isFinite,
              previous.map({ $0 < lower }) ?? true else { return nil }
        deviceID = first.deviceID
        start = lower
        end = upper
    }
}

enum ChargeEdit {
    case remove(ChargeCut)
    case undo
}

/// Separate undo stack per phone. Replaying a stack against an original
/// timestamp also handles samples that arrived after a deletion or undo.
struct ChargeEdits: Codable, Hashable, Sendable {
    private(set) var byDevice: [String: [ChargeCut]] = [:]

    func canUndo(_ id: String) -> Bool { byDevice[id]?.isEmpty == false }

    @discardableResult
    mutating func apply(_ edit: ChargeEdit, to id: String) -> Bool {
        switch edit {
        case .remove(let cut):
            guard cut.deviceID == id else { return false }
            byDevice[id, default: []].append(cut)
        case .undo:
            guard canUndo(id) else { return false }
            byDevice[id]?.removeLast()
            if byDevice[id]?.isEmpty == true { byDevice[id] = nil }
        }
        return true
    }

    private func position(_ time: Double, for id: String) -> (time: Double, part: Int)? {
        guard let cuts = byDevice[id] else { return (time, 0) }
        var value = time, part = 0
        for cut in cuts {
            if value < cut.start { continue }
            guard value >= cut.end else { return nil }
            value -= cut.length
            part += 1
        }
        return (max(0, value), part)
    }

    func duration(_ duration: Double, for id: String) -> Double {
        guard let cuts = byDevice[id] else { return duration }
        return cuts.reduce(duration) { time, cut in
            time <= cut.start ? time : max(cut.start, time - cut.length)
        }
    }

    func retained(_ row: PowerZSample) -> PowerZSample? {
        guard let cuts = byDevice[row.deviceID] else { return row }
        guard let position = position(row.elapsedSeconds, for: row.deviceID) else { return nil }
        var visible = row
        visible.elapsedSeconds = position.time
        // A cut is a real integration boundary even when the elapsed times
        // on the two sides now touch. Carry that boundary into the CSV too.
        visible.originalSegment = row.segment
        visible.segment = (row.segment &- 1) &* (cuts.count + 1) &+ position.part &+ 1
        return visible
    }

    func retained(_ row: BatterySample) -> BatterySample? {
        guard let time = position(row.elapsedSeconds, for: row.deviceID)?.time else { return nil }
        var visible = row
        visible.elapsedSeconds = time
        return visible
    }
}

extension TestSession {
    var timeline: ChargeEdits { edits ?? ChargeEdits() }

    var retainedSamples: [BatterySample] {
        guard let edits else { return samples }
        return samples.compactMap(edits.retained)
    }

    var retainedPower: [PowerZSample] {
        guard let edits else { return powerZ ?? [] }
        return (powerZ ?? []).compactMap(edits.retained)
    }

    func duration(for id: String) -> Double { timeline.duration(durationSeconds, for: id) }

    var canExport: Bool {
        guard let edits else { return hasPowerZ || samples.contains(where: \.hasValidLevel) }
        return samples.contains(where: { $0.hasValidLevel && edits.retained($0) != nil }) ||
            powerZ?.contains(where: { edits.retained($0) != nil }) == true
    }

    var retainedDuration: Double {
        guard let edits else { return durationSeconds }
        let ids = Set(samples.map(\.deviceID)).union((powerZ ?? []).map(\.deviceID))
        return ids.map { edits.duration(durationSeconds, for: $0) }.max() ?? 0
    }

    func applying(_ edit: ChargeEdit, to id: String) -> Self? {
        var updated = self
        var changes = timeline
        guard changes.apply(edit, to: id) else { return nil }
        updated.edits = changes.byDevice.isEmpty ? nil : changes
        return updated
    }
}
