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
struct TestSession: Codable, Identifiable {
    let id: UUID
    let startedAt: Date
    let endedAt: Date
    let durationSeconds: Double
    let sourceID: String
    let deviceIDs: [String]
    let samples: [BatterySample]
}

@MainActor
final class SamplingEngine: ObservableObject {
    var onRunChange: ((Bool) -> Void)?
    @Published var state: RunState = .idle {
        didSet {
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
    private var draftCursor = 0
    private let sources: [BatteryDataSource]
    private var samplingTask: Task<Void, Never>?
    private var displayTimer: Timer?
    private var segmentStart: Date?
    private var accumulated: Double = 0
    private var sessionStart: Date?
    private var sampleIndex: Int = 0
    /// 每个设备最近若干条样本，供实时表格直接使用，避免每次渲染全量过滤
    private var recentByDevice: [String: [BatterySample]] = [:]
    /// 运行中的草稿保存节流
    private var lastDraftSavedAt: Date = .distantPast
    private let draftInterval: TimeInterval = 10
    /// 测试期间防止系统空闲休眠，允许显示器息屏
    private var wakeActivity: NSObjectProtocol?

    init(sources: [BatteryDataSource], store: SessionStore = .shared) {
        self.store = store
        self.sources = sources
    }

    deinit {
        samplingTask?.cancel()
        displayTimer?.invalidate()
        if let wakeActivity {
            ProcessInfo.processInfo.endActivity(wakeActivity)
        }
    }

    private func beginKeepAwake() {
        guard wakeActivity == nil else { return }
        wakeActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "充电测试进行中：保持系统唤醒，确保每秒采样与 WiFi/USB 连接不中断"
        )
    }

    private func endKeepAwake() {
        if let wakeActivity {
            ProcessInfo.processInfo.endActivity(wakeActivity)
            self.wakeActivity = nil
        }
    }

    /// 获取指定平台的数据源（用于无线切换等操作）
    func source(for id: String) -> BatteryDataSource? { sources.first { $0.id == id } }

    var sampleCount: Int { samples.count }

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
        selectedDeviceIDs = ids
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
        return rows.map { row in
            guard let date = row.lastUpdate, date >= start, now.timeIntervalSince(date) <= 10,
                  (0...100).contains(row.batteryLevel) else { return row.unavailable }
            return row
        }
    }

    func refreshOnce() async {
        let rows = await readDevices()
        guard !Task.isCancelled else { return }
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
        state = .running
        beginKeepAwake()
        startDisplayTimer()
        startSamplingLoop()
    }

    func forgetFinishedSession(_ id: UUID) {
        guard state == .finished, id == sessionID else { return }
        clearMeasurements()
        state = .idle
    }

    private func clearMeasurements() {
        draftCursor = 0
        elapsedSeconds = 0
        samples = []
        staleSampleCount = 0
        recentByDevice = [:]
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
        state = .paused
        samplingTask?.cancel()
        samplingTask = nil
        endKeepAwake()
        saveDraftNow()
    }

    func resume() {
        guard state == .paused else { return }
        segmentStart = Date()
        state = .running
        beginKeepAwake()
        startDisplayTimer()
        startSamplingLoop()
    }

    @discardableResult
    func stop() -> TestSession? {
        guard state == .running || state == .paused else { return nil }
        accumulated = currentElapsed
        segmentStart = nil
        samplingTask?.cancel()
        samplingTask = nil
        stopDisplayTimer()
        endKeepAwake()
        elapsedSeconds = accumulated
        state = .finished

        saveDraftNow()
        let session = TestSession(
            id: sessionID,
            startedAt: sessionStart ?? Date(),
            endedAt: Date(),
            durationSeconds: accumulated,
            sourceID: "multi",
            deviceIDs: Array(selectedDeviceIDs),
            samples: samples
        )
        sessionStart = nil
        // 草稿在最终会话保存成功后由调用方清除；这里先保留，防止保存前退出丢数据
        return session
    }

    /// 从草稿恢复一次未正常结束的测试（状态置为已结束，可在历史中重导出）
    func restore(_ session: TestSession) {
        samplingTask?.cancel()
        samplingTask = nil
        stopDisplayTimer()
        endKeepAwake()
        sessionID = session.id
        samples = session.samples
        staleSampleCount = session.samples.filter(\.isStale).count
        recentByDevice = [:]
        for sample in session.samples {
            var list = recentByDevice[sample.deviceID] ?? []
            list.append(sample)
            if list.count > 8 { list.removeFirst(list.count - 8) }
            recentByDevice[sample.deviceID] = list
        }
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
            samples: Array(samples[draftCursor...])
        )
    }

    private func saveDraftNow() {
        guard draftCursor < samples.count else { return }
        lastDraftSavedAt = Date()
        store.saveDraft(currentDraft())
        draftCursor = samples.count
    }

    // MARK: - 定时逻辑

    private func startDisplayTimer() {
        displayTimer?.invalidate()
        displayTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.elapsedSeconds = self?.currentElapsed ?? 0
            }
        }
        RunLoop.main.add(displayTimer!, forMode: .common)
    }

    private func stopDisplayTimer() {
        displayTimer?.invalidate()
        displayTimer = nil
    }

    private func startSamplingLoop() {
        samplingTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let tickStart = Date()
                await self.performSample()
                if Task.isCancelled { break }
                let elapsed = Date().timeIntervalSince(tickStart)
                let delay = max(0, 1.0 - elapsed)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    private func performSample() async {
        guard state == .running else { return }
        let allDevices = await readDevices()
        guard state == .running, !Task.isCancelled else { return }
        devices = allDevices
        let now = Date()
        let elapsed = currentElapsed
        var newSamples: [BatterySample] = []

        for device in allDevices where selectedDeviceIDs.contains(device.id) {
            let age = device.lastUpdate.map { now.timeIntervalSince($0) }
            let stale = device.batteryLevel < 0
            newSamples.append(BatterySample(
                id: UUID(), index: sampleIndex, timestamp: now, elapsedSeconds: elapsed,
                deviceID: device.id, deviceName: device.deviceName,
                batteryLevel: device.batteryLevel, chargingState: device.chargingState,
                acPowered: device.acPowered, deviceLastUpdate: device.lastUpdate,
                dataAgeSeconds: age, isStale: stale, sourceID: device.sourceID
            ))
            sampleIndex += 1
        }

        // 已选中但本次未出现的设备：写入明确标记的无效记录，保持每秒节拍
        let present = Set(allDevices.map(\.id))
        for id in selectedDeviceIDs where !present.contains(id) {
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

        // 增量更新统计与最近样本缓存（O(devices) 而不是 O(samples)）
        var newStale = 0
        for sample in newSamples {
            if sample.isStale { newStale += 1 }
            var list = recentByDevice[sample.deviceID] ?? []
            list.append(sample)
            if list.count > 8 { list.removeFirst(list.count - 8) }
            recentByDevice[sample.deviceID] = list
        }
        staleSampleCount += newStale

        // 定期落盘草稿，防止进程意外退出/断电导致整段测试数据丢失
        if now.timeIntervalSince(lastDraftSavedAt) >= draftInterval {
            saveDraftNow()
        }
    }
}
