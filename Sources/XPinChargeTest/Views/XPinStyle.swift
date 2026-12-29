import AppKit
import SwiftUI
import XPinCore

typealias XPin = XPinCore.XPin
typealias XPinAppearance = XPinCore.XPinAppearance
typealias XPinButton = XPinCore.XPinButton

extension View {
    func xpinCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: 14)
        return padding(18).background(XPin.surface, in: shape).overlay(shape.stroke(XPin.line))
    }
}

struct PairingGuide: View {
    let hasHDC: Bool
    let search: () -> Void
    let wireless: () -> Void
    @ChargeState private var preview = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "laptopcomputer")
                ForEach(0..<3) { i in
                    Circle().opacity(0.4 + Double(i) * 0.25).frame(width: 5, height: 5)
                }
                Image(systemName: "iphone")
            }
            .font(.system(size: 53, weight: .light))
            .foregroundStyle(XPin.brand)
            .frame(height: 120)
            .background {
                RadialGradient(colors: [XPin.brand.opacity(0.1), .clear], center: .center,
                               startRadius: 6, endRadius: 175).frame(width: 360, height: 360)
            }
            Text("连接设备，开始充电测试").font(.system(size: 25, weight: .semibold))
            Text("查找 USB 和 Wi-Fi 设备，选择无线连接后拔掉电脑数据线。")
                .font(.system(size: 14)).foregroundStyle(XPin.muted).padding(.top, 10)
            HStack(spacing: 12) {
                Button(action: search) {
                    Label("查找设备", systemImage: "arrow.triangle.2.circlepath")
                }.buttonStyle(XPinButton(fill: XPin.brand))
                Button(action: wireless) {
                    Label("手动连接", systemImage: "wifi")
                }.buttonStyle(XPinButton())
                ThermalLayoutButton()
                Button { preview = true } label: {
                    Label("POWER-Z 预览", systemImage: "bolt.horizontal.circle")
                }.buttonStyle(XPinButton())
                .sheet(isPresented: $preview) { PowerZPreview() }
            }.padding(.top, 24)
            VStack(spacing: 15) {
                hint("smartphone", "Android", "授权 USB 调试后可一键转无线，也可手动配对。")
                Divider()
                hint("iphone", "iPhone", "通过 USB 信任此电脑，在 iPhone 上打开开发者模式。")
                Divider()
                hint("smartphone", DevicePlatform.harmonyOS.rawValue, hasHDC ?
                    "授权 USB 调试后可一键转无线，也可手动输入地址。" : HDC.missingToolMessage)
            }
            .xpinCard().frame(maxWidth: 470).padding(.top, 44)
        }
        .padding(.bottom, 50).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func hint(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.title3).foregroundStyle(XPin.muted).frame(width: 22)
            Text(title).fontWeight(.medium).frame(width: 66, alignment: .leading)
            Text(detail).font(.system(size: 12)).foregroundStyle(XPin.muted)
            Spacer(minLength: 0)
        }
    }
}
