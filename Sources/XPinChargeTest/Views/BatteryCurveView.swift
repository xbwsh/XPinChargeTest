import XPinCore
import SwiftUI
import Charts

private enum CurveMode: String, CaseIterable {
    case together = "同图对比"
    case separate = "分开展示"
    case single = "单台查看"
}

private struct DeviceLine: Identifiable {
    let curve: BatteryCurve
    let title: String
    let color: Color
    let scale: BatteryCurveScale
    var id: String { curve.id }

    static func make(_ curves: [BatteryCurve]) -> [DeviceLine] {
        let palette: [Color] = [XPin.brand, XPin.blue, .orange, .purple, .pink, .brown, .cyan, .indigo]
        let counts = Dictionary(grouping: curves, by: \.name).mapValues(\.count)
        return curves.enumerated().map { index, curve in
            let color = index < palette.count ? palette[index] :
                Color(hue: (Double(index) * 0.618034).truncatingRemainder(dividingBy: 1), saturation: 0.75, brightness: 0.78)
            let title = counts[curve.name] == 1 ? curve.name : "\(curve.name) · \(index + 1)"
            return DeviceLine(curve: curve, title: title, color: color, scale: BatteryCurveScale([curve]))
        }
    }

    var range: String {
        guard let first = curve.readings.first, let last = curve.readings.last else { return "无有效读数" }
        return "\(first.sample.levelText) → \(last.sample.levelText)"
    }
}

private struct CurveData {
    let lines: [DeviceLine]
    let scale: BatteryCurveScale

    init(_ session: TestSession) {
        let curves = BatteryCurve.curves(for: session)
        lines = DeviceLine.make(curves)
        scale = BatteryCurveScale(curves)
    }
}

private func elapsed(_ seconds: Double) -> String {
    let n = Int(seconds.rounded())
    return String(format: "%02d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
}

struct BatteryCurveView: View {
    let session: TestSession
    var edit: ((String, ChargeEdit) -> Void)? = nil
    @ChargeState private var data: CurveData?
    @ChargeState private var mode = CurveMode.together
    @ChargeState private var selected = 0
    @ChargeState private var showPower = false
    @ChargeState private var cursor: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 18) {
                if session.hasPowerZ {
                    XPinSegments("曲线", selection: $showPower, options: [false, true]) {
                        $0 ? "POWER-Z" : "电量曲线"
                    }.frame(width: 210)
                } else {
                    Label("电量曲线", systemImage: "chart.xyaxis.line").font(.headline)
                }
                Spacer()
                if !showPower, let data, data.lines.count > 1 {
                    XPinSegments("显示方式", selection: $mode, options: CurveMode.allCases) {
                        $0.rawValue
                    }.frame(width: 284)
                }
            }
            if showPower {
                PowerZHistory(session: session, batteries: data?.lines.map(\.curve) ?? [], edit: edit)
            } else if let data {
                if data.lines.isEmpty {
                    Text("这次测试没有采样记录").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if data.lines.count == 1 || mode == .single {
                    single(data.lines)
                } else {
                    comparison(data)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: mode) { _ in cursor = nil }
        .onChange(of: selected) { _ in cursor = nil }
        .task(id: session.edits) {
            if session.samples.isEmpty && session.hasPowerZ { showPower = true }
            let record = session
            let refreshed = await Task.detached(priority: .userInitiated) { CurveData(record) }.value
            guard !Task.isCancelled else { return }
            if !refreshed.lines.indices.contains(selected) { selected = 0 }
            cursor = nil
            data = refreshed
        }
    }

    @ViewBuilder private func single(_ lines: [DeviceLine]) -> some View {
        let line = lines[selected]
        if lines.count > 1 {
            Picker("设备", selection: $selected) {
                ForEach(lines.indices, id: \.self) { i in Text(lines[i].title).tag(i) }
            }.xpinFilterMenu(line.title).frame(maxWidth: 400)
        } else {
            Text(line.title).font(.headline).lineLimit(1).help(line.title)
        }
        VStack(spacing: 16) {
            HStack {
                Text(line.range).font(.title2.bold()).foregroundStyle(line.color)
                Spacer()
                Text("测试时长  \(elapsed(line.curve.duration))     有效读数  \(line.curve.readings.count) 条")
                    .foregroundStyle(XPin.muted)
            }
            CurvePlot(lines: [line], scale: line.scale, cursor: $cursor)
            HStack {
                if let cursor {
                    details(line, at: cursor)
                } else { Text("移动鼠标查看采样详情").foregroundStyle(XPin.muted) }
                Spacer()
                Text("测试用时（时:分:秒）").foregroundStyle(XPin.muted)
            }.font(.callout)
        }.monospacedDigit().xpinCard()
    }

    @ViewBuilder private func comparison(_ data: CurveData) -> some View {
        HStack {
            Text("\(data.lines.count) 台设备 · 测试时长 \(elapsed(data.scale.duration))").fontWeight(.medium)
            Spacer()
            Text(cursor.map { "测试用时  " + elapsed($0) } ?? "移动鼠标对比同一时刻的电量")
                .foregroundStyle(XPin.muted)
        }.monospacedDigit()
        if mode == .separate {
            ScrollView {
                LazyVStack(spacing: 9) {
                    ForEach(data.lines) { line in
                        VStack(spacing: 6) {
                            legend(line)
                            CurvePlot(lines: [line], scale: data.scale, cursor: $cursor).frame(height: data.lines.count == 2 ? 164 : 95)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(XPin.surface, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(XPin.line))
                    }
                }
            }
        } else {
            VStack(spacing: 14) {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                        ForEach(data.lines) { line in legend(line) }
                    }
                }.frame(height: CGFloat(min(3, (data.lines.count + 1) / 2)) * 36 - 12)
                Divider()
                CurvePlot(lines: data.lines, scale: data.scale, cursor: $cursor)
                Text("测试用时（时:分:秒）").font(.caption).foregroundStyle(XPin.muted)
            }.xpinCard()
        }
    }

    private func legend(_ line: DeviceLine) -> some View {
        HStack(spacing: 7) {
            Circle().fill(line.color).frame(width: 9, height: 9)
            Text(line.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(line.title)
            Spacer(minLength: 4)
            if let cursor { details(line, at: cursor) }
            else { Text(line.range).fontWeight(.semibold).foregroundStyle(line.color) }
        }.font(.callout).monospacedDigit().frame(height: 24).padding(.horizontal, 5)
    }

    @ViewBuilder private func details(_ line: DeviceLine, at time: Double) -> some View {
        if let sample = line.curve.nearest(to: time) {
            Text(sample.timestamp.formatted(date: .omitted, time: .standard)).foregroundStyle(XPin.muted)
            Text(sample.levelText).bold().foregroundStyle(line.color)
            Text(sample.chargingState.rawValue)
        } else { Text("无读数").foregroundStyle(XPin.muted) }
    }
}

private struct CurvePlot: View {
    let lines: [DeviceLine]
    let scale: BatteryCurveScale
    @Binding var cursor: Double?

    var body: some View {
        if lines.allSatisfy({ $0.curve.readings.isEmpty }) {
            Text("没有有效电量读数").foregroundStyle(XPin.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            plot
        }
    }

    private var plot: some View {
        Chart {
            ForEach(lines) { line in
                ForEach(line.curve.plotted) { p in
                    LineMark(x: .value("用时", p.sample.elapsedSeconds),
                             y: .value("电量", p.sample.batteryLevel),
                             series: .value("设备与连续采样段", "\(line.id):\(p.segment)"))
                        .interpolationMethod(.stepEnd)
                        .lineStyle(StrokeStyle(lineWidth: 2.5, lineJoin: .round))
                        .foregroundStyle(line.color)
                        .symbol(.circle).symbolSize(line.curve.plotted.count > 60 ? 4 : 12)
                }
            }
            if let cursor {
                RuleMark(x: .value("用时", cursor)).foregroundStyle(XPin.muted.opacity(0.55))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                ForEach(lines) { line in
                    if let sample = line.curve.nearest(to: cursor) {
                        PointMark(x: .value("用时", sample.elapsedSeconds), y: .value("电量", sample.batteryLevel))
                            .foregroundStyle(line.color).symbolSize(75)
                    }
                }
            }
        }
        .chartXScale(domain: 0...scale.duration, range: .plotDimension(startPadding: 5, endPadding: 5))
        .chartYScale(domain: scale.ticks[0]...scale.ticks[4], range: .plotDimension(startPadding: 5, endPadding: 5))
        .chartYAxis {
            AxisMarks(position: .leading, values: scale.ticks) { value in
                AxisGridLine()
                AxisValueLabel { if let n = value.as(Int.self) { Text("\(n)%") } }
            }
        }
        .chartXAxis {
            AxisMarks(values: scale.timeTicks) { value in
                AxisGridLine()
                AxisValueLabel(anchor: value.index == 0 ? .topLeading : (value.as(Double.self) ?? 0) > scale.duration * 0.95 ? .topTrailing : .top) {
                    if let t = value.as(Double.self) { Text(elapsed(t)) }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle().fill(.clear).contentShape(Rectangle()).onContinuousHover { phase in
                    let frame = geo[proxy.plotAreaFrame]
                    if case .active(let location) = phase, frame.contains(location) {
                        cursor = proxy.value(atX: location.x - frame.minX, as: Double.self)
                    } else { cursor = nil }
                }
            }
        }
    }
}
