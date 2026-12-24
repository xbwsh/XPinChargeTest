import Foundation
import XPinCore

@main
struct ChargeRegression {
    static func channelLifecycle() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let helper = folder.appendingPathComponent("XPinChargeTestIOS")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "Tests/Fixtures/XPinChargeTestIOS"), to: helper)
        let source = LibimobiledeviceSource(helpers: folder)
        let initial = await source.refresh()
        let scan = try await AppleScan.find(helper, known: [], skipping: [])
        precondition(initial.devices.isEmpty && scan.devices.count == 2)
        precondition(scan.devices[0].samePhone(as: scan.devices[1]) && scan.devices[1].key == "demo")
        precondition(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("starts").path))
        precondition(source.activate("demo"))
        let warm = await source.refresh()
        precondition(warm.devices.first?.batteryLevel == 12)
        let recovered = await source.refresh()
        precondition(recovered.devices.first?.batteryLevel == 21)
        try Data().write(to: folder.appendingPathComponent("bad"))
        let failed = await source.refresh()
        precondition(failed.devices.first?.batteryLevel == -1 && !failed.status.isReady && failed.devices.first?.lastUpdate == recovered.devices.first?.lastUpdate)
        source.deactivate("demo")
        let idle = await source.refresh()
        precondition(idle.devices.first?.lastUpdate == nil && !source.isActive("demo"))

        print("PASS manual discovery, reuse, disconnect recovery, stale timestamp and removal")
    }

    static func harmonyIdentity() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tool = folder.appendingPathComponent("hdc")
        let script = """
        #!/bin/bash
        cd "$(dirname "$0")" || exit 1
        if [[ $1 == list ]]; then
            echo "192.0.2.1:5555 TCP Offline"
            echo "test USB Connected"
        elif [[ $2 == test ]]; then
            if [[ $4 == 'bm get -u' ]]; then
                if [[ -f retry ]]; then printf '%064d\n' 1; else touch retry; fi
            fi
        elif [[ $2 == 192.0.2.2:5555 ]]; then
            printf '%064d\ncapacity: 98\n' 2
        fi
        """
        try script.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let client = HDC(executable: tool)
        let devices = try await client.devices()
        let expected = String(repeating: "0", count: 63) + "1"
        precondition(devices.count == 1 && devices.first?.hardwareSerial == expected)
        do {
            _ = try await client.verifiedIdentity("192.0.2.1:5555")
            fatalError("offline transport accepted")
        } catch CommandError.failed(let message) { precondition(message.contains("离线")) }
        do {
            _ = try await client.battery("192.0.2.2:5555", expected: expected)
            fatalError("wrong device accepted")
        } catch CommandError.failed(let message) { precondition(message.contains("身份已变化")) }
        print("PASS Harmony identity retry, stale transport filtering, offline diagnosis and mismatch rejection")
    }

    @MainActor static func disconnectedSamples() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SessionStore(directory: folder)
        let sources = ["adb", "hdc", "libimobiledevice"].map { CachedSource(id: $0) }
        let engine = SamplingEngine(sources: sources, store: store)
        engine.chooseDevices(Set(sources.flatMap { [$0.id, $0.id + "-online"] }))
        await engine.start()
        for _ in 0..<100 {
            if engine.sampleCount >= 18 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        engine.pause()
        let session = engine.stop()!
        for source in sources {
            let rows = session.samples.filter { $0.deviceID == source.id }
            precondition(rows.map(\.batteryLevel) == [73, -1, 73])
            precondition(rows[1].isStale && !rows[1].acPowered && rows[1].chargingState == .unknown)
            let payload = try CSVExporter.shared.devicePayload(session, deviceID: source.id).get()
            precondition(CSVExporter.shared.csvText(for: payload.session).split(whereSeparator: \.isNewline).count == 2)
            precondition(engine.recentSamples(for: source.id + "-online").map(\.batteryLevel) == [73,73,73])
        }
        let curves = BatteryCurve.curves(for: session)
        precondition(curves.count == 6)
        for curve in curves {
            if curve.id.hasSuffix("-online") {
                precondition(curve.plotted.count == 2 && curve.readings.count == 3)
                precondition(curve.nearest(to: curve.readings[1].sample.elapsedSeconds)?.id == curve.readings[1].id)
            } else {
                precondition(curve.plotted.map(\.segment) == [0, 1])
                let middle = (curve.readings[0].sample.elapsedSeconds + curve.readings[1].sample.elapsedSeconds) / 2
                precondition(curve.nearest(to: middle) == nil)
            }
        }
        print("PASS battery curves separate devices, preserve gaps and retain hover samples")
        precondition(engine.staleSampleCount == 3)
        store.flushDraft()
        let file = try FileHandle(forWritingTo: folder.appendingPathComponent("draft.jsonl"))
        try file.seekToEnd()
        try file.write(contentsOf: Data("{".utf8))
        try file.close()
        let draftHistory = await store.loadHistory()
        precondition(store.loadDraft()?.samples == session.samples && draftHistory.isEmpty)
        store.clearDraft()
        try JSONEncoder().encode(session).write(to: folder.appendingPathComponent("draft.json"))
        precondition(store.loadDraft()?.samples == session.samples)
        store.clearDraft()
        precondition(store.loadDraft() == nil)
        _ = try store.save(session).get()
        try store.delete(session.id)
        engine.forgetFinishedSession(UUID())
        precondition(engine.state == .finished && engine.sampleCount > 0)
        engine.forgetFinishedSession(session.id)
        precondition(engine.state == .idle && engine.sampleCount == 0 && engine.elapsedSeconds == 0)
        precondition(engine.recentSamples(for: sources[0].id).isEmpty)
        let afterDelete = await store.loadHistory()
        precondition(afterDelete.isEmpty)
        do {
            try store.delete(session.id)
            preconditionFailure("missing record reported as deleted")
        } catch CocoaError.fileNoSuchFile {}
        print("PASS cached readings suppressed, same levels retained, mixed connectivity, recovery and CSV")
    }

    @MainActor static func usbLifecycle() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let helper = dir.appendingPathComponent("XPinChargeTestIOS")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "Tests/Fixtures/XPinChargeTestIOS"), to: helper)
        let store = WirelessHistoryStore(directory: dir)
        let links = PairingSession(helper: helper, store: store)
        let source = LibimobiledeviceSource(helpers: dir)
        let engine = SamplingEngine(sources: [source], store: SessionStore(directory: dir))
        let phone = TestDevice(id: "wifi:demo", state: "device", transport: "Wi-Fi", platform: .iPhone)
        let cable = dir.appendingPathComponent("plugged")
        try Data().write(to: cable)
        do {
            try await links.attach(phone, engine: engine)
            fatalError("accepted plugged device")
        } catch CommandError.failed { }
        precondition(links.active.isEmpty)
        try FileManager.default.removeItem(at: cable)
        try await links.attach(phone, engine: engine)
        let saved = try store.load()
        precondition(saved.first?.serial == "demo")
        try Data().write(to: cable)
        do {
            try await links.begin(engine)
            fatalError("started with USB")
        } catch CommandError.failed { }
        try FileManager.default.removeItem(at: cable)
        try await links.begin(engine)
        let guardTask = Task { await links.guardUSB(engine) }
        defer { guardTask.cancel(); source.deactivate("demo") }
        try Data().write(to: cable)
        for _ in 0..<60 where engine.state == .running { try await Task.sleep(for: .milliseconds(100)) }
        precondition(engine.state == .paused && links.pauseReason != nil)
        do {
            try await links.begin(engine)
            fatalError("resumed with USB")
        } catch CommandError.failed { }
        try FileManager.default.removeItem(at: cable)
        try await links.begin(engine)
        precondition(engine.state == .running)
        _ = engine.stop()
        print("PASS USB attach, start, replug pause, blocked resume and wireless recovery")
    }

    static func fullHistory(_ sample: TestSession) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SessionStore(directory: folder)
        var ids = [UUID]()
        for i in 0..<24 {
            let date = sample.startedAt.addingTimeInterval(Double(i))
            let row = TestSession(id: UUID(), startedAt: date, endedAt: date, durationSeconds: 1,
                                  sourceID: sample.sourceID, deviceIDs: sample.deviceIDs, samples: sample.samples)
            ids.append(row.id)
            if i.isMultiple(of: 2) {
                try JSONEncoder().encode(row).write(to: folder.appendingPathComponent("\(row.id).json"))
            } else {
                _ = try store.save(row).get()
            }
        }
        let first = await store.loadHistory()
        precondition(first.map(\.id) == Array(ids.reversed()))
        let oldest = try await store.load(ids[0])
        precondition(oldest.samples == sample.samples && first.last?.filterNames == ["设备 a", "设备 b"])
        _ = try CSVExporter.shared.devicePayload(oldest, deviceID: "a").get()
        let cache = folder.appendingPathComponent(".\(oldest.id).json.summary-v1")
        let original = folder.appendingPathComponent("\(oldest.id).json")
        precondition(FileManager.default.fileExists(atPath: cache.path))
        try Data("broken".utf8).write(to: cache)
        let rebuilt = await store.loadHistory()
        precondition(rebuilt.count == 24)
        let updated = TestSession(id: oldest.id, startedAt: oldest.startedAt, endedAt: oldest.endedAt,
                                  durationSeconds: 1, sourceID: oldest.sourceID, deviceIDs: ["a"],
                                  samples: Array(oldest.samples.prefix(1)))
        try JSONEncoder().encode(updated).write(to: original, options: .atomic)
        let changed = await store.loadHistory()
        precondition(changed.last?.sampleCount == 1)
        try store.delete(oldest.id)
        let remaining = await store.loadHistory()
        precondition(remaining.count == 23 && !FileManager.default.fileExists(atPath: cache.path))
        print("PASS 24 records, legacy index, lazy open, export, cache rebuild and deletion")
    }

    static func main() async throws {
        try await usbLifecycle()
        for platform in DevicePlatform.allCases {
            let apple = platform == .iPhone
            let phone = TestDevice(id: apple ? "wifi:demo" : "192.168.1.2:5555", state: "device",
                                   transport: "Wi-Fi", platform: platform, hardwareSerial: apple ? nil : "demo")
            var usb = TestDevice(id: apple ? "demo" : "USB-1", state: "device", transport: "USB",
                                 platform: platform, hardwareSerial: apple ? nil : "demo")
            var history = ConnectionHistory()
            precondition(history.arrivals([usb, phone]).map(\.address) == [phone.id])
            precondition(WirelessPeer.verified(usb)?.id == WirelessPeer(phone)?.id)
            try PairingSession.requireUnplugged([phone], usb: [])
            do {
                try PairingSession.requireUnplugged([phone], usb: [usb])
                fatalError("USB guard bypassed for \(platform)")
            } catch CommandError.failed { }
            usb.hardwareSerial = "other"
            if !apple { try PairingSession.requireUnplugged([phone], usb: [usb]) }
        }
        print("PASS USB gate for iPhone, Android and Harmony")
        try await disconnectedSamples()
        try await harmonyIdentity()
        try await channelLifecycle()
        let sample = LibimobiledeviceSource.parseBattery("BatteryCurrentCapacity: 81\nBatteryIsCharging: true")
        precondition(sample?.level == 81 && sample?.charging == true)
        precondition(LibimobiledeviceSource.parseBattery("CurrentCapacity: 105\nExternalConnected: 1") == nil)
        let adb = WirelessSource("adb")
        let usb = TestDevice(id: "demo", state: "device", transport: "USB")
        do {
            try await adb.attach(usb) { fatalError("USB must never be sampled") }
            fatalError("accepted USB")
        } catch CommandError.failed { }
        let harmony = try HDC.targets("demo USB Connected\n192.168.1.2:5555 TCP Connected")
        precondition(harmony.count == 2 && !harmony[0].isWireless && harmony[1].isWireless)
        let hdc = WirelessSource("hdc")
        do {
            try await hdc.attach(harmony[0]) { fatalError("USB must never be sampled") }
            fatalError("accepted USB")
        } catch CommandError.failed { }
        try await hdc.attach(harmony[1]) { "capacity: 42\nchargingStatus: 1\npluggedType: 2" }
        let hs = await hdc.refresh()
        precondition(hs.devices.first?.batteryLevel == 42 && hs.devices.first?.chargingState == .charging)
        let wireless = TestDevice(id: "192.168.1.3:5555", state: "device", transport: "Wi-Fi", hardwareSerial: "demo")
        let paired = ChargeSidebarDevices(available: [usb, wireless], active: [])
        let lost = TestDevice(id: wireless.id, state: "offline", transport: "Wi-Fi", hardwareSerial: "demo")
        precondition(ChargeSidebarDevices(available: [lost, usb], active: []).rows == [usb])
        precondition(ChargeSidebarDevices(available: [lost], active: [], history: [WirelessPeer(wireless)!]).rows.isEmpty)
        precondition(paired.rows == [wireless] && paired.wired.contains(wireless.physicalID))
        precondition(ChargeSidebarDevices(available: [usb], active: [wireless]).rows.isEmpty)
        precondition(ChargeSidebarDevices(available: [usb], active: []).rows == [usb])
        precondition(ChargeSidebarDevices(available: harmony, active: [wireless]).rows.count == 2)

        precondition(wireless.samePhone(as: usb))
        try await adb.attach(wireless) { "level: 73\nstatus: 2\nAC powered: true" }
        let reading = await adb.refresh()
        precondition(reading.devices.first?.batteryLevel == 73 && reading.devices.first?.chargingState == .charging)
        var rebound = wireless
        rebound.transportID = 42
        try await adb.attach(rebound, replacing: wireless) { "level: 74" }
        let resumed = await adb.refresh()
        precondition(resumed.devices.first?.batteryLevel == 74)
        adb.deactivate(wireless.id)
        do {
            try await adb.attach(rebound, replacing: rebound) { "level: 75" }
            fatalError("recovery revived a detached device")
        } catch is CancellationError { }
        let after = await adb.refresh()
        precondition(after.devices.isEmpty)
        let found = ADB.mdnsWirelessAddresses("a _adb-tls-connect._tcp 192.168.1.3:4000\nb _adb-tls-pairing._tcp 192.168.1.3:4001")
        precondition(found == ["192.168.1.3:4000"])
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let rows = [("a", 23), ("a", 23), ("b", 90), ("a", -1), ("a", 24)].map { key, level in
            BatterySample(id: UUID(), index: 1, timestamp: now, elapsedSeconds: 1,
                          deviceID: key, deviceName: "设备 " + key, batteryLevel: level,
                          chargingState: .charging, acPowered: true, deviceLastUpdate: level == 24 ? now.addingTimeInterval(1) : now,
                          dataAgeSeconds: 0, isStale: false, sourceID: "adb")
        }
        let session = TestSession(id: UUID(), startedAt: now, endedAt: now, durationSeconds: 1,
                                  sourceID: "adb", deviceIDs: ["a","b"], samples: rows)
        await MainActor.run {
            let engine = SamplingEngine(sources: [])
            engine.restore(session)
            precondition(engine.recentSamples(for: "a", limit: 2).map(\.batteryLevel) == [-1, 24])
            precondition(engine.recentSamples(for: "b").map(\.batteryLevel) == [90])
            print("PASS recent samples keep the newest row last for each device")
        }
        let charts = BatteryCurve.curves(for: session)
        let comparison = BatteryCurveScale(charts)
        precondition(comparison.ticks.first! <= 23 && comparison.ticks.last! >= 90)
        precondition(comparison.duration == 1 && comparison.timeTicks == [0, 1])
        precondition(BatteryCurveScale([charts[1]]).ticks != comparison.ticks)
        precondition(charts[0].readings.map(\.sample.batteryLevel) == [23, 24])
        precondition(charts[1].plotted.count == 1 && charts[1].nearest(to: 1)?.batteryLevel == 90)
        try await fullHistory(session)
        precondition(HistoryEntry(session).deviceNames == "设备 a、设备 b")
        let file = try CSVExporter.shared.devicePayload(session, deviceID: "a").get()
        precondition(HistoryEntry(file.session).deviceNames == "设备 a")
        precondition(file.fileName == "25℃_设备 a_24.csv")
        let csv = CSVExporter.shared.csvText(for: file.session)
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy/M/d HH:mm:ss"
        let stamp = date.string(from: now)
        precondition(csv == "\(stamp),23\r\n\(stamp),24\r\n")
        precondition(UpdateService.isNewer("1.0.10", than: "1.0.2"))
        precondition(!UpdateService.isNewer("1.0.2", than: "1.0.2"))
        func release(_ name: String, gitee: Bool) throws -> UpdateRelease {
            let host = gitee ? "gitee.com" : "github.com"
            let assets = ["", ".sig", ".sha256"].map { suffix in
                ["name": name+suffix, "browser_download_url": "https://\(host)/xbwsh/XPinChargeTest/releases/download/v1.0.3/\(name)\(suffix)"]
            }
            let data = try JSONSerialization.data(withJSONObject: ["tag_name":"v1.0.3","assets":assets])
            return try UpdateService.parseRelease(data, gitee: gitee, architecture: "arm64")
        }
        let zip = "XPinChargeTest-1.0.3-arm64.zip"
        let result = UpdateService.preferred(gitee: try release(zip, gitee: true), github: try release(zip, gitee: false))
        precondition(result?.sources.map { $0.archive.host } == ["gitee.com","github.com"])
        let wrong = try release("XPinPerfTest-1.0.3-arm64.zip", gitee: false)
        precondition(!wrong.supportsInAppUpdate)
        print("PASS battery parsing, Wi-Fi guards, per-device CSV, channel selection and product isolation")
    }
}

private final class CachedSource: BatteryDataSource {
    let id: String
    var displayName: String { id }
    private var previous: Date?
    private var tick = 0
    init(id: String) { self.id = id }
    func isActive(_ key: String) -> Bool { true }
    func deactivate(_ key: String) {}
    func refresh() async -> SourceSnapshot {
        tick += 1
        let now = Date()
        if tick != 2 { previous = now }
        let devices = [id, id + "-online"].map { key in
            BatteryDevice(deviceID: key, deviceName: key, deviceType: id, deviceModel: nil,
                          batteryLevel: 73, chargingState: .charging, acPowered: true,
                          lastUpdate: key == id ? previous : now, sourceID: id)
        }
        return SourceSnapshot(devices: devices, status: tick == 2 ? .degraded("") : .ready(""), fetchedAt: now)
    }
}
