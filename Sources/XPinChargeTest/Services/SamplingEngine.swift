import XPinCore
import Foundation
import Combine

/// 测试会话运行状态
enum RunState: String {
    case idle = "未开始"
    case running = "测试中"
    case paused = "已暂停"
    case finished = "已结束"
}

/// 一次完整测试，可持久化、可再次导出
struct TestSession: Codable, Identifiable, Equatable {
    let id: UUID
    let startedAt: Date
    let endedAt: Date
    let durationSeconds: Double
    let sourceID: String
    let deviceIDs: [String]
    let samples: [BatterySample]
    var powerZ: [PowerZSample]? = nil
    var edits: ChargeEdits? = nil
    // A session-wide label for history. It never assigns a rectangle to a phone.
    var thermalNames: [String]? = nil
    var hasPowerZ: Bool { powerZ?.isEmpty == false }
    var hasReadings: Bool { !samples.isEmpty || hasPowerZ }
}

@MainActor
final class SamplingEngine: ObservableObject {
    var onRunChange: ((Bool) -> Void)?
    @Published var state: RunState = .idle {
        didSet {
            guard oldValue != state else { return }
            wakeLock = state == .running ? CaptureWakeLock() : nil
            onStateChange?(state)
            if (state == .running) != (oldValue == .running) { onRunChange?(state == .running) }
        }
    }
    @Published var samples: [BatterySample] = []
    @Published var elapsedSeconds: Double = 0
    @Published var devices: [BatteryDevice] = []
    @Published var selectedDeviceIDs: Set<String> = []
    @Published private(set) var staleSampleCount: Int = 0

    private let store: SessionStore
    private var sessionID = UUID()
    let powerZ: PowerZMonitor
    let thermal = ThermalSession()
    private var draftCursor = 0
    private var powerCursor = 0
    private let sources: [BatteryDataSource]
    private var samplingTasks: [String?: Task<Void, Never>] = [:]
    private var displayTimer: Timer?
    private var segmentStart: Date?
    private var accumulated: Double = 0
    private var sessionStart: Date?
    private var sampleIndex: Int = 0
    /// 每个设备最近若干条样本，供实时表格直接使用，避免每次渲染全量过滤
    private var recentByDevice: [String: [BatterySample]] = [:]
    private var batteryCurves = [String: BatteryCurve]()

    func batteryCurve(for id: String) -> BatteryCurve? { batteryCurves[id] }
    /// 运行中的草稿保存节流
    private var lastDraftSavedAt: Date = .distantPast
    private let draftInterval: TimeInterval = 10
    /// 测试期间防止系统空闲休眠，允许显示器息屏
    private var wakeLock: CaptureWakeLock?
    var onStateChange: ((RunState) -> Void)?

    init(sources: [BatteryDataSource], store: SessionStore = .shared, powerZ: PowerZMonitor? = nil) {
        self.store = store
        self.sources = sources
        self.powerZ = powerZ ?? PowerZMonitor()
        self.powerZ.onSample = { [weak self] in self?.saveDraftIfDue() }
    }

    func bindPowerZ(_ meter: PowerZMeter, to id: String) throws {
        guard selectedDeviceIDs.contains(id) else { throw CommandError.failed("请先连接需要测量的手机。") }
        try powerZ.bind(meter, to: id)
    }

    deinit {
        samplingTasks.values.forEach { $0.cancel() }
        displayTimer?.invalidate()
    }

    /// 获取指定平台的数据源（用于无线切换等操作）
    func source(for id: String) -> BatteryDataSource? { sources.first { $0.id == id } }

    private var removedCount = 0
    var sampleCount: Int { samples.count - removedCount }
    private var savedEdits: ChargeEdits? { powerZ.edits.byDevice.isEmpty ? nil : powerZ.edits }

    /// Editing never changes the sampling clock or the raw journal cursors.
    /// Late phone responses are projected through the same edits on arrival.
    func edit(_ change: ChargeEdit, for id: String) {
        guard state == .running || state == .paused else { return }
        var changes = powerZ.edits
        guard changes.apply(change, to: id) else { return }
        applyEdits(changes, for: id)
        saveDraftNow(force: true)
    }

    func didSaveEdits(_ session: TestSession, for id: String) {
        guard state == .finished, session.id == sessionID else { return }
        applyEdits(session.timeline, for: id)
    }

    private func applyEdits(_ changes: ChargeEdits, for id: String) {
        powerZ.updateEdits(changes, for: id)
        rebuildRecent()
    }

    private func rebuildRecent() {
        recentByDevice = [:]
        batteryCurves = [:]
        removedCount = 0
        staleSampleCount = 0
        updateRecent(samples)
    }

    /// 指定设备的最近样本，按采集顺序排列，最新一条在末尾
    func recentSamples(for deviceID: String, limit: Int = 8) -> [BatterySample] {
        let list = recentByDevice[deviceID] ?? []
        return Array(list.suffix(limit))
    }

    var currentElapsed: Double {
        accumulated + (segmentStart.map { Date().timeIntervalSince($0) } ?? 0)
    }

    /// 手动选择要监控的设备（连接/移出时调用）
    func chooseDevices(_ ids: Set<String>) {
        guard selectedDeviceIDs != ids else { return }
        selectedDeviceIDs = ids
        powerZ.retain(ids)
        if state == .running { startSamplingLoop() }
    }

    private func current(_ row: BatteryDevice, since start: Date, at now: Date) -> BatteryDevice {
        guard let date = row.lastUpdate, date >= start, date <= now,
              now.timeIntervalSince(date) <= 10, (0...100).contains(row.batteryLevel) else { return row.unavailable }
        return row
    }

    private func readDevices() async -> [BatteryDevice] {
        let start = Date()
        let rows = await withTaskGroup(of: SourceSnapshot.self) { group in
            for source in sources { group.addTask { await source.refresh() } }
            var result: [BatteryDevice] = []
            for await snapshot in group { result.append(contentsOf: snapshot.devices) }
            return result
        }
        let now = Date()
        // 逐台判断本轮是否读到新值，不能因同平台另一台手机成功而沿用缓存。
        return rows.map { current($0, since: start, at: now) }
    }

    func refreshOnce() async {
        guard state != .running else { return }
        let selection = selectedDeviceIDs
        let rows = await readDevices()
        guard !Task.isCancelled, state != .running, selection == selectedDeviceIDs else { return }
        devices = rows
    }

    // MARK: - 生命周期

    func start() async {
        guard state != .running else { return }
        if state == .paused { resume(); return }

        sessionID = UUID()
        clearMeasurements()
        sessionStart = Date()
        segmentStart = sessionStart
        if let segmentStart {
            powerZ.record(since: segmentStart, elapsed: 0)
            thermal.begin(in: store.directory, id: sessionID, at: segmentStart)
        }
        state = .running
        startDisplayTimer()
        startSamplingLoop()
    }

    // Bind confirmation to this test so a stale alert cannot clear a later one.
    var resetTarget: UUID? {
        state == .running || state == .paused ? sessionID : nil
    }

    func resetRecording(_ target: UUID) throws {
        guard target == resetTarget else { return }
        try store.discardDraft()
        thermal.stop(elapsed: currentElapsed)
        store.removeThermal(sessionID)
        thermal.restore(nil)
        sessionID = UUID()
        clearMeasurements()
        sessionStart = Date()
        segmentStart = state == .running ? sessionStart : nil
        if let segmentStart {
            powerZ.record(since: segmentStart, elapsed: 0)
            thermal.begin(in: store.directory, id: sessionID, at: segmentStart)
        }
        // Cancel the old HDC stream now. A late packet from the previous
        // session cannot drive the new clock. Other readers keep their cadence.
        for id in selectedDeviceIDs { restartHarmonyReader(id) }
    }

    func forgetFinishedSession(_ id: UUID) {
        guard state == .finished, id == sessionID else { return }
        clearMeasurements()
        thermal.restore(nil)
        state = .idle
    }

    private func clearMeasurements() {
        draftCursor = 0
        powerCursor = 0
        powerZ.clear()
        elapsedSeconds = 0
        samples = []
        staleSampleCount = 0
        removedCount = 0
        recentByDevice = [:]
        batteryCurves = [:]
        accumulated = 0
        sampleIndex = 0
        lastDraftSavedAt = .distantPast
    }

    func pause() {
        guard state == .running else { return }
        accumulated = currentElapsed
        segmentStart = nil
        stopDisplayTimer()
        elapsedSeconds = accumulated
        thermal.pause(elapsed: accumulated)
        powerZ.suspend(paused: true)
        state = .paused
        cancelSampling()
        saveDraftNow()
    }

    func resume() {
        guard state == .paused else { return }
        segmentStart = Date()
        if let segmentStart {
            powerZ.record(since: segmentStart, elapsed: accumulated)
            if thermal.active { thermal.resume(at: segmentStart, elapsed: accumulated) }
            else if let sessionStart {
                thermal.begin(in: store.directory, id: sessionID, at: sessionStart, resumingAt: segmentStart)
            }
        }
        state = .running
        startDisplayTimer()
        startSamplingLoop()
    }

    @discardableResult
    func stop() -> TestSession? {
        guard state == .running || state == .paused else { return nil }
        accumulated = currentElapsed
        segmentStart = nil
        cancelSampling()
        stopDisplayTimer()
        elapsedSeconds = accumulated
        thermal.stop(elapsed: accumulated)
        powerZ.suspend(paused: false)
        state = .finished

        saveDraftNow()
        let session = TestSession(
            id: sessionID,
            startedAt: sessionStart ?? Date(),
            endedAt: Date(),
            durationSeconds: accumulated,
            sourceID: "multi",
            deviceIDs: Array(selectedDeviceIDs),
            samples: samples, powerZ: powerZ.samples.isEmpty ? nil : powerZ.samples, edits: savedEdits,
            thermalNames: thermal.record?.regionNames
        )
        sessionStart = nil
        // 草稿在最终会话保存成功后由调用方清除；这里先保留，防止保存前退出丢数据
        return session
    }

    /// 从草稿恢复一次未正常结束的测试（状态置为已结束，可在历史中重导出）
    func restore(_ session: TestSession) {
        cancelSampling()
        stopDisplayTimer()
        powerZ.retain([])
        powerZ.suspend(paused: false)
        powerZ.clear(restoring: session.powerZ ?? [], edits: session.timeline)
        sessionID = session.id
        thermal.restore(store.thermal(session.id))
        samples = session.samples
        rebuildRecent()
        accumulated = session.durationSeconds
        elapsedSeconds = session.durationSeconds
        segmentStart = nil
        sessionStart = nil
        sampleIndex = (session.samples.map(\.index).max() ?? -1) + 1
        // 恢复的样本只用于查看/重导出；设备并未手动连接，因此不自动加入监控
        selectedDeviceIDs = []
        state = .finished
    }

    /// 当前测试快照（供草稿保存）
    private func currentDraft() -> TestSession {
        TestSession(
            id: sessionID,
            startedAt: sessionStart ?? Date(),
            endedAt: Date(),
            durationSeconds: currentElapsed,
            sourceID: "multi",
            deviceIDs: Array(selectedDeviceIDs),
            samples: Array(samples[draftCursor...]),
            powerZ: powerCursor < powerZ.samples.count ? Array(powerZ.samples[powerCursor...]) : nil,
            edits: savedEdits, thermalNames: thermal.record?.regionNames
        )
    }

    private func saveDraftIfDue() {
        if Date().timeIntervalSince(lastDraftSavedAt) >= draftInterval { saveDraftNow() }
    }

    private func saveDraftNow(force: Bool = false) {
        guard force || draftCursor < samples.count || powerCursor < powerZ.samples.count || thermal.hasCapture else { return }
        lastDraftSavedAt = Date()
        store.saveDraft(currentDraft())
        draftCursor = samples.count
        powerCursor = powerZ.samples.count
    }

    // MARK: - 定时逻辑

    private func startDisplayTimer() {
        displayTimer?.invalidate()
        displayTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.elapsedSeconds = self?.currentElapsed ?? 0
                if let self, self.state == .running, self.thermal.hasCapture { self.saveDraftIfDue() }
            }
        }
        RunLoop.main.add(displayTimer!, forMode: .common)
    }

    private func stopDisplayTimer() {
        displayTimer?.invalidate()
        displayTimer = nil
    }

    private func cancelSampling() {
        samplingTasks.values.forEach { $0.cancel() }
        samplingTasks.removeAll()
    }

    private func startSamplingLoop() {
        cancelSampling()
        // Older plug-ins expose only a combined snapshot. All built-in sources
        // support individually timed reads, including multiple phones per platform.
        let keys: [String?] = sources.allSatisfy { $0 is DeviceBatterySource }
            ? selectedDeviceIDs.sorted().map { Optional($0) } : [nil]
        for key in keys { startReader(key) }
    }

    func restartHarmonyReader(_ key: String) {
        guard state == .running, samplingTasks[key] != nil,
              let source = source(for: "hdc") as? WirelessSource, source.batteryStream(for: key) != nil else { return }
        startReader(key)
    }

    // On battery some phones suspend the shell's sleep timer. While another
    // collector is active the device stays busy and opening a shell every
    // second competes with its counter queries. Presence only selects timing.
    private static func pollFromMac(_ row: BatteryDevice, physicalID: String) -> Bool {
        !row.acPowered && row.chargingState == .discharging &&
            !CapturePresence.shared.isVisible(.performance, for: physicalID)
    }

    private func startReader(_ key: String?) {
        samplingTasks[key]?.cancel()
        let harmony = source(for: "hdc") as? WirelessSource
        samplingTasks[key] = Task { @MainActor [weak self] in
            var pollingOnly: UUID?
            while !Task.isCancelled {
                guard self != nil else { return }
                if let key, let harmony, let feed = harmony.batteryStream(for: key),
                   feed.token != pollingOnly, !Self.pollFromMac(feed.last, physicalID: feed.physicalID) {
                    let session = self?.sessionID
                    var received = false
                    var switchToPolling = false
                    do {
                        for try await observation in try await feed.open() {
                            guard !Task.isCancelled, let self, self.state == .running else { return }
                            guard self.sessionID == session, let start = self.segmentStart else { break }
                            let now = Date()
                            guard observation.sampledAt >= start, observation.sampledAt <= now,
                                  now.timeIntervalSince(observation.sampledAt) <= 10 else { continue }
                            guard let row = harmony.accept(observation, for: key, token: feed.token) else { break }
                            self.record([row], for: key, since: start, observedAt: observation.sampledAt)
                            received = true
                            // Recheck before awaiting another device-side tick:
                            // the last performance request may have just ended.
                            if !row.acPowered, row.chargingState == .discharging {
                                let delay = 1 - now.timeIntervalSince(observation.sampledAt)
                                if delay > 0 {
                                    try await Task.sleep(for: .seconds(delay))
                                    if Self.pollFromMac(row, physicalID: feed.physicalID) {
                                        switchToPolling = true
                                        break
                                    }
                                }
                            }
                        }
                    } catch CommandError.timeout {
                        // An established but stalled stream can time out repeatedly.
                        pollingOnly = feed.token
                    } catch {
                        // The normal verified read below checks connectivity.
                        // Only the running session's recovery path may redial.
                    }
                    guard !Task.isCancelled, self?.state == .running else { return }
                    guard self?.sessionID == session, harmony.batteryStream(for: key)?.token == feed.token else { continue }
                    if switchToPolling { continue }
                    // Older shells may not support timed output. Avoid probing
                    // them every second. Retry on a new attachment or session.
                    if !received { pollingOnly = feed.token }
                }
                let tick = ContinuousClock.now
                await self?.performSample(key)
                guard !Task.isCancelled else { return }
                // Never issue catch-up reads for elapsed seconds.
                try? await Task.sleep(until: tick.advanced(by: .seconds(1)), clock: .continuous)
            }
        }
    }

    private func performSample(_ key: String?) async {
        guard state == .running else { return }
        let readingSession = sessionID
        let selection = selectedDeviceIDs
        let rows: [BatteryDevice]
        if let key {
            let source = sources.first { $0.isActive(key) } as? DeviceBatterySource
            let start = Date()
            let device = await source?.refreshDevice(key)
            if let device, device.id == key, source?.isActive(key) == true {
                rows = [current(device, since: start, at: Date())]
            } else { rows = [] }
        } else {
            rows = await readDevices()
        }
        guard readingSession == sessionID, state == .running, !Task.isCancelled,
              selectedDeviceIDs == selection, let segmentStart else { return }
        record(rows, for: key, since: segmentStart)
    }

    private func record(_ rows: [BatteryDevice], for key: String?, since segmentStart: Date, observedAt: Date? = nil) {
        let selection = selectedDeviceIDs
        if let key {
            if let index = devices.firstIndex(where: { $0.id == key }) {
                devices[index] = rows.first ?? devices[index].unavailable
            } else if let value = rows.first { devices.append(value) }
        } else { devices = rows }
        let targets = key.map { Set([$0]) } ?? selection
        let now = Date()
        let elapsed = accumulated + now.timeIntervalSince(segmentStart)
        var newSamples: [BatterySample] = []

        for device in rows where targets.contains(device.id) {
            let age = device.lastUpdate.map { now.timeIntervalSince($0) }
            let stale = device.batteryLevel < 0
            let timestamp = observedAt ?? (stale ? now : (device.lastUpdate ?? now))
            newSamples.append(BatterySample(
                id: UUID(), index: sampleIndex, timestamp: timestamp,
                elapsedSeconds: accumulated + timestamp.timeIntervalSince(segmentStart),
                deviceID: device.id, deviceName: device.deviceName,
                batteryLevel: device.batteryLevel, chargingState: device.chargingState,
                acPowered: device.acPowered, deviceLastUpdate: device.lastUpdate,
                dataAgeSeconds: age, isStale: stale, sourceID: device.sourceID
            ))
            sampleIndex += 1
        }

        // 已选中但本次未出现的设备：写入明确标记的无效记录，保持每秒节拍
        let present = Set(rows.map(\.id))
        for id in targets where !present.contains(id) {
            let knownName = recentByDevice[id]?.last?.deviceName ?? id
            newSamples.append(BatterySample(
                id: UUID(), index: sampleIndex, timestamp: now, elapsedSeconds: elapsed,
                deviceID: id, deviceName: knownName, batteryLevel: -1,
                chargingState: .unknown, acPowered: false, deviceLastUpdate: nil,
                dataAgeSeconds: nil, isStale: true, sourceID: "unknown"
            ))
            sampleIndex += 1
        }

        samples.append(contentsOf: newSamples)

        updateRecent(newSamples)
        saveDraftIfDue()
    }

    private func updateRecent(_ rows: [BatterySample]) {
        var newStale = 0
        for original in rows {
            guard let sample = powerZ.edits.retained(original) else {
                removedCount += 1
                batteryCurves[original.deviceID]?.breakLine()
                continue
            }
            batteryCurves[sample.deviceID, default: BatteryCurve(id: sample.deviceID, name: "未知设备")].append(sample)
            if sample.isStale { newStale += 1 }
            var list = recentByDevice[sample.deviceID] ?? []
            list.append(sample)
            if list.count > 8 { list.removeFirst(list.count - 8) }
            recentByDevice[sample.deviceID] = list
        }
        staleSampleCount += newStale
    }
}
