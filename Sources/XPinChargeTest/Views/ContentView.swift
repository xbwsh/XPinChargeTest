import XPinCore
import SwiftUI
import AppKit

struct ContentView: View {
    @StateObject private var engine = SamplingEngine(sources: [
        LibimobiledeviceSource(), WirelessSource("adb"), WirelessSource("hdc")
    ])
    @State private var viewedSession: TestSession?
    @State private var sessions: [HistoryEntry] = []
    @State private var alertRoute: AlertRoute?
    @AppStorage("appAppearance") private var appearance = XPinAppearance.system
    @StateObject private var links = PairingSession()
    @State private var toastMessage: String?
    @State private var toastIcon: String = "checkmark.circle.fill"
    @State private var toastShowsSpinner = false
    @State private var toastTask: Task<Void, Never>?
    @State private var isExporting = false
    @State private var loadingDraft = true
    @State private var isSaving = false
    @State private var completedSession: TestSession?
    private var handlingFiles: Bool { isSaving || isExporting }
    @State private var focusedDevice: String?
    @State private var focusRequest = 0
    @State private var showHistory = false
    @State private var showWireless = false

    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(XPin.line).frame(width: 1)
            if monitoredDevices.isEmpty && completedSession == nil && engine.state != .running && engine.state != .paused {
                PairingGuide(hasHDC: links.hasHDC, search: scanDevices, wireless: { showWireless = true })
                    .disabled(links.busy || links.scanning)
            } else {
                dataPane
            }
        }
        .frame(minWidth: 980, minHeight: 700)
        .background(XPin.background.ignoresSafeArea())
        .tint(XPin.brand)
        .onAppear {
            appearance.apply()
            CapturePresence.shared.start()
        }
        .onChange(of: appearance) { $0.apply() }
        .overlay(alignment: .top) {
            if let toastMessage {
                HStack(spacing: 8) {
                    if toastShowsSpinner {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                            .frame(width: 14, height: 14)
                    } else {
                        Image(systemName: toastIcon)
                            .font(.system(size: 13))
                    }
                    Text(toastMessage)
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color.black.opacity(0.82))
                .cornerRadius(9)
                .padding(.top, 18)
                .transition(.move(edge: .top).combined(with: .opacity))
                .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.22), value: toastMessage)
        .sheet(item: $viewedSession) { session in
            BatteryCurveView(session: session)
        }
        .sheet(item: $links.pending) { target in
            VStack(spacing: 16) {
                Image(systemName: "cable.connector").font(.largeTitle).foregroundStyle(XPin.brand)
                Text("请拔掉连接 Mac 的 USB 线").font(.title2.bold())
                Text("已通过 Wi-Fi 读取「\(target.name)」的电量。请拔掉数据线，避免电脑供电影响测试。确认后将再次验证无线电量读数。")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("取消") { links.pending = nil }
                    Button("已拔线，加入监控") { links.pending = nil; attach(target) }
                        .buttonStyle(XPinButton(fill: XPin.brand))
                }
            }.padding(26).frame(width: 420)
        }
        .task { await links.watch(engine) }
        .task { await links.guardUSB(engine) }
        .onChange(of: links.pauseReason) { reason in
            if let reason { notify(reason); links.pauseReason = nil }
        }
        .alert(item: $alertRoute) { route in
            alert(for: route)
        }
        .task {
            AppDelegate.cleanup = { [engine, links] in
                engine.pause()
                SessionStore.shared.flushDraft()
                await links.close()
            }
#if DEBUG
            AutoTest.shared.startIfNeeded()
#endif
            // 测试进行中退出时弹确认
            AppDelegate.isTesting = { [engine] in
                MainActor.assumeIsolated {
                    engine.state == .running || engine.state == .paused
                }
            }
            // 历史会话在后台加载解码，不阻塞启动
            sessions = await SessionStore.shared.loadHistory()
            await engine.refreshOnce()
            // 若上次测试未正常结束，提示恢复草稿数据
            let savedDraft = await Task.detached(priority: .utility) { SessionStore.shared.loadDraft() }.value
            loadingDraft = false
            if let draft = savedDraft, !draft.samples.isEmpty {
                alertRoute = .draft(draft)
#if DEBUG
                if ProcessInfo.processInfo.environment["XPINCHARGETEST_AUTOTEST_RESTORE"] == "1" {
                    AutoTest.log("autotest: restoring draft with \(draft.samples.count) samples")
                    restoreDraft(draft)
                    alertRoute = nil
                }
#endif
            }
#if DEBUG
            // 自动验证钩子（仅环境变量控制）
            let env = ProcessInfo.processInfo.environment
            if let spec = env["XPINCHARGETEST_AUTOTEST_PAIR"], !spec.isEmpty {
                await simulateSessionPairing(spec)
            }
#endif
        }
    }

    /// 统一弹窗路由：提示 / WiFi 失败重试 / 二次确认 / 草稿恢复
    private func alert(for route: AlertRoute) -> Alert {
        switch route {
        case .message(let text):
            return Alert(title: Text("提示"), message: Text(text), dismissButton: .default(Text("好")))
        case .confirm(let title, let message, let confirmTitle, let destructive, let kind):
            let primary: Alert.Button = destructive
                ? .destructive(Text(confirmTitle)) { performConfirm(kind) }
                : .default(Text(confirmTitle)) { performConfirm(kind) }
            return Alert(
                title: Text(title),
                message: Text(message),
                primaryButton: primary,
                secondaryButton: .cancel(Text("取消"))
            )
        case .draft(let session):
            let count = session.samples.count
            let duration = formatDuration(session.durationSeconds)
            return Alert(
                title: Text("发现未保存的测试数据"),
                message: Text("上次测试在退出前未正常结束（时长 \(duration)，共 \(count) 条样本）。\n是否恢复到历史记录？恢复后可重新打开导出 CSV。"),
                primaryButton: .default(Text("恢复")) { restoreDraft(session) },
                secondaryButton: .destructive(Text("丢弃")) { SessionStore.shared.clearDraft() }
            )
        }
    }

    // MARK: - 左侧栏

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 44, height: 44)
                Text("XPinChargeTest").font(.system(size: 23, weight: .bold, design: .rounded))
                    .lineLimit(1).minimumScaleFactor(0.86)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 15).padding(.top, 28).padding(.bottom, 19)
            HStack(spacing: 8) {
                FindDevicesButton(scanning: links.scanning, action: scanDevices)
                    .keyboardShortcut("r", modifiers: .command)
                Button { showWireless = true } label: {
                    Label("手动连接", systemImage: "wifi").frame(maxWidth: .infinity)
                }.keyboardShortcut("u", modifiers: .command)
                .popover(isPresented: $showWireless, arrowEdge: .trailing) {
                    WirelessPanel(links: links) { device in
                        showWireless = false
                        prepare(device)
                    }
                }
            }
            .disabled(links.scanning || links.busy)
            .buttonStyle(XPinButton()).padding(.horizontal, 12)
            deviceSections
            Rectangle().fill(XPin.line).frame(height: 1)
            footer
        }
        .frame(width: 256).background(XPin.rail)
    }

    private var deviceSections: some View {
        let devices = ChargeSidebarDevices(available: links.available, active: Array(links.active.values))
        let online = devices.rows.filter { $0.state == "device" }
        let checking = devices.rows.filter { $0.state != "device" }
        let joined = monitoredDevices
        let live = engine.state == .running ? joined : []
        let peers = links.offlinePeers
        return DeviceSections(connected: joined.map { "active:" + $0.id } + online.map(\.rowID),
                              checking: checking.map(\.rowID), peers: peers, live: live.map(\.id),
                              saved: sessions.map(\.id.uuidString), message: links.status,
                              showHistory: $showHistory) {
            ForEach(joined) { device in
                deviceRow(device).sidebarTransition()
            }
            discoveryRows(online, wired: devices.wired)
            if !checking.isEmpty {
                Text("待授权或离线 · \(checking.count)").font(.caption)
                    .foregroundStyle(XPin.warning).padding(.horizontal, 9).frame(height: 21)
                discoveryRows(checking, wired: devices.wired)
            }
        } peer: { peer in
            historyCard(peer)
        } browser: {
            DeviceHistorySearch(peers: peers) { peer in historyCard(peer) }
                .padding(16).frame(width: 360, height: 460)
        } monitoring: {
            ForEach(live) { device in
                Button {
                    focus(device.id)
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(device.deviceName).font(.system(size: 13, weight: .semibold))
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Image(systemName: "waveform")
                            Text(isOffline(device) ? "离线" : device.levelText)
                            Spacer()
                            Text(formatDuration(engine.elapsedSeconds)).monospacedDigit()
                        }.font(.caption).foregroundStyle(isOffline(device) ? XPin.warning : XPin.brand)
                    }.padding(.horizontal, 11).frame(minHeight: 58).contentShape(Rectangle())
                }.buttonStyle(.plain).sidebarHighlight(selected: focusedDevice == device.id).sidebarTransition()
            }
        } records: {
            ForEach(sessions) { entry in historyRow(entry).sidebarHighlight().sidebarTransition() }
        } tools: { EmptyView() }
    }

    private func discoveryRows(_ devices: [TestDevice], wired: Set<String>) -> some View {
        ForEach(devices, id: \.rowID) { device in
            DiscoveryRow(device: device, ready: device.isWireless && wired.contains(device.physicalID),
                         disconnecting: links.disconnecting == device.rowID,
                         select: { prepare(device) }, disconnect: { disconnect(device) })
                .disabled(links.busy || links.scanning).sidebarHighlight().sidebarTransition()
        }
    }

    private func historyCard(_ peer: WirelessPeer) -> some View {
        HistoryCard(peer, status: links.availabilityFor(peer), blocked: links.scanning || links.busy,
            reconnect: {
                showHistory = false
                Task {
                    do { prepare(try await links.reconnect(peer)) }
                    catch { notify(error.localizedDescription) }
                }
            }, forget: { links.refreshHistory(forgetting: [peer.id]) })
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text("v\(UpdateService.appVersion())").font(.caption.monospacedDigit())
                .foregroundStyle(XPin.muted).textSelection(.enabled)
            Menu {
                Picker("外观", selection: $appearance) {
                    ForEach(XPinAppearance.allCases, id: \.self) { mode in
                        Label(mode.label, systemImage: mode.icon).tag(mode)
                    }
                }.pickerStyle(.inline)
            } label: {
                Image(systemName: appearance.icon).frame(width: 20, height: 24)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .foregroundStyle(XPin.muted)
            .help("外观 · " + appearance.label).accessibilityLabel("外观")
            .accessibilityValue(appearance.label)
            Spacer(minLength: 2)
            UpdateControls(engine: engine, handlingFiles: handlingFiles)
        }
        .padding(.horizontal, 18).frame(height: 50)
    }

    private func historyRow(_ entry: HistoryEntry) -> some View {
        let session = entry.session
        return HStack {
            Button { viewedSession = session } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.deviceNames).fontWeight(.semibold)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        .help(entry.deviceNames)
                    Text(session.startedAt.formatted(date: .numeric, time: .shortened))
                        .foregroundStyle(XPin.muted)
                    Text("\(formatDuration(session.durationSeconds)) · \(session.samples.count) 条")
                        .font(.caption.monospacedDigit()).foregroundStyle(XPin.muted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .help("查看电量曲线")
            .accessibilityHint("查看电量曲线")
            Button { export(session) } label: { Image(systemName: "square.and.arrow.up") }
                .help("重新导出 CSV").accessibilityLabel("重新导出 CSV").disabled(handlingFiles)
            Button {
                alertRoute = .confirm(title: "删除已保存的测试？",
                    message: "将永久删除 \(session.startedAt.formatted()) 的 \(session.samples.count) 条样本。已导出的 CSV 不受影响。",
                    confirmTitle: "删除", destructive: true, kind: .deleteSession(session))
            } label: { Image(systemName: "trash").foregroundStyle(XPin.danger) }
            .help("删除记录").accessibilityLabel("删除记录")
        }.buttonStyle(.plain).font(.system(size: 12)).padding(.horizontal, 9).padding(.vertical, 6)
    }

    private func focus(_ id: String) {
        focusedDevice = id
        focusRequest &+= 1
    }

    private func deviceRow(_ device: BatteryDevice) -> some View {
        let offline = isOffline(device)

        return HStack(spacing: 7) {
            Button { focus(device.id) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(device.deviceName).font(.system(size: 13, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    if let target = links.active[device.id] { CaptureNotice(target.physicalID) }
                    HStack(spacing: 4) {
                        if engine.state == .running { Image(systemName: "waveform").foregroundStyle(XPin.brand) }
                        Text(sourceName(for: device.sourceID))
                        Image(systemName: "wifi")
                        Text(offline ? "离线" : "Wi-Fi · " + device.levelText)
                    }.font(.caption).foregroundStyle(offline ? XPin.warning : XPin.muted)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            if offline {
                Button("重连") {
                    Task {
                        do { try await links.reconnect(device.id, engine: engine) }
                        catch { notify(error.localizedDescription) }
                    }
                }.foregroundStyle(XPin.brand).disabled(links.busy || links.scanning)
            }
            if let target = links.active[device.id] {
                if links.disconnecting == target.rowID {
                    ProgressView().controlSize(.small).accessibilityLabel("正在断开")
                } else {
                    ChargeDisconnect(device: target) { disconnect(target) }
                        .disabled(links.busy || links.scanning)
                }
            }
        }.buttonStyle(.plain).padding(.horizontal, 11).padding(.vertical, 7).frame(minHeight: 58)
            .sidebarHighlight(selected: focusedDevice == device.id)
    }

    private func isOffline(_ device: BatteryDevice) -> Bool {
        device.lastUpdate == nil || device.batteryLevel < 0
    }

    private func prepare(_ device: TestDevice, confirmed: Bool = false) {
        let needsConfirmation = !device.isWireless || links.devices.contains { !$0.isWireless && $0.samePhone(as: device) }
        Task {
            do {
                showToast("正在核对设备和无线连接…", duration: 30, loading: true)
                let target = try await links.wireless(device, confirmed: confirmed)
                if needsConfirmation {
                    try await links.attach(target, engine: engine, probe: true)
                    finishToast()
                } else { attach(target) }
            } catch is WirelessPortClosed {
                finishToast()
                alertRoute = .confirm(title: "开启无线调试？",
                    message: "这会重启手机的调试服务，可能中断性能狗等工具。请先结束其他采集，或改用手动连接。",
                    confirmTitle: "开启并连接", destructive: false, kind: .openPort(device))
            } catch { finishToast(); notify(error.localizedDescription) }
        }
    }

    private func attach(_ target: TestDevice) {
        showToast("正在验证无线电量…", duration: 18, loading: true)
        Task {
            do {
                try await links.attach(target, engine: engine)
                showToast("已加入监控 · " + target.name)
            } catch { finishToast(); notify(error.localizedDescription) }
        }
    }

    private func disconnect(_ device: TestDevice) {
        Task {
            do { try await links.disconnect(device, engine: engine) }
            catch { notify(error.localizedDescription) }
        }
    }

    private func performConfirm(_ kind: ConfirmKind) {
        switch kind {
        case .openPort(let device):
            prepare(device, confirmed: true)
        case .deleteSession(let session):
            if completedSession?.id == session.id { completedSession = nil }
            SessionStore.shared.delete(session)
            sessions.removeAll { $0.id == session.id }
            showToast("已删除该次测试记录", icon: "trash", duration: 2)
        }
    }

#if DEBUG
    private func simulateSessionPairing(_ spec: String) async {
        await links.search(manual: true)
        for item in spec.split(separator: ";") {
            let parts = item.split(separator: "|").map(String.init)
            guard parts.count >= 2, let device = links.devices.first(where: {
                $0.isWireless && $0.sourceID == parts[0] && $0.key == parts[1]
            }) else { continue }
            do { try await links.attach(device, engine: engine) }
            catch { AutoTest.log(error.localizedDescription) }
        }
    }
#endif

    /// 恢复异常退出前的草稿：写入历史记录并载入样本供查看/导出
    private func restoreDraft(_ session: TestSession) {
        // 编码/写盘放到后台，避免大会话草稿阻塞主线程
        isSaving = true
        Task {
            defer { isSaving = false }
            switch await SessionStore.shared.saveAsync(session) {
            case .success:
                SessionStore.shared.clearDraft()
            case .failure(let error):
                notify("草稿保存失败，请先导出 CSV。\n\(error.localizedDescription)")
                return
            }
            sessions = await SessionStore.shared.loadHistory()
        }
        completedSession = session
        engine.restore(session)
        showToast("已恢复上次的测试数据（可在侧栏「测试记录」中重新导出）", icon: "checkmark.circle.fill", duration: 3)
    }

    private func showToast(_ text: String, icon: String = "info.circle.fill", duration: Double = 2.5, loading: Bool = false) {
        toastTask?.cancel()
        toastIcon = icon
        toastShowsSpinner = loading
        toastTask = Task { @MainActor in
            withAnimation { toastMessage = text }
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            if !Task.isCancelled {
                withAnimation { toastMessage = nil }
                toastShowsSpinner = false
            }
        }
    }

    /// 固定顺序：iOS → Android → 鸿蒙，再按设备名，避免实时数据面板位置跳动
    private var monitoredDevices: [BatteryDevice] {
        sortedDevices.filter { engine.selectedDeviceIDs.contains($0.id) }
    }

    private var sortedDevices: [BatteryDevice] {
        let order = ["libimobiledevice": 0, "adb": 1, "hdc": 2]
        return engine.devices.sorted {
            let a = order[$0.sourceID] ?? 99
            let b = order[$1.sourceID] ?? 99
            if a != b { return a < b }
            return $0.deviceName < $1.deviceName
        }
    }

    /// 电量分级色：低于 80% 蓝色，80%–99% 橙色，100% 绿色；无效读数使用次要色
    private func levelColor(_ level: Int) -> Color {
        guard level >= 0 else { return .secondary }
        if level >= 100 { return XPin.brand }
        if level >= 80 { return XPin.warning }
        return XPin.blue
    }

    private var dataPane: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("充电测试").font(.system(size: 23, weight: .semibold))
                        let color = engine.state == .running ? XPin.brand : XPin.muted
                        HStack(spacing: 5) {
                            Circle().fill(color).frame(width: 6, height: 6)
                            Text(engine.state.rawValue).font(.system(size: 11, weight: .medium))
                        }.foregroundStyle(color).padding(.horizontal, 9).frame(height: 22)
                            .background(color.opacity(0.10), in: Capsule())
                    }
                    Label("Wi-Fi · 监控 \(monitoredDevices.count) 台设备", systemImage: "wifi")
                        .font(.system(size: 12)).foregroundStyle(XPin.muted)
                }
                Spacer()
                Button(action: finishTest) {
                    Label(isSaving ? "保存中…" : "结束测试", systemImage: "stop.fill")
                }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .disabled(handlingFiles || (engine.state != .running && engine.state != .paused))
                Button {
                    if let session = completedSession { export(session) }
                } label: {
                    Label(isExporting ? "正在导出…" : "导出 CSV", systemImage: "square.and.arrow.up")
                }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(handlingFiles || engine.state != .finished || completedSession?.samples.isEmpty != false)
            }.buttonStyle(XPinButton())
            HStack(spacing: 14) {
                if engine.state == .running {
                    Button(action: engine.pause) { Label("暂停", systemImage: "pause.fill") }
                        .keyboardShortcut("p", modifiers: .command)
                } else if engine.state == .paused {
                    Button(action: beginTest) { Label("继续", systemImage: "play.fill") }
                        .keyboardShortcut(.return, modifiers: .command)
                } else {
                    Button(action: beginTest) { Label("开始测试", systemImage: "play.fill") }
                    .keyboardShortcut(.return, modifiers: .command).disabled(engine.selectedDeviceIDs.isEmpty || loadingDraft)
                }
                Label(formatDuration(engine.elapsedSeconds), systemImage: "timer")
                    .font(.system(size: 15, weight: .medium, design: .rounded)).monospacedDigit()
                Spacer()
                stat("样本数", String(engine.sampleCount))
                if engine.staleSampleCount > 0 {
                    stat("异常样本", String(engine.staleSampleCount), warn: true)
                }
            }.buttonStyle(XPinButton(fill: XPin.brand)).disabled(handlingFiles)
            ScrollViewReader { reader in
                ScrollView {
                LazyVStack(spacing: 12) {
                    if monitoredDevices.isEmpty {
                        Text("设备已移出，仍可结束测试并导出已采集的数据。")
                            .foregroundStyle(XPin.muted).padding()
                    }
                    ForEach(monitoredDevices) { device in
                        HStack(alignment: .top, spacing: 18) {
                            deviceInfoCell(device).frame(maxWidth: .infinity, alignment: .leading)
                            Divider()
                            deviceTableBlock(device).frame(width: 260)
                            Divider()
                            deviceStatusCell(device).frame(width: 112, alignment: .trailing)
                        }.frame(minHeight: 136, alignment: .top).xpinCard().id(device.id)
                    }
                }.padding(1)
                }
                .onChange(of: focusRequest) { _ in
                    if let focusedDevice { reader.scrollTo(focusedDevice, anchor: .top) }
                }
            }
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func stat(_ title: String, _ value: String, warn: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: 10)).foregroundStyle(XPin.muted)
            Text(value).font(.system(size: 15, weight: .medium, design: .monospaced))
                .foregroundStyle(warn ? XPin.warning : Color.primary)
        }
    }

    /// 数据1：设备信息
    private func deviceInfoCell(_ device: BatteryDevice) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle().fill(isOffline(device) ? XPin.warning : XPin.brand).frame(width: 8, height: 8)
                Text(device.deviceName).font(.system(size: 13, weight: .semibold))
                    .lineLimit(2).truncationMode(.middle)
            }
            Text(sourceName(for: device.sourceID))
                .font(.system(size: 10)).foregroundStyle(XPin.muted)
            if let model = device.deviceModel, !model.isEmpty, !device.deviceName.contains(model) {
                Text(model).font(.system(size: 10)).foregroundStyle(XPin.muted)
            }
        }.help("设备 ID：\(device.id)")
    }

    /// 数据2：竖向采样表格（使用引擎维护的最近样本缓存，避免每帧全量过滤）
    private func deviceTableBlock(_ device: BatteryDevice) -> some View {
        let rowLimit = 8
        let rowHeight: CGFloat = 16
        let rows = engine.recentSamples(for: device.id, limit: rowLimit)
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
                            Text(timeFormatter.string(from: sample.timestamp))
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
    private func deviceStatusCell(_ device: BatteryDevice) -> some View {
        let tint = levelColor(device.batteryLevel)
        return VStack(alignment: .trailing, spacing: 4) {
            Text(device.levelText)
                .font(.system(size: 24, weight: .semibold, design: .rounded))
                .foregroundStyle(tint)
            // 状态无法可靠判断时不显示，避免误导
            if isOffline(device) {
                Text("离线").font(.caption).foregroundStyle(XPin.warning)
            } else if device.chargingState != .unknown {
                Text(device.chargingState.rawValue)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(tint)
            }
            if let last = device.lastUpdate {
                Text(timeFormatter.string(from: last))
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(XPin.muted)
            }
        }
    }

    private func sourceName(for id: String) -> String {
        switch id {
        case "libimobiledevice": return "iOS"
        case "adb": return "Android"
        case "hdc": return "鸿蒙"
        default: return id
        }
    }

    // MARK: - 行为

    private func finishTest() {
        guard !handlingFiles, let session = engine.stop() else { return }
        completedSession = session
        isSaving = true
        Task { @MainActor in
            defer { isSaving = false }
            switch await SessionStore.shared.saveAsync(session) {
            case .success:
                SessionStore.shared.clearDraft()
                sessions = await SessionStore.shared.loadHistory()
                showToast("测试已结束，已保存到测试记录", icon: "checkmark.circle.fill")
            case .failure(let error):
                notify("本地保存失败：\(error.localizedDescription)\n请在开始新测试前导出 CSV。")
            }
        }
    }

    private func export(_ session: TestSession) {
        guard !handlingFiles else { return }
        isExporting = true
        Task { @MainActor in
            defer { isExporting = false }
            // 等待按钮事件结束后再打开保存面板。
            try? await Task.sleep(nanoseconds: 180_000_000)
            await exportDevices(session)
        }
    }

    @MainActor
    private func exportDevices(_ session: TestSession) async {
        let grouped = await Task.detached(priority: .userInitiated) {
            Dictionary(grouping: session.samples, by: \.deviceID)
        }.value
        let orderedIDs = session.deviceIDs.filter { grouped[$0] != nil }
            + grouped.keys.filter { !session.deviceIDs.contains($0) }.sorted()
        guard !orderedIDs.isEmpty else { notify("没有可导出的数据"); return }
        var exported: [String] = []
        var cancelled = 0
#if DEBUG
        AutoTest.log("exportDevices: devices=\(orderedIDs.count) samples=\(session.samples.count)")
#endif

        for (index, id) in orderedIDs.enumerated() {
            let payload: CSVExportPayload
            let prepared = await Task.detached(priority: .userInitiated) {
                CSVExporter.shared.devicePayload(session, deviceID: id, groupedSamples: grouped[id])
            }.value
            switch prepared {
            case .success(let p): payload = p
            case .failure(let error):
                if let e = error as? CSVExportError, e == .cancelled { cancelled += 1; continue }
#if DEBUG
                AutoTest.log("devicePayload failed: \(error.localizedDescription)")
#endif
                finishToast()
                notify("导出失败：\(error.localizedDescription)")
                return
            }
            let deviceName = grouped[id]?.first?.deviceName ?? id
            // 多设备连续导出：更新提示并在两次面板之间留出关闭动画时间
            showToast("正在导出 \(index + 1)/\(orderedIDs.count)：\(deviceName)", icon: "square.and.arrow.down", duration: 60)
            let delay: UInt64 = index == 0 ? 0 : 350_000_000
            let result = await CSVExporter.shared.exportInteractive(payload, delayNanoseconds: delay)
            switch result {
            case .success(let url):
#if DEBUG
                AutoTest.log("exported \(deviceName) -> \(url.path)")
#endif
                exported.append("\(deviceName) → \(url.lastPathComponent)")
            case .failure(let error):
                if let e = error as? CSVExportError, e == .cancelled {
#if DEBUG
                    AutoTest.log("export cancelled: \(deviceName)")
#endif
                    cancelled += 1
                }
                else {
#if DEBUG
                    AutoTest.log("export failed: \(deviceName) \(error.localizedDescription)")
#endif
                    finishToast()
                    notify("导出失败：\(error.localizedDescription)")
                    return
                }
            }
        }

        finishToast()
        if exported.isEmpty {
#if DEBUG
            AutoTest.log("exportDevices: nothing exported, cancelled=\(cancelled)")
#endif
            if cancelled > 0 { notify("已取消导出。") }
            return
        }
        var message = "已导出 \(exported.count) 个 CSV：\n" + exported.joined(separator: "\n")
        if cancelled > 0 { message += "\n另有 \(cancelled) 个已取消。" }
#if DEBUG
        AutoTest.log("exportDevices: done exported=\(exported.count) cancelled=\(cancelled)")
#endif
        notify(message)
    }

    private func finishToast() {
        toastTask?.cancel()
        toastTask = nil
        toastShowsSpinner = false
        withAnimation { toastMessage = nil }
    }

    private func beginTest() {
        Task {
            do {
                try await links.begin(engine)
                completedSession = nil
            } catch { notify(error.localizedDescription) }
        }
    }

    private func scanDevices() {
        Task { await links.search(manual: true) }
    }

    private func notify(_ text: String) { alertRoute = .message(text) }
    private func formatDuration(_ seconds: Double) -> String {
        let t = Int(seconds)
        return String(format: "%02d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
    }
}

// MARK: - 弹窗路由

/// 需要二次确认的操作
private enum ConfirmKind {
    case openPort(TestDevice)
    case deleteSession(TestSession)
}

private enum AlertRoute: Identifiable {
    case message(String)
    case confirm(title: String, message: String, confirmTitle: String, destructive: Bool, kind: ConfirmKind)
    case draft(TestSession)

    var id: String {
        switch self {
        case .message(let text):
            return "message-\(text)"
        case .confirm(let title, _, _, _, _):
            return "confirm-\(title)"
        case .draft(let session):
            return "draft-\(session.id.uuidString)"
        }
    }
}

