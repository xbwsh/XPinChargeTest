import Foundation
import Combine

private enum MeterFailure: String, LocalizedError {
    case access = "!access", busy = "!busy", offline = "!offline", timeout = "!timeout"
    case io = "!io", frame = "!frame", interface = "!interface", helper = "!helper"

    var errorDescription: String? {
        switch self {
        case .access: return "无法访问 USB，请允许 Mac 连接配件"
        case .busy: return "仪表被占用，请关闭其他上位机"
        case .offline: return "仪表已离线，接回后请重新绑定"
        case .timeout: return "仪表读取超时"
        case .io: return "仪表通信失败"
        case .frame: return "仪表数据格式异常"
        case .interface: return "没有可用的 KM003C 测量接口"
        case .helper: return "无法启动 POWER-Z 采集助手"
        }
    }
}

/// One serial queue and one persistent pipe per meter. A slow USB transfer
/// never blocks the UI, a phone's Wi-Fi read or another power meter.
private final class PowerZReader: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.xpin.chargetest.km003c", qos: .userInitiated)
    private var channel: HelperChannel?
    private let helper: URL
    private let meter: PowerZMeter

    init(_ helper: URL, _ meter: PowerZMeter) {
        self.helper = helper
        self.meter = meter
    }

    func read() async -> (Date, Result<PowerZReading, MeterFailure>) {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                let row = next()
                continuation.resume(returning: (Date(), row))
            }
        }
    }

    private func next() -> Result<PowerZReading, MeterFailure> {
        if channel == nil {
            channel = try? HelperChannel(helper: helper, key: meter.id, initialTimeout: 2, timeout: 1)
        }
        guard let pipe = channel else { return .failure(.helper) }
        if let raw = pipe.read() {
            if let reading = PowerZReading(raw) { return .success(reading) }
            channel = nil
            return .failure(MeterFailure(rawValue: raw) ?? .frame)
        }
        channel = nil
        return .failure(.timeout)
    }
}

struct PowerZLive {
    let meter: PowerZMeter
    var reading: PowerZReading?
    var issue: String?
    // Kept separately from captured samples. The idle preview is never saved.
    var preview: [(date: Date, reading: PowerZReading)] = []
    var previewTrace: PowerZTrace {
        guard let first = preview.first else { return PowerZTrace() }
        return PowerZTrace(preview.map {
            PowerZSample(deviceID: meter.id, port: meter.port, segment: 0, timestamp: $0.date,
                         elapsedSeconds: $0.date.timeIntervalSince(first.date), reading: $0.reading)
        })
    }
}

@MainActor
final class PowerZMonitor: ObservableObject {
    @Published private(set) var live: [String: PowerZLive] = [:]
    private(set) var samples: [PowerZSample] = []
    // Keep the journal in arrival order but don't filter every device's
    // complete session for each hover, slider drag or phone refresh.
    private var traces: [String: PowerZTrace] = [:]
    @Published private(set) var generation = UUID()
    @Published private(set) var edits = ChargeEdits()

    func trace(for id: String) -> PowerZTrace { traces[id] ?? PowerZTrace() }

    var onSample: (() -> Void)?
    private var tasks: [String: Task<Void, Never>] = [:]
    private var segment = 0
    private let helper: URL
    private var recordingStart: Date?
    private var offset: Double = 0
    private var paused = false

    init(helper: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/XPinChargeTestPowerZ")) {
        self.helper = helper
    }

    deinit { tasks.values.forEach { $0.cancel() } }

    func discover() async throws -> [PowerZMeter] {
        let output = try await Subprocess.run(helper, ["devices"], timeout: 4)
        return PowerZMeter.devices(from: output)
    }

    func boundElsewhere(_ meter: PowerZMeter, deviceID: String) -> Bool {
        live.contains { $0.key != deviceID && $0.value.meter.id == meter.id }
    }

    func bind(_ meter: PowerZMeter, to id: String) throws {
        guard !boundElsewhere(meter, deviceID: id) else {
            throw CommandError.failed("这只 POWER-Z 已绑定其他设备，请先解除原绑定。")
        }
        live[id] = PowerZLive(meter: meter)
        launch(id)
    }

    func unbind(_ id: String) {
        tasks.removeValue(forKey: id)?.cancel()
        live[id] = nil
    }

    func retain(_ selection: Set<String>) {
        for id in live.keys where !selection.contains(id) { unbind(id) }
    }

    func clear(restoring rows: [PowerZSample] = [], edits: ChargeEdits = ChargeEdits()) {
        samples = rows
        self.edits = edits
        traces = Dictionary(grouping: rows.compactMap(edits.retained), by: \.deviceID).mapValues(PowerZTrace.init)
        for id in live.keys { live[id]?.preview.removeAll() }
        generation = UUID()
    }

    func updateEdits(_ changes: ChargeEdits, for id: String) {
        let rows = samples.lazy.filter { $0.deviceID == id }.compactMap(changes.retained)
        traces[id] = PowerZTrace(Array(rows))
        edits = changes
    }

    func record(since start: Date, elapsed: Double) {
        paused = false
        recordingStart = start
        offset = elapsed
        for id in live.keys {
            live[id]?.preview.removeAll()
            launch(id)
        }
    }

    func suspend(paused: Bool) {
        recordingStart = nil
        self.paused = paused
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        for id in live.keys { live[id]?.reading = nil }
    }

    private func launch(_ id: String) {
        tasks.removeValue(forKey: id)?.cancel()
        guard let meter = live[id]?.meter, !paused else { return }
        live[id]?.reading = nil
        live[id]?.issue = nil
        let reader = PowerZReader(helper, meter)
        let recording = recordingStart != nil
        // Paused time isn't part of the recording. Resuming or replacing a
        // meter immediately after a sample must not count the same second twice.
        var firstTick = ContinuousClock.now
        if let recordingStart, let last = samples.last(where: { $0.deviceID == id }) {
            let elapsed = offset + Date().timeIntervalSince(recordingStart)
            let remaining = last.elapsedSeconds + Double(PowerZSample.periodMS) / 1_000 - elapsed
            if remaining > 0 { firstTick += .seconds(min(remaining, 1)) }
        }
        tasks[id] = Task { [weak self] in
            let period = Duration.milliseconds(PowerZSample.periodMS)
            var deadline = firstTick
            var newSegment = true
            var currentSegment = 0
            while !Task.isCancelled {
                do { try await Task.sleep(until: deadline, tolerance: .milliseconds(2), clock: .continuous) }
                catch { return }
                guard !Task.isCancelled else { return }
                let (date, result) = await reader.read()
                guard !Task.isCancelled, let self, var state = self.live[id], state.meter == meter else { return }
                switch result {
                case .success(let reading):
                    state.reading = reading
                    state.issue = nil
                    if let start = self.recordingStart, date >= start {
                        if newSegment {
                            self.segment += 1
                            currentSegment = self.segment
                            newSegment = false
                        }
                        let row = PowerZSample(deviceID: id, port: meter.port, segment: currentSegment, timestamp: date,
                                               elapsedSeconds: self.offset + date.timeIntervalSince(start), reading: reading)
                        self.samples.append(row)
                        if let visible = self.edits.retained(row) {
                            self.traces[id, default: PowerZTrace()].append(visible)
                        }
                        self.onSample?()
                    } else if !recording {
                        state.preview.append((date, reading))
                        if state.preview.count > 60 { state.preview.removeFirst() }
                    }
                case .failure(let error):
                    state.reading = nil
                    state.issue = error.localizedDescription
                    newSegment = true
                    // A new attachment, even in the same socket, must be confirmed
                    // by the user. Retry only the selected session for transient I/O.
                    guard recording && [.timeout, .io, .frame, .busy].contains(error) else {
                        self.live[id] = state
                        return
                    }
                }
                self.live[id] = state
                // A single physical ADC request per second, even in preview.
                // Never burst through missed ticks after a slow read or sleep.
                deadline += period
                let now = ContinuousClock.now
                if deadline <= now { deadline = now + period }
            }
        }
    }
}
