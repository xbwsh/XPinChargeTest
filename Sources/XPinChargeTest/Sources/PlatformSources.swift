import Foundation

/// Each reader is bound to the transport verified during pairing. Discovery
/// never changes a running reader or adds phones to the current recording.
final class WirelessSource: DeviceBatterySource {
    let id: String
    let displayName: String
    init(_ id: String) {
        self.id = id
        displayName = id == "adb" ? "Android" : "鸿蒙"
    }

    typealias Reading = (level: Int, charging: Bool, full: Bool, ac: Bool)
    typealias Reader = () async throws -> String
    private struct Entry {
        let token = UUID()
        let device: TestDevice
        let read: Reader
        var last: BatteryDevice
    }
    private var entries: [String: Entry] = [:]
    private let lock = NSLock()
    func isActive(_ key: String) -> Bool { lock.withLock { entries[key] != nil } }
    func deactivate(_ key: String) { _ = lock.withLock { entries.removeValue(forKey: key) } }

    private func sample(_ device: TestDevice, read: Reader) async throws -> BatteryDevice {
        guard device.isWireless, device.state == "device", device.sourceID == id else {
            throw CommandError.failed("必须使用已授权的 Wi-Fi 通道。")
        }
        let response = try await read()
        guard let result = id == "adb" ? Self.android(response) : Self.harmony(response) else {
            throw CommandError.failed("未能通过 Wi-Fi 读取电量，请检查调试授权。")
        }
        return BatteryDevice(deviceID: device.id, deviceName: device.name, deviceType: displayName,
            deviceModel: device.modelCode, batteryLevel: result.level,
            chargingState: Self.chargingState(isCharging: result.charging, level: result.level, isFull: result.full),
            acPowered: result.ac, lastUpdate: Date(), sourceID: id)
    }

    func attach(_ device: TestDevice, replacing previous: TestDevice? = nil, read: @escaping Reader) async throws {
        let token = lock.withLock { entries[device.id]?.token }
        let first = try await sample(device, read: read)
        try Task.checkCancellation()
        try lock.withLock {
            if let previous, entries[device.id]?.device != previous || entries[device.id]?.token != token { throw CancellationError() }
            entries[device.id] = Entry(device: device, read: read, last: first)
        }
    }

    func refreshDevice(_ key: String) async -> BatteryDevice? {
        guard let entry = lock.withLock({ entries[key] }), !Task.isCancelled else { return nil }
        let result = try? await sample(entry.device, read: entry.read)
        return lock.withLock {
            guard !Task.isCancelled, entries[key]?.token == entry.token else { return nil }
            let value = result ?? entry.last.unavailable
            entries[key]?.last = value
            return value
        }
    }

    func refresh() async -> SourceSnapshot {
        let keys = lock.withLock { Array(entries.keys) }
        await withTaskGroup(of: Void.self) { group in
            for key in keys {
                group.addTask { _ = await self.refreshDevice(key) }
            }
        }
        let rows = lock.withLock { entries.values.map(\.last) }
        let status: SourceStatus = rows.isEmpty ? .unavailable("尚未连接，请查找设备") :
            rows.contains { $0.batteryLevel < 0 } ? .degraded("有设备无响应，请检查 Wi-Fi 连接") : .ready("已连接 \(rows.count) 台")
        return SourceSnapshot(devices: rows, status: status, fetchedAt: Date())
    }

    static func parseKeyValue(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let index = trimmed.firstIndex(of: ":") else { continue }
            let key = String(trimmed[..<index]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(trimmed[trimmed.index(after: index)...]).trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { result[key] = value }
        }
        return result
    }

    static func chargingState(isCharging: Bool, level: Int, isFull: Bool = false) -> ChargingState {
        if isFull || (isCharging && level >= 100) { return .full }
        return isCharging ? .charging : .discharging
    }
    static func android(_ text: String) -> Reading? {
        let kv = parseKeyValue(text)
        guard let levelText = kv["level"], let level = Int(levelText), (0...100).contains(level) else { return nil }
        let status = Int(kv["status"] ?? "") ?? 0
        let scale = Int(kv["scale"] ?? "100") ?? 100
        guard scale > 0 else { return nil }
        let normalized = scale == 100 ? level : Int(Double(level) / Double(scale) * 100)

        // 以供电字段为准：仅当实际有电源接入且 status 表示充电时才算充电中。
        // 避免 USB 调试线或 status 残留值导致误显示"充电中"。
        let acPowered = kv["ac powered"] == "true"
        let usbPowered = kv["usb powered"] == "true"
        let wirelessPowered = kv["wireless powered"] == "true"
        let powered = acPowered || usbPowered || wirelessPowered
        let full = status == 5
        let charging = powered && (status == 2 || status == 5)
        return (max(0, min(100, normalized)), charging, full, powered)
    }
    static func harmony(_ text: String) -> Reading? {
        let kv = parseKeyValue(text)
        var level: Int?
        if let capacity = kv["capacity"], let value = Int(capacity), (0...100).contains(value) {
            level = value
        } else if let ratio = kv["batterylevel"], let value = Double(ratio), (0...100).contains(value) {
            level = Int((value <= 1 ? value * 100 : value).rounded())
        }
        guard let percent = level else { return nil }
        let chargeStatus = Int(kv["chargingstatus"] ?? "") ?? 0
        let plugged = Int(kv["pluggedtype"] ?? "") ?? 0
        // 以 pluggedType 为准：无电源接入时一律视为放电，忽略 chargingStatus 残留值
        let powered = plugged != 0
        let full = chargeStatus == 3 && powered
        let charging = powered && (chargeStatus == 1 || chargeStatus == 3)
        return (max(0, min(100, percent)), charging, full, powered)
    }
}
