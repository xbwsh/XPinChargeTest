import SwiftUI
import XPinCore
import Charts

func formattedPower(_ value: Double?, digits: Int = 2) -> String {
    guard let value, value.isFinite else { return "—" }
    return String(format: "%.*f", digits, value)
}

private struct MeterValue: View {
    let label: String
    let value: Double?
    let unit: String
    var digits = 2
    var emphasized = false
    var large = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: large ? 12 : 11)).foregroundStyle(XPin.muted)
            HStack(alignment: .lastTextBaseline, spacing: 3) {
                Text(formattedPower(value, digits: digits))
                    .font(.system(size: large ? 22 : (emphasized ? 19 : 16), weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text(unit).font(large ? .callout : .caption)
            }
            .foregroundStyle(emphasized ? XPin.brand : Color.primary)
        }.lineLimit(1).minimumScaleFactor(0.75).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Also available on the welcome screen, without connecting a phone or
/// creating an empty phone session. The last meter is never auto-selected.
struct PowerZPreview: View {
    @StateObject private var monitor = PowerZMonitor()
    var body: some View {
        PowerZPicker(monitor: monitor, id: "preview", phone: nil) {
            try monitor.bind($0, to: "preview")
        }
        .onDisappear { monitor.retain([]) }
    }
}

private struct PowerZPicker: View {
    @ObservedObject var monitor: PowerZMonitor
    let id: String
    let phone: String?
    let choose: (PowerZMeter) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @ChargeState private var list: [PowerZMeter] = []
    @ChargeState private var searching = true
    @ChargeState private var revision = 0
    @ChargeState private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label(phone == nil ? "POWER-Z 实时预览" : "绑定 POWER-Z", systemImage: "bolt.horizontal.circle")
                    .font(.title3.bold())
                Spacer()
                Button { revision += 1 } label: { Label("刷新", systemImage: "arrow.clockwise") }
                    .buttonStyle(XPinButton()).disabled(searching)
            }
            if let phone {
                Text(phone).font(.headline).lineLimit(2).truncationMode(.middle)
            }
            Text("将 KM003C 串在充电器与手机之间，用数据线连接仪表的 HID 口和 Mac。")
                .foregroundStyle(XPin.muted).fixedSize(horizontal: false, vertical: true)
            if let issue {
                Text(issue).foregroundStyle(XPin.warning).fixedSize(horizontal: false, vertical: true)
            }
            if searching {
                ProgressView("正在查找仪表…").controlSize(.small)
            } else if list.isEmpty && issue == nil {
                Text("未发现 KM003C，请检查 HID 数据线和 USB 授权。")
                    .foregroundStyle(XPin.muted).padding(.vertical, 10)
            } else if !list.isEmpty {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(list) { meter in
                            let used = monitor.boundElsewhere(meter, deviceID: id)
                            let current = monitor.live[id]?.meter == meter
                            HStack {
                                Image(systemName: "cable.connector").foregroundStyle(XPin.brand)
                                Text(meter.title).lineLimit(1)
                                Spacer()
                                Button(used ? "其他设备使用中" : current ? "重新连接" : phone == nil ? "预览" : "绑定") {
                                    do {
                                        try choose(meter)
                                        issue = nil
                                        if phone != nil { dismiss() }
                                    } catch { issue = error.localizedDescription }
                                }.buttonStyle(XPinButton(fill: XPin.brand)).disabled(used)
                            }
                            .padding(.horizontal, 12).frame(height: 48)
                            .background(XPin.brand.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }.frame(height: min(162, CGFloat(list.count) * 54))
            }
            if let live = monitor.live[id] {
                if let issue = live.issue {
                    Text(issue).foregroundStyle(XPin.warning).fixedSize(horizontal: false, vertical: true)
                } else if let r = live.reading {
                    HStack {
                        MeterValue(label: "USB 输入功率", value: r.watts, unit: "W", emphasized: true)
                        MeterValue(label: "电压", value: r.volts, unit: "V", digits: 3)
                        MeterValue(label: "电流", value: r.amps, unit: "A", digits: 3)
                    }
                    Text("原上位机功率  \(formattedPower(r.meterWatts)) W · 负值表示反向电流")
                        .font(.caption).foregroundStyle(XPin.muted).monospacedDigit()
                } else if phone == nil {
                    ProgressView("正在读取…").controlSize(.small)
                }
            }
            Text(phone == nil ? "预览不保存数据。要记录功率，请连接手机并在设备卡片上绑定仪表。" :
                    "一只表只能绑定一台手机。请按实际接线选择，USB 输入功率包含手机运行和充电转换的消耗。")
                .font(.callout).foregroundStyle(XPin.muted).fixedSize(horizontal: false, vertical: true)
            HStack {
                if monitor.live[id] != nil {
                    Button(phone == nil ? "断开" : "解除绑定") {
                        monitor.unbind(id)
                        if phone != nil { dismiss() }
                    }.foregroundStyle(XPin.danger)
                }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }.buttonStyle(XPinButton())
        }.padding(22).frame(width: 438)
        .task(id: revision) {
            searching = true
            issue = nil
            do {
                let devices = try await monitor.discover()
                guard !Task.isCancelled else { return }
                list = devices
            } catch {
                guard !Task.isCancelled else { return }
                list = []
                issue = "查找失败，请检查仪表和采集助手。"
            }
            searching = false
        }
    }
}

struct PowerZBindingButton: View {
    @ObservedObject var monitor: PowerZMonitor
    let device: BatteryDevice
    let choose: (PowerZMeter) throws -> Void
    @ChargeState private var presented = false

    var body: some View {
        Button { presented = true } label: {
            Label(monitor.live[device.id]?.meter.title ?? "绑定 POWER-Z", systemImage: "bolt.horizontal.circle")
                .font(.system(size: 11, weight: .medium)).lineLimit(1).minimumScaleFactor(0.85)
                .padding(.vertical, 5).padding(.horizontal, 8)
                .background(XPin.brand.opacity(0.09), in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain).foregroundStyle(XPin.brand)
        .help("绑定或更换 USB 功率计")
        .sheet(isPresented: $presented) {
            PowerZPicker(monitor: monitor, id: device.id, phone: device.deviceName, choose: choose)
        }
    }
}

struct PowerZLiveStrip: View {
    let live: PowerZLive?
    let summary: PowerZSummary
    let state: RunState

    var body: some View {
        Divider()
        VStack(alignment: .leading, spacing: 8) {
            PowerZReadouts(live: live, summary: summary)
            PowerZStatusLine(live: live, summary: summary, state: state)
        }
    }
}

struct PowerZReadouts: View {
    let live: PowerZLive?
    let summary: PowerZSummary
    var large = false

    var body: some View {
        HStack(spacing: large ? 0 : 10) {
            metric("USB 输入功率", live?.reading?.watts, "W", highlighted: true)
            metric("电压", live?.reading?.volts, "V", digits: 3)
            metric("电流", live?.reading?.amps, "A", digits: 3)
            metric("峰值功率", summary.peak?.reading.watts, "W")
            metric("平均功率", summary.averageWatts, "W")
            metric("输入电能", summary.wattHours, "Wh", digits: 3)
        }
        .padding(.vertical, large ? 14 : 0)
        .background(large ? XPin.background : .clear, in: RoundedRectangle(cornerRadius: 11))
        .help("USB 输入功率按瞬时电压和电流计算。仪表参考功率按仪表返回的平均电压和平均电流计算。")
    }

    private func metric(_ label: String, _ value: Double?, _ unit: String,
                        digits: Int = 2, highlighted: Bool = false) -> some View {
        MeterValue(label: label, value: value, unit: unit, digits: digits, emphasized: highlighted, large: large)
            .padding(.leading, large ? 14 : 0)
            .padding(.trailing, large ? 6 : 0)
            .overlay(alignment: .leading) {
                if large && !highlighted { Rectangle().fill(XPin.line).frame(width: 1).padding(.vertical, 3) }
            }
    }
}

struct PowerZStatusLine: View {
    let live: PowerZLive?
    let summary: PowerZSummary
    let state: RunState

    var body: some View {
        HStack {
            if state == .paused {
                Text("已暂停，继续测试后恢复读数")
            } else if live == nil {
                Text("已解除绑定，保留已采集的读数")
            } else if let issue = live?.issue {
                Text(issue).foregroundStyle(XPin.warning)
            } else if let reading = live?.reading {
                Text("仪表参考功率  \(formattedPower(reading.meterWatts)) W")
                if reading.amps < 0 { Text("电流方向为反向").foregroundStyle(XPin.warning) }
            } else if state == .finished {
                Text("测试已结束，完整曲线保存在记录中")
            } else {
                Text("正在读取仪表…")
            }
            Spacer(minLength: 8)
            Text(state == .idle ? "预览 · 开始测试后记录" : "POWER-Z · \(summary.count) 条实测")
        }.font(.caption).monospacedDigit().foregroundStyle(XPin.muted)
        .help("仪表参考功率按仪表返回的平均电压和平均电流计算。")
    }
}

private enum MeterMetric: String, CaseIterable {
    case power = "输入功率", voltage = "电压", current = "电流"

    var key: KeyPath<PowerZReading, Double> {
        switch self {
        case .power: return \.watts
        case .voltage: return \.volts
        case .current: return \.amps
        }
    }

    var unit: String {
        switch self {
        case .power: return "W"
        case .voltage: return "V"
        case .current: return "A"
        }
    }
}

private struct MeterLine {
    let id: String
    let cuts: [ChargeCut]
    let duration: Double
    let title: String
    let trace: PowerZTrace
    let plots: [MeterMetric: [PowerZTrace.Point]]

    static func load(_ session: TestSession) -> [Self] {
        let groups = Dictionary(grouping: session.powerZ ?? [], by: \.deviceID)
        var names: [String: String] = [:]
        for row in session.samples where names[row.deviceID] == nil && row.deviceName != row.deviceID {
            names[row.deviceID] = row.deviceName
        }
        let sorted = groups.keys.sorted()
        let edits = session.timeline
        return sorted.enumerated().map { index, id in
            let name = names[id] ?? "KM003C"
            let repeated = sorted.filter { (names[$0] ?? "KM003C") == name }.count > 1
            let trace = PowerZTrace((groups[id] ?? []).compactMap(edits.retained))
            let plots = Dictionary(uniqueKeysWithValues: [MeterMetric.voltage, .current].map { ($0, trace.points($0.key)) })
            return MeterLine(id: id, cuts: edits.byDevice[id] ?? [], duration: session.duration(for: id),
                             title: repeated ? "\(name) · \(index + 1)" : name, trace: trace, plots: plots)
        }
    }
}

struct PowerZHistory: View {
    let session: TestSession
    var batteries: [BatteryCurve] = []
    var edit: ((String, ChargeEdit) -> Void)? = nil
    @ChargeState private var lines: [MeterLine] = []
    @ChargeState private var index = 0
    @ChargeState private var metric = MeterMetric.power
    @ChargeState private var cursor: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if lines.indices.contains(index) {
                let line = lines[index]
                HStack {
                    if lines.count > 1 {
                        Picker("设备", selection: $index) {
                            ForEach(lines.indices, id: \.self) { i in Text(lines[i].title).tag(i) }
                        }.xpinFilterMenu(line.title).frame(maxWidth: 300)
                    } else {
                        Text(line.title).font(.headline).lineLimit(1)
                    }
                    Spacer()
                    XPinSegments("指标", selection: $metric, options: MeterMetric.allCases) { $0.rawValue }
                        .frame(width: 242)
                }
                chartCard(line)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: metric) { _ in cursor = nil }
        .onChange(of: index) { _ in cursor = nil }
        .task(id: session.edits) {
            let record = session
            let loaded = await Task.detached(priority: .userInitiated) { MeterLine.load(record) }.value
            guard !Task.isCancelled else { return }
            if !loaded.indices.contains(index) { index = 0 }
            cursor = nil
            lines = loaded
        }
    }

    private func chartCard(_ line: MeterLine) -> some View {
        let summary = line.trace.summary
        let selection = cursor.flatMap { line.trace.nearest($0) }
        return VStack(alignment: .leading, spacing: 15) {
            HStack {
                MeterValue(label: "平均输入功率", value: summary.averageWatts, unit: "W", emphasized: true)
                MeterValue(label: "峰值功率", value: summary.peak?.reading.watts, unit: "W")
                MeterValue(label: "累计输入电能", value: summary.wattHours, unit: "Wh", digits: 3)
                MeterValue(label: "有效时长", value: summary.measuredSeconds, unit: "s", digits: 1)
            }
            Divider()
            if metric == .power {
                let changes = session.timeline.byDevice[line.id] ?? []
                let action = edit.map { handler in { (value: ChargeEdit) in handler(line.id, value) } }
                let editor = PowerChartEditor(deviceID: line.id, cuts: line.cuts, apply: changes == line.cuts ? action : nil)
                PowerZChart(trace: line.trace, elapsed: line.duration, preview: false, editor: editor,
                            battery: changes == line.cuts ? batteries.first { $0.id == line.id } : nil)
                    .id(line.cuts).id(line.id)
                Text("\(summary.count) 条实测 · 拖动框选后，右键可同步剪辑该设备的电量与功率。")
                    .font(.callout).foregroundStyle(XPin.muted)
            } else if line.trace.rows.isEmpty {
                Text("没有保留的读数，请在输入功率曲线中撤销删除。")
                    .foregroundStyle(XPin.muted).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                otherMetric(line, selection: selection)
            }
            if let peak = summary.peak {
                Text("峰值出现在 \(formattedPower(peak.elapsedSeconds)) s · \(formattedPower(peak.reading.volts, digits: 3)) V × \(formattedPower(peak.reading.amps, digits: 3)) A")
                    .font(.caption).foregroundStyle(XPin.muted)
            }
            Text("平均功率和输入电能只统计连续的实测区间，暂停与缺失时段不计入。")
                .font(.caption).foregroundStyle(XPin.muted)
        }.monospacedDigit().xpinCard()
    }

    @ViewBuilder private func otherMetric(_ line: MeterLine, selection: PowerZSample?) -> some View {
        let summary = line.trace.summary
        HStack {
            Text("USB \(metric.rawValue)（\(metric.unit)）").fontWeight(.medium)
            Spacer()
            Text("\(summary.count) 条读数 · 时间轴单位为秒").foregroundStyle(XPin.muted)
        }.font(.callout)
        Chart {
            ForEach(line.plots[metric] ?? []) { point in
                LineMark(x: .value("用时", point.time), y: .value(metric.rawValue, point.value),
                         series: .value("连续采样段", point.line))
                    .lineStyle(StrokeStyle(lineWidth: 1.75, lineJoin: .round))
                    .foregroundStyle(XPin.brand).symbol(.circle).symbolSize(3)
            }
            if let selection {
                RuleMark(x: .value("用时", selection.elapsedSeconds))
                    .foregroundStyle(XPin.muted).lineStyle(StrokeStyle(dash: [4, 3]))
                PointMark(x: .value("用时", selection.elapsedSeconds),
                          y: .value(metric.rawValue, selection.reading[keyPath: metric.key]))
                    .foregroundStyle(XPin.brand).symbolSize(66)
            }
        }
        .chartLegend(.hidden)
        .chartXScale(domain: 0...max(1, line.duration))
        .chartYScale(domain: .automatic(includesZero: false))
        .chartYAxis { AxisMarks(position: .leading) }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle().fill(.clear).contentShape(Rectangle()).onContinuousHover { phase in
                    let rect = geometry[proxy.plotAreaFrame]
                    if case .active(let point) = phase, rect.contains(point) {
                        cursor = proxy.value(atX: point.x - rect.minX, as: Double.self)
                    } else { cursor = nil }
                }
            }
        }
        if let row = selection {
            HStack {
                Text("USB \(row.port) · \(formattedPower(row.elapsedSeconds, digits: 3)) s")
                Spacer()
                Text("\(formattedPower(row.reading.volts, digits: 3)) V   \(formattedPower(row.reading.amps, digits: 3)) A")
                Text("\(formattedPower(row.reading.watts, digits: 3)) W").foregroundStyle(XPin.brand).bold()
            }.font(.callout)
        } else {
            Text(cursor == nil ? "移动鼠标查看原始读数" : "此时没有仪表读数").font(.callout).foregroundStyle(XPin.muted)
        }
    }
}
