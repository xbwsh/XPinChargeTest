import SwiftUI
import XPinCore

struct ChargeDeviceCard: View {
    let device: BatteryDevice
    let sourceName: String
    let offline: Bool
    let recent: [BatterySample]
    @ObservedObject var monitor: PowerZMonitor
    let state: RunState
    let elapsed: Double
    let choose: (PowerZMeter) throws -> Void
    var singleSize: CGSize? = nil
    var battery: BatteryCurve? = nil
    var edit: ((ChargeEdit) -> Void)? = nil

    var body: some View {
        let live = monitor.live[device.id]
        let captured = monitor.trace(for: device.id)
        let cuts = monitor.edits.byDevice[device.id] ?? []
        let preview = state == .idle || (state == .finished && battery == nil && captured.rows.isEmpty && cuts.isEmpty)
        let editor = PowerChartEditor(deviceID: device.id, cuts: cuts, apply: edit)
        let trace = preview ? live?.previewTrace ?? PowerZTrace() : captured
        Group {
            if let singleSize {
                single(singleSize, live: live, trace: trace, preview: preview, editor: editor)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    CardLayout(chartHeight: battery != nil && (!trace.rows.isEmpty || editor.canUndo) ? 255 : 184) {
                        deviceInfoCell
                        HStack(alignment: .top, spacing: 18) {
                            Divider()
                            deviceTableBlock.frame(width: 260)
                            Divider()
                            deviceStatusCell.frame(width: 112, alignment: .trailing)
                        }
                        if !trace.rows.isEmpty || editor.canUndo || live != nil || battery != nil {
                            chart(trace: trace, editor: editor, preview: preview)
                        }
                    }
                    if live != nil || !captured.rows.isEmpty || editor.canUndo {
                        PowerZLiveStrip(live: live, summary: captured.summary, state: state)
                    }
                }
            }
        }.xpinCard()
    }

    // One large interactive chart per device. AnyLayout reflows the same
    // instance at a size change, preserving its zoom, pan and selection.
    @ViewBuilder private func single(_ size: CGSize, live: PowerZLive?, trace: PowerZTrace,
                                     preview: Bool, editor: PowerChartEditor) -> some View {
        let sideBySide = size.width >= 925
        let hasPower = live != nil || !trace.rows.isEmpty || editor.canUndo
        let height = min(540, max(hasPower ? 338 : 290, size.height - (hasPower ? 240 : 128)))
        let chartHeight = sideBySide ? height : min(370, height)
        let layout = sideBySide ? AnyLayout(HStackLayout(alignment: .top, spacing: 20))
                                : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
        VStack(alignment: .leading, spacing: 16) {
            singleHeader
            if hasPower {
                PowerZReadouts(live: live, summary: trace.summary, large: true)
            } else {
                Divider()
            }
            layout {
                chart(trace: trace, editor: editor, preview: preview)
                    .frame(maxWidth: .infinity).frame(height: chartHeight)
                recentReadings(height: sideBySide ? chartHeight : nil)
                    .padding(.leading, sideBySide ? 20 : 0)
                    .frame(width: sideBySide ? 268 : nil, alignment: .topLeading)
                    .overlay(alignment: .leading) {
                        if sideBySide { Rectangle().fill(XPin.line).frame(width: 1) }
                    }
            }
            if hasPower {
                Divider()
                PowerZStatusLine(live: live, summary: trace.summary, state: state)
            }
        }
    }

    private var singleHeader: some View {
        let tint = offline ? XPin.muted : levelColor(device.batteryLevel)
        let tablet = device.deviceType.lowercased().contains("ipad") || device.deviceName.lowercased().contains("pad")
        return HStack(spacing: 12) {
            Image(systemName: tablet ? "ipad" : "smartphone")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(offline ? XPin.muted : XPin.brand)
                .frame(width: 42, height: 42)
                .background((offline ? XPin.muted : XPin.brand).opacity(0.09), in: RoundedRectangle(cornerRadius: 11))
            VStack(alignment: .leading, spacing: 5) {
                Text(device.deviceName).font(.system(size: 17, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle)
                HStack(spacing: 7) {
                    Text(sourceName)
                    Circle().frame(width: 3, height: 3)
                    Image(systemName: offline ? "wifi.slash" : "wifi")
                    Text(offline ? "离线" : "Wi-Fi")
                    if monitor.edits.canUndo(device.id) {
                        let seconds = monitor.edits.duration(elapsed, for: device.id)
                        Text("·  剪辑后 \(elapsedTimeText(seconds))").monospacedDigit()
                            .help("当前设备保留的时长。顶部计时器显示整场测试用时。")
                    }
                }.font(.system(size: 11)).foregroundStyle(XPin.muted).lineLimit(1)
            }
            .help([device.deviceName, device.deviceModel].compactMap { $0 }.joined(separator: " · "))
            PowerZBindingButton(monitor: monitor, device: device, choose: choose)
                .fixedSize().padding(.leading, 4)
            Spacer(minLength: 0)
            HStack(spacing: 12) {
                VStack(alignment: .trailing, spacing: 4) {
                    if !offline && device.chargingState != .unknown {
                        Text(device.chargingState.rawValue).font(.system(size: 13, weight: .medium))
                    } else {
                        Text(offline ? "上次读数" : "电量").font(.callout).foregroundStyle(XPin.muted)
                    }
                    if let last = device.lastUpdate {
                        Text(Self.timeFormatter.string(from: last)).monospacedDigit()
                            .font(.system(size: 11)).foregroundStyle(XPin.muted)
                    }
                }
                Text(offline ? "—" : device.levelText)
                    .font(.system(size: 33, weight: .semibold, design: .rounded))
                    .monospacedDigit().foregroundStyle(tint)
            }.fixedSize()
        }
    }

    private func recentReadings(height: CGFloat?) -> some View {
        let rows = recent.suffix(8)
        let rowHeight = height.map { ($0 - 68) / 8 } ?? 27
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "clock").foregroundStyle(XPin.brand)
                Text("最近采样").font(.system(size: 14, weight: .semibold))
                Spacer()
                if !rows.isEmpty { Text("\(rows.count) 条").font(.caption).foregroundStyle(XPin.muted) }
            }.frame(height: 36)
            HStack(spacing: 0) {
                Text("时间").frame(maxWidth: .infinity, alignment: .leading)
                Text("电量").frame(maxWidth: .infinity)
                Text("状态").frame(maxWidth: .infinity, alignment: .trailing)
            }.font(.system(size: 11, weight: .medium)).foregroundStyle(XPin.muted).frame(height: 30)
            Divider()
            if rows.isEmpty {
                Text(state == .idle ? "开始测试后显示电量记录" : "暂无电量样本")
                    .font(.callout).foregroundStyle(XPin.muted).padding(.vertical, 14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            ForEach(Array(rows.reversed()), id: \.id) { sample in
                HStack(spacing: 0) {
                    Text(Self.sampleTime.string(from: sample.timestamp)).minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(sample.isStale ? "—" : sample.levelText)
                        .foregroundStyle(sample.isStale ? XPin.muted : levelColor(sample.batteryLevel))
                        .fontWeight(.medium).frame(maxWidth: .infinity)
                    Text(sample.isStale ? "未读到" : sample.chargingState == .unknown ? "—" : sample.chargingState.rawValue)
                        .foregroundStyle(sample.isStale ? XPin.warning : XPin.muted)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .font(.system(size: 12)).monospacedDigit().lineLimit(1)
                .frame(height: rowHeight)
                .overlay(alignment: .bottom) {
                    if sample.id != rows.first?.id { Rectangle().fill(XPin.line.opacity(0.5)).frame(height: 0.5) }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .topLeading).frame(height: height, alignment: .topLeading)
    }

    @ViewBuilder private func chart(trace: PowerZTrace, editor: PowerChartEditor, preview: Bool) -> some View {
        if !trace.rows.isEmpty || editor.canUndo || battery != nil || singleSize != nil {
            let levels = battery ?? (singleSize == nil ? nil : BatteryCurve(id: device.id, name: device.deviceName))
            PowerZChart(trace: trace, elapsed: preview ? 0 : monitor.edits.duration(elapsed, for: device.id),
                        preview: preview, editor: preview ? nil : editor, battery: levels)
                .id(editor.cuts).id(monitor.generation)
        } else {
            Label("等待功率计读数", systemImage: "waveform.path.ecg")
                .font(.callout).foregroundStyle(XPin.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // Samples either side of a polling delay can share a wall-clock second.
    private static let sampleTime: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    /// 电量分级色：低于 80% 蓝色，80%–99% 橙色，100% 绿色；无效读数使用次要色
    private func levelColor(_ level: Int) -> Color {
        guard level >= 0 else { return .secondary }
        if level >= 100 { return XPin.brand }
        if level >= 80 { return XPin.warning }
        return XPin.blue
    }

    /// 数据1：设备信息
    private var deviceInfoCell: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle().fill(offline ? XPin.warning : XPin.brand).frame(width: 8, height: 8)
                Text(device.deviceName).font(.system(size: 13, weight: .semibold))
                    .lineLimit(2).truncationMode(.middle)
            }
            Text(sourceName)
                .font(.system(size: 10)).foregroundStyle(XPin.muted)
            if let model = device.deviceModel, !model.isEmpty, !device.deviceName.contains(model) {
                Text(model).font(.system(size: 10)).foregroundStyle(XPin.muted)
            }
            PowerZBindingButton(monitor: monitor, device: device, choose: choose).padding(.top, 5)
            if monitor.edits.canUndo(device.id) {
                let seconds = monitor.edits.duration(elapsed, for: device.id)
                Text("剪辑后 \(elapsedTimeText(seconds))").font(.caption).foregroundStyle(XPin.muted)
                    .monospacedDigit().help("此设备的保留时长。顶部计时器显示整场测试用时。")
            } else if monitor.live[device.id] == nil && monitor.trace(for: device.id).rows.isEmpty {
                Text("绑定后显示功率曲线").font(.caption).foregroundStyle(XPin.muted)
            }
        }.help("设备 ID：\(device.id)")
    }

    /// 数据2：竖向采样表格（使用引擎维护的最近样本缓存，避免每帧全量过滤）
    private var deviceTableBlock: some View {
        let rowLimit = 8
        let rowHeight: CGFloat = 16
        let rows = recent.suffix(rowLimit)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 0) {
                Text("时间").font(.system(size: 11, weight: .medium)).frame(width: 104, alignment: .leading)
                Text("电量").font(.system(size: 11, weight: .medium)).frame(width: 74, alignment: .leading)
                Text("状态").font(.system(size: 11, weight: .medium)).frame(width: 82, alignment: .leading)
            }
            .foregroundStyle(XPin.muted)
            Divider()
            // 固定八行的空间，第一条从底部出现，后续读数将旧行向上推。
            VStack(alignment: .leading, spacing: 2) {
                if rows.isEmpty {
                    Text("等待采样数据…").font(.system(size: 10)).foregroundStyle(XPin.muted)
                        .padding(.top, 6)
                } else {
                    ForEach(rows, id: \.id) { sample in
                        HStack(spacing: 0) {
                            Text(Self.timeFormatter.string(from: sample.timestamp))
                                .font(.system(size: 11, design: .monospaced)).frame(width: 104, alignment: .leading)
                            Text(sample.levelText)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(levelColor(sample.batteryLevel))
                                .frame(width: 74, alignment: .leading)
                            Text(sample.isStale ? "未读到" : sample.chargingState == .unknown ? "—" : sample.chargingState.rawValue)
                                .font(.system(size: 11))
                                .foregroundStyle(sample.isStale ? XPin.warning : sample.chargingState == .unknown ? XPin.muted : levelColor(sample.batteryLevel))
                                .frame(width: 82, alignment: .leading)
                        }
                        .frame(height: rowHeight)
                    }
                }
            }
            .frame(height: CGFloat(rowLimit) * rowHeight + CGFloat(rowLimit - 1) * 2,
                   alignment: rows.isEmpty ? .topLeading : .bottomLeading)
        }
    }

    /// 数据3：大号电量与状态（颜色按电量分级）
    private var deviceStatusCell: some View {
        let tint = levelColor(device.batteryLevel)
        return VStack(alignment: .trailing, spacing: 4) {
            Text(device.levelText)
                .font(.system(size: 24, weight: .semibold, design: .rounded))
                .foregroundStyle(tint)
            // 状态无法可靠判断时不显示，避免误导
            if offline {
                Text("离线").font(.caption).foregroundStyle(XPin.warning)
            } else if device.chargingState != .unknown {
                Text(device.chargingState.rawValue)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(tint)
            }
            if let last = device.lastUpdate {
                Text(Self.timeFormatter.string(from: last))
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(XPin.muted)
            }
        }
    }
}

/// Use the space between identity and battery readings when the window
/// allows it. Keep the same chart (including its zoom and selection) when
/// moving it to a dedicated row in a narrower window.
private struct CardLayout: Layout {
    private let right: CGFloat = 428
    private let spacing: CGFloat = 18
    let chartHeight: CGFloat

    private func stacked(_ width: CGFloat, _ views: Subviews) -> Bool {
        views.count > 2 && width < 1050
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 800
        let height: CGFloat = stacked(width, subviews) ? 162 + 12 + chartHeight : (subviews.count > 2 ? chartHeight : 162)
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let below = stacked(bounds.width, subviews)
        let rightX = bounds.maxX - right
        let identity = below || subviews.count == 2 ? max(0, bounds.width - right - spacing) : 178
        subviews[0].place(at: bounds.origin, anchor: .topLeading,
                          proposal: ProposedViewSize(width: identity, height: 162))
        subviews[1].place(at: CGPoint(x: rightX, y: bounds.minY), anchor: .topLeading,
                          proposal: ProposedViewSize(width: right, height: below ? 162 : bounds.height))
        if subviews.count > 2 {
            let x = below ? bounds.minX : bounds.minX + identity + spacing
            let y = below ? bounds.maxY - chartHeight : bounds.minY
            let width = below ? bounds.width : rightX - x - spacing
            subviews[2].place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                              proposal: ProposedViewSize(width: width, height: chartHeight))
        }
    }
}
