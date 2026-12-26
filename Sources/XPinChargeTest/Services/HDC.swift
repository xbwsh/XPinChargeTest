import XPinCore
// Adapted from XPinPerfTest (GPL-3.0-only).
import Foundation

/// HarmonyOS uses HDC connect keys, independent of the Android ADB server.
/// Keep one client per dashboard so that only links opened here are released.
actor HDC {
    nonisolated let executable: URL
    private var owned: [String: String] = [:] // TCP connect key -> device identity
    private var pending: Task<String, Error>?
    private var closed = false

    // Only the bundled build is known to support the unpublished -p switch.
    nonisolated private let bundled: Bool
    nonisolated private let managed: Bool

    init(executable: URL, managed: Bool = false, bundled: Bool = false) {
        self.managed = managed
        self.bundled = bundled
        self.executable = executable
    }

    static let missingToolMessage = "未找到可用的 HDC。请重新安装完整的 XPinChargeTest，或用 XPIN_HDC 指定本机工具。"

    static func locate(resources: URL? = Bundle.main.resourceURL,
                       environment env: [String: String] = ProcessInfo.processInfo.environment) -> HDC? {
        let fm = FileManager.default
        func tool(at path: String?, bundled: Bool = false) -> HDC? {
            var directory: ObjCBool = false
            guard let path, path.hasPrefix("/"), fm.fileExists(atPath: path, isDirectory: &directory),
                  !directory.boolValue, fm.isExecutableFile(atPath: path) else { return nil }
            return HDC(executable: URL(fileURLWithPath: path), managed: true, bundled: bundled)
        }
        // The shipped host loads libusb relative to its own executable. An
        // explicit override wins, just like XPIN_ADB. Avoid probing external
        // SDK directories at startup when the bundled tool is available.
        if let override = tool(at: AppSettings(environment: env)["HDC"]) { return override }
        if let resources, fm.isReadableFile(atPath: resources.appendingPathComponent("libusb-1.0.0.dylib").path),
           let bundled = tool(at: resources.appendingPathComponent("hdc").path, bundled: true) {
            return bundled
        }
        let home = fm.homeDirectoryForCurrentUser.path
        var paths: [String] = []
        for base in [env["HDC_SDK_PATH"], env["DEVECO_SDK_HOME"], env["OHOS_SDK_HOME"]].compactMap({ $0 }) {
            paths += [base, "\(base)/hdc", "\(base)/toolchains/hdc", "\(base)/openharmony/toolchains/hdc",
                      "\(base)/default/openharmony/toolchains/hdc"]
        }
        for root in ["/Applications", "\(home)/Applications"] {
            paths.append("\(root)/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains/hdc")
        }
        for root in ["\(home)/Library/OpenHarmony/Sdk", "\(home)/Library/Huawei/Sdk"] {
            let versions = (try? fm.contentsOfDirectory(atPath: root)) ?? []
            for version in versions.sorted(by: { $0.localizedStandardCompare($1) == .orderedDescending }) {
                paths += ["\(root)/\(version)/toolchains/hdc", "\(root)/\(version)/openharmony/toolchains/hdc"]
            }
        }
        paths += ["/opt/homebrew/bin/hdc", "/usr/local/bin/hdc"]
        paths += (env["PATH"] ?? "").split(separator: ":").map { "\($0)/hdc" }
        for path in paths {
            if let hdc = tool(at: path) { return hdc }
        }
        return nil
    }

    nonisolated private func run(_ args: [String], timeout: Double = 5) async throws -> String {
        let command = bundled && args.first != "-p" ? ["-p"] + args : args
        let output = try await Subprocess.run(executable, command, timeout: timeout)
            .replacingOccurrences(of: "\r", with: "")
        let first = output.prefix(100).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if first.hasPrefix("[fail]") || first.hasPrefix("[error]") || first.hasPrefix("connect failed") ||
            first.hasPrefix("no target") || first.hasPrefix("target not found") {
            throw CommandError.failed("HDC 无法访问设备，请检查调试授权和连接状态。")
        }
        return output
    }

    nonisolated func shell(_ key: String, _ command: String, timeout: Double = 5) async throws -> String {
        guard !key.isEmpty, !key.hasPrefix("-") else { throw CommandError.failed("无效的 HDC 设备标识。") }
        return try await run(["-t", key, "shell", command], timeout: timeout)
    }

    static func targets(_ output: String) throws -> [TestDevice] {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        // With -v the 3.2.0f client also appends a tab and the backend name
        // on its own line for an empty list, including after the last removal.
        let fields = text.split(whereSeparator: \.isWhitespace)
        if fields.first?.lowercased() == "[empty]",
           fields.count == 1 || (fields.count == 2 && fields[1].lowercased() == "hdc") { return [] }
        var found: [TestDevice] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 3, !parts[0].hasPrefix("-") else { continue }
            let kind = parts[1].uppercased()
            let wifi = ["TCP", "TCP/IP", "WIFI", "WI-FI"].contains(kind)
            guard wifi || kind == "USB" else { continue }
            let state: String
            switch parts[2].lowercased() {
            case "connected": state = "device"
            case "unauthorized", "unauthorised": state = "unauthorized"
            case "offline": state = "offline"
            default: state = "unavailable"
            }
            let device = TestDevice(id: String(parts[0]), state: state, model: nil,
                                    transport: wifi ? "Wi-Fi" : "USB", platform: .harmonyOS)
            if !found.contains(where: { $0.id == device.id }) { found.append(device) }
        }
        // An HDC diagnostic can arrive on stdout with exit status 0.
        guard !found.isEmpty else { throw CommandError.failed("无法读取 HDC 设备列表，请检查调试连接后重新查找。") }
        return found
    }

    func targets(discovery: DebugDiscovery = .explicit) async throws -> [TestDevice] {
        var args = ["list", "targets", "-v"]
        if managed {
            guard let command = try await discovery.hdcListArguments(executable: executable, bundled: bundled) else { return [] }
            args = command
        }
        guard !closed || discovery == .existingOnly else { throw CancellationError() }
        return try Self.targets(await run(args))
    }

    nonisolated private func describe(_ target: TestDevice, nameOnly: Bool = false) async throws -> TestDevice {
        // Explicit discovery reads the label and identity on an already
        // authorized transport. Manual connection verifies identity again.
        let keys = "const.product.name const.product.model"
        let command = """
            for k in \(keys); do
                echo "$k=$(param get $k)"
            done
            \(nameOnly ? "" : "bm get -u")
            """
        let output = try await shell(target.id, command, timeout: nameOnly ? 2 : 5)
        var fields: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let pair = line.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty && !value.hasPrefix("Get parameter") && value.lowercased() != "unknown" {
                fields[String(pair[0])] = value
            }
        }
        var device = target
        if !nameOnly { device.hardwareSerial = Self.identity(from: output) }
        device.modelCode = fields["const.product.model"]
        device.model = fields["const.product.name"] ?? device.modelCode
        return device
    }

    // A transport may show Connected before its shell is ready. Retry only
    // missing reads, never a positive identity mismatch.
    nonisolated func verifiedIdentity(_ key: String, expected: String? = nil) async throws -> String {
        var timedOut = false
        for attempt in 0..<3 {
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(for: .milliseconds(300 * attempt)) }
            let output: String
            do { output = try await shell(key, "bm get -u", timeout: 2) }
            catch CommandError.timeout { timedOut = true; continue }
            catch { try Task.checkCancellation(); continue }
            guard let serial = Self.identity(from: output) else { continue }
            if let expected, serial != expected {
                throw CommandError.failed("鸿蒙设备身份与原连接不符，已停止连接。请重新查找并核对手机。")
            }
            return serial
        }
        let current = try await targets().first { $0.id == key }
        if current?.state == "unauthorized" {
            throw CommandError.failed("请解锁鸿蒙手机并允许调试连接。")
        }
        guard current?.state == "device" else {
            throw CommandError.failed("鸿蒙设备已离线，请检查 USB 或 Wi-Fi 后重新查找。")
        }
        throw CommandError.failed(timedOut ? "读取鸿蒙设备身份超时，请稍后重试。" : "HDC 未返回有效的设备标识，请检查调试连接后重试。")
    }

    /// Only a previously verified wireless reader may reconnect. The device
    /// identity and battery must come from the very same shell invocation.
    func battery(_ key: String, expected: String) async throws -> String {
        let address = try Self.address(key)
        for attempt in 0...1 {
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            var output = ""
            do {
                output = try await shell(address, "bm get -u; hidumper -s BatteryService -a -i", timeout: 3)
            } catch CommandError.timeout {
                if attempt == 1 { throw CommandError.failed("鸿蒙 Wi-Fi 调试通道超时，请检查无线连接。") }
            } catch {
                if error is CancellationError { throw error }
                if let row = try await targets().first(where: { $0.id == address }), row.state == "device" { throw error }
            }
            if let serial = Self.identity(from: output) {
                guard serial == expected else {
                    throw CommandError.failed("鸿蒙设备身份已变化，请重新查找。")
                }
                return output
            }
            guard attempt == 0 else { break }
            let current = try await targets().first { $0.id == address }
            if current?.state == "unauthorized" { throw CommandError.failed("请在鸿蒙手机上允许无线调试。") }
            // A read may be an idle refresh. Only a running session may redial.
            guard current?.state == "device" else { throw CommandError.failed("鸿蒙无线连接已离线。") }
            try await Task.sleep(for: .milliseconds(350))
        }
        throw CommandError.failed("鸿蒙设备未返回有效的身份和电量，请检查无线调试连接。")
    }

    func devices(excluding skipped: Set<String> = [], discovery: DebugDiscovery = .explicit,
                 inspect: Set<String>? = nil, includeNames: Bool = false) async throws -> [TestDevice] {
        let list = try await targets(discovery: discovery).filter { !skipped.contains($0.id) }
        var result = list
        await withTaskGroup(of: (Int, TestDevice).self) { group in
            for (index, device) in list.enumerated() where device.state == "device" && (includeNames || (inspect?.contains(device.id) ?? true)) {
                group.addTask {
                    if let inspect, !inspect.contains(device.id) {
                        return (index, (try? await self.describe(device, nameOnly: true)) ?? device)
                    }
                    var row = (try? await self.describe(device)) ?? device
                    if row.hardwareSerial == nil {
                        row.hardwareSerial = try? await self.verifiedIdentity(device.id)
                    }
                    return (index, row)
                }
            }
            for await (index, device) in group { result[index] = device }
        }
        try Task.checkCancellation()
        owned = owned.filter { key, identity in
            result.contains { $0.isWireless && $0.id == key && $0.state == "device" &&
                ($0.hardwareSerial == nil || $0.hardwareSerial == identity) }
        }
        for index in result.indices {
            result[index].hdcOwned = owned[result[index].id] != nil
        }
        return result.filter { $0.state != "offline" }
    }


    private func usbAddress(_ source: TestDevice) async throws -> String {
        let output = try await shell(source.id, """
            bm get -u
            ifconfig wlan0 2>/dev/null || ip -4 addr show dev wlan0 2>/dev/null
            """)
        guard let id = Self.identity(from: output), id == source.hardwareSerial else {
            throw CommandError.failed("无法核实这台 Harmony 手机的身份，请重新查找并授权 USB 调试。")
        }
        guard let host = Self.wifiIPv4(output) else {
            throw CommandError.failed("未读到手机的 Wi-Fi 地址，请与 Mac 连接同一 Wi-Fi，或改用「输入地址」。")
        }
        return "\(host):5555"
    }

    private struct Unreachable: LocalizedError {
        var errorDescription: String? { "HDC 连接失败，请检查无线调试开关、IP 地址和端口。" }
    }

    func enableWireless(from source: TestDevice, existing: TestDevice? = nil, allowPortRestart: Bool = false) async throws -> String {
        guard source.platform == .harmonyOS, source.transport == "USB", source.state == "device" else {
            throw CommandError.failed("请先连接 Harmony 手机并授权 USB 调试，再重新查找设备。")
        }
        guard let identity = source.hardwareSerial else {
            throw CommandError.failed("未读到鸿蒙 USB 设备标识，请重新查找。")
        }
        return try await perform {
            if let existing, existing.isWireless, existing.samePhone(as: source) {
                let key = try Self.address(existing.id)
                if try await self.targets().contains(where: { $0.id == key && $0.state == "device" }) {
                    try await self.checkIdentity(key, expected: identity)
                    return key
                }
            }
            let key = try await self.usbAddress(source)
            do {
                return try await self.open(key, expected: identity)
            } catch is Unreachable {
                guard allowPortRestart else { throw WirelessPortClosed() }
                return try await self.enablePortAndConnect(source, key: key, identity: identity)
            }
        }
    }

    private func enablePortAndConnect(_ source: TestDevice, key: String, identity: String) async throws -> String {
        // tmode restarts the phone's debug service. Never send it for auth
        // failures, an occupied address, a changed USB phone, or on exit.
        let list = try await targets()
        if list.contains(where: { $0.id == key && $0.state != "offline" }) {
            return try await open(key, expected: identity)
        }
        guard list.contains(where: { $0.id == source.id && !$0.isWireless && $0.state == "device" }),
              !list.contains(where: { $0.isWireless && $0.state != "offline" && ADB.hostPart($0.id) == ADB.hostPart(key) }),
              try await usbAddress(source) == key else {
            throw CommandError.failed("设备连接或 Wi-Fi 地址已变化，请重新查找，或改用「输入地址」。")
        }
        guard !closed else { throw CancellationError() }
        let reply: String?
        do {
            let lease = try DeviceLease("hdc:" + identity, exclusive: true)
            defer { withExtendedLifetime(lease) {} }
            reply = try? await run(["-t", source.id, "tmode", "port", "5555"])
        }
        guard reply?.localizedCaseInsensitiveContains("set device run mode successful") == true else {
            throw CommandError.failed("无法自动开启无线调试，请在手机「开发者选项」中开启后重试，或改用「输入地址」。")
        }
        for attempt in 1...3 {
            try await Task.sleep(for: .milliseconds(800))
            guard !closed else { throw CancellationError() }
            do {
                return try await open(key, expected: identity)
            } catch is Unreachable where attempt < 3 { continue }
        }
        throw Unreachable()
    }

    func reconnect(_ peer: WirelessPeer, known: [TestDevice]) async throws -> String {
        return try await perform {
            let key = try await peer.harmonyEndpoint(live: self.targets(), known: known,
                identity: { try await self.shell($0, "bm get -u", timeout: 3) },
                currentAddress: { target in
                    var usb = target
                    usb.hardwareSerial = peer.serial
                    return try await self.usbAddress(usb)
                })
            try Task.checkCancellation()
            do {
                return try await self.open(key, expected: peer.serial, history: true)
            } catch CommandError.timeout {
                throw CommandError.failed("连接 \(key) 超时。请检查同一 Wi-Fi 和手机无线调试端口，或接 USB 授权后重试。")
            } catch is Unreachable {
                throw CommandError.failed("无法连接 \(key)。请确认手机和 Mac 在同一 Wi-Fi，并在「开发者选项 → 无线调试」检查开关与端口。地址变化时可接 USB 授权后重连，或在「手动连接 → Harmony」输入新地址。")
            }
        }
    }

    func connect(_ input: String, expected: String? = nil) async throws {
        let key = try Self.address(input)
        _ = try await perform { try await self.open(key, expected: expected) }
    }

    private func perform(_ operation: @escaping @Sendable () async throws -> String) async throws -> String {
        guard !closed, pending == nil else { throw CancellationError() }
        let task = Task { try await operation() }
        pending = task
        defer { pending = nil }
        return try await task.value
    }

    private func checkIdentity(_ key: String, expected: String) async throws {
        _ = try await verifiedIdentity(key, expected: expected)
    }

    private func open(_ key: String, expected: String? = nil, history: Bool = false) async throws -> String {
        // HDC can retain an Offline row long after -remove has succeeded.
        if let previous = try await targets().first(where: { $0.id == key && $0.state != "offline" }) {
            guard previous.isWireless, previous.state == "device" else {
                throw CommandError.failed("请在 Harmony 手机上确认无线调试授权后重试。")
            }
            if let expected { try await checkIdentity(key, expected: expected) }
            return key // A connection made by another client stays with that client.
        }
        guard !closed else { throw CancellationError() }
        owned.removeValue(forKey: key)
        let reply = try await Subprocess.run(executable, (bundled ? ["-p"] : []) + ["tconn", key], timeout: 8)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard reply.hasPrefix("connect ok") else {
            if reply.contains("auth") || reply.contains("permission") || reply.contains("授权") {
                throw CommandError.failed("请解锁 Harmony 手机并确认无线调试授权后重试。")
            }
            if reply.contains("connect failed") || reply.contains("connection refused") { throw Unreachable() }
            throw CommandError.failed("HDC 未确认连接，请检查手机的无线调试设置后重试。")
        }
        // A successful tconn alone cannot protect against address reuse.
        // Do not claim a connection if the target cannot be identified.
        let identity = try await verifiedIdentity(key)
        if let expected, expected != identity {
            if !history { _ = try? await remove(key, identity: identity) }
            throw CommandError.failed("Wi-Fi 地址对应的是另一台手机，已取消切换。")
        }
        owned[key] = identity
        return key
    }

    func owns(_ key: String, identity: String) -> Bool { owned[key] == identity }

    func disconnect(_ device: TestDevice) async throws {
        guard device.platform == .harmonyOS, device.isWireless, device.hdcOwned == true,
              let identity = device.hardwareSerial, owned[device.id] == identity else {
            throw CommandError.failed("这条连接由共享 HDC 管理，已保留。")
        }
        _ = try await perform {
            guard try await self.remove(device.id, identity: identity) else { return device.id }
            if try await self.targets().contains(where: { $0.id == device.id && $0.state == "device" }) {
                throw CommandError.failed("HDC 尚未断开此设备，请重试。")
            }
            return device.id
        }
        owned.removeValue(forKey: device.id)
    }

    // A peer using this transport keeps it alive. Only detach locally in that case.
    @discardableResult
    nonisolated private func remove(_ key: String, identity: String) async throws -> Bool {
        guard let lease = try? DeviceLease("hdc:" + identity, exclusive: true),
              let endpoint = try? DeviceLease("wifi:" + ADB.hostPart(key), exclusive: true) else { return false }
        defer { withExtendedLifetime(endpoint) {} }
        defer { withExtendedLifetime(lease) {} }
        let output = try await shell(key, "bm get -u", timeout: 2)
        guard Self.identity(from: output) == identity else {
            throw CommandError.failed("Harmony 设备身份已变更，已保留当前连接。")
        }
        // Only detach locally if another XPin app is recording or discovery failed.
        guard (try? CapturePresence.requireIdle("hdc:" + identity)) != nil else { return false }
        _ = try await run(["tconn", key, "-remove"], timeout: 3)
        return true
    }

    func closeWirelessSession() async {
        closed = true
        // A tconn in progress may publish a new transport after exit starts.
        // Let it finish identifying the target before taking our snapshot.
        _ = await pending?.result
        let links = owned
        owned.removeAll()
        guard !links.isEmpty, !managed || bundled,
              let current = try? await targets(discovery: .existingOnly) else { return }
        await withTaskGroup(of: Void.self) { group in
            for target in current where target.isWireless && target.state == "device" {
                guard let identity = links[target.id] else { continue }
                group.addTask { _ = try? await self.remove(target.id, identity: identity) }
            }
        }
    }
}

extension HDC: HDCParsing {}
