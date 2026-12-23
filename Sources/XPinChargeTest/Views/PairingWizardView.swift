import XPinCore
import SwiftUI

struct WirelessPanel: View {
    @ObservedObject var links: PairingSession
    let connected: (TestDevice) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var platform = DevicePlatform.android
    @State private var method = LinkMethod.pair
    private var pairing: Bool { platform == .android && method == .pair }
    @State private var address = ""
    @State private var code = ""
    @State private var message = ""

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
                }.keyboardShortcut(.defaultAction).disabled(address.isEmpty || links.scanning)
            }
        }
        .padding(20).frame(width: 412, height: 296, alignment: .topLeading)
        .disabled(links.busy).interactiveDismissDisabled(links.busy)
    }
}

struct DiscoveryRow: View {
    let device: TestDevice
    let monitored: Bool
    let ready: Bool
    let disconnecting: Bool
    let select: () -> Void
    let disconnect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(device.name).font(.system(size: 13, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            CaptureNotice(device.physicalID)
            HStack(spacing: 5) {
                Text(device.platform.rawValue)
                Image(systemName: device.isWireless ? "wifi" : "cable.connector")
                Text(device.transport ?? "USB")
                Spacer(minLength: 0)
                if disconnecting {
                    ProgressView().controlSize(.mini)
                    Text("正在断开")
                } else {
                    if device.state != "device" {
                        Text(device.state == "unauthorized" ? "待授权" : "离线").foregroundStyle(XPin.warning)
                    } else if monitored {
                        Text("监控中").foregroundStyle(XPin.brand)
                    } else if ready && !device.isWireless {
                        Text("可拔线").connectionBadge()
                    } else {
                        Button(action: select) {
                            Label(device.isWireless ? "连接" : "转无线", systemImage: "wifi").connectionBadge()
                        }
                    }
                    ChargeDisconnect(device: device, action: disconnect)
                }
            }.font(.system(size: 11)).foregroundStyle(XPin.muted)
        }.buttonStyle(.plain).padding(.horizontal, 9).padding(.vertical, 6)
    }
}

struct ChargeDisconnect: View {
    let device: TestDevice
    let action: () -> Void
    @State private var presented = false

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
                    }
                }.padding(16).frame(width: 280)
            }
    }
}

struct ChargeHistory: View {
    @ObservedObject var links: PairingSession
    let reconnect: (WirelessPeer) -> Void
    @State private var browser = false
    @State private var query = ""

    private func row(_ peer: WirelessPeer) -> some View {
        HistoryCard(peer, status: links.availabilityFor(peer), blocked: links.scanning || links.busy,
            reconnect: { browser = false; reconnect(peer) },
            forget: { links.refreshHistory(forgetting: [peer.id]) })
    }

    var body: some View {
        let peers = links.offlinePeers
        ForEach(Array(peers.prefix(5))) { peer in row(peer) }
        if peers.count > 5 {
            Button("查看全部历史设备") { query = ""; browser = true }
                .popover(isPresented: $browser, arrowEdge: .trailing) {
                    VStack {
                        TextField("搜索设备名称、平台或地址", text: $query)
                        ScrollView {
                            LazyVStack {
                                ForEach(peers.filter { $0.matches(query) }) { peer in row(peer) }
                            }
                        }
                    }.padding().frame(width: 350, height: 420)
                }
        }
    }
}
