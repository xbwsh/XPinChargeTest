import XPinCore
import Foundation
import Combine

extension TestDevice: LinkDevice {
    var sourceID: String {
        switch platform {
        case .android: return "adb"
        case .harmonyOS: return "hdc"
        case .iPhone: return "libimobiledevice"
        }
    }
    var key: String { platform == .iPhone && id.hasPrefix("wifi:") ? String(id.dropFirst(5)) : id }
    var rowID: String { sourceID + ":" + id }
    var owned: Bool { adbSessionID != nil || hdcOwned == true }
}

// Presentation only. Preserve the complete transport list for USB guards and cleanup.
struct ChargeSidebarDevices {
    let rows: [TestDevice]
    let wired: Set<String>

    init(available: [TestDevice], active: [TestDevice], history: [WirelessPeer] = []) {
        wired = Set(available.filter { !$0.isWireless }.map(\.physicalID))
        let known = Set(history.map(\.id))
        var visible: [TestDevice] = []
        for device in available where !active.contains(where: { $0.samePhone(as: device) }) {
            if device.state == "offline", let id = ConnectionHistory.sidebarIdentity(device), known.contains(id) {
                continue
            }
            if let index = visible.firstIndex(where: { $0.samePhone(as: device) }) {
                if rank(device) > rank(visible[index]) { visible[index] = device }
            } else {
                visible.append(device)
            }
        }
        rows = visible

        func rank(_ device: TestDevice) -> (Int, Int) {
            (device.state == "device" ? 2 : device.state == "unauthorized" ? 1 : 0, device.isWireless ? 1 : 0)
        }
    }
}

struct AppleScan: Decodable {
    let devices: [TestDevice]
    let usbComplete: Bool
    let wifiComplete: Bool

    static func find(_ helper: URL, known: Set<String>, skipping: Set<String>) async throws -> AppleScan {
        let args = ["devices"] + known.sorted().flatMap { ["--known", $0] }
            + skipping.sorted().flatMap { ["--exclude", $0] }
        let text = try await Subprocess.run(helper, args, timeout: 9)
        return try JSONDecoder().decode(Self.self, from: Data(text.utf8))
    }
}

@MainActor
final class PairingSession: ObservableObject {
    @Published private(set) var devices: [TestDevice] = []
    @Published private(set) var active: [String: TestDevice] = [:]
    @Published private(set) var scanning = false
    @Published private(set) var busy = false
    @Published private(set) var searched = false
    @Published private(set) var status = ""
    @Published private(set) var history: [WirelessPeer] = []
    @Published private(set) var availability: [String: LinkAvailability] = [:]
    @Published var pauseReason: String?
    @Published private(set) var disconnecting: String?
    private let store: WirelessHistoryStore
    private var connections = ConnectionHistory()
    private var detachedRows: [String: String] = [:]
    private var checks: [String: RetrySchedule] = [:]
    private var pendingLeases: [DeviceLease] = []
    @Published var pending: TestDevice? {
        didSet { if pending == nil { pendingLeases.removeAll() } }
    }
    // Background scans are passive. User actions supersede them without
    // disabling the sidebar or letting a late scan overwrite newer results.
    private var revision = 0
    private var shuttingDown = false
    private var known = Set<String>()
    private var hidden = Set<String>()
    private var leases: [String: [DeviceLease]] = [:]
    private var lastDiscovery: [TestDevice]?
    private var incompletePlatforms = Set<DevicePlatform>()

    func diagnostics() -> ConnectionDiagnostics {
        let sidebar = ChargeSidebarDevices(available: available, active: Array(active.values))
        return ConnectionDiagnostics(adb: adb?.executable, hdc: hdc?.executable, helper: helper,
                                     wireless: adb?.diagnosticServer, scanned: lastDiscovery,
                                     visible: sidebar.rows + Array(active.values), incomplete: incompletePlatforms)
    }

    private let adb = ADB.locate()
    private let hdc = HDC.locate()
    var hasHDC: Bool { hdc != nil }
    private let helper: URL
    init(helper: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/XPinChargeTestIOS"),
         store: WirelessHistoryStore = WirelessHistoryStore()) {
        self.store = store
        self.helper = helper
    }

    var available: [TestDevice] {
        devices.filter { d in
            !hidden.contains(d.rowID) && !active.values.contains { $0.samePhone(as: d) && d.isWireless }
        }
    }

    private func android(manual: Bool) async throws -> [TestDevice] {
        guard let adb else { throw CommandError.failed("未找到 ADB") }
        return try await adb.devices(verifyWireless: manual, discovery: manual ? .explicit : .automatic)
    }

    private func harmony(manual: Bool) async throws -> [TestDevice] {
        guard let hdc else { throw CommandError.failed(HDC.missingToolMessage) }
        return try await hdc.devices(discovery: manual ? .explicit : .automatic)
    }

    func search(manual: Bool) async {
        guard !busy, !scanning, pending == nil else { return }
        refreshHistory()
        if manual { hidden.removeAll(); detachedRows.removeAll(); checks.removeAll() }
        await scan(manual: manual, background: !manual)
    }

    private let discoveryTasks = DiscoveryTasks()

    private func scan(manual: Bool, background: Bool = false) async {
        await discoveryTasks.run { await self.performScan(manual: manual, background: background) }
    }

    private func performScan(manual: Bool, background: Bool) async {
        guard !shuttingDown else { return }
        revision += 1
        let current = revision
        if !background { scanning = true }
        if !searched { searched = true }
        defer { if !background { scanning = false } }
        let skip = Set(active.values.filter { $0.platform == .iPhone }.map(\.id))
        async let apple = AppleScan.find(helper, known: known, skipping: skip)
        async let androidRows = android(manual: manual)
        async let harmonyRows = harmony(manual: manual)
        var rows: [TestDevice] = []
        var issues: [String] = []
        var incomplete = Set<DevicePlatform>()
        do {
            let result = try await apple
            rows += result.devices
            known.formUnion(result.devices.map(\.key))
            if !result.wifiComplete || !result.usbComplete {
                incomplete.insert(.iPhone)
                issues.append("iPhone 查找不完整，请检查信任和 Wi-Fi 同步")
            }
        } catch {
            incomplete.insert(.iPhone)
            issues.append("iPhone · " + error.localizedDescription)
        }
        do { rows += try await androidRows } catch {
            incomplete.insert(.android)
            issues.append("Android · " + error.localizedDescription)
        }
        do { rows += try await harmonyRows } catch {
            incomplete.insert(.harmonyOS)
            issues.append("鸿蒙 · " + error.localizedDescription)
        }
        var unique = [TestDevice]()
        for row in rows.sorted(by: { ($0.state != "device" ? 1 : 0, $0.owned ? 0 : 1, $0.rowID) <
                                       ($1.state != "device" ? 1 : 0, $1.owned ? 0 : 1, $1.rowID) }) {
            if !unique.contains(where: { $0.rowID == row.rowID || ($0.isWireless && row.isWireless && $0.samePhone(as: row)) }) {
                unique.append(row)
            }
        }
        guard revision == current, !Task.isCancelled else { return }
        lastDiscovery = rows
        incompletePlatforms = incomplete
        if devices != unique { devices = unique }
        status = issues.joined(separator: "\n")
        let arrivals = connections.arrivals(Array(active.values) + available, incomplete: incomplete)
        if !arrivals.isEmpty {
            for peer in arrivals {
                checks[peer.id] = nil
                availability[peer.id] = nil
            }
            refreshHistory(adding: arrivals)
        }
        if devices.isEmpty && active.isEmpty && status.isEmpty { status = "未找到设备，请解锁手机并检查授权或 Wi-Fi。" }
    }

    var offlinePeers: [WirelessPeer] {
        ConnectionHistory.offline(history, connected: Array(active.values) + available)
    }

    func refreshHistory(adding: [WirelessPeer] = [], forgetting: Set<String> = []) {
        do {
            let rows = try store.update(adding: adding, forgetting: forgetting)
            if rows != history { history = rows }
        } catch { status = "无法同步历史设备 · " + error.localizedDescription }
    }

    func availabilityFor(_ peer: WirelessPeer) -> LinkAvailability {
        ConnectionHistory.status(peer, last: availability[peer.id], detached: detachedRows[peer.id] != nil)
    }

    func recheck(_ peer: WirelessPeer, engine: SamplingEngine) async {
        guard !busy, !scanning, pending == nil, offlinePeers.contains(peer) else { return }
        if peer.platform == .iPhone { known.insert(peer.serial) }
        if let row = detachedRows.removeValue(forKey: peer.id) { hidden.remove(row) }
        checks[peer.id] = nil
        await scan(manual: false)
        await checkHistory(engine, only: peer.id)
    }

    private func checkHistory(_ engine: SamplingEngine, only: String? = nil) async {
        let now = ProcessInfo.processInfo.systemUptime
        guard !shuttingDown, engine.state != .running else { return }
        let peers = only.map { id in offlinePeers.filter { $0.id == id } } ?? Array(offlinePeers.prefix(5))
        let services = peers.contains { $0.platform == .android && now >= (checks[$0.id]?.next ?? 0) }
            ? await adb?.historyServices() ?? "" : ""
        for peer in peers {
            guard !Task.isCancelled, !busy, !scanning, pending == nil, engine.state != .running else { return }
            guard now >= (checks[peer.id]?.next ?? 0), !devices.contains(where: { WirelessPeer($0)?.id == peer.id }) else { continue }
            let endpoint: String
            switch ConnectionHistory.probe(peer, services: services, visible: devices) {
            case .result(let state):
                checks[peer.id, default: RetrySchedule()].update(now: now, reachable: false)
                availability[peer.id] = state
                continue
            case .endpoint(let address):
                endpoint = address
            }
            let token = revision
            let reachable = await LinkProbe.reachable(endpoint)
            guard token == revision, !Task.isCancelled, history.contains(peer) else { return }
            checks[peer.id, default: RetrySchedule()].update(now: now, reachable: reachable)
            availability[peer.id] = reachable ? .reachable : .unavailable
        }
    }

    func reconnect(_ peer: WirelessPeer) async throws -> TestDevice {
        guard !busy, !scanning, pending == nil else { throw CommandError.failed("请等待连接完成。") }
        busy = true
        revision += 1
        availability[peer.id] = .connecting
        defer {
            busy = false
            if availability[peer.id] == .connecting { availability[peer.id] = .failed }
        }
        let target: TestDevice?
        switch peer.platform {
        case .android:
            guard let adb else { throw CommandError.failed("未找到 ADB") }
            let usb = devices.first { $0.platform == .android && !$0.isWireless && $0.hardwareSerial == peer.serial }
            target = try await adb.resolveWireless(serial: peer.serial, usb: usb, stored: peer.address)
        case .harmonyOS:
            guard let hdc else { throw CommandError.failed(HDC.missingToolMessage) }
            let key = try await hdc.reconnect(peer, known: devices)
            target = try await hdc.devices().first { $0.id == key }
        case .iPhone:
            let skip = Set(active.values.filter { $0.platform == .iPhone }.map(\.id))
            let scan = try await AppleScan.find(helper, known: [peer.serial], skipping: skip)
            target = scan.devices.first { $0.id == "wifi:" + peer.serial }
        }
        guard let target, WirelessPeer(target)?.id == peer.id else {
            throw CommandError.failed("未找到原设备，请检查无线调试、信任状态和 Wi-Fi。")
        }
        hidden.remove(target.rowID)
        detachedRows[peer.id] = nil
        devices.removeAll { $0.rowID == target.rowID }
        devices.append(target)
        availability[peer.id] = .reachable
        return target
    }

    nonisolated static func requireUnplugged(_ phones: [TestDevice], usb: [TestDevice]) throws {
        for d in phones {
            guard WirelessPeer(d) != nil else { throw CommandError.failed("请先核实无线设备身份。") }
            for row in usb where !row.isWireless && row.platform == d.platform {
                if row.samePhone(as: d) || row.id == d.hardwareSerial {
                    throw CommandError.failed("请先拔掉「\(d.name)」连接 Mac 的 USB 线，再通过 Wi-Fi 测试。")
                }
                if row.platform != .iPhone && row.hardwareSerial == nil {
                    throw CommandError.failed("无法核实 \(d.platform.rawValue) USB 设备身份，请授权或拔掉数据线后重试。")
                }
            }
        }
    }

    private func checkUSB(_ phones: [TestDevice]) async throws {
        var rows: [TestDevice] = []
        for platform in Set(phones.map(\.platform)) {
            switch platform {
            case .iPhone:
                let ids = try await Subprocess.run(helper, ["-l"], timeout: 3)
                rows += ids.split(whereSeparator: \.isWhitespace).map {
                    TestDevice(id: String($0), state: "device", platform: .iPhone)
                }
            case .android:
                guard let adb else { throw CommandError.failed("无法检测 Android USB 连接。") }
                for var usb in try await adb.sharedTransports() where !usb.isWireless {
                    if usb.state == "device" {
                        usb.hardwareSerial = try await adb.pinned(to: usb).shell(usb.id, "getprop ro.serialno")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if usb.hardwareSerial == "" { usb.hardwareSerial = nil }
                    }
                    rows.append(usb)
                }
            case .harmonyOS:
                guard let hdc else { throw CommandError.failed(HDC.missingToolMessage) }
                for var usb in try await hdc.targets() where !usb.isWireless && usb.state != "offline" {
                    usb.hardwareSerial = try await hdc.verifiedIdentity(usb.id)
                    rows.append(usb)
                }
            }
        }
        try Task.checkCancellation()
        try Self.requireUnplugged(phones, usb: rows)
    }

    private var announced = Set<String>()
    private func updatePresence(_ running: Bool) {
        let keys = running ? Set(active.values.map(\.physicalID)) : []
        for key in announced.subtracting(keys) { CapturePresence.shared.set(key, kind: .charging, active: false) }
        for key in keys.subtracting(announced) { CapturePresence.shared.set(key, kind: .charging, active: true) }
        announced = keys
    }

    func begin(_ engine: SamplingEngine) async throws {
        guard !busy, !scanning, pending == nil, engine.state != .running,
              !engine.selectedDeviceIDs.isEmpty, engine.selectedDeviceIDs == Set(active.keys) else {
            throw CommandError.failed("请先完成无线设备连接。")
        }
        busy = true
        defer { busy = false }
        revision += 1
        let before = engine.state
        try await checkUSB(Array(active.values))
        guard engine.state == before else { throw CancellationError() }
        engine.onRunChange = { [weak self] running in self?.updatePresence(running) }
        await engine.start()
    }

    func guardUSB(_ engine: SamplingEngine) async {
        while !shuttingDown && !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard engine.state == .running else { continue }
            do { try await checkUSB(Array(active.values)) }
            catch {
                guard !Task.isCancelled, engine.state == .running else { continue }
                engine.pause()
                pauseReason = "已暂停测试 · " + error.localizedDescription
            }
        }
    }

    @Published private(set) var recoveringKey: String?
    private var misses: [String: Int] = [:]

    // Rebind only an existing reader on our private ADB server. Never change
    // the selected devices, their leases, or the recording key during recovery.
    private func recoverReaders(_ engine: SamplingEngine) async {
        guard let adb, let source = engine.source(for: "adb") as? WirelessSource else { return }
        let token = revision
        for (key, device) in active {
            guard !Task.isCancelled, token == revision, !busy, engine.state == .running else { return }
            guard let link = WirelessRecovery(device, session: device.adbSessionID, transport: device.transportID) else { continue }
            if engine.devices.contains(where: { $0.id == key && $0.lastUpdate != nil && $0.batteryLevel >= 0 }) {
                misses[key] = nil
                continue
            }
            let count = (misses[key] ?? 0) + 1
            misses[key] = count
            recoveringKey = key
            defer { recoveringKey = nil }
            guard var candidates = try? await adb.verifiedTransports(key), token == revision,
                  !Task.isCancelled, engine.state == .running else { continue }
            if link.shouldRetry(misses: count, visible: candidates) {
                candidates = await adb.recover(link)
            }
            guard let target = candidates.first(where: {
                link.accepts($0, session: $0.adbSessionID, transport: $0.transportID)
            }), target.transportID != device.transportID, token == revision,
                engine.state == .running, !Task.isCancelled else { continue }
            let pinned = adb.pinned(to: target)
            do {
                try await source.attach(target, replacing: device) {
                    try await pinned.shell(target.id, "dumpsys battery", timeout: 3)
                }
                if active[key] == device { active[key] = target }
            } catch { continue }
        }
    }

    func watch(_ engine: SamplingEngine) async {
        await search(manual: false)
        await checkHistory(engine)
        while !shuttingDown && !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(engine.state == .running ? 3 : 10)) }
            catch { return }
            if engine.state == .running { refreshHistory(); await recoverReaders(engine); continue }
            misses.removeAll()
            await search(manual: false)
            await checkHistory(engine)
        }
    }

    func manual(platform: DevicePlatform, address raw: String, code: String?) async throws -> TestDevice {
        guard !busy, !scanning else { throw CommandError.failed("请等待查找完成。") }
        revision += 1
        busy = true
        defer { busy = false }
        let address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if platform == .harmonyOS {
            guard let hdc else { throw CommandError.failed(HDC.missingToolMessage) }
            try await hdc.connect(address)
        } else {
            guard let adb else { throw CommandError.failed("未找到 ADB") }
            guard !address.isEmpty, !address.hasPrefix("-"), !address.contains(where: \.isWhitespace) else {
                throw CommandError.failed("请输入有效的连接地址。")
            }
            if let code {
                guard code.count == 6, code.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                    throw CommandError.failed("请输入 6 位数字配对码。")
                }
                _ = try await adb.pair(address: address, code: code)
                _ = try await adb.connectDiscoveredWireless(retries: 3, host: ADB.hostPart(address))
            } else { _ = try await adb.connect(address: address) }
        }
        await scan(manual: false)
        let matches = devices.filter {
            $0.platform == platform && $0.state == "device" && $0.isWireless &&
            (code == nil ? $0.id == ADB.normalizedConnectAddress(address) : ADB.hostPart($0.id) == ADB.hostPart(address))
        }
        guard matches.count == 1, let target = matches.first else {
            throw CommandError.failed(code == nil ? "未确认无线连接，请检查调试授权。" : "已配对，请改用无线调试主页的连接地址。")
        }
        hidden.remove(target.rowID)
        return target
    }

    func wireless(_ device: TestDevice, confirmed: Bool = false) async throws -> TestDevice {
        guard !busy, !scanning, devices.contains(device), device.state == "device" else {
            throw CommandError.failed("设备状态已变化，请重新查找。")
        }
        guard !active.values.contains(where: { $0.samePhone(as: device) }) else {
            throw CommandError.failed("此设备已在监控中。")
        }
        if device.isWireless && (device.platform != .harmonyOS || device.hardwareSerial != nil) { return device }
        revision += 1
        busy = true
        defer { busy = false }
        var verified = device
        if device.platform == .harmonyOS, device.hardwareSerial == nil, let hdc {
            verified.hardwareSerial = try await hdc.verifiedIdentity(device.id, expected: device.hardwareSerial)
            if verified.isWireless { return verified }
        }
        let device = verified
        if let existing = devices.first(where: { $0.isWireless && $0.samePhone(as: device) && $0.state == "device" }) {
            hidden.remove(existing.rowID)
            return existing
        }
        let address: String
        switch device.platform {
        case .iPhone:
            address = "wifi:" + device.key
        case .android:
            guard let adb else { throw CommandError.failed("未找到 ADB") }
            guard let serial = device.hardwareSerial else { throw CommandError.failed("请先授权 USB 调试并核实设备身份。") }
            do { address = try await adb.resolveWireless(serial: serial, usb: device, stored: nil).id }
            catch is WirelessPortClosed {
                guard confirmed else { throw WirelessPortClosed() }
                address = try await adb.openConfirmedPort(device, serial: serial).id
            }
        case .harmonyOS:
            guard let hdc else { throw CommandError.failed(HDC.missingToolMessage) }
            address = try await hdc.enableWireless(from: device, allowPortRestart: confirmed)
        }
        await scan(manual: false)
        guard let target = devices.first(where: { $0.platform == device.platform && $0.id == address && $0.isWireless && $0.state == "device" }),
              device.hardwareSerial == nil || target.hardwareSerial == device.hardwareSerial else {
            throw CommandError.failed(device.platform == .iPhone ? "请在 Finder 中信任 iPhone，启用「接入 Wi-Fi 时显示此 iPhone」，再查找设备。" : "无法核对无线设备身份，请重新查找。")
        }
        hidden.remove(target.rowID)
        return target
    }

    func attach(_ d: TestDevice, engine: SamplingEngine, probe: Bool = false) async throws {
        guard !busy, d.isWireless, d.state == "device", let source = engine.source(for: d.sourceID),
              !active.values.contains(where: { ($0.key == d.key || $0.samePhone(as: d)) && $0.rowID != d.rowID }) else {
            throw CommandError.failed("请选择尚未监控的 Wi-Fi 设备。")
        }
        revision += 1
        busy = true
        defer { busy = false }
        if !probe { try await checkUSB([d]) }
        if d.platform == .android, let adb {
            guard let serial = d.hardwareSerial,
                  try await adb.verifiedTransports(d.id).contains(where: {
                      $0.hardwareSerial == serial && $0.transportID == d.transportID && $0.adbSessionID == d.adbSessionID
                  }) else { throw CommandError.failed("设备已变化，请重新查找并核实无线连接。") }
        }
        var held: [DeviceLease] = []
        defer { withExtendedLifetime(held) {} }
        let dataSource: BatteryDataSource
        if probe {
            guard active[d.key] == nil else { throw CommandError.failed("此设备已在监控中。") }
            dataSource = d.platform == .iPhone ? LibimobiledeviceSource(helpers: helper.deletingLastPathComponent()) : WirelessSource(d.sourceID)
        } else { dataSource = source }
        if let phone = dataSource as? LibimobiledeviceSource {
            guard await Task.detached(operation: { phone.activate(d.key) }).value else {
                throw CommandError.failed("无法通过 Wi-Fi 读取电量，请解锁 iPhone 并检查 Finder 信任和 Wi-Fi 同步。")
            }
        } else if let wireless = dataSource as? WirelessSource, d.platform == .android, let adb {
            held = try DeviceLease.reading(d.physicalID, endpoint: ADB.hostPart(d.id))
            let pinned = adb.pinned(to: d)
            try await wireless.attach(d) {
                try await pinned.shell(d.id, "dumpsys battery", timeout: 3)
            }
        } else if let wireless = dataSource as? WirelessSource, let hdc, d.platform == .harmonyOS {
            let serial: String
            if let verified = d.hardwareSerial { serial = verified }
            else { serial = try await hdc.verifiedIdentity(d.id) }
            held = try DeviceLease.reading("hdc:" + serial, endpoint: ADB.hostPart(d.id))
            try await wireless.attach(d) {
                try await hdc.battery(d.id, expected: serial)
            }
        } else { throw CommandError.failed("缺少设备工具。") }
        if let peer = WirelessPeer(d) {
            detachedRows[peer.id] = nil
            refreshHistory(adding: [peer])
            availability[peer.id] = .reachable
        }
        if probe {
            dataSource.deactivate(d.key)
            pendingLeases = held
            pending = d
            return
        }
        leases[d.key] = held
        misses[d.key] = nil
        active[d.key] = d
        updatePresence(engine.state == .running)
        engine.chooseDevices(engine.selectedDeviceIDs.union([d.key]))
        await engine.refreshOnce()
    }

    func reconnect(_ key: String, engine: SamplingEngine) async throws {
        guard let old = active[key], !busy, !scanning else { throw CommandError.failed("请在查找完成后重试。") }
        if old.platform == .iPhone { return try await attach(old, engine: engine) }
        let target: TestDevice
        // Keep a recording bound to its original key even after an address change.
        if old.platform == .harmonyOS, let peer = WirelessPeer(old) {
            target = try await reconnect(peer)
            guard target.key == key else { throw CommandError.failed("设备地址已更改，请结束原测试后重新连接。") }
        } else if old.platform == .android && old.adbSessionID != nil && old.id.contains(":") {
            target = try await manual(platform: .android, address: old.id, code: nil)
        } else if let current = devices.first(where: { $0.rowID == old.rowID && $0.state == "device" }) {
            target = current
        } else {
            target = try await manual(platform: old.platform, address: key, code: nil)
        }
        guard (old.hardwareSerial != nil && old.hardwareSerial == target.hardwareSerial) ||
              (old.transportID != nil && old.transportID == target.transportID && old.adbSessionID == target.adbSessionID) else {
            throw CommandError.failed("设备身份不符，请重新查找。")
        }
        try await attach(target, engine: engine)
    }

    func disconnect(_ d: TestDevice, engine: SamplingEngine) async throws {
        guard !busy else { throw CommandError.failed("请等待连接完成。") }
        revision += 1
        busy = true
        defer { busy = false }
        guard !((engine.state == .running || engine.state == .paused) &&
                active.values.contains(where: { $0.samePhone(as: d) })) else {
            throw CommandError.failed("请先结束这台设备的测试，再断开连接。")
        }
        disconnecting = d.rowID
        defer { disconnecting = nil }
        if pending?.rowID == d.rowID { pending = nil }
        if active[d.key]?.rowID == d.rowID { leases[d.key] = nil }
        var failure: Error?
        do {
            if d.adbSessionID != nil { _ = try await adb?.disconnect(d) }
            if d.hdcOwned == true { try await hdc?.disconnect(d) }
        } catch { failure = error }
        hidden.insert(d.rowID)
        if let peer = WirelessPeer.verified(d) {
            detachedRows[peer.id] = d.rowID
            availability[peer.id] = .detached
        }
        if active[d.key]?.rowID == d.rowID {
            active[d.key] = nil
            engine.chooseDevices(engine.selectedDeviceIDs.subtracting([d.key]))
            if let source = engine.source(for: d.sourceID) {
                await Task.detached { source.deactivate(d.key) }.value
            }
            await engine.refreshOnce()
        }
        _ = connections.arrivals(Array(active.values) + available)
        if let failure { throw CommandError.failed("已从应用移除，未确认无线通道已断开。 " + failure.localizedDescription) }
    }

    func close() async { await beginShutdown().value }

    func beginShutdown(phone: LibimobiledeviceSource? = nil) -> Task<Void, Never> {
        shuttingDown = true
        discoveryTasks.shutdown()
        updatePresence(false)
        revision += 1
        pendingLeases.removeAll()
        leases.removeAll()
        return Task.detached(priority: .userInitiated) { [adb, hdc] in
            async let android: Void = adb?.closeWirelessSession() ?? ()
            async let harmony: Void = hdc?.closeWirelessSession() ?? ()
            phone?.shutdown()
            _ = await (android, harmony)
        }
    }
}
