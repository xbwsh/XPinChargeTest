import Foundation
import XPinCore

extension ChargeRegression {
    @MainActor static func fixtureMeter(in folder: URL) throws -> PowerZMonitor {
        let helper = folder.appendingPathComponent("powerz-test")
        let script = #"""
        #!/bin/bash
        cd "$(dirname "$0")"
        if [[ $1 == devices ]]; then
            printf '100\t1.1\n101\t1.2\n101\t1.2\nbogus\n00\t3\n'
            exit 0
        fi
        while read -r -n 1 cmd; do
            if [[ -e unavailable && "$2" == 100 ]]; then printf '!offline\0'; exit 0; fi
            if [[ "$2" == 100 ]]; then printf '9000000 2000000 8800000 2100000\0'
            elif [[ "$2" == 101 ]]; then printf '5000000 1500000 5000000 1400000\0'
            else printf '!offline\0'; exit 0; fi
        done
        """#
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        return PowerZMonitor(helper: helper)
    }

    @MainActor static func powerZRegression() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SessionStore(directory: folder)
        let monitor = try fixtureMeter(in: folder)
        let meters = try await monitor.discover()
        precondition(meters.map(\.id) == ["100", "101"])
        let engine = SamplingEngine(sources: [], store: store, powerZ: monitor)
        defer { monitor.retain([]) }
        do { try engine.bindPowerZ(meters[0], to: "a"); preconditionFailure("unselected phone") }
        catch CommandError.failed {}
        engine.chooseDevices(["a","b"])
        try engine.bindPowerZ(meters[0], to: "a")
        do { try engine.bindPowerZ(meters[0], to: "b"); preconditionFailure("meter bound twice") }
        catch CommandError.failed {}
        try engine.bindPowerZ(meters[1], to: "b")
        for _ in 0..<60 where monitor.live["a"]?.reading == nil { try await Task.sleep(for: .milliseconds(25)) }
        precondition(monitor.live["a"]?.reading?.watts == 18 && monitor.samples.isEmpty)
        let preview = monitor.live["a"]!.previewTrace
        precondition(preview.rows.count == 1 && preview.summary.last?.reading.watts == 18)
        let initialGeneration = monitor.generation
        await engine.start()
        for _ in 0..<100 where monitor.trace(for: "b").rows.count < 2 { try await Task.sleep(for: .milliseconds(25)) }
        precondition(monitor.generation != initialGeneration && monitor.live["a"]?.preview.isEmpty == true)
        precondition(monitor.samples.count >= 3)
        let generation = monitor.generation
        try engine.resetRecording(engine.resetTarget!)
        precondition(monitor.samples.isEmpty && monitor.live.count == 2 && monitor.trace(for: "a").rows.isEmpty)
        precondition(monitor.generation != generation)
        for _ in 0..<140 where monitor.trace(for: "a").rows.count < 3 { try await Task.sleep(for: .milliseconds(25)) }
        let three = monitor.trace(for: "a").rows
        precondition(three.count == 3 && three.allSatisfy { $0.intervalMS == 1_000 })
        for (before, after) in zip(three, three.dropFirst()) {
            precondition((0.80...1.25).contains(after.elapsedSeconds - before.elapsedSeconds))
        }
        engine.pause()
        let paused = monitor.samples
        try await Task.sleep(for: .milliseconds(220))
        precondition(!paused.isEmpty && monitor.samples == paused && monitor.live["a"]?.reading == nil)
        precondition(store.loadDraft()?.powerZ == paused)
        let initial = monitor.trace(for: "a")
        let untouched = monitor.trace(for: "b").rows
        let cut = ChargeCut(initial.rows[1...1], in: initial.rows)!
        engine.edit(.remove(cut), for: "a")
        precondition(monitor.trace(for: "a").rows.count == 2 && monitor.trace(for: "b").rows == untouched)
        precondition(store.loadDraft()?.edits == monitor.edits)
        precondition(store.loadDraft()?.retainedPower.filter { $0.deviceID == "a" } == monitor.trace(for: "a").rows)
        engine.resume()
        for _ in 0..<110 where monitor.samples.count < paused.count + 4 { try await Task.sleep(for: .milliseconds(25)) }
        let aRows = monitor.samples.filter { $0.deviceID == "a" }
        precondition(Set(aRows.map(\.segment)).count == 2)
        precondition(monitor.trace(for: "a").rows.count == aRows.count - 1)
        engine.edit(.undo, for: "a")
        precondition(monitor.trace(for: "a").rows == aRows)
        precondition(store.loadDraft()?.edits == nil && store.loadDraft()?.powerZ == monitor.samples)
        precondition(Set(aRows.map { Int($0.elapsedSeconds) }).count == aRows.count)
        try Data().write(to: folder.appendingPathComponent("unavailable"))
        for _ in 0..<90 where monitor.live["a"]?.issue == nil { try await Task.sleep(for: .milliseconds(25)) }
        let lost = monitor.trace(for: "a").rows.count
        let ok = monitor.trace(for: "b").rows.count
        for _ in 0..<90 where monitor.trace(for: "b").rows.count == ok { try await Task.sleep(for: .milliseconds(25)) }
        precondition(monitor.live["a"]?.issue != nil && monitor.live["a"]?.reading == nil)
        precondition(monitor.trace(for: "a").rows.count == lost && monitor.trace(for: "b").rows.count > ok)
        precondition(monitor.trace(for: "a").rows == monitor.samples.filter { $0.deviceID == "a" })
        precondition(monitor.trace(for: "b").rows == monitor.samples.filter { $0.deviceID == "b" })
        let session = engine.stop()!
        precondition(session.hasPowerZ && session.samples.allSatisfy(\.isStale))
        precondition(store.loadDraft()?.powerZ == session.powerZ)
        precondition(session.powerZ!.allSatisfy { $0.reading.watts == ($0.deviceID == "a" ? 18 : 7.5) })
        _ = try store.save(session).get()
        let loaded = try await store.load(session.id)
        precondition(loaded.powerZ == session.powerZ)
        let payload = try CSVExporter.shared.devicePayload(loaded, deviceID: "a").get()
        precondition(payload.session.powerZ?.count == lost && payload.session.samples.isEmpty)
        precondition(loaded.canExport && payload.session.canExport && HistoryEntry(loaded).canExport)
        let csv = CSVExporter.shared.csvText(for: payload.session)
        let records = csv.split(whereSeparator: \.isNewline)
        precondition(records.count == lost + 1 && !csv.contains("USB 1.2"))
        precondition(records.allSatisfy { $0.split(separator: ",", omittingEmptySubsequences: false).count == 11 })
        precondition(records.dropFirst().allSatisfy { $0.contains(",,9.000000,2.000000,18.000000,") })
        engine.chooseDevices(["a"])
        precondition(monitor.live["b"] == nil && !monitor.trace(for: "b").rows.isEmpty)
        engine.restore(loaded)
        precondition(monitor.live.isEmpty && monitor.samples == session.powerZ)
        precondition(monitor.trace(for: "a").rows == session.powerZ?.filter { $0.deviceID == "a" })
        print("PASS POWER-Z explicit one-to-one binding, reset, pause, loss isolation, draft, export and restore")
        try powerZMeasurements(store: store)
        try await meterRoundTrips(folder)
        try await timelineRegression(store)
    }

    @MainActor private static func meterRoundTrips(_ folder: URL) async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let reading = PowerZReading("5000000 1000000 5000000 1000000")!
        func row(_ seconds: Double, _ segment: Int = 1, port: String = "A", wall: Double? = nil,
                 legacy: Bool = false) -> PowerZSample {
            PowerZSample(deviceID: "a", port: port, segment: segment,
                         timestamp: start.addingTimeInterval(wall ?? seconds), elapsedSeconds: seconds,
                         reading: reading, intervalMS: legacy ? nil : 1000)
        }
        func verify(_ rows: [PowerZSample], seconds: Double, segments: [Int]) async throws {
            let duration = rows.last!.elapsedSeconds
            let session = TestSession(id: UUID(), startedAt: start, endedAt: start.addingTimeInterval(duration),
                                      durationSeconds: duration, sourceID: "multi", deviceIDs: ["a"],
                                      samples: [], powerZ: rows)
            let expected = PowerZTrace(rows).summary
            precondition(abs(expected.measuredSeconds - seconds) < 1e-8)
            let output = folder.appendingPathComponent("meter-\(session.id).csv")
            var saved = 0
            let skipped = try await CSVExporter.shared.exportDevices(session, destination: { _ in output },
                writing: { _ in }, saved: { i,n,_,_ in precondition(i == 0 && n == 1); saved += 1 })
            precondition(saved == 1 && skipped.isEmpty && session.powerZ == rows)
            let text = try String(contentsOf: output, encoding: .utf8)
            let ids = text.split(whereSeparator: \.isNewline).dropFirst().map {
                Int($0.split(separator: ",", omittingEmptySubsequences: false)[9])!
            }
            precondition(ids == segments)
            let native = try await session.analysisRuns()[0]
            let imported = try AnalysisImport.read(output, kind: .charging)
            for result in [native, imported] {
                let stats = AnalysisSummary(result).stats[.usbPower]!
                precondition(abs(stats.measuredSeconds - seconds) < 1e-8)
                precondition(abs(stats.wattHours! - expected.wattHours!) < 1e-10)
                precondition(stats.gaps == segments.last! - 1)
                precondition(result.traces[.voltage]?.map(\.link) == result.traces[.usbPower]?.map(\.link))
                precondition(result.traces[.current]?.map(\.link) == result.traces[.usbPower]?.map(\.link))
            }
        }
        try await verify([0, 0.1, 0.4, 0.7, 0.8].map { row($0, legacy: true) },
                         seconds: 0.2, segments: [1,1,2,3,3])
        try await verify([row(0),row(1),row(2),row(3,2),row(4,2,port:"B"),row(5,2,port:"B")],
                         seconds: 3, segments: [1,1,1,2,3,3])
        try await verify([row(0),row(1),row(2,wall:12),row(3,wall:13),row(5,wall:15)],
                         seconds: 2, segments: [1,1,2,2,3])
        try await verify([row(0,legacy:true),row(0.1,legacy:true),row(0.2,legacy:true),row(0.3),row(1.3)],
                         seconds: 1.2, segments: [1,1,1,2,2])
        print("PASS meter-only CSV round trips preserve 10 Hz loss, 1 Hz, pause, port, clock and cadence boundaries")
    }

    private static func powerZMeasurements(store: SessionStore) throws {
        let start = Date()
        let reading = PowerZReading("5000000 2000000 5000000 1000000")!
        let second = PowerZReading("5000000 4000000 5000000 1000000")!
        precondition(PowerZReading("0 0 0 0")?.watts == 0)
        precondition(PowerZReading("5000000 -2000000 5000000 0")?.watts == -10)
        for bad in ["5 2","NaN 0 0 0","0 2147483647 0 0","!offline","1 2 3 4 5"] {
            precondition(PowerZReading(bad) == nil)
        }
        func row(_ time: Double, _ r: PowerZReading, _ segment: Int) -> PowerZSample {
            PowerZSample(deviceID: "a", port: "1.1", segment: segment,
                         timestamp: start.addingTimeInterval(time), elapsedSeconds: time, reading: r)
        }
        let trace = PowerZTrace([row(0,reading,1),row(1,second,1),row(5,reading,1),row(6,reading,2),row(7,reading,2)])
        precondition(trace.summary.peak?.reading.watts == 20 && second.meterWatts == 5)
        precondition(abs(trace.summary.averageWatts! - 12.5) < 0.000001)
        precondition(abs(trace.summary.wattHours! - 25.0/3600) < 1e-10)
        precondition(trace.nearest(2) == nil && trace.nearest(0.8)?.reading == second)
        precondition(trace.points(\.watts).map(\.line) == [0,0,1,2,2])
        let many = PowerZTrace((0..<5000).map { row(Double($0), $0 == 123 ? second : reading, 1) })
        let plotted = many.points(\.watts, maxBuckets: 100)
        precondition(plotted.count <= 400 && plotted.contains { $0.value == 20 })
        let zoom = many.points(\.watts, maxBuckets: 100, visible: 121...126)
        precondition(zoom.map(\.time) == [120,121,122,123,124,125,126,127])
        let reverse = trace.selection(from: 6.99, to: 0.8)
        precondition(reverse == 1...6 && trace.window(reverse).map(\.elapsedSeconds) == [1,5,6])
        precondition(trace.window(trace.selection(from: 3.5, to: 2.5)).isEmpty)
        precondition(trace.window(0...1).reduce(into: PowerZSummary()) { $0.append($1) }.averageWatts == 15)
        precondition(trace.nearest(3) == nil && trace.nearest(1.15, in: 1.1...5) == nil)
        precondition(trace.selection(from: 1.nextUp, to: 5.nextDown) == 1...5)
        let mixed = PowerZTrace([row(0,PowerZReading("5000000 -1000000 5000000 0")!,1), row(1,second,1)])
        let axis = PowerChartAxis(mixed.summary)
        precondition(axis.lower < -5 && axis.upper > 20 && axis.ticks.contains(0))
        precondition(axis.plotY(-5, height: 100) > axis.plotY(0, height: 100))
        precondition(PowerChartAxis(PowerZSummary()).upper > 0)
        let archived = [row(0,reading,1),row(0.1,second,1),row(0.3,reading,1)]
        let encoded = try JSONEncoder().encode(archived)
        var json = try JSONSerialization.jsonObject(with: encoded) as! [[String:Any]]
        for i in json.indices { json[i].removeValue(forKey: "intervalMS") }
        let original = try JSONSerialization.data(withJSONObject: json)
        let legacyTrace = PowerZTrace(try JSONDecoder().decode([PowerZSample].self, from: original))
        precondition(legacyTrace.rows.allSatisfy { $0.intervalMS == nil })
        precondition(legacyTrace.points(\.watts).map(\.line) == [0,0,1])
        precondition(legacyTrace.nearest(0.2) == nil && legacyTrace.summary.averageWatts == 15)
        precondition(!row(1,reading,1).contiguous(after: legacyTrace.rows.first!))
        var latest = ChartViewport()
        latest.show(start: 80, length: 20, duration: 100)
        precondition(latest.visible(duration: 110) == 90...110)
        var earlier = latest
        earlier.drag(.pan, from: 90...110, by: -10, duration: 110)
        precondition(earlier.visible(duration: 120) == 80...100 && latest.visible(duration: 120) == 100...120)
        earlier.zoom(factor: 2, anchor: 0.5, duration: 120)
        precondition(earlier.visible(duration: 120) == 85...95)
        let thumb = ChartThumb(track: 350, visible: 100...103, duration: 7200)
        precondition(thumb.width == 28 && thumb.drag(at: thumb.left) == .start && thumb.drag(at: thumb.left + 28) == .end)
        let labels = ChartTimeLabel.layout(width: 300, duration: 125, ticks: ChartViewport.ticks(in: 0...125),
                                           selection: 120...125) { 300 * $0 / 125 }
        precondition(labels.contains { $0.kind == .selection && $0.text.contains("02:05") })
        print("PASS POWER-Z 1 Hz timing, legacy 10 Hz gaps, signed axis, drag, peak, hover, isolated zoom and follow")
        let phone = BatterySample(id: UUID(), index: 0, timestamp: start, elapsedSeconds: 0, deviceID: "a", deviceName: "Phone",
                                  batteryLevel: 45, chargingState: .charging, acPowered: true, deviceLastUpdate: start,
                                  dataAgeSeconds: 0, isStale: false, sourceID: "adb")
        var old = TestSession(id: UUID(), startedAt: start, endedAt: start, durationSeconds: 1, sourceID: "multi",
                              deviceIDs: ["a"], samples: [phone])
        let legacy = try JSONDecoder().decode(TestSession.self, from: JSONEncoder().encode(old))
        precondition(!legacy.hasPowerZ && CSVExporter.shared.csvText(for: legacy).hasSuffix(",45\r\n"))
        let first = TestSession(id: old.id, startedAt: start, endedAt: start, durationSeconds: 0.1, sourceID: "multi",
                                deviceIDs: ["a"], samples: [], powerZ: [row(0.01,reading,1)])
        store.saveDraft(first)
        store.saveDraft(old)
        let recovered = store.loadDraft()
        precondition(recovered?.powerZ == first.powerZ && recovered?.samples == [phone])
        old.powerZ = trace.rows
        let combined = CSVExporter.shared.csvText(for: old).split(whereSeparator: \.isNewline)
        let cells = combined.dropFirst().map { $0.split(separator: ",", omittingEmptySubsequences: false) }
        precondition(cells.count == 6 && cells.allSatisfy { $0.count == 11 })
        let battery = cells.filter { !$0[2].isEmpty }
        precondition(battery.count == 1 && battery[0][2] == "45" && battery[0].dropFirst(3).allSatisfy(\.isEmpty))
        precondition(cells.filter { !$0[5].isEmpty && $0[2].isEmpty }.count == 5)
        let times = cells.compactMap { Double($0[1]) }
        precondition(times == [0, 0, 1, 5, 6, 7])
        print("PASS POWER-Z time-weighted Wh, real zero, reverse direction, gaps, peak, legacy records and meter-first recovery")
    }
}

extension ChargeRegression {
    @MainActor private static func timelineRegression(_ store: SessionStore) async throws {
        let start = Date()
        var battery: [BatterySample] = [], meter: [PowerZSample] = []
        for step in 0..<8 {
            for id in ["a", "b"] {
                // The battery response alternates between before and after USB.
                let t = Double(step) + (step.isMultiple(of: 2) ? 0.012 : 0.23)
                let time = start.addingTimeInterval(t)
                battery.append(BatterySample(id: UUID(), index: battery.count, timestamp: time,
                                             elapsedSeconds: t, deviceID: id, deviceName: "Test \(id)",
                                             batteryLevel: 40 + step, chargingState: .charging, acPowered: true,
                                             deviceLastUpdate: time, dataAgeSeconds: 0, isStale: false, sourceID: "adb"))
                let powerTime = Double(step) + 0.04
                let amps = step == 3 ? 4_000_000 : 1_000_000
                let reading = PowerZReading("5000000 \(amps) 5000000 \(amps)")!
                meter.append(PowerZSample(deviceID: id, port: id == "a" ? "1.1" : "1.2", segment: 1,
                                          timestamp: start.addingTimeInterval(powerTime),
                                          elapsedSeconds: powerTime, reading: reading))
            }
        }
        let original = TestSession(id: UUID(), startedAt: start, endedAt: start.addingTimeInterval(8),
                                   durationSeconds: 8, sourceID: "multi", deviceIDs: ["a", "b"],
                                   samples: battery, powerZ: meter)
        let a = meter.filter { $0.deviceID == "a" }
        let b = meter.filter { $0.deviceID == "b" }
        let cut = ChargeCut(a[2...4], in: a)!
        let stale = BatterySample(id: UUID(), index: 0, timestamp: start, elapsedSeconds: 0, deviceID: "a",
                                  deviceName: "A", batteryLevel: -1, chargingState: .unknown, acPowered: false,
                                  deviceLastUpdate: nil, dataAgeSeconds: nil, isStale: true, sourceID: "adb")
        let isolated = TestSession(id: UUID(), startedAt: start, endedAt: original.endedAt, durationSeconds: 8,
                                   sourceID: "adb", deviceIDs: ["a"], samples: [stale, battery[6]], powerZ: [a[3]])
        let onlyStale = isolated.applying(.remove(cut), to: "a")!
        precondition(isolated.canExport && onlyStale.retainedSamples == [stale] && !onlyStale.canExport)
        precondition(!HistoryEntry(onlyStale).canExport && onlyStale.applying(.undo, to: "a")?.canExport == true)
        precondition(cut.start == 2 && cut.end == 5)
        precondition(original.applying(.remove(cut), to: "b") == nil)
        let edited = original.applying(.remove(cut), to: "a")!
        precondition(edited.duration(for: "a") == 5 && edited.duration(for: "b") == 8)
        precondition(edited.retainedDuration == 8 && HistoryEntry(edited).sampleCount == 26)
        let retained = edited.retainedPower.filter { $0.deviceID == "a" }
        let phones = edited.retainedSamples.filter { $0.deviceID == "a" }
        precondition(phones.map(\.batteryLevel) == [40,41,45,46,47])
        precondition(phones.map { Int($0.elapsedSeconds) } == [0,1,2,3,4])
        precondition(retained.map { Int($0.elapsedSeconds) } == [0,1,2,3,4])
        precondition(retained[2].timestamp == a[5].timestamp && phones[2].timestamp == battery[10].timestamp)
        precondition(retained[1].segment != retained[2].segment)
        precondition(PowerZTrace(retained).points(\.watts).filter(\.followsCut).map(\.id) == [2])
        precondition(!retained[2].contiguous(after: retained[1]))
        var replaced = retained[2]
        replaced.originalSegment = 55
        precondition(!replaced.followsCut(after: retained[1]))
        precondition(edited.retainedPower.filter { $0.deviceID == "b" } == b)
        precondition(edited.retainedSamples.filter { $0.deviceID == "b" } == battery.filter { $0.deviceID == "b" })
        let summary = PowerZTrace(retained).summary
        precondition(summary.peak?.reading.watts == 5 && summary.averageWatts == 5)
        precondition(abs(summary.measuredSeconds - 3) < 1e-9 && abs(summary.wattHours! - 15.0 / 3600) < 1e-9)
        let curves = BatteryCurve.curves(for: edited)
        precondition(curves.first?.readings.map(\.sample) == phones && curves.first?.duration == 5)
        let csv = CSVExporter.shared
        let payload = try csv.devicePayload(edited, deviceID: "a").get()
        let text = csv.csvText(for: payload.session)
        let compared = try await edited.analysisRuns()
        let firstRun = compared.first { $0.title == "Test a" }!
        let otherRun = compared.first { $0.title == "Test b" }!
        precondition(firstRun.traces[.level]?.count == phones.count && firstRun.traces[.usbPower]?.count == retained.count)
        precondition(otherRun.traces[.level]?.count == 8 && otherRun.traces[.usbPower]?.count == 8)
        precondition(firstRun.duration == 5 && otherRun.duration == 8)
        var expected = PowerZSummary()
        for row in retained { expected.append(row) }
        let measured = AnalysisSummary(firstRun).stats[.usbPower]!
        precondition(measured.wattHours == expected.wattHours && measured.weightedAverage == expected.averageWatts)
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        defer { try? FileManager.default.removeItem(at: copy) }
        try text.write(to: copy, atomically: true, encoding: .utf8)
        let exported = try AnalysisImport.read(copy, kind: .charging)
        precondition(exported.traces[.level]?.map(\.value) == firstRun.traces[.level]?.map(\.value))
        precondition(AnalysisSummary(exported).stats[.usbPower]?.wattHours == measured.wattHours)
        print("PASS analysis separates two phones, retained charge readings and POWER-Z segments")
        precondition(payload.session.samples == phones && payload.session.powerZ == retained)
        precondition(payload.session.durationSeconds == 5 && !text.contains(",20.000000,"))
        let times = text.split(whereSeparator: \.isNewline).dropFirst().compactMap {
            Double($0.split(separator: ",", omittingEmptySubsequences: false)[1])
        }
        precondition(times == [0.012,0.04,1.04,1.23,2.04,2.23,3.012,3.04,4.04,4.23])
        let second = ChargeCut(retained[1...2], in: retained)!
        let twice = edited.applying(.remove(second), to: "a")!
        precondition(twice.retainedSamples.filter { $0.deviceID == "a" }.map(\.batteryLevel) == [40,46,47])
        let independent = twice.applying(.remove(ChargeCut(b[0...1], in: b)!), to: "b")!
        _ = try store.save(independent).get()
        let reopened = try await store.load(original.id)
        precondition(reopened.timeline == independent.timeline)
        let undoA = reopened.applying(.undo, to: "a")!
        precondition(undoA.retainedPower.filter { $0.deviceID == "a" } == retained)
        precondition(undoA.retainedPower.filter { $0.deviceID == "b" }.count == 6)
        let undoAll = undoA.applying(.undo, to: "b")!.applying(.undo, to: "a")!
        precondition(undoAll.edits == nil && undoAll.retainedPower == meter && undoAll.retainedSamples == battery)
        let empty = original.applying(.remove(ChargeCut(a[...], in: a)!), to: "a")!
        precondition(empty.retainedPower == b && empty.duration(for: "a") == 0)
        precondition(empty.applying(.undo, to: "a")?.retainedPower == meter)
        let allRemoved = empty.applying(.remove(ChargeCut(b[...], in: b)!), to: "b")!
        precondition(!allRemoved.canExport && allRemoved.hasReadings && allRemoved.retainedDuration == 0)
        precondition(allRemoved.applying(.undo, to: "a")?.canExport == true)
        let tailCut = original.applying(.remove(ChargeCut(a[7...7], in: a)!), to: "a")!
        precondition(tailCut.timeline.duration(7.1, for: "a") == 7)
        precondition(tailCut.retainedSamples.filter { $0.deviceID == "a" }.last?.batteryLevel == 46)
        let engine = SamplingEngine(sources: [], store: store)
        engine.restore(reopened)
        precondition(engine.sampleCount == 9 && engine.powerZ.trace(for: "a").rows.count == 3)
        engine.didSaveEdits(undoA, for: "a")
        precondition(engine.recentSamples(for: "a") == phones)
        let batteryTrace = engine.batteryCurve(for: "a")!
        precondition(batteryTrace.readings.map(\.sample) == phones)
        precondition(batteryTrace.window(1...3).map(\.sample.batteryLevel) == [41,45])
        precondition(batteryTrace.readings[1].segment != batteryTrace.readings[2].segment)
        precondition(batteryTrace.nearest(to: 1.7) == nil)
        precondition(curves.first?.plotted.map(\.id) == batteryTrace.plotted.map(\.id))
        precondition(engine.batteryCurve(for: "b")?.readings.count == 6)
        precondition(engine.sampleCount == 11 && engine.powerZ.trace(for: "b").rows.count == 6)
        print("PASS paired battery/USB cuts, per-device duration, undo after reload, CSV, energy and independent devices")
    }
}
