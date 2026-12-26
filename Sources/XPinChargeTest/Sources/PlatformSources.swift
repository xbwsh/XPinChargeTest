import Foundation
import XPinCore

/// Each reader is bound to the transport verified during pairing. Discovery
/// never changes a running reader or adds phones to the current recording.
final class WirelessSource: DeviceBatterySource {
    let id: String
    let displayName: String
    init(_ id: String) {
        self.id = id
        displayName = id == "adb" ? "Android" : "鸿蒙"
    }

    typealias Reading = (level: Int, charging: Bool?, full: Bool, ac: Bool)
    typealias Reader = () async throws -> String
    typealias BatteryStream = () async throws -> AsyncThrowingStream<HarmonyBatteryObservation, Error>
    private struct Entry {
        let token = UUID()
        let device: TestDevice
        let read: Reader
        let stream: BatteryStream?
        var last: BatteryDevice
        var clock: HarmonyBatteryObservation.Clock?
    }
    private var entries: [String: Entry] = [:]
    private let lock = NSLock()
    func isActive(_ key: String) -> Bool { lock.withLock { entries[key] != nil } }
    func deactivate(_ key: String) { _ = lock.withLock { entries.removeValue(forKey: key) } }

    private func sample(_ device: TestDevice, read: Reader, clock: HarmonyBatteryObservation.Clock? = nil) async throws -> BatteryDevice {
        guard device.isWireless, device.state == "device", device.sourceID == id else {
            throw CommandError.failed("必须使用已授权的 Wi-Fi 通道。")
        }
        let requested = Date()
        let response = try await read()
        let received = Date()
        guard let result = id == "adb" ? Self.android(response) : Self.harmony(response) else {
            throw CommandError.failed("未能通过 Wi-Fi 读取电量，请检查调试授权。")
        }
        let time = clock?.time(in: response, requestedAt: requested, receivedAt: received)
        return reading(result, from: device, at: time ?? received)
    }

    private func reading(_ result: Reading, from device: TestDevice, at time: Date) -> BatteryDevice {
        BatteryDevice(deviceID: device.key, deviceName: device.name, deviceType: displayName,
            deviceModel: device.modelCode, batteryLevel: result.level,
            chargingState: result.charging.map {
                Self.chargingState(isCharging: $0, level: result.level, isFull: result.full)
            } ?? .unknown,
            acPowered: result.ac, lastUpdate: time, sourceID: id)
    }

    @MainActor
    func attach(_ device: TestDevice, replacing previous: TestDevice? = nil,
                ifCurrent: () -> Bool = { true }, stream: BatteryStream? = nil, read: @escaping Reader) async throws {
        let key = device.key
        let token = lock.withLock { entries[key]?.token }
        let first = try await sample(device, read: read)
        try Task.checkCancellation()
        guard ifCurrent() else { throw CancellationError() }
        try lock.withLock {
            if let previous, entries[key]?.device != previous || entries[key]?.token != token { throw CancellationError() }
            entries[key] = Entry(device: device, read: read, stream: stream, last: first)
        }
    }

    @MainActor
    func attachHarmony(_ device: TestDevice, client: HDC, expected: String,
                       replacing previous: TestDevice? = nil, ifCurrent: () -> Bool = { true }) async throws {
        try await attach(device, replacing: previous, ifCurrent: ifCurrent, stream: {
            try await client.batteryReadings(device.id, expected: expected)
        }) {
            try await client.battery(device.id, expected: expected)
        }
    }

    // Streaming is reserved for a verified HDC reader during an active recording.
    // Replacing an address invalidates queued responses from the previous shell.
    func batteryStream(for key: String) -> (token: UUID, open: BatteryStream, physicalID: String, last: BatteryDevice)? {
        lock.withLock {
            guard let entry = entries[key], let open = entry.stream else { return nil }
            return (entry.token, open, entry.device.physicalID, entry.last)
        }
    }

    func accept(_ observation: HarmonyBatteryObservation, for key: String, token: UUID) -> BatteryDevice? {
        lock.withLock {
            guard let entry = entries[key], entry.token == token else { return nil }
            let result = Self.harmony(observation.text).map {
                reading($0, from: entry.device, at: observation.sampledAt)
            } ?? entry.last.unavailable
            entries[key]?.last = result
            entries[key]?.clock = observation.clock
            return result
        }
    }

    func refreshDevice(_ key: String) async -> BatteryDevice? {
        guard let entry = lock.withLock({ entries[key] }), !Task.isCancelled else { return nil }
        let result = try? await sample(entry.device, read: entry.read, clock: entry.clock)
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
        guard let levelText = kv["level"], let level = Int(levelText),
              let scale = Int(kv["scale"] ?? "100"), scale > 0, (0...scale).contains(level) else { return nil }
        let status = Int(kv["status"] ?? "") ?? 0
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
        guard kv["present"] == nil || kv["present"] == "1" || kv["present"] == "true" else { return nil }
        let percent: Int
        if let capacity = kv["capacity"] {
            // BatteryService also returns a batteryLevel enum. Never turn it
            // into a percentage when the real capacity is missing or invalid.
            guard let value = Int(capacity), (0...100).contains(value) else { return nil }
            percent = value
        } else {
            // Some HDC builds omit the dump header. An unlabeled integer
            // such as batteryLevel: 1 can be a state enum, not a full battery.
            guard let raw = kv["batterylevel"] else { return nil }
            let marked = raw.hasSuffix("%")
            let number = marked ? raw.dropLast().trimmingCharacters(in: .whitespaces) : raw
            guard let value = Double(number), (0...100).contains(value),
                  marked || value > 7 || (value <= 1 && number.contains(".")) else { return nil }
            percent = Int((!marked && value <= 1 ? value * 100 : value).rounded())
        }
        // Missing or negative service fields do not establish a charging
        // state. Keep a valid capacity even when the state is unknown.
        guard let plugged = Int(kv["pluggedtype"] ?? ""), plugged >= 0 else {
            return (percent, nil, false, false)
        }
        let powered = plugged > 0
        guard let chargeStatus = Int(kv["chargingstatus"] ?? ""), (0...3).contains(chargeStatus) else {
            return (percent, nil, false, powered)
        }
        let full = chargeStatus == 3 && powered
        let charging = powered && (chargeStatus == 1 || chargeStatus == 3)
        return (max(0, min(100, percent)), charging, full, powered)
    }
}
