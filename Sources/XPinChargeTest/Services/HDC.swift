import XPinCore
import Foundation

typealias HDC = HarmonyClient<TestDevice>

extension TestDevice: HarmonyDevice {
    init(hdcKey: String, state: String, wireless: Bool) {
        self.init(id: hdcKey, state: state, model: nil,
                  transport: wireless ? "Wi-Fi" : "USB", platform: .harmonyOS)
    }
}

extension HarmonyClient where Row == TestDevice {
    static var missingToolMessage: String { "未找到可用的 HDC。请重新安装完整的 XPin ChargeTest，或用 XPIN_HDC 指定本机工具。" }

    static func locate(resources: URL? = Bundle.main.resourceURL,
                       environment env: [String: String] = ProcessInfo.processInfo.environment) -> HDC? {
        locate(resources: resources, override: AppSettings(environment: env)["HDC"], environment: env)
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
                output = try await shell(address, "bm get -u; hidumper -s BatteryService -a -i", timeout: Self.wirelessReadTimeout)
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
}
