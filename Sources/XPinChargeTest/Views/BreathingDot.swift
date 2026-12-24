import SwiftUI

/// 呼吸灯圆点：绿色渐隐渐现，用于表示设备正在被监控
struct BreathingDot: View {
    var color: Color = .green
    var size: CGFloat = 8
    @ChargeState private var breathing = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .opacity(breathing ? 0.25 : 1.0)
            .shadow(color: color.opacity(breathing ? 0.1 : 0.5), radius: breathing ? 2 : 4)
            .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: breathing)
            .onAppear { breathing = true }
    }
}
