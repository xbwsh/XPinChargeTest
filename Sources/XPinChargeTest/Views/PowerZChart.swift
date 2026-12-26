import Accessibility
import SwiftUI
import XPinCore

struct PowerChartEditor {
    let deviceID: String
    let cuts: [ChargeCut]
    let apply: ((ChargeEdit) -> Void)?
    var canUndo: Bool { !cuts.isEmpty }
}

/// Local interaction state keeps each meter independent when several phones
/// are charging. The parent keys this view by the recording generation.
struct PowerZChart: View {
    let trace: PowerZTrace
    let elapsed: Double
    let preview: Bool
    var editor: PowerChartEditor? = nil
    var battery: BatteryCurve? = nil
    @ChargeState private var selection: ClosedRange<Double>?
    @ChargeState private var viewport = ChartViewport()

    private var duration: Double { max(1, elapsed, trace.rows.last?.elapsedSeconds ?? 0, battery?.duration ?? 0) }
    private var selectedCut: ChargeCut? {
        guard !preview, let selection else { return nil }
        guard let cut = ChargeCut(trace.window(selection), in: trace.rows),
              cut.deviceID == editor?.deviceID else { return nil }
        return cut
    }

    private func change(_ edit: ChargeEdit) {
        guard let apply = editor?.apply, !preview else { return }
        apply(edit)
        selection = nil
        viewport = ChartViewport()
    }

    var body: some View {
        let visible = viewport.visible(duration: duration)
        let plot = PowerPlot(trace: trace, visible: visible, ticks: ChartViewport.ticks(in: visible),
                             axis: PowerChartAxis(trace.summary))
        VStack(alignment: .leading, spacing: 7) {
            header.frame(height: 36)
            if trace.rows.isEmpty && battery == nil {
                Text("没有保留的功率读数，可撤销删除")
                    .font(.callout).foregroundStyle(XPin.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                geometry(plot)
            }
        }
        .transaction { $0.animation = nil }
        .contextMenu { chartMenu }
    }

    private func geometry(_ plot: PowerPlot) -> some View {
        GeometryReader { space in
            let width = max(1, space.size.width - PowerPlot.leading - PowerPlot.trailing)
            let height = max(1, space.size.height - 44)
            let bands = ChargeBands(height: height, power: !trace.rows.isEmpty, battery: battery)
            ZStack(alignment: .topLeading) {
                if !trace.rows.isEmpty {
                    plot.equatable().frame(height: bands.powerHeight + 12)
                }
                if let battery {
                    BatteryPlot(curve: battery, bands: bands, visible: plot.visible, ticks: plot.ticks, preview: preview)
                        .frame(height: bands.levelHeight + 12).offset(y: bands.levelTop)
                }
                VStack(spacing: 0) {
                    PowerSelection(plot: plot, bands: bands, selection: $selection, preview: preview)
                        .frame(height: height + 22)
                    ChartRangeBar(color: trace.rows.isEmpty ? XPin.blue : XPin.brand, duration: duration, viewport: $viewport)
                        .frame(height: 16)
                }
                .frame(width: width)
                .background(ChartZoomSurface(duration: duration, viewport: $viewport))
                .offset(x: PowerPlot.leading, y: 6)
            }
        }
    }

    @ViewBuilder private var chartMenu: some View {
        if let selection {
            if let cut = selectedCut, let editor {
                Button(role: .destructive) {
                    change(.remove(cut))
                } label: { Label("删除选区", systemImage: "trash") }
                    .disabled(editor.apply == nil)
            }
            Button("放大选区") { zoom(selection) }.disabled(duration <= ChartViewport.minimumSpan)
            Button("清除选区") { self.selection = nil }
        }
        if editor?.canUndo == true {
            Button("撤销删除") { change(.undo) }.disabled(editor?.apply == nil)
        }
        Button("恢复全程视图") { viewport = ChartViewport() }.disabled(viewport == ChartViewport())
    }

    private func zoom(_ range: ClosedRange<Double>) {
        let length = max(ChartViewport.minimumSpan, range.span)
        viewport.show(start: range.lowerBound - (length - range.span) / 2, length: length, duration: duration)
    }

    private var header: some View {
        HStack(spacing: 8) {
            if let selection {
                let rows = trace.window(selection)
                let summary = rows.reduce(into: PowerZSummary()) { $0.append($1) }
                let levels = battery?.window(selection)
                VStack(alignment: .leading, spacing: 3) {
                    if !rows.isEmpty {
                        HStack(spacing: 5) {
                            Text("选区").foregroundStyle(XPin.brand)
                            endpoint(rows, start: true)
                            Text("–")
                            endpoint(rows, start: false)
                            Text("\(rows.count) 条").foregroundStyle(XPin.muted)
                        }
                        .font(.system(size: 12, weight: .medium))
                        HStack(spacing: 5) {
                            Text("\(formattedPower(summary.minimumWatts))–\(formattedPower(summary.peak?.reading.watts)) W · \(formattedPower(summary.wattHours, digits: 3)) Wh")
                            if let cut = selectedCut, editor != nil {
                                Text("· 删后 \(elapsedTimeText(max(cut.start, max(elapsed, trace.rows.last?.elapsedSeconds ?? 0) - cut.length)))")
                            }
                        }
                        .font(.caption).foregroundStyle(XPin.muted)
                        .help("右键删除选区会同时剪掉这台设备的电量和功率，后续读数前移，可逐次撤销。")
                    } else if let first = levels?.first?.sample, let last = levels?.last?.sample {
                        Text("电量  \(first.levelText) → \(last.levelText)").font(.headline).foregroundStyle(XPin.blue)
                        Text("\(elapsedTimeText(first.elapsedSeconds)) – \(elapsedTimeText(last.elapsedSeconds)) · \(levels?.count ?? 0) 条实测")
                            .font(.caption).foregroundStyle(XPin.muted)
                    } else {
                        Text("选区内无采样").font(.callout)
                        Text("请扩大选区后重试").font(.caption).foregroundStyle(XPin.muted)
                    }
                }.lineLimit(1).minimumScaleFactor(0.75)
                Spacer(minLength: 0)
                if !rows.isEmpty {
                    if let first = levels?.first?.sample, let last = levels?.last?.sample {
                        Text("\(first.levelText) → \(last.levelText)").font(.caption)
                            .foregroundStyle(XPin.blue).lineLimit(1)
                    }
                    VStack(alignment: .trailing, spacing: 1) {
                        Text("\(formattedPower(summary.averageWatts)) W").foregroundStyle(XPin.brand)
                            .font(.system(size: 15, weight: .semibold, design: .rounded))
                        Text("选区均值").font(.caption2).foregroundStyle(XPin.muted)
                    }.fixedSize().help("只计算选区内连续的实测区间。至少需要两个连续读数。")
                }
                chartButton("清除选区", symbol: "xmark.circle.fill") { self.selection = nil }
            } else {
                if !trace.rows.isEmpty || battery == nil {
                    HStack(spacing: 6) {
                        Image(systemName: "bolt.fill").foregroundStyle(XPin.brand)
                        Text("功率曲线").font(.system(size: 14, weight: .semibold))
                        Text("W").font(.caption).foregroundStyle(XPin.muted)
                    }.fixedSize()
                }
                if battery != nil {
                    HStack(spacing: 6) {
                        Image(systemName: "battery.75").foregroundStyle(XPin.blue)
                        Text("电量曲线").font(.system(size: 14, weight: .semibold))
                        Text("%").font(.caption).foregroundStyle(XPin.muted)
                    }.fixedSize().padding(.leading, trace.rows.isEmpty ? 0 : 9)
                }
                Spacer(minLength: 0)
                if !trace.rows.isEmpty || battery?.readings.isEmpty == false {
                    let rate = !trace.rows.isEmpty && trace.rows.first?.intervalMS == nil ? "10 次/秒" : "1 秒/次"
                    Text(preview ? "预览 · \(rate)" : "\(rate) · 拖动框选 · 滚轮缩放")
                        .font(.caption).foregroundStyle(XPin.muted).lineLimit(1).minimumScaleFactor(0.8)
                }
                if editor?.canUndo == true {
                    Button { change(.undo) } label: {
                        Label("撤销删除", systemImage: "arrow.uturn.backward").fixedSize()
                    }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(XPin.brand)
                    .disabled(editor?.apply == nil)
                    .help("已剪掉 \(editor?.cuts.count ?? 0) 段，撤销最近一次电量与功率剪辑。虚线仅标出剪辑接点，不计入电能。")
                }
            }
            if viewport != ChartViewport() {
                chartButton("恢复全程视图", symbol: "arrow.left.and.right") { viewport = ChartViewport() }
            }
        }.monospacedDigit()
    }

    private func chartButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 18, height: 20) }
            .buttonStyle(.plain).foregroundStyle(XPin.brand).help(title).accessibilityLabel(title)
    }

    private func endpoint(_ rows: ArraySlice<PowerZSample>, start: Bool) -> some View {
        let first = rows.startIndex
        let last = rows.endIndex - 1
        let index = start ? first : last
        let bounds = start ? 0...last : first...(trace.rows.count - 1)
        let title = start ? "选区起点" : "选区终点"
        let label = elapsedTimeText(rows[index].elapsedSeconds)
        let binding = Binding(get: { index }, set: { next in
            guard bounds.contains(next) else { return }
            selection = trace.rows[start ? next : first].elapsedSeconds...trace.rows[start ? last : next].elapsedSeconds
        })
        return HStack(spacing: 2) {
            Text(verbatim: label)
            Stepper(title, value: binding, in: bounds).labelsHidden().controlSize(.mini).fixedSize()
                .accessibilityValue(label).help("逐条微调\(title)")
        }
    }
}

/// Both plots share the exact same horizontal coordinates and edit window.
/// The vertical axes stay independent so a percentage never reads as watts.
private struct ChargeBands {
    let battery: BatteryCurve?
    let scale: BatteryCurveScale
    let powerHeight: CGFloat
    let levelTop: CGFloat
    let levelHeight: CGFloat

    init(height: CGFloat, power: Bool, battery: BatteryCurve?) {
        self.battery = battery
        scale = BatteryCurveScale(battery.map { [$0] } ?? [])
        let gap: CGFloat = power && battery != nil ? 21 : 0
        levelHeight = battery == nil ? 0 : power ? max(1, (height - gap) * 0.32) : height
        powerHeight = power ? max(1, height - gap - levelHeight) : 0
        levelTop = powerHeight + gap
    }

    func y(_ level: Int) -> CGFloat {
        let low = scale.ticks.first ?? 0, high = scale.ticks.last ?? 100
        return CGFloat(high - level) / CGFloat(max(1, high - low)) * levelHeight
    }
}

private struct BatteryPlot: View {
    let curve: BatteryCurve
    let bands: ChargeBands
    let visible: ClosedRange<Double>
    let ticks: [Double]
    let preview: Bool

    var body: some View {
        Canvas { context, size in
            let origin = PowerPlot.leading
            let width = max(1, size.width - origin - PowerPlot.trailing)
            func x(_ time: Double) -> CGFloat { origin + width * visible.fraction(at: time) }
            var grid = Path()
            for (index, value) in bands.scale.ticks.enumerated() {
                if bands.levelHeight < 84 && index % 2 == 1 { continue }
                let y = 6 + bands.y(value)
                grid.move(to: CGPoint(x: origin, y: y))
                grid.addLine(to: CGPoint(x: origin + width, y: y))
                let label = Text(verbatim: "\(value)%").font(.system(size: 11))
                    .monospacedDigit().foregroundColor(XPin.muted)
                context.draw(label, at: CGPoint(x: origin - 5, y: y), anchor: .trailing)
            }
            context.stroke(grid, with: .color(.primary.opacity(0.115)), lineWidth: 0.7)
            var vertical = Path()
            for tick in ticks {
                vertical.move(to: CGPoint(x: x(tick), y: 6))
                vertical.addLine(to: CGPoint(x: x(tick), y: 6 + bands.levelHeight))
            }
            context.stroke(vertical, with: .color(.primary.opacity(0.085)), style: StrokeStyle(lineWidth: 1, dash: [3,4]))
            guard !curve.readings.isEmpty else {
                let text = Text(preview ? "开始测试后显示电量曲线" : "暂无有效电量读数")
                    .font(.callout).foregroundColor(XPin.muted)
                context.draw(text, at: CGPoint(x: origin + width / 2, y: size.height / 2))
                return
            }
            // Clip after mapping the neighbours so a plateau remains visible
            // when both of its endpoints are outside the zoomed time window.
            context.clip(to: Path(CGRect(x: origin - 3, y: 0, width: width + 6, height: size.height)))
            var stroke = Path(), markers = Path()
            var previous: BatteryCurve.Point?
            for point in curve.plotted {
                let time = point.sample.elapsedSeconds
                defer { previous = point }
                if time < visible.lowerBound { continue }
                let p = CGPoint(x: x(time), y: 6 + bands.y(point.sample.batteryLevel))
                if let prev = previous, prev.segment == point.segment {
                    let priorY = 6 + bands.y(prev.sample.batteryLevel)
                    stroke.move(to: CGPoint(x: max(origin, x(prev.sample.elapsedSeconds)), y: priorY))
                    stroke.addLine(to: CGPoint(x: min(origin + width, p.x), y: priorY))
                    if time <= visible.upperBound { stroke.addLine(to: p) }
                }
                if time > visible.upperBound { break }
                if previous?.segment != point.segment || point.id == curve.plotted.last?.id || curve.plotted.count < 40 {
                    let r: CGFloat = point.id == curve.plotted.last?.id ? 2.7 : 1.6
                    markers.addEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2*r, height: 2*r))
                }
            }
            context.stroke(stroke, with: .color(XPin.blue), style: StrokeStyle(lineWidth: 1.85, lineJoin: .round))
            context.fill(markers, with: .color(XPin.blue))
        }
        .accessibilityLabel("电量曲线")
        .accessibilityValue(curve.readings.last?.sample.levelText ?? "暂无读数")
    }
}

private struct PowerPlot: View, Equatable {
    let trace: PowerZTrace
    let visible: ClosedRange<Double>
    let ticks: [Double]
    let axis: PowerChartAxis
    static let leading: CGFloat = 38
    static let trailing: CGFloat = 4

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.visible == rhs.visible && lhs.axis == rhs.axis && lhs.trace.rows.count == rhs.trace.rows.count &&
            lhs.trace.rows.last == rhs.trace.rows.last && lhs.trace.rows.first == rhs.trace.rows.first
    }

    var body: some View {
        let points = trace.points(\.watts, visible: visible)
        Canvas { context, size in
            let width = max(1, size.width - Self.leading - Self.trailing)
            let height = max(1, size.height - 12)
            func x(_ time: Double) -> CGFloat { Self.leading + width * visible.fraction(at: time) }
            func y(_ value: Double) -> CGFloat { 6 + axis.plotY(value, height: height) }
            var grid = Path()
            for value in axis.ticks {
                let row = y(value)
                grid.move(to: CGPoint(x: Self.leading, y: row))
                grid.addLine(to: CGPoint(x: Self.leading + width, y: row))
                let label = Text(verbatim: value.formatted(.number.precision(.fractionLength(0...3))))
                    .font(.system(size: 11)).monospacedDigit().foregroundColor(XPin.muted)
                context.draw(label, at: CGPoint(x: Self.leading - 5, y: row), anchor: .trailing)
            }
            context.stroke(grid, with: .color(.primary.opacity(0.115)), lineWidth: 0.7)
            var vertical = Path()
            for tick in ticks {
                vertical.move(to: CGPoint(x: x(tick), y: 6))
                vertical.addLine(to: CGPoint(x: x(tick), y: height + 6))
            }
            context.stroke(vertical, with: .color(.primary.opacity(0.085)), style: StrokeStyle(lineWidth: 1, dash: [3,4]))

            let zero = y(0)
            var line = Path(), area = Path(), markers = Path(), cuts = Path()
            var last: PowerZTrace.Point?
            for point in points {
                let location = CGPoint(x: x(point.time), y: y(point.value))
                let starts = point.line != last?.line
                if starts {
                    if let last {
                        area.addLine(to: CGPoint(x: x(last.time), y: zero))
                        if point.followsCut {
                            cuts.move(to: CGPoint(x: x(last.time), y: y(last.value)))
                            cuts.addLine(to: location)
                        }
                    }
                    area.move(to: CGPoint(x: location.x, y: zero))
                    line.move(to: location)
                } else {
                    line.addLine(to: location)
                }
                area.addLine(to: location)
                last = point
                let final = point.id == points.last?.id
                if visible.contains(point.time), points.count < 50 || starts || final {
                    let radius: CGFloat = final ? 2.6 : 1.5
                    markers.addEllipse(in: CGRect(x: location.x - radius, y: location.y - radius,
                                                  width: radius * 2, height: radius * 2))
                }
            }
            if let last { area.addLine(to: CGPoint(x: x(last.time), y: zero)) }
            var plot = context
            plot.clip(to: Path(CGRect(x: Self.leading, y: 0, width: width, height: size.height)))
            let fill = Gradient(colors: [XPin.brand.opacity(0.20), XPin.brand.opacity(0.01)])
            plot.fill(area, with: .linearGradient(fill, startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            plot.stroke(cuts, with: .color(XPin.brand.opacity(0.65)), style: StrokeStyle(lineWidth: 1.4, dash: [4, 4]))
            plot.stroke(line, with: .color(XPin.brand), style: StrokeStyle(lineWidth: 1.7, lineJoin: .round))
            context.fill(markers, with: .color(XPin.brand))
        }
        .accessibilityElement()
        .accessibilityChartDescriptor(PowerDescriptor(axis: axis, visible: visible, ticks: ticks, points: points))
    }
}

private struct PowerDescriptor: AXChartDescriptorRepresentable {
    let axis: PowerChartAxis
    let visible: ClosedRange<Double>
    let ticks: [Double]
    let points: [PowerZTrace.Point]

    func makeChartDescriptor() -> AXChartDescriptor {
        let x = AXNumericDataAxisDescriptor(title: "时间", range: visible, gridlinePositions: ticks,
                                             valueDescriptionProvider: elapsedTimeText)
        let y = AXNumericDataAxisDescriptor(title: "USB 输入功率", range: axis.lower...axis.upper,
                                             gridlinePositions: axis.ticks) { "\(formattedPower($0)) W" }
        let groups = Dictionary(grouping: points.filter { visible.contains($0.time) }, by: \.line)
        let series = groups.keys.sorted().map { key in
            AXDataSeriesDescriptor(name: "输入功率", isContinuous: true,
                                   dataPoints: (groups[key] ?? []).map { AXDataPoint(x: $0.time, y: $0.value) })
        }
        return AXChartDescriptor(title: "USB 输入功率曲线", xAxis: x, yAxis: y, series: series)
    }
}

/// Drag feedback is separate from the stable grid and series. Statistics and
/// endpoint labels use the actual retained samples, even for a reverse drag.
private struct PowerSelection: View {
    let plot: PowerPlot
    let bands: ChargeBands
    private var visible: ClosedRange<Double> { plot.visible }
    @Binding var selection: ClosedRange<Double>?
    let preview: Bool
    @ChargeState private var dragAnchor: Double?
    @GestureState private var dragging: ClosedRange<Double>?

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            let height = max(1, geometry.size.height - 22)
            let color = XPin.brand
            let labels = ChartTimeLabel.layout(width: width, duration: visible.upperBound,
                                               ticks: plot.ticks, selection: selection) { seconds in
                visible.contains(seconds) ? width * visible.fraction(at: seconds) : nil
            }
            ZStack(alignment: .topLeading) {
                if let range = dragging ?? selection, range.overlaps(visible) {
                    let start = max(0, width * visible.fraction(at: range.lowerBound))
                    let end = min(width, width * visible.fraction(at: range.upperBound))
                    Rectangle()
                        .fill(color.opacity(0.13))
                        .frame(width: max(1, end - start), height: height)
                        .offset(x: start)
                    Path { path in
                        for time in [range.lowerBound, range.upperBound] where visible.contains(time) {
                            let x = width * visible.fraction(at: time)
                            path.move(to: CGPoint(x: x, y: 0))
                            path.addLine(to: CGPoint(x: x, y: height + 4))
                        }
                    }
                    .stroke(color.opacity(0.85), lineWidth: 1)
                }
                ForEach(labels.indices, id: \.self) { index in
                    let label = labels[index]
                    let selected = label.kind == .selection
                    Text(verbatim: label.text)
                        .font(.system(size: 11, weight: label.kind == .tick ? .regular : .semibold, design: .monospaced))
                        .lineLimit(1).minimumScaleFactor(0.75)
                        .foregroundStyle(selected ? Color.white : label.kind == .duration ? color : XPin.muted)
                        .frame(width: label.width, height: 18)
                        .background(selected ? color : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                        .position(x: label.center, y: height + 12)
                }
            }
            .allowsHitTesting(false)
            Color.clear
                .overlay(alignment: .topLeading) {
                    if selection == nil, dragging == nil {
                        PowerHover(plot: plot, bands: bands)
                            .frame(width: width, height: height)
                    }
                }
                .contentShape(Rectangle())
                .gesture(drag(width: width), including: preview ? .subviews : .all)
                .onChange(of: dragging == nil) { ended in
                    if ended { dragAnchor = nil }
                }
        }
    }

    private func drag(width: CGFloat) -> some Gesture {
        func range(_ value: DragGesture.Value) -> ClosedRange<Double> {
            let anchor = dragAnchor ?? visible.time(at: value.startLocation.x / width)
            let current = visible.time(at: value.location.x / width)
            return min(anchor, current)...max(anchor, current)
        }
        func update(_ value: DragGesture.Value) {
            let region = range(value)
            let snapped = plot.trace.selection(from: region.lowerBound, to: region.upperBound)
            if selection != snapped { selection = snapped }
        }
        return DragGesture(minimumDistance: 2)
            .updating($dragging) { value, state, _ in state = range(value) }
            .onChanged { value in
                // Incoming samples can move the time axis during a live drag.
                // Keep the timestamp through mouse-up, even if GestureState resets first.
                if dragAnchor == nil { dragAnchor = visible.time(at: value.startLocation.x / width) }
                update(value)
            }
            .onEnded { value in
                if dragAnchor != nil { update(value) }
                dragAnchor = nil
            }
    }
}

/// Pointer updates stay local to the chart. A gap is never labelled with
/// a reading from a previous interval or another meter.
private struct PowerHover: View {
    let plot: PowerPlot
    let bands: ChargeBands
    @ChargeState private var position: CGPoint?

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            Color.clear.contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active(let point) = phase, CGRect(origin: .zero, size: size).contains(point) {
                        position = point
                    } else { position = nil }
                }
                .overlay(alignment: .topLeading) {
                    if let position, size.width > 0, size.height > 0 {
                        annotation(position, size: size).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
        }
    }

    private func annotation(_ position: CGPoint, size: CGSize) -> some View {
        let time = plot.visible.time(at: position.x / size.width)
        let row = plot.trace.nearest(time, in: plot.visible)
        let sampleTime = row?.elapsedSeconds ?? time
        let level = bands.battery?.nearest(to: sampleTime).flatMap {
            plot.visible.contains($0.elapsedSeconds) ? $0 : nil
        }
        let x = size.width * plot.visible.fraction(at: row?.elapsedSeconds ?? level?.elapsedSeconds ?? time)
        let width = min(170, max(0, size.width / 2 - 10))
        let height: CGFloat = bands.battery != nil && !plot.trace.rows.isEmpty ? 84 : 62
        let left = x + width + 10 <= size.width ? x + 10 : max(0, x - 10 - width)
        let top = max(0, min(size.height - height, position.y - height / 2))
        return ZStack(alignment: .topLeading) {
            Path { path in
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
            }.stroke(XPin.brand.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [4,3]))
            if let row {
                Circle().fill(XPin.surface).overlay(Circle().stroke(XPin.brand, lineWidth: 2))
                    .frame(width: 7, height: 7)
                    .position(x: x, y: plot.axis.plotY(row.reading.watts, height: bands.powerHeight))
            }
            if let level {
                Circle().fill(XPin.surface).overlay(Circle().stroke(XPin.blue, lineWidth: 2))
                    .frame(width: 7, height: 7)
                    .position(x: size.width * plot.visible.fraction(at: level.elapsedSeconds),
                              y: bands.levelTop + bands.y(level.batteryLevel))
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: elapsedTimeText(row?.elapsedSeconds ?? level?.elapsedSeconds ?? time)).font(.caption).foregroundStyle(XPin.muted)
                if let r = row?.reading {
                    Label("\(formattedPower(r.watts)) W", systemImage: "bolt.fill")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(XPin.brand)
                    Text("\(formattedPower(r.volts, digits: 3)) V  ·  \(formattedPower(r.amps, digits: 3)) A")
                        .font(.caption).foregroundStyle(XPin.muted)
                } else if !plot.trace.rows.isEmpty {
                    Text("功率无读数").font(.callout).foregroundStyle(XPin.muted)
                }
                if let level {
                    Label("\(level.levelText) · \(level.chargingState.rawValue)", systemImage: "battery.75")
                        .font(.callout.weight(.medium)).foregroundStyle(XPin.blue)
                } else if bands.battery != nil {
                    Text("电量无读数").font(.callout).foregroundStyle(XPin.muted)
                }
            }
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.75).padding(.horizontal, 10)
            .frame(width: width, height: height, alignment: .leading)
            .background(XPin.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(XPin.line))
            .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
            .offset(x: left, y: top)
        }.frame(width: size.width, height: size.height, alignment: .topLeading)
    }
}
