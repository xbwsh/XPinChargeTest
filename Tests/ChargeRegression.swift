import Foundation
import XPinCore

@main
struct ChargeRegression {
    @MainActor
    static func androidReaderIdentity() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tool = folder.appendingPathComponent("adb")
        let script = #"""
        #!/bin/bash
        set -eu
        cd "$(dirname "$0")"
        read address transport serial level < phone
        if [[ "$1" == devices ]]; then
            echo "$address device model:Test transport_id:$transport"
        elif [[ "$1" == -t && "$2" == "$transport" && "$3" == shell ]]; then
            if [[ "$4" == *getprop*ro.serialno* ]]; then echo "XPIN_SERIAL=$serial"; fi
            if [[ "$4" == *'dumpsys battery'* ]]; then echo "level: $level"; fi
        else
            exit 1
        fi
        """#
        try script.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let key = "192.0.2.1:5555"
        func phone(_ serial: String, _ transport: Int, _ level: Int, address: String = "192.0.2.1:5555") throws {
            try "\(address) \(transport) \(serial) \(level)\n".write(to: folder.appendingPathComponent("phone"),
                                                                      atomically: true, encoding: .utf8)
        }
        let source = WirelessSource("adb")
        let store = SessionStore(directory: folder.appendingPathComponent("sessions"))
        let monitor = try fixtureMeter(in: folder)
        defer { monitor.retain([]) }
        let meter = try await monitor.discover()[0]
        let engine = SamplingEngine(sources: [source], store: store, powerZ: monitor)
        let adb = ADB(executable: tool)
        let links = PairingSession(helper: URL(fileURLWithPath: "/usr/bin/false"),
                                   store: WirelessHistoryStore(directory: folder), adb: adb, hdc: nil)
        func manual() async throws -> TestDevice {
            let found = try await links.manual(platform: .android, address: key, code: nil)
            return try await links.wireless(found)
        }
        try phone("first", 2, 15)
        let original = try await manual()
        try await links.attach(original, engine: engine)
        try engine.bindPowerZ(meter, to: key)
        try await links.begin(engine)
        let session = engine.resetTarget
        for _ in 0..<60 where engine.samples.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        precondition(engine.samples.first?.batteryLevel == 15)

        // A new public daemon reused the same transport number. No manual reconnect.
        try phone("second", 2, 88, address: "192.0.2.2:5555")
        for _ in 0..<60 where engine.samples.last?.isStale != true { try await Task.sleep(for: .milliseconds(50)) }
        precondition(engine.samples.last?.isStale == true)
        try phone("second", 2, 88)
        let rescanned = try await adb.devices()
        precondition(rescanned.first?.hardwareSerial == "second")
        let reading = await source.refreshDevice(key)
        precondition(reading?.batteryLevel == -1)
        await links.search()
        do { try await links.reconnect(key, engine: engine); fatalError("trusted a reused transport ID") }
        catch CommandError.failed { }

        // Even a new transport and two successful identity lookups cannot give
        // another phone the original key, including via a stale disconnect action.
        try phone("second", 7, 88)
        let replacement = try await manual()
        precondition(replacement.hardwareSerial == "second" && replacement.transportID == 7)
        for _ in 0..<2 {
            do { try await links.attach(replacement, engine: engine); fatalError("replaced recording device") }
            catch CommandError.failed { }
            do { try await links.disconnect(replacement, engine: engine); fatalError("released recording key") }
            catch CommandError.failed { }
            precondition(links.active[key] == original && source.isActive(key) && engine.resetTarget == session)
            precondition(monitor.live[key]?.meter == meter && monitor.live.count == 1)
            if engine.state == .running { engine.pause() }
        }
        // The original phone may return on a new transport and resume the same session.
        try phone("first", 8, 16)
        try await links.begin(engine)
        let watch = Task { await links.watch(engine) }
        for _ in 0..<140 where engine.samples.last?.batteryLevel != 16 { try await Task.sleep(for: .milliseconds(50)) }
        watch.cancel()
        await watch.value
        precondition(links.active[key]?.transportID == 8 && links.active[key]?.hardwareSerial == "first")
        precondition(engine.samples.last?.batteryLevel == 16)
        engine.pause()
        try phone("second", 8, 88)
        let afterRecovery = await source.refreshDevice(key)
        precondition(afterRecovery?.batteryLevel == -1)
        let result = engine.stop()!
        precondition(result.id == session && result.deviceIDs == [key])
        precondition(result.samples.last?.batteryLevel == 16 && !result.samples.contains { $0.batteryLevel == 88 })
        precondition(result.hasPowerZ && result.powerZ!.allSatisfy { $0.deviceID == key && $0.port == meter.port })
        _ = try store.save(result).get()
        let reopened = try await store.load(result.id)
        precondition(reopened.samples == result.samples && reopened.powerZ == result.powerZ)
        let payload = try CSVExporter.shared.devicePayload(reopened, deviceID: key).get()
        precondition(Set(payload.session.samples.map(\.batteryLevel)) == [15, 16])
        let runs = try await result.analysisRuns()
        precondition(runs.count == 1 && runs[0].traces[.level]?.contains { $0.value == 88 } == false)
        await links.close()
        store.flushDraft()
        print("PASS Android per-read identity, same-key replacement refused, pause and verified recovery")
    }

    static func channelLifecycle() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let helper = folder.appendingPathComponent("XPinChargeTestIOS")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "Tests/Fixtures/XPinChargeTestIOS"), to: helper)
        let source = LibimobiledeviceSource(helpers: folder)
        let initial = await source.refresh()
        let scan = try await AppleScan.find(helper, inspect: [], skipping: [])
        precondition(initial.devices.isEmpty && scan.devices.count == 2)
        precondition(scan.devices.allSatisfy { $0.name == "iPhone18promax" && $0.iOSVersion == "iOS 27.3" })
        precondition(WirelessPeer(scan.devices[1])?.name == "iPhone18promax")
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
        precondition(source.isActive("demo"))
        try FileManager.default.removeItem(at: folder.appendingPathComponent("bad"))
        let resumed = await source.refresh()
        precondition(resumed.devices.first?.batteryLevel == 41 && resumed.status.isReady)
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
        if [[ $1 == tconn ]]; then touch unwanted; exit 1; fi
        if [[ $1 == list ]]; then
            echo "192.0.2.1:5555 TCP Offline"
            echo "test USB Connected"
        elif [[ $2 == test ]]; then
            if [[ $4 == *'param get'* && $4 != *'bm get -u'* ]]; then
                echo "const.product.name=HUAWEI Mate 70 Pro+ "
                echo "const.product.model=PLA-AL10"
            elif [[ $4 == 'bm get -u' ]]; then
                if [[ -f retry ]]; then printf '%064d\n' 1; else touch retry; fi
            fi
        elif [[ $2 == 192.0.2.2:5555 ]]; then
            printf '%064d\ncapacity: 98\n' 2
        fi
        """
        try script.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let client = HDC(executable: tool)
        let labels = try await client.devices(inspect: [], includeNames: true)
        precondition(labels.first?.name == "HUAWEI Mate 70 Pro+" && labels.first?.modelCode == "PLA-AL10")
        precondition(labels.first?.hardwareSerial == nil && !FileManager.default.fileExists(atPath: folder.appendingPathComponent("retry").path))
        let devices = try await client.devices()
        let expected = String(repeating: "0", count: 63) + "1"
        precondition(devices.count == 1 && devices.first?.hardwareSerial == expected)
        let recovered = try await client.devices(includeNames: true)
        precondition(recovered.first?.hardwareSerial == expected && recovered.first?.name == "HUAWEI Mate 70 Pro+")
        precondition(recovered.first?.modelCode == "PLA-AL10")
        do {
            _ = try await client.verifiedIdentity("192.0.2.1:5555")
            fatalError("offline transport accepted")
        } catch CommandError.failed(let message) { precondition(message.contains("离线")) }
        do {
            _ = try await client.battery("192.0.2.2:5555", expected: expected)
            fatalError("wrong device accepted")
        } catch CommandError.failed(let message) { precondition(message.contains("身份已变化")) }
        do {
            _ = try await client.battery("192.0.2.1:5555", expected: expected)
            fatalError("offline battery accepted")
        } catch {
            precondition(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("unwanted").path))
        }
        print("PASS Harmony identity retry, stale transport filtering, offline diagnosis and mismatch rejection")
    }

    @MainActor static func harmonyStream() async throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let tool = folder.appendingPathComponent("hdc")
        let script = #"""
        #!/bin/bash
        cd "$(dirname "$0")" || exit 1
        if [[ "$4" != *XPIN_CLOCK* ]]; then
            printf '%064d\ncapacity: 30\n' 1
            exit
        fi
        echo $$ >> streams
        echo 'XPIN_CLOCK=1700000000000 +0000'
        sleep 1.3
        for i in 0 1; do
            printf '%064d\n' 1
            echo "Current time: 2023-11-14 22:13:2$i.100"
            echo "capacity: $((70+i))"
            echo "XPIN_END=170000000${i}150"
        done
        exec sleep 6
        """#
        try script.write(to: tool, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let client = HDC(executable: tool)
        let serial = String(repeating: "0", count: 63) + "1"
        let phone = TestDevice(id: "192.0.2.1:5555", state: "device", transport: "Wi-Fi",
                               platform: .harmonyOS, hardwareSerial: serial)
        let source = WirelessSource("hdc")
        let engine = SamplingEngine(sources: [source], store: SessionStore(directory: folder.appendingPathComponent("session")))
        try await source.attachHarmony(phone, client: client, expected: serial)
        engine.chooseDevices([phone.key])
        let pids = folder.appendingPathComponent("streams")
        func launches() -> [Int32] {
            ((try? String(contentsOf: pids, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { Int32($0) }
        }
        precondition(launches().isEmpty)
        await engine.start()
        for _ in 0..<75 where engine.samples.count < 2 { try await Task.sleep(for: .milliseconds(40)) }
        let rows = engine.samples
        precondition(rows.map(\.batteryLevel) == [70,71] && engine.staleSampleCount == 0)
        precondition(abs(rows[1].elapsedSeconds - rows[0].elapsedSeconds - 1) < 0.001)
        precondition((rows[0].dataAgeSeconds ?? 0) > 1 && launches().count == 1)
        precondition(engine.batteryCurve(for: phone.key)?.readings.map(\.sample) == rows)
        engine.pause()
        try await Task.sleep(for: .milliseconds(140))
        precondition(engine.samples == rows && launches().allSatisfy { kill($0,0) != 0 })
        engine.resume()
        for _ in 0..<40 where launches().count < 2 { try await Task.sleep(for: .milliseconds(25)) }
        try engine.resetRecording(engine.resetTarget!)
        // When a once-working shell stalls, verify subsequent independent
        // reads instead of repeatedly waiting for the same stream to time out.
        for _ in 0..<210 where engine.samples.count < 4 { try await Task.sleep(for: .milliseconds(40)) }
        let session = engine.stop()!
        precondition(session.samples.map(\.batteryLevel) == [70,71,30,30] && launches().count == 3)
        precondition(session.samples[2].elapsedSeconds - session.samples[1].elapsedSeconds > 3)
        try await Task.sleep(for: .milliseconds(150))
        precondition(launches().allSatisfy { kill($0,0) != 0 })
        precondition(WirelessSource.harmony("capacity: -1\nbatteryLevel: 3") == nil)
        precondition(WirelessSource.harmony("BatteryService\nbatteryLevel: 3") == nil)
        precondition(WirelessSource.harmony("present: 0\ncapacity: 0") == nil)
        precondition(WirelessSource.harmony("capacity: 0")?.level == 0)
        precondition(WirelessSource.harmony("batteryLevel: 0.42")?.level == 42)
        precondition(WirelessSource.harmony("batteryLevel: 1.0")?.level == 100)
        precondition(WirelessSource.harmony("batteryLevel: 1%")?.level == 1)
        precondition(WirelessSource.harmony("batteryLevel: 62")?.level == 62)
        for code in 0...7 { precondition(WirelessSource.harmony("batteryLevel: \(code)") == nil) }
        let unknown = WirelessSource.harmony("capacity: 72\npluggedType: -1\nchargingStatus: 1")
        precondition(unknown?.level == 72 && unknown?.charging == nil && unknown?.ac == false)
        precondition(WirelessSource.android("level: 125\nscale: 250")?.level == 50)
        precondition(WirelessSource.android("level: 95\nscale: 90") == nil)
        precondition(WirelessSource.android("level: 90\nscale: invalid") == nil)
        print("PASS Harmony delayed real timestamps, stream timeout fallback, cleanup and no pre-reset replay")

        let changingPower = #"""
        #!/bin/bash
        cd "$(dirname "$0")" || exit 1
        if [[ "$4" == *XPIN_CLOCK* ]]; then
            echo $$ >> streams
            echo 'XPIN_CLOCK=1700000000000 +0000'
            sleep 0.25
            printf '%064d\n' 1
            echo 'Current time: 2023-11-14 22:13:20.100'
            printf 'capacity: 43\npluggedType: 0\nchargingStatus: 0\n'
            echo 'XPIN_END=1700000000150'
            exec sleep 6
        fi
        echo read >> polls
        printf '%064d\n' 1
        case $(wc -l < polls | tr -d ' ') in
            1|2) printf 'capacity: 41\npluggedType: 0\nchargingStatus: 0\n' ;;
            3) printf 'capacity: 42\npluggedType: 1\nchargingStatus: 1\n' ;;
            *) printf 'capacity: 44\npluggedType: 0\nchargingStatus: 0\n' ;;
        esac
        """#
        try changingPower.write(to: tool, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        try await source.attachHarmony(phone, client: client, expected: serial)
        await engine.start()
        for _ in 0..<155 where engine.samples.count < 4 { try await Task.sleep(for: .milliseconds(40)) }
        let switched = engine.stop()!.samples
        precondition(switched.map(\.batteryLevel) == [41,42,43,44] && launches().count == 4)
        precondition(switched.map(\.acPowered) == [false,true,false,false])
        precondition(switched[3].elapsedSeconds - switched[2].elapsedSeconds > 0.8)
        print("PASS Harmony discharging polls, powered stream and unplugged handoff without duplicate samples")
    }

    @MainActor static func harmonyMove() async throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let tool = folder.appendingPathComponent("hdc")
        let script = #"""
        #!/bin/bash
        cd "$(dirname "$0")" || exit 1
        addr=$(cat route)
        if [[ $1 == tconn || $3 == tmode ]]; then touch unwanted; exit 1; fi
        if [[ $1 == list ]]; then
            echo "192.0.2.1:38457 TCP Offline"
            echo "$addr TCP Connected"
            if [[ -e usb ]]; then echo "mobile USB Connected"; fi
        elif [[ $2 == "$addr" || ( $2 == mobile && -e usb ) ]]; then
            printf '%064d\n' 9
            echo "const.product.name=Test Harmony"
            case "$2" in
                192.0.2.2:*) echo "capacity: 71" ;;
                192.0.2.3:*) echo "capacity: 72" ;;
                *) echo "capacity: 73" ;;
            esac
        else
            echo '[Fail] target unavailable'
        fi
        """#
        try script.write(to: tool, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let history = WirelessHistoryStore(directory: folder)
        let client = HDC(executable: tool)
        let links = PairingSession(helper: URL(fileURLWithPath: "/usr/bin/false"), store: history, adb: nil, hdc: client)
        let source = WirelessSource("hdc")
        let engine = SamplingEngine(sources: [source], store: SessionStore(directory: folder.appendingPathComponent("record")))
        let route = folder.appendingPathComponent("route")
        let usb = folder.appendingPathComponent("usb")
        try Data().write(to: usb)
        try "192.0.2.2:5555".write(to: route, atomically: true, encoding: .utf8)
        await links.search()
        let selected = try await links.wireless(links.devices.first { !$0.isWireless }!)
        let key = selected.key
        precondition(links.active.isEmpty && selected.id == "192.0.2.2:5555" && key != selected.id)
        try fm.removeItem(at: usb)
        try await links.attach(selected, engine: engine)
        precondition(engine.devices.first?.batteryLevel == 71 && links.active[key] == selected)
        try "192.0.2.3:38654".write(to: route, atomically: true, encoding: .utf8)
        await links.search()
        precondition(links.history.first?.address == "192.0.2.3:38654" && links.active[key] == selected)
        await engine.refreshOnce()
        precondition(engine.devices.first?.batteryLevel == -1 && links.active[key] == selected)
        try await links.reconnect(key, engine: engine)
        precondition(links.active[key]?.id == "192.0.2.3:38654" && engine.devices.first?.batteryLevel == 72)
        await engine.start()
        let watch = Task { await links.watch(engine) }
        defer { watch.cancel() }
        let id = engine.resetTarget
        for _ in 0..<50 where engine.samples.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        try "192.0.2.4:5577".write(to: route, atomically: true, encoding: .utf8)
        for _ in 0..<160 where engine.samples.last?.batteryLevel != 73 {
            try await Task.sleep(for: .milliseconds(50))
        }
        watch.cancel()
        await watch.value
        let record = engine.stop()!
        precondition(record.id == id && record.deviceIDs == [key] && record.samples.allSatisfy { $0.deviceID == key })
        precondition(record.samples.first?.batteryLevel == 72 && record.samples.last?.batteryLevel == 73)
        precondition(record.samples.contains { $0.isStale && $0.batteryLevel == -1 })
        let curve = engine.batteryCurve(for: key)!
        precondition(curve.readings.first?.segment != curve.readings.last?.segment)
        precondition(curve.nearest(to: record.samples.first { $0.isStale }!.elapsedSeconds) == nil)
        precondition(links.active[key]?.id == "192.0.2.4:5577" && links.history.first?.address == "192.0.2.4:5577")
        try await links.disconnect(links.active[key]!, engine: engine)
        await links.search()
        precondition(links.active.isEmpty && !source.isActive(key) && engine.selectedDeviceIDs.isEmpty)
        await links.close()
        precondition(!fm.fileExists(atPath: folder.appendingPathComponent("unwanted").path))
        print("PASS Harmony USB handoff, discovery without attach, manual and running address recovery, gap and detach")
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
        let links = PairingSession(helper: helper, store: store, adb: nil, hdc: nil)
        let source = LibimobiledeviceSource(helpers: dir)
        let engine = SamplingEngine(sources: [source], store: SessionStore(directory: dir))
        let phone = TestDevice(id: "wifi:demo", state: "device", transport: "Wi-Fi", platform: .iPhone)
        let watch = Task { await links.watch(engine) }
        try await Task.sleep(for: .milliseconds(100))
        watch.cancel()
        await watch.value
        precondition(!links.searched && links.devices.isEmpty && links.active.isEmpty)
        await links.search()
        precondition(links.available.contains { $0.id == phone.id } && links.active.isEmpty &&
                     !source.isActive("demo") && links.history.isEmpty)
        let queries = try String(contentsOf: dir.appendingPathComponent("queries"), encoding: .utf8)
        precondition(queries.contains("devices --list-only --models") && !queries.contains("--inspect"))
        let pending = links.sidebarPending
        precondition(pending.count == 1 && pending.first?.id == phone.id && pending.first?.modelCode == "iPhone19,7")
        let target = try await links.wireless(links.available.first { $0.id == phone.id }!)
        precondition(target.appleName == "iPhone18promax")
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
        let peer = saved[0]
        precondition(!store.canForget(peer))
        links.refreshHistory(forgetting: [peer.id])
        precondition(links.history == saved && links.status.contains("无法忘记"))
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
        precondition(!store.canForget(peer))
        do {
            try await links.begin(engine)
            fatalError("resumed with USB")
        } catch CommandError.failed { }
        try FileManager.default.removeItem(at: cable)
        try await links.begin(engine)
        precondition(engine.state == .running)
        _ = engine.stop()
        try await links.disconnect(phone, engine: engine)
        precondition(store.canForget(peer))
        await links.search()
        precondition(links.available.contains { $0.id == phone.id } && links.active.isEmpty &&
                     !source.isActive("demo") && engine.selectedDeviceIDs.isEmpty)
        try Data().write(to: dir.appendingPathComponent("empty"))
        await links.search()
        precondition(links.devices.isEmpty && links.active.isEmpty)
        precondition(links.status.contains("Android · 未找到 ADB") && links.status.contains(HDC.missingToolMessage))
        await links.close()
        let empty = PairingSession(helper: helper, store: store, adb: ADB(executable: helper), hdc: HDC(executable: helper))
        await empty.search()
        precondition(empty.searched && empty.devices.isEmpty && empty.active.isEmpty && empty.status.isEmpty)
        await empty.close()
        print("PASS manual startup, discovery, disconnect suppression and empty device list")
        print("PASS USB attach, start, replug pause, blocked resume and wireless recovery")
    }

    static func draftConflicts(_ full: TestSession) async throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        let store = SessionStore(directory: folder)
        let journal = folder.appendingPathComponent("draft.jsonl")
        let legacy = folder.appendingPathComponent("draft.json")
        let prefix = TestSession(id: full.id, startedAt: full.startedAt, endedAt: full.endedAt,
                                 durationSeconds: 0.5, sourceID: full.sourceID, deviceIDs: full.deviceIDs,
                                 samples: Array(full.samples.prefix(2)))
        func truncated() throws {
            var data = try JSONEncoder().encode(prefix)
            data.append(contentsOf: "\n{\"id\":".utf8)
            try data.write(to: journal)
        }
        // A crash before the final save still recovers complete batches.
        try truncated()
        let offered = store.loadDraft()!
        precondition(offered == prefix && full.samples.count == 5)
        guard case .restored = try await store.restoreDraft(offered) else { fatalError("not restored") }
        let identical = try store.inspectDraft()
        precondition(identical.draft == nil && identical.backup == nil && !fm.fileExists(atPath: journal.path))
        let restored = try await store.load(full.id)
        precondition(restored == prefix)

        // A regular save/edit can replace an existing file. A recovery cannot.
        let file = try store.save(full).get()
        let original = try Data(contentsOf: file)
        try truncated()
        let check = try store.inspectDraft()
        precondition(check.draft == nil && !fm.fileExists(atPath: journal.path))
        let backup = try JSONDecoder().decode(TestSession.self, from: Data(contentsOf: check.backup!))
        precondition(backup == prefix)
        try original.write(to: legacy)
        precondition(store.loadDraft() == nil && !fm.fileExists(atPath: legacy.path))
        let entries = await store.loadHistory()
        precondition(entries.count == 1 && entries[0].sampleCount == 5)

        // Simulate a final save between presenting the recovery prompt and accepting it.
        try store.delete(full.id)
        try truncated()
        let pending = store.loadDraft()!
        _ = try SessionStore(directory: folder).save(full).get()
        let before = try Data(contentsOf: file)
        guard case .alreadySaved(let copy) = try await store.restoreDraft(pending), copy != nil else {
            fatalError("late save was not protected")
        }
        let after = try Data(contentsOf: file)
        precondition(before == after)
        let retained = try await store.load(full.id)
        precondition(retained == full)

        // A broken file must neither hide the draft nor be overwritten by it.
        let corrupt = Data("damaged".utf8)
        try corrupt.write(to: file)
        precondition(store.loadDraft() == prefix)
        do {
            _ = try await store.restoreDraft(prefix)
            fatalError("unreadable history overwritten")
        } catch is DecodingError {}
        let unchanged = try Data(contentsOf: file)
        precondition(unchanged == corrupt && store.loadDraft() == prefix)
        print("PASS draft recovery, truncated journal, identical, conflicting, late and damaged history")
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

    @MainActor
    static func validExports(_ session: TestSession) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SessionStore(directory: folder)
        let output = folder.appendingPathComponent("charge.csv")
        let csv = CSVExporter.shared
        let stale = BatterySample(id: UUID(), index: 0, timestamp: session.startedAt, elapsedSeconds: 0,
                                  deviceID: "a", deviceName: "离线", batteryLevel: 42, chargingState: .unknown,
                                  acPowered: false, deviceLastUpdate: nil, dataAgeSeconds: 9, isStale: true, sourceID: "adb")
        func recording(_ rows: [BatterySample], _ ids: [String]) -> TestSession {
            TestSession(id: UUID(), startedAt: session.startedAt, endedAt: session.endedAt, durationSeconds: 1,
                        sourceID: "adb", deviceIDs: ids, samples: rows)
        }
        let invalid = [stale, session.samples.first { $0.batteryLevel == -1 }!]
        let empty = recording(invalid, ["a"])
        precondition(empty.hasReadings && !empty.canExport && !HistoryEntry(empty).canExport)
        _ = try store.save(empty).get()
        // Previously cached headers only counted rows, including stale ones.
        let cache = folder.appendingPathComponent(".\(empty.id).json.summary-v1")
        var old = try JSONSerialization.jsonObject(with: Data(contentsOf: cache)) as! [String: Any]
        var entry = old["entry"] as! [String: Any]
        entry.removeValue(forKey: "canExport")
        old["entry"] = entry
        try JSONSerialization.data(withJSONObject: old).write(to: cache)
        let history = await store.loadHistory()
        precondition(history.first?.canExport == false)
        do {
            _ = try csv.devicePayload(empty, deviceID: "a").get()
            fatalError("no readings")
        } catch CSVExportError.noData {}
        do {
            try await csv.exportDevices(empty, destination: { _ in fatalError("opened empty panel") },
                                        writing: { _ in fatalError("empty write") },
                                        saved: { _,_,_,_ in fatalError("empty progress") })
            fatalError("accepted stale-only session")
        } catch CSVExportError.noData {}
        precondition(!FileManager.default.fileExists(atPath: output.path))
        try Data("original".utf8).write(to: output)
        do {
            try await csv.writeAsync(CSVExportPayload(session: empty, fileName: "empty", message: ""), to: output)
            fatalError("BOM-only file")
        } catch CSVExportError.noData {}
        let unchanged = try Data(contentsOf: output)
        precondition(unchanged == Data("original".utf8))
        let good = session.samples.first { $0.deviceID == "b" }!
        let mixed = recording(invalid + [good], ["a", "b"])
        precondition(mixed.canExport && HistoryEntry(mixed).canExport)
        var saved = 0
        let skipped = try await csv.exportDevices(mixed, destination: {
            precondition($0.session.samples == [good])
            return output
        }, writing: { _ in }, saved: { index, total, name, _ in
            precondition(index == 0 && total == 1 && name == good.deviceName)
            saved += 1
        })
        let file = try String(contentsOf: output, encoding: .utf8)
        precondition(skipped == ["离线"] && saved == 1 && file.hasSuffix(",90\r\n"))
        print("PASS stale-only CSV rejection, history eligibility, mixed-device progress and BOM guard")
    }

    @MainActor
    static func cancelExport(_ session: TestSession) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("first.csv")
        for cancelAt in [0, 1] {
            var panels = 0, saved = 0, starts = 0
            var message: String?
            do {
                try await CSVExporter.shared.exportDevices(session, destination: { _ in
                    precondition(message == nil)
                    defer { panels += 1 }
                    return panels == cancelAt ? nil : file
                }, writing: {
                    message = $0
                    if message != nil { starts += 1 }
                }, saved: { index, total, _, url in
                    precondition(index == 0 && total == 2 && url == file)
                    saved += 1
                })
                preconditionFailure("cancel should stop the batch")
            } catch CSVExportError.cancelled {}
            precondition(message == nil && starts == cancelAt && saved == cancelAt)
            precondition(panels == cancelAt + 1 && FileManager.default.fileExists(atPath: file.path) == (cancelAt == 1))
        }
        var savedNames: [String] = []
        try await CSVExporter.shared.exportDevices(session, destination: {
            folder.appendingPathComponent($0.fileName)
        }, writing: { _ in }, saved: { _, _, _, url in savedNames.append(url.lastPathComponent) })
        precondition(Set(savedNames).count == 2)
        if session.samples.first?.deviceName == "同款" {
            precondition(savedNames == ["25℃_同款_90.csv", "25℃_同款_90_2.csv"])
        }
        var writes = 0
        do {
            try await CSVExporter.shared.exportDevices(session, destination: { _ in file },
                writing: { _ in }, saved: { _, _, _, _ in writes += 1 })
            preconditionFailure("duplicate destination accepted")
        } catch CSVExportError.duplicateDestination { precondition(writes == 1) }
        let first = try CSVExporter.shared.devicePayload(session, deviceID: "a").get()
        let contents = try Data(contentsOf: file)
        precondition(contents == Data(("\u{FEFF}" + CSVExporter.shared.csvText(for: first.session)).utf8))
        var writing = false
        do {
            try await CSVExporter.shared.exportDevices(session, destination: { _ in folder },
                writing: { writing = $0 != nil }, saved: { _, _, _, _ in preconditionFailure() })
            preconditionFailure("cannot write a CSV over a directory")
        } catch { precondition(!writing) }
        print("PASS CSV cancel, retry, partial progress and failed write cleanup")
    }

    @MainActor static func resetLifecycle() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SessionStore(directory: folder)
        let source = CachedSource(id: "adb")
        let engine = SamplingEngine(sources: [source], store: store)
        let selection: Set<String> = ["adb", "adb-online", "offline"]
        engine.chooseDevices(selection)
        precondition(engine.resetTarget == nil)
        var previous: TestSession?
        source.duringSecondRead = { [weak engine] in
            guard let engine, let target = engine.resetTarget else { preconditionFailure() }
            let draft = store.loadDraft()!
            previous = draft
            precondition(draft.id == target && draft.samples.count == 3 && engine.staleSampleCount == 1)
            _ = try! store.save(draft).get()
            try! engine.resetRecording(target)
            precondition(engine.state == .running && engine.elapsedSeconds == 0 && engine.samples.isEmpty)
            precondition(engine.selectedDeviceIDs == selection && engine.devices.count == 2)
            precondition(engine.staleSampleCount == 0 && engine.recentSamples(for: "adb").isEmpty)
            precondition(store.loadDraft() == nil && engine.resetTarget != target)
        }
        await engine.start()
        for _ in 0..<100 {
            if previous != nil && engine.sampleCount > 0 { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        engine.pause()
        let old = previous!
        let target = engine.resetTarget!
        // The second read had cached battery data and must not enter the new timeline.
        precondition(engine.samples.map(\.index) == [0, 1, 2] && engine.staleSampleCount == 1)
        precondition(engine.recentSamples(for: "adb").first?.batteryLevel == 73)
        precondition(store.loadDraft()?.id == target)
        try engine.resetRecording(old.id)
        precondition(engine.sampleCount == 3)
        try engine.resetRecording(target)
        precondition(engine.state == .paused && engine.currentElapsed == 0 && engine.elapsedSeconds == 0)
        precondition(engine.selectedDeviceIDs == selection && engine.sampleCount == 0 && store.loadDraft() == nil)
        let resumed = engine.resetTarget!
        engine.resume()
        for _ in 0..<50 where engine.sampleCount == 0 { try await Task.sleep(for: .milliseconds(40)) }
        let finished = engine.stop()!
        precondition(finished.id == resumed && finished.samples.map(\.index) == [0, 1, 2])
        precondition(finished.samples.allSatisfy { $0.timestamp >= finished.startedAt })
        precondition(store.loadDraft()?.samples == finished.samples)
        try engine.resetRecording(resumed)
        precondition(engine.resetTarget == nil && engine.samples == finished.samples)
        let archived = try await store.load(old.id)
        precondition(archived.samples == old.samples)
        print("PASS reset running and paused, in-flight read, stale confirmation, drafts, history and device selection")
    }

    @MainActor static func independentReaders() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let slow = TestDevice(id: "192.168.1.11:5555", state: "device", transport: "Wi-Fi", platform: .android)
        let fast = TestDevice(id: "192.168.1.12:5555", state: "device", transport: "Wi-Fi", platform: .android)
        let mate = TestDevice(id: "192.168.1.13:5555", state: "device", transport: "Wi-Fi", platform: .harmonyOS)
        let adb = WirelessSource("adb"), hdc = WirelessSource("hdc")
        let block = folder.appendingPathComponent("delay")
        try await adb.attach(slow) {
            if FileManager.default.fileExists(atPath: block.path) {
                try await Task.sleep(for: .seconds(3))
            }
            return "level: 62"
        }
        try await adb.attach(fast) { "level: 74" }
        try await hdc.attach(mate) { "capacity: 86" }

        let helper = folder.appendingPathComponent("XPinChargeTestIOS")
        let script = #"""
        #!/bin/bash
        count=0
        while read -r -n 1 cmd; do
            count=$((count + 1))
            if [[ "$2" == delayed && $count == 2 ]]; then sleep 1.4; fi
            printf 'BatteryCurrentCapacity: 40\nBatteryIsCharging: false\n\0'
        done
        """#
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let apple = LibimobiledeviceSource(helpers: folder)
        precondition(apple.activate("delayed") && apple.activate("normal"))
        defer { apple.shutdown() }
        let engine = SamplingEngine(sources: [adb, hdc, apple], store: SessionStore(directory: folder))
        engine.chooseDevices([slow.id, fast.id, mate.id, "delayed", "normal"])
        try Data().write(to: block)
        await engine.start()
        for _ in 0..<75 where engine.recentSamples(for: "normal").count < 3 {
            try await Task.sleep(for: .milliseconds(35))
        }
        for key in [fast.id, mate.id, "normal"] {
            let readings = engine.recentSamples(for: key)
            precondition(readings.count >= 3 && readings[0].elapsedSeconds < 0.8)
            precondition(readings.allSatisfy { !$0.isStale && $0.timestamp == $0.deviceLastUpdate })
        }
        precondition(engine.recentSamples(for: slow.id).isEmpty)
        precondition((engine.recentSamples(for: "delayed").first?.elapsedSeconds ?? 0) >= 1.3)
        engine.pause()
        let count = engine.sampleCount
        try await Task.sleep(for: .milliseconds(120))
        precondition(engine.sampleCount == count)
        _ = engine.stop()
        print("PASS one slow Android and one slow iPhone do not delay other Android, iOS or Harmony readings")
    }

    static func main() async throws {
        try await powerZRegression()
        try await androidReaderIdentity()
        try await independentReaders()
        try await resetLifecycle()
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
        try await harmonyStream()
        try await harmonyMove()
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
        var wireless = TestDevice(id: "192.168.1.3:5555", state: "device", transport: "Wi-Fi", hardwareSerial: "demo")
        wireless.transportID = 41
        let paired = ChargeSidebarDevices(available: [usb, wireless], active: [])
        let lost = TestDevice(id: wireless.id, state: "offline", transport: "Wi-Fi", hardwareSerial: "demo")
        precondition(ChargeSidebarDevices(available: [lost, usb], active: []).rows == [usb])
        precondition(ChargeSidebarDevices(available: [lost], active: [], history: [WirelessPeer(wireless)!]).rows.isEmpty)
        precondition(paired.rows == [wireless] && wireless.cardName(among: paired.rows) == wireless.name)
        precondition(ChargeSidebarDevices(available: [usb], active: [wireless]).rows.isEmpty)
        var unidentified = wireless
        unidentified.hardwareSerial = nil
        let saved = [WirelessPeer(wireless)!]
        precondition(ChargeSidebarDevices(available: [unidentified], active: [], history: saved).rows.isEmpty)
        unidentified.hardwareSerial = "new"
        precondition(ChargeSidebarDevices(available: [unidentified], active: [], history: saved).rows == [unidentified])
        precondition(ChargeSidebarDevices(available: [usb], active: []).rows == [usb])
        precondition(ChargeSidebarDevices(available: harmony, active: [wireless]).rows.count == 2)

        precondition(wireless.samePhone(as: usb))
        try await adb.attach(wireless) { "level: 73\nstatus: 2\nAC powered: true" }
        let reading = await adb.refresh()
        precondition(reading.devices.first?.batteryLevel == 73 && reading.devices.first?.chargingState == .charging)
        var rebound = wireless
        rebound.transportID = 42
        let link = WirelessRecovery(wireless, session: nil, transport: wireless.transportID)
        precondition(link?.accepts(rebound, session: nil, transport: rebound.transportID) == true)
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
        try await draftConflicts(session)
        try await fullHistory(session)
        try await validExports(session)
        try await cancelExport(session)
        let twins = ["a", "b"].map { key in
            BatterySample(id: UUID(), index: 1, timestamp: now, elapsedSeconds: 1,
                          deviceID: key, deviceName: "同款", batteryLevel: 90,
                          chargingState: .charging, acPowered: true, deviceLastUpdate: now,
                          dataAgeSeconds: 0, isStale: false, sourceID: "adb")
        }
        try await cancelExport(TestSession(id: UUID(), startedAt: now, endedAt: now,
            durationSeconds: 1, sourceID: "adb", deviceIDs: ["a", "b"], samples: twins))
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
    var duringSecondRead: (@MainActor () -> Void)?
    init(id: String) { self.id = id }
    func isActive(_ key: String) -> Bool { true }
    func deactivate(_ key: String) {}
    func refresh() async -> SourceSnapshot {
        tick += 1
        if tick == 2 { await duringSecondRead?() }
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
