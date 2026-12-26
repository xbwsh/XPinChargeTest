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
        let deadline = ProcessInfo.processInfo.systemUptime + (ready ? 2 : 13)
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
final class LibimobiledeviceSource: DeviceBatterySource, @unchecked Sendable {
    let id = "libimobiledevice"
    let displayName = "内置驱动（WiFi）"

    private let resourceRoot: URL?
    // Polling a pipe is blocking. Each phone has one serial queue; no I/O is
    // performed under the registry lock or on the UI / Swift cooperative pool.
    // After activation, mutable channel state is confined to this reader's queue.
    private final class Reader: @unchecked Sendable {
        let queue = DispatchQueue(label: "XPinChargeTest.iPhone", qos: .userInitiated)
        var channel: IOSBatteryChannel?
        var last: BatteryDevice?
        var info: (name: String, model: String, type: String)?
    }
    private let lock = NSLock()
    private var readers: [String: Reader] = [:]
    private var closed = false

    init(helpers: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true)) {
        resourceRoot = helpers
    }

    func isActive(_ key: String) -> Bool { lock.withLock { readers[key] != nil } }

    func activate(_ key: String) -> Bool {
        guard lock.withLock({ !closed }) else { return false }
        let reader = Reader()
        // The new reader is private until its first authenticated response.
        guard read(key, reader: reader).batteryLevel >= 0 else { return false }
        return lock.withLock {
            guard !closed else { return false }
            readers[key] = reader
            return true
        }
    }

    func shutdown() {
        lock.withLock {
            closed = true
            readers.removeAll()
        }
    }

    func deactivate(_ key: String) {
        _ = lock.withLock { readers.removeValue(forKey: key) }
    }

    func refreshDevice(_ key: String) async -> BatteryDevice? {
        guard !Task.isCancelled, let reader = lock.withLock({ readers[key] }) else { return nil }
        return await withCheckedContinuation { continuation in
            reader.queue.async {
                guard self.lock.withLock({ self.readers[key] === reader }) else {
                    continuation.resume(returning: nil)
                    return
                }
                let value = self.read(key, reader: reader)
                let active = self.lock.withLock { self.readers[key] === reader }
                continuation.resume(returning: active ? value : nil)
            }
        }
    }

    func refresh() async -> SourceSnapshot {
        let keys = lock.withLock { readers.keys.sorted() }
        let devices = await withTaskGroup(of: BatteryDevice?.self) { group in
            for key in keys { group.addTask { await self.refreshDevice(key) } }
            var result: [BatteryDevice] = []
            for await value in group { if let value { result.append(value) } }
            return result.sorted { $0.id < $1.id }
        }
        let failed = devices.filter { $0.batteryLevel < 0 }.count
        let status: SourceStatus
        if !helperAvailable {
            status = .unavailable("内置组件缺失或不可执行，请检查 App 资源完整性。")
        } else if devices.isEmpty {
            status = .unavailable("点击「查找设备」选择无线 iPhone。")
        } else if failed > 0 {
            status = .degraded("已读取 \(devices.count - failed) 台，\(failed) 台暂时无响应。")
        } else {
            status = .ready("已连接 \(devices.count) 台 iOS 设备（WiFi）")
        }
        return SourceSnapshot(devices: devices, status: status, fetchedAt: Date())
    }

    private func read(_ key: String, reader: Reader) -> BatteryDevice {
        let placeholder = reader.last?.unavailable ?? BatteryDevice(
            deviceID: key, deviceName: "iOS 设备 (\(key.suffix(4)))", deviceType: "iPhone", deviceModel: nil,
            batteryLevel: -1, chargingState: .unknown, acPowered: false, lastUpdate: nil, sourceID: id)
        guard let helperURL, helperAvailable else { return placeholder }
        let attempts = reader.channel == nil ? 1 : 2
        for attempt in 0..<attempts {
            // A late failure must never reopen a phone after manual detach.
            if attempt > 0 && !lock.withLock({ readers[key] === reader }) { break }
            if reader.channel == nil {
                reader.channel = try? IOSBatteryChannel(helper: helperURL, udid: key)
            }
            guard let text = reader.channel?.read(), let battery = Self.parseBattery(text) else {
                reader.channel = nil
                continue
            }
            let measured = Date()
            if text.contains("ProductType:") {
                let fields = Self.parseKeyValue(text)
                let name = fields["DeviceName"] ?? reader.last?.deviceName ?? cachedInfo(for: key)?.name ?? placeholder.deviceName
                let model = fields["ProductType"] ?? ""
                let type = fields["DeviceClass"] ?? "iPhone"
                reader.info = (name, model, type)
                persistInfo(name: name, model: model, type: type, for: key)
            }
            let meta = reader.info ?? cachedInfo(for: key)
            let value = BatteryDevice(deviceID: key, deviceName: meta?.name ?? placeholder.deviceName,
                deviceType: meta?.type ?? "iPhone", deviceModel: meta?.model, batteryLevel: battery.level,
                chargingState: battery.charging ? (battery.level >= 100 ? .full : .charging) : .discharging,
                acPowered: battery.charging, lastUpdate: measured, sourceID: id)
            reader.last = value
            return value
        }
        return placeholder
    }

    private func persistInfo(name: String, model: String, type: String, for udid: String) {
        let d = UserDefaults.standard
        d.set(name, forKey: "iosInfo.name.\(udid)")
        d.set(model, forKey: "iosInfo.model.\(udid)")
        d.set(type, forKey: "iosInfo.type.\(udid)")
    }

    private func cachedInfo(for udid: String) -> (name: String, model: String, type: String)? {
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
