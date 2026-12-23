// Explicit, read-only live test. Refuse ambiguous device selection.
import Foundation

@main
struct IOSLive {
    @MainActor static func main() async throws {
        let source = LibimobiledeviceSource(helpers: URL(fileURLWithPath: CommandLine.arguments[1]))
        let count = Int(CommandLine.arguments[2]) ?? 30
        let engine = SamplingEngine(sources: [source])
        let links = PairingSession(helper: source.helperURL!)
        await links.search(manual: true)
        print("discovery:",links.devices.map { $0.platform.rawValue + "/" + ($0.transport ?? "") },links.status)
        let phones = links.available.filter { $0.platform == .iPhone && $0.isWireless }
        precondition(engine.selectedDeviceIDs.isEmpty)
        guard phones.count == 1, count > 0 else {
            print("Expected one Wi-Fi device, found", phones.count)
            exit(2)
        }
        let target = try await links.wireless(phones[0])
        let key = target.key
        let clock = ProcessInfo.processInfo
        let start = clock.systemUptime
        try await links.attach(target, engine: engine)
        precondition(engine.selectedDeviceIDs == [key] && engine.devices.first?.lastUpdate != nil)
        let watch = Task { await links.watch(engine) }
        defer { watch.cancel() }
        print("connect ms", Int((clock.systemUptime-start)*1000))
        var previous: Date?
        var times = [Int]()
        var failed = 0
        var levels = Set<Int>()
        for i in 0..<count {
            let tick = clock.systemUptime
            let snapshot = await source.refresh()
            let elapsed = clock.systemUptime - tick
            if snapshot.status.isReady, let d = snapshot.devices.first, d.id == key,
               let timestamp = d.lastUpdate, timestamp != previous, (0...100).contains(d.batteryLevel) {
                previous = timestamp
                levels.insert(d.batteryLevel)
                times.append(Int(elapsed*1000))
            } else {
                failed += 1
            }
            if i + 1 < count && elapsed < 1 {
                try await Task.sleep(nanoseconds: UInt64((1-elapsed)*1e9))
            }
        }
        watch.cancel()
        try await Task.sleep(for: .seconds(17))
        let resumed = await source.refresh()
        precondition(resumed.status.isReady && resumed.devices.first?.lastUpdate != previous)
        print("PASS fresh battery after 17 seconds idle")
        try await links.disconnect(target, engine: engine)
        precondition(engine.selectedDeviceIDs.isEmpty && links.available.allSatisfy { $0.rowID != target.rowID })
        await links.search(manual: true)
        precondition(links.available.contains { $0.rowID == target.rowID })
        try await links.attach(target, engine: engine)
        precondition(engine.devices.first?.lastUpdate != nil)
        try await links.disconnect(target, engine: engine)
        await links.close()
        print("PASS discover, select, disconnect, rediscover, reconnect")

        let idle = await source.refresh()
        precondition(!source.isActive(key) && idle.devices.first?.lastUpdate == nil)
        times.sort()
        print("fresh:",times.count,"failed:",failed,"levels:",levels.sorted(),"ms:",times)
        print("over 1s:",times.filter { $0 >= 1000 }.count)
        if failed != 0 { exit(4) }
    }
}
