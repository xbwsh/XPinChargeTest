import Foundation
import Darwin

/// One helper per explicitly selected iPhone. All calls are serialized by the
/// source lock. Never reuse a timed-out pipe: its next reply could be stale.
private final class IOSBatteryChannel {
    private let process = Process()
    private let request = Pipe()
    private let response = Pipe()
    private var ready = false

    init(helper: URL, udid: String) throws {
        process.executableURL = helper
        process.arguments = ["stream", udid]
        process.standardInput = request
        process.standardOutput = response
        process.standardError = FileHandle.nullDevice
        guard fcntl(request.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        try process.run()
    }

    deinit {
        try? request.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        try? response.fileHandleForReading.close()
    }

    func read() -> String? {
        guard process.isRunning else { return nil }
        var command: UInt8 = 0x42 // B
        guard Darwin.write(request.fileHandleForWriting.fileDescriptor, &command, 1) == 1 else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + (ready ? 1 : 13)
        var data = Data()
        let fd = response.fileHandleForReading.fileDescriptor
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 1024)
        while data.count < 8192 {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return nil }
            let result = poll(&descriptor, 1, Int32(ceil(remaining * 1000)))
            if result < 0 && errno == EINTR { continue }
            guard result > 0, descriptor.revents & Int16(POLLIN) != 0 else { return nil }
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return nil }
            data.append(contentsOf: buffer.prefix(count))
            if data.last == 0 {
                ready = true
                return String(data: data.dropLast(), encoding: .utf8)
            }
        }
        return nil
    }
}


/// Battery streams always use verified Wi-Fi, via usbmuxd or Bonjour.
final class LibimobiledeviceSource: BatteryDataSource {
    let id = "libimobiledevice"
    let displayName = "内置驱动（WiFi）"

    private let resourceRoot: URL?
    private let lock = NSRecursiveLock()
    /// 轻量状态快照：主线程渲染 isActive 时只读此锁，避免等待 refresh 的 I/O 锁
    private let stateLock = NSLock()
    private var activeSnapshot: Set<String> = []
    private var activeKeys: Set<String> = []
    private var infoCache: [String: (name: String, model: String, type: String, at: Date)] = [:]
    private var lastKnownDevices: [BatteryDevice] = []

    private var closed = false
    private var channels: [String: IOSBatteryChannel] = [:]

    init(helpers: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true)) {
        self.resourceRoot = helpers
    }

    // MARK: - 手动连接控制

    func isActive(_ key: String) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return activeSnapshot.contains(key)
    }

    /// 由持有主锁的调用方在修改 activeKeys 后调用
    private func syncActiveSnapshotUnlocked() {
        let snapshot = activeKeys
        stateLock.lock()
        activeSnapshot = snapshot
        stateLock.unlock()
    }

    func activate(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        channels[key] = nil
        guard readBattery(key) != nil else { channels[key] = nil; return false }
        activeKeys.insert(key)
        syncActiveSnapshotUnlocked()
        return true
    }

    func shutdown() {
        lock.lock(); defer { lock.unlock() }
        closed = true
        channels.removeAll()
        activeKeys.removeAll()
        lastKnownDevices.removeAll()
        syncActiveSnapshotUnlocked()
    }

    func deactivate(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        channels[key] = nil
        activeKeys.remove(key)
        lastKnownDevices.removeAll { $0.id == key }
        syncActiveSnapshotUnlocked()
    }

    // MARK: - 刷新

    func refresh() async -> SourceSnapshot {
        refreshSnapshot()
    }

    private func refreshSnapshot() -> SourceSnapshot {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        guard resourceRoot != nil, helperAvailable else {
            return SourceSnapshot(
                devices: lastKnownDevices.map(\.unavailable),
                status: .unavailable("内置组件缺失或不可执行，请检查 App 资源完整性。"),
                fetchedAt: now
            )
        }

        let visibleKeys = activeKeys
        guard !visibleKeys.isEmpty else {
            return SourceSnapshot(
                devices: [],
                status: .unavailable("点击「查找设备」选择无线 iPhone。"),
                fetchedAt: now
            )
        }

        let udids = visibleKeys.sorted()
        var devices: [BatteryDevice] = []
        var failedIDs: [String] = []
        var activeCount = 0

        // 按设备复用独立会话，采样时不再单独枚举网络设备。
        for udid in udids {
            activeCount += 1

            if let battery = readBattery(udid) {
                let meta = cachedInfo(for: udid)
                let state: ChargingState = battery.charging
                    ? (battery.level >= 100 ? .full : .charging)
                    : .discharging
                devices.append(BatteryDevice(
                    deviceID: udid,
                    deviceName: meta?.name ?? lastKnownName(for: udid),
                    deviceType: meta?.type ?? "iPhone",
                    deviceModel: meta?.model,
                    batteryLevel: battery.level,
                    chargingState: state,
                    acPowered: battery.charging,
                    lastUpdate: Date(),
                    sourceID: id
                ))
            } else {
                failedIDs.append(udid)
                // 仅保留设备信息和最后一次成功读取的时间
                if let previous = lastKnownDevices.first(where: { $0.id == udid }) {
                    devices.append(previous.unavailable)
                } else {
                    let cached = cachedInfo(for: udid)
                    devices.append(BatteryDevice(
                        deviceID: udid,
                        deviceName: cached?.name ?? lastKnownName(for: udid),
                        deviceType: cached?.type ?? "iPhone",
                        deviceModel: cached?.model,
                        batteryLevel: -1,
                        chargingState: .unknown,
                        acPowered: false,
                        lastUpdate: nil,
                        sourceID: id
                    ))
                }
            }
        }

        lastKnownDevices = devices

        let validCount = activeCount - failedIDs.count
        let status: SourceStatus
        if activeCount == 0 {
            status = .degraded("发现 \(devices.count) 台 iOS 设备，均未连接；点击设备右侧「连接」开始读取。")
        } else if failedIDs.count == activeCount {
            status = .degraded("已连接的 \(activeCount) 台设备暂时无响应，请检查设备 WiFi 或点击「重连」。")
        } else if !failedIDs.isEmpty {
            status = .degraded("已读取 \(validCount) 台，\(failedIDs.count) 台暂时无响应。")
        } else {
            status = .ready("已连接 \(activeCount) 台 iOS 设备（WiFi）")
        }
        return SourceSnapshot(devices: devices, status: status, fetchedAt: now)
    }

    // MARK: - 辅助

    private func lastKnownName(for udid: String) -> String {
        lastKnownDevices.first { $0.id == udid }?.deviceName
            ?? cachedInfo(for: udid)?.name
            ?? "iOS 设备 (\(udid.suffix(4)))"
    }

    /// 仅为用户选择的设备建立无线电量通道。
    private func readBattery(_ key: String) -> (level: Int, charging: Bool)? {
        guard !closed else { return nil }
        guard let helperURL else { return nil }
        // One reconnect on failure, including after the helper's idle shutdown.
        // Limit a failed cold start to one handshake per refresh.
        let attempts = channels[key] == nil ? 1 : 2
        for _ in 0..<attempts {
            if channels[key] == nil {
                channels[key] = try? IOSBatteryChannel(helper: helperURL, udid: key)
            }
            guard let text = channels[key]?.read(), let battery = Self.parseBattery(text) else {
                channels[key] = nil
                continue
            }
            if text.contains("ProductType:") {
                let fields = Self.parseKeyValue(text)
                let name = fields["DeviceName"] ?? lastKnownName(for: key)
                let model = fields["ProductType"] ?? ""
                let type = fields["DeviceClass"] ?? "iPhone"
                infoCache[key] = (name, model, type, Date())
                persistInfo(name: name, model: model, type: type, for: key)
            }
            return battery
        }
        return nil
    }

    private func persistInfo(name: String, model: String, type: String, for udid: String) {
        let d = UserDefaults.standard
        d.set(name, forKey: "iosInfo.name.\(udid)")
        d.set(model, forKey: "iosInfo.model.\(udid)")
        d.set(type, forKey: "iosInfo.type.\(udid)")
    }

    private func cachedInfo(for udid: String) -> (name: String, model: String, type: String)? {
        if let cached = infoCache[udid] { return (cached.name, cached.model, cached.type) }
        let d = UserDefaults.standard
        let name = d.string(forKey: "iosInfo.name.\(udid)") ?? ""
        let model = d.string(forKey: "iosInfo.model.\(udid)") ?? ""
        let type = d.string(forKey: "iosInfo.type.\(udid)") ?? "iPhone"
        guard !name.isEmpty || !model.isEmpty else { return nil }
        return (name.isEmpty ? "iOS 设备" : name, model, type)
    }

    private var helperAvailable: Bool {
        guard let url = helperURL else { return false }
        return FileManager.default.isExecutableFile(atPath: url.path)
    }

    var helperURL: URL? {
        resourceRoot?.appendingPathComponent("XPinChargeTestIOS")
    }

    static func parseKeyValue(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.components(separatedBy: .newlines) {
            guard let index = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<index]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: index)...]).trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { result[key] = value }
        }
        return result
    }

    static func parseBattery(_ text: String) -> (level: Int, charging: Bool)? {
        let kv = parseKeyValue(text)
        let levelField = kv["BatteryCurrentCapacity"] ?? kv["CurrentCapacity"]
        let chargeField = kv["BatteryIsCharging"] ?? kv["IsBatteryCharging"] ?? kv["ExternalConnected"]
        guard let levelField, let level = Int(levelField), (0...100).contains(level) else { return nil }
        guard let chargeField else { return nil }
        let normalized = chargeField.lowercased()
        let charging: Bool
        switch normalized {
        case "true", "1", "yes": charging = true
        case "false", "0", "no": charging = false
        default: return nil
        }
        return (level, charging)
    }
}
