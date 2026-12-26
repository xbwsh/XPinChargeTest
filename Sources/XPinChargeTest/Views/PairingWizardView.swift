import XPinCore
import SwiftUI

struct WirelessPanel: View {
    @ObservedObject var links: PairingSession
    let connected: (TestDevice) -> Void
    @Environment(\.dismiss) private var dismiss
    @ChargeState private var platform = DevicePlatform.android
    @ChargeState private var method = LinkMethod.pair
    private var pairing: Bool { platform == .android && method == .pair }
    @ChargeState private var address = ""
    @ChargeState private var code = ""
    @ChargeState private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("手动连接", systemImage: "wifi").font(.system(size: 15, weight: .semibold))
            LinkPicker(platform: $platform, method: $method, hasHDC: links.hasHDC, busy: links.busy) {
                address = ""; code = ""; message = ""
            }
            if !message.isEmpty {
                ScrollView { Text(message).foregroundStyle(XPin.warning).textSelection(.enabled) }.frame(height: 44)
            } else {
                Text(pairing ? "在手机「无线调试」中选择「使用配对码配对设备」，填写配对地址和配对码。" :
                 "手机与 Mac 连接同一 Wi-Fi，填写无线调试主页的 IP 地址和端口。")
                    .font(.system(size: 12)).foregroundStyle(XPin.muted).frame(height: 44)
            }
            TextField("IP 地址和端口，例如 192.168.1.20:5555", text: $address)
            if pairing { SecureField("6 位配对码", text: $code) }
            Spacer(minLength: 0)
            HStack {
                if links.busy || links.scanning { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(pairing ? "配对并连接" : "连接") {
                    message = ""
                    Task {
                        do {
                            let target = try await links.manual(platform: platform, address: address, code: pairing ? code : nil)
                            dismiss()
                            connected(target)
                        } catch { message = error.localizedDescription }
                    }
                }.xpinPrimaryAction().keyboardShortcut(.defaultAction).disabled(address.isEmpty || links.scanning)
            }
        }
        .padding(20).frame(width: 412, height: 296, alignment: .topLeading)
        .disabled(links.busy).interactiveDismissDisabled(links.busy)
    }
}

struct ChargeDisconnect: View {
    let device: TestDevice
    let action: () -> Void
    @ChargeState private var presented = false

    var body: some View {
        Button { presented = true } label: { LinkMenuIcon(presented: presented) }
            .buttonStyle(.plain).accessibilityLabel("断开 \(device.name) 的连接")
            .popover(isPresented: $presented, arrowEdge: .trailing) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(device.name).font(.headline)
                    Text(device.owned ? "断开本应用建立的无线连接，保留测试记录。" : "仅从本应用移除，保留系统配对、其他工具的连接和测试记录。")
                        .fixedSize(horizontal: false, vertical: true).foregroundStyle(XPin.muted)
                    HStack {
                        Spacer()
                        Button("取消") { presented = false }
                        Button("断开连接", role: .destructive) { presented = false; action() }
                            .xpinPrimaryAction(tint: XPin.danger)
                    }
                }.padding(16).frame(width: 280)
            }
    }
}
