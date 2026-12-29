import XPinCore
// Adapted from XPinPerfTest (GPL-3.0-only).
import Foundation

struct TestDevice: Identifiable, Hashable, Decodable, Sendable {
    let id: String
    let state: String
    var model: String?
    var transport: String? = nil
    var platform: DevicePlatform = .android
    var hardwareSerial: String? = nil
    var modelCode: String? = nil
    var osVersion: String? = nil
    var appleName: String? = nil
    var transportID: Int? = nil
    // Transport IDs are only unique within a particular ADB server.
    var adbSessionID: UUID? = nil
    var hdcOwned: Bool? = nil

    var isWireless: Bool { transport == "Wi-Fi" }
    var disconnectsLocally: Bool {
        !isWireless || platform == .iPhone || (platform == .harmonyOS && hdcOwned != true)
    }

    // A missing Wi-Fi serial cannot establish that two transports are different phones.
    // Use this conservative check for locks only, never to select a connection.
    func conflictsWithCapture(on other: TestDevice) -> Bool {
        if samePhone(as: other) { return true }
        guard platform == .android, other.platform == .android else { return false }
        return (isWireless && hardwareSerial == nil) || (other.isWireless && other.hardwareSerial == nil)
    }

    func samePhone(as other: TestDevice) -> Bool {
        physicalID == other.physicalID || sameAndroidWirelessDevice(as: other)
    }

    func sameAndroidWirelessDevice(as other: TestDevice) -> Bool {
        guard platform == .android, isWireless, other.platform == .android, other.isWireless else { return false }
        if let hardwareSerial, let serial = other.hardwareSerial { return hardwareSerial == serial }
        return ADB.hostPart(id) == ADB.hostPart(other.id)
    }

    var physicalID: String {
        if platform == .iPhone {
            return "ios:" + (id.hasPrefix("wifi:") ? String(id.dropFirst(5)) : id)
        }
        if platform == .harmonyOS { return "hdc:" + (hardwareSerial ?? id) }
        if let hardwareSerial { return "android:" + hardwareSerial }
        return isWireless ? "wifi:" + ADB.hostPart(id) : "android:" + id
    }

    private var displayModel: String {
        let displayModel = model?.replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return displayModel.flatMap { $0.isEmpty ? nil : $0 } ?? platform.rawValue
    }

    // Only the Apple bridge encodes the OS version in the model string.
    // Other separators may be part of the actual user-visible device name.
    var iOSVersion: String? {
        guard platform == .iPhone, let model, let split = model.range(of: " · iOS ", options: .backwards) else { return nil }
        return "iOS " + model[split.upperBound...]
    }

    var name: String {
        if platform == .iPhone, let appleName, !appleName.isEmpty { return appleName }
        let base = displayModel
        if platform == .iPhone, let split = base.range(of: " · iOS ", options: .backwards) {
            return String(base[..<split.lowerBound])
        }
        return base
    }

    var label: String {
        let base = platform == .iPhone ? name + (iOSVersion.map { " · " + $0 } ?? "") : displayModel
        if let transport, !transport.isEmpty { return "\(base) · \(transport)" }
        return base
    }
}

typealias DevicePlatform = XPinCore.DevicePlatform

struct ADB: Sendable, AndroidLink {
    typealias Row = TestDevice
    let executable: URL
    private let identityCache = IdentityCache()
    private let wireless: WirelessADBServer
    var diagnosticServer: WirelessADBServer { wireless }
    private var sessionID: UUID?
    private var pinnedTransport: Int?

    private let sharedCheck: SharedADBCheck?

    init(executable: URL, checkSharedServer: Bool = false) {
        sharedCheck = checkSharedServer ? SharedADBCheck() : nil
        self.executable = executable
        wireless = WirelessADBServer(executable: executable, application: "XPin ChargeTest")
    }

    /// Use a specific transport while recording. Reusing an IP should never
    /// silently redirect the running sampler to a different handset.
    func pinned(to device: TestDevice) -> ADB {
        var copy = scoped(to: device.adbSessionID)
        copy.pinnedTransport = device.transportID
        return copy
    }

    private func scoped(to sessionID: UUID?) -> ADB {
        var copy = self
        copy.sessionID = sessionID
        copy.pinnedTransport = nil
        return copy
    }

    private func selector(_ device: String) -> [String] {
        pinnedTransport.map { ["-t", String($0)] } ?? ["-s", device]
    }

    private actor IdentityCache {
        struct Key: Hashable {
            let session: UUID?
            let serial: String

            init(_ device: TestDevice) {
                session = device.adbSessionID
                serial = device.id
            }
        }

        private var entries: [Key: (Int, String?, DeviceIdentity)] = [:]

        func prune(to online: Set<Key>) {
            entries = entries.filter { online.contains($0.key) }
        }

        func get(_ device: TestDevice) -> DeviceIdentity? {
            guard let (transport, model, identity) = entries[Key(device)],
                  device.transportID == transport, device.model == model else { return nil }
            return identity
        }

        func store(_ identity: DeviceIdentity, for device: TestDevice) {
            guard let transport = device.transportID, identity.serial != nil else { return }
            entries[Key(device)] = (transport, device.model, identity)
        }
    }

    static func locate() -> ADB? {
        let environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let directories = [
            environment["ANDROID_HOME"], environment["ANDROID_SDK_ROOT"]
        ].compactMap { $0 }.map { "\($0)/platform-tools/adb" }
        // Prefer the copy bundled inside the app so XPinChargeTest works on Macs
        // without Android Platform Tools installed; XPIN_ADB still overrides.
        let bundled = Bundle.main.url(forResource: "adb", withExtension: nil)?.path
        let paths = [AppSettings(environment: environment)["ADB"]].compactMap { $0 }
            + [bundled].compactMap { $0 }
            + directories
            + ["\(home)/Library/Android/sdk/platform-tools/adb", "/opt/homebrew/bin/adb", "/usr/local/bin/adb"]
            + (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/adb" }
        return paths.first(where: FileManager.default.isExecutableFile(atPath:))
            .map { ADB(executable: URL(fileURLWithPath: $0), checkSharedServer: true) }
    }

    private func transports(discovery: DebugDiscovery = .explicit) async throws -> [TestDevice] {
        let output = try await run(["devices", "-l"], discovery: discovery)
        lazy var usbNames = AndroidUSBNames()
        return output.split(separator: "\n").compactMap { line in
            guard !line.hasPrefix("List of devices"), !line.hasPrefix("*") else { return nil }
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            guard fields.count >= 2 else { return nil }
            let serial = String(fields[0])
            let model = fields.first { $0.hasPrefix("model:") }.map { String($0.dropFirst(6)) }
            let transportID = fields.first { $0.hasPrefix("transport_id:") }
                .flatMap { Int($0.dropFirst("transport_id:".count)) }
            let wireless = Self.isWirelessSerial(serial)
            let product = wireless ? nil : usbNames.product(for: serial)
            return TestDevice(id: serial, state: String(fields[1]), model: product ?? model,
                              transport: wireless ? "Wi-Fi" : "USB", modelCode: model,
                              transportID: transportID, adbSessionID: sessionID)
        }
    }

    // Listing for the sidebar must neither inspect phones nor prune the sampling identity cache.
    func listedTransports() async throws -> [TestDevice] {
        var rows = try await scoped(to: nil).transports(discovery: .existingOnly)
        if let id = await wireless.runningID {
            let owned = try await scoped(to: id).transports(discovery: .existingOnly)
            rows += owned.filter(\.isWireless)
        }
        return rows
    }

    func devices(verifyWireless: Bool = false, excludingUSB skipped: Set<String> = [],
                 onlySession: UUID? = nil, onlyAddress: String? = nil, discovery: DebugDiscovery = .explicit,
                 inspect: Set<String>? = nil) async throws -> [TestDevice] {
        var result: [TestDevice] = []
        if onlySession == nil {
            result = try await scoped(to: nil).transports(discovery: discovery).filter { !skipped.contains($0.id) }
        }
        if let id = await wireless.runningID, onlySession == nil || onlySession == id {
            result += try await scoped(to: id).transports().filter(\.isWireless)
        }
        if let onlyAddress {
            result.removeAll { $0.id != onlyAddress }
        } else if onlySession == nil {
            await identityCache.prune(to: Set(result.filter { $0.state == "device" }.map(IdentityCache.Key.init)))
        }
        let indices = result.indices.filter { result[$0].state == "device" && (inspect?.contains(result[$0].id) ?? true) }
        for start in stride(from: 0, to: indices.count, by: 4) {
            try Task.checkCancellation()
            await withTaskGroup(of: (Int, DeviceIdentity).self) { group in
                for index in indices[start...].prefix(4) {
                    let device = result[index]
                    group.addTask {
                        // A public daemon may recycle an address and ID after restart.
                        let cacheable = !device.isWireless || device.adbSessionID != nil
                        if cacheable, !(verifyWireless && device.isWireless), let cached = await identityCache.get(device) {
                            return (index, cached)
                        }
                        let identity = await pinned(to: device).lookupIdentity(device: device.id)
                        if cacheable { await identityCache.store(identity, for: device) }
                        return (index, identity)
                    }
                }
                for await (index, identity) in group {
                    if let name = identity.name { result[index].model = name }
                    result[index].hardwareSerial = identity.serial
                    if let code = identity.modelCode { result[index].modelCode = code }
                }
            }
        }
        try Task.checkCancellation()
        return result
    }

    private struct DeviceIdentity: Sendable {
        var name: String?
        var serial: String?
        var modelCode: String?
    }

    private func lookupIdentity(device: String) async -> DeviceIdentity {
        let command = """
            printf 'XPIN_SERIAL=%s\\n' "$(getprop ro.serialno 2>/dev/null)"
            printf 'XPIN_MODEL=%s\\n' "$(getprop ro.product.model 2>/dev/null)"
            for p in \(Self.nameProperties.joined(separator: " ")); do
                v=$(getprop "$p" 2>/dev/null)
                [ -n "$v" ] && printf '%s=%s\\n' "$p" "$v"
            done
            exit 0
            """
        guard let output = try? await shell(device, command, timeout: 6) else {
            return DeviceIdentity()
        }
        return DeviceIdentity(
            name: Self.marketingName(from: output),
            serial: Self.hardwareSerial(from: output),
            modelCode: Self.marketingName(from: output, key: "XPIN_MODEL")
        )
    }

    private func connectOnce(address: String) async throws -> String {
        let output = try await run(["connect", address], timeout: 8)
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        if lower.contains("connected to"), !lower.contains("failed"), !lower.contains("cannot") {
            return text
        }
        throw CommandError.failed(text.isEmpty ? "无法连接 \(address)" : text)
    }

    struct Unreachable: LocalizedError {
        let address: String
        var errorDescription: String? {
            "无法访问 \(address)（No route to host）。请检查手机和 Mac 是否在同一网络，并允许 XPin ChargeTest 访问本地网络。"
        }
    }

    func connect(address rawAddress: String) async throws -> String {
        let address = Self.normalizedConnectAddress(rawAddress)
        guard !address.isEmpty else { throw CommandError.failed("请输入连接地址（IP:端口）") }
        do {
            // Share a pre-existing connection without taking ownership of it.
            if let list = try? await scoped(to: nil).transports(discovery: .existingOnly),
               list.contains(where: { $0.isWireless && $0.id == address && $0.state == "device" }) {
                return "already connected to \(address)"
            }
            let id = try await wireless.start()
            return try await scoped(to: id).connectOnce(address: address)
        } catch let error as CommandError where error.localizedDescription.localizedCaseInsensitiveContains("no route to host") {
            // adb can report this on stdout with a zero exit code or on stderr.
            throw Unreachable(address: address)
        }
    }

    func recover(_ link: WirelessRecovery) async -> [TestDevice] {
        await wireless.retry(link)
        return (try? await verifiedTransports(link.address)) ?? []
    }

    func historyServices() async -> String {
        (try? await run(["mdns", "services"], timeout: 3, discovery: .existingOnly)) ?? ""
    }

    func advertisedServices() async -> String {
        (try? await run(["mdns", "services"], timeout: 3)) ?? ""
    }

    typealias PortClosed = WirelessPortClosed

    func sharedTransports() async throws -> [TestDevice] { try await scoped(to: nil).transports() }
    func verifiedTransports(_ address: String) async throws -> [TestDevice] {
        try await devices(verifyWireless: true, onlyAddress: address)
    }
    func usbInfo(_ source: TestDevice, command: String) async throws -> String {
        try await pinned(to: source).shell(source.id, command)
    }
    func discardNewTransport(_ link: TestDevice, address: String) async {
        if let session = link.adbSessionID, let transport = link.transportID {
            let client = scoped(to: session)
            if let list = try? await client.transports(),
               list.contains(where: { $0.id == address && $0.transportID == transport }) {
                _ = try? await client.run(["disconnect", address], timeout: 3)
            }
        }
    }

    func restartWirelessServer() async throws {
        await wireless.stop()
        _ = try await wireless.start()
    }

    func closeWirelessSession() async {
        await sharedCheck?.close()
        await wireless.stop(permanently: true)
    }

    private func pairOnce(address: String, code: String) async throws -> String {
        let output = try await run(["pair", address, code], timeout: 20)
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        if lower.contains("successfully paired") || lower.contains("already paired") { return text }
        throw CommandError.failed(text.isEmpty ? "配对失败，请检查地址、配对码和 Wi‑Fi 连接" : text)
    }

    func pair(address rawAddress: String, code rawCode: String) async throws -> String {
        let address = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, !code.isEmpty else {
            throw CommandError.failed("请输入配对地址和 6 位配对码")
        }
        let id = try await wireless.start()
        return try await scoped(to: id).pairOnce(address: address, code: code)
    }

    func connectDiscoveredWireless(retries: Int = 1, excluding: Set<String> = [], host: String) async throws -> [String] {
        var unreachable: Unreachable?
        for attempt in 0..<max(1, retries) {
            if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
            guard let output = try? await run(["mdns", "services"], timeout: 5) else { continue }
            let existing = (try? await scoped(to: nil).transports(discovery: .existingOnly)) ?? []
            let shared = existing.filter { $0.isWireless && $0.state == "device" }.map(\.id)
            var batch: [String] = []
            for address in Self.mdnsWirelessAddresses(output, excluding: excluding.union(shared), requireTLS: true) {
                guard host == Self.hostPart(address) else { continue }
                do {
                    _ = try await connect(address: address)
                    batch.append(address)
                    break
                } catch let error as Unreachable {
                    unreachable = error
                } catch {
                    try Task.checkCancellation()
                }
            }
            if !batch.isEmpty { return batch }
        }
        // Offer recovery only for a phone the user explicitly paired.
        if let unreachable { throw unreachable }
        return []
    }

    // Never issue disconnect on the public ADB server. Only release the
    // verified private transport, without affecting other ports or clients.
    func releaseForgotten(_ row: TestDevice) async {
        guard row.platform == .android, row.isWireless, let serial = row.hardwareSerial,
              let session = row.adbSessionID, let transport = row.transportID,
              let device = try? DeviceLease(row.physicalID, exclusive: true),
              let endpoint = try? DeviceLease("wifi:" + Self.hostPart(row.id), exclusive: true) else { return }
        defer { withExtendedLifetime((device, endpoint)) {} }
        guard let list = try? await devices(verifyWireless: true, onlySession: session, onlyAddress: row.id),
              list.contains(where: { $0.state == "device" && $0.adbSessionID == session &&
                  $0.transportID == transport && $0.hardwareSerial == serial }) else { return }
        _ = try? await scoped(to: session).run(["disconnect", row.id], timeout: 3)
    }

    func disconnect(_ device: TestDevice) async throws -> Set<String> {
        guard device.platform == .android, device.isWireless, !device.id.isEmpty else {
            throw CommandError.failed("请选择 Android 无线设备。")
        }
        // Recheck the actual transport before disconnecting. A confirmation can
        // stay open while the device at this address is replaced.
        // Only recheck the private session. A shared server can contain hundreds of other phones.
        let list = try await devices(verifyWireless: true, onlySession: device.adbSessionID)
        guard let current = list.first(where: { $0.id == device.id && $0.adbSessionID == device.adbSessionID &&
                                                $0.state == "device" && $0.isWireless }),
              current.transportID == device.transportID,
              device.hardwareSerial == nil || current.hardwareSerial == device.hardwareSerial else {
            throw CommandError.failed("设备连接已变化，请重新查找后再试。")
        }
        // Disconnect extra ports only when the phone's serial confirms them.
        guard current.adbSessionID != nil else {
            throw CommandError.failed("共享 ADB 连接仅允许在本软件内移除。")
        }
        // A shared IP alone isn't enough to disconnect an unrelated transport.
        let targets = list.filter {
            $0.adbSessionID == current.adbSessionID && $0.state == "device" && $0.isWireless &&
                ($0.id == current.id || (current.hardwareSerial != nil && $0.hardwareSerial == current.hardwareSerial))
        }
        for target in targets {
            let output = try await scoped(to: target.adbSessionID).run(["disconnect", target.id], timeout: 8)
            guard output.localizedCaseInsensitiveContains("disconnected") else {
                throw CommandError.failed("未能断开 \(device.name) 的 Wi-Fi 连接，请重新查找后再试。")
            }
        }
        return Set(targets.map { Self.hostPart($0.id) })
    }

    func disconnectOwnedWireless() async {
        await wireless.stop()
    }

    func openConfirmedPort(_ source: TestDevice, serial: String) async throws -> TestDevice {
        let address = try await usbEndpoint(source, serial: serial, fallback: 5555)
        guard address.hasSuffix(":5555"), source.transportID != nil else {
            throw CommandError.failed("调试端口或 USB 连接已变化，请重新查找。")
        }
        try Task.checkCancellation()
        let client = pinned(to: source)
        do {
            let phone = try DeviceLease("android:" + serial, exclusive: true)
            let endpoint = try DeviceLease("wifi:" + Self.hostPart(address), exclusive: true)
            defer { withExtendedLifetime((phone, endpoint)) {} }
            _ = try await client.run(client.selector(source.id) + ["tcpip", "5555"], timeout: 10)
        }
        for attempt in 0..<5 {
            try await Task.sleep(for: .milliseconds(800))
            do { return try await reconnect(address: address, serial: serial) }
            catch let error as CommandError where attempt < 4 && error.localizedDescription.localizedCaseInsensitiveContains("connection refused") { continue }
        }
        throw PortClosed()
    }

    func shell(_ device: String, _ command: String, timeout: Double = 4) async throws -> String {
        try await run(selector(device) + ["shell", command], timeout: timeout)
    }

    func battery(_ phone: TestDevice) async throws -> String {
        let client = pinned(to: phone)
        return try await Self.verifiedRead("dumpsys battery", serial: phone.hardwareSerial) {
            try await client.shell(phone.id, $0, timeout: 3)
        }
    }

    private func run(_ arguments: [String], timeout: Double = 6, input: URL? = nil,
                     discovery: DebugDiscovery = .explicit) async throws -> String {
        if let sessionID {
            return try await wireless.run(on: sessionID, arguments, timeout: timeout, input: input)
        }
        if let sharedCheck, try await !sharedCheck.validate(executable, discovery: discovery) { return "" }
        // If our client has to launch a server, do not request paired Wi-Fi connections.
        var environment = ProcessInfo.processInfo.environment
        environment["ADB_MDNS_AUTO_CONNECT"] = "0"
        return try await Subprocess.run(executable, arguments, timeout: timeout, input: input, environment: environment)
    }
}
