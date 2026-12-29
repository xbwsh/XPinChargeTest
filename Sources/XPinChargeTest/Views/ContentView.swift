import XPinCore
import SwiftUI
import AppKit

// Select the property wrapper on Command Line Tools without the SwiftUI State macro.
typealias ChargeState<Value> = SwiftUI.State<Value>

struct ContentView: View {
    @StateObject private var engine = SamplingEngine(sources: [
        LibimobiledeviceSource(), WirelessSource("adb"), WirelessSource("hdc")
    ])
    @ChargeState private var loadingRecord: UUID?
    @ChargeState private var previewID: UUID?
    @ChargeState private var pendingHeaderDeletion: UUID?
    private var selectedHistory: UUID? { previewID ?? viewedSession?.id }
    private var recordBusy: Bool { handlingFiles || loadingRecord != nil || previewID != nil }
    @ChargeState private var pendingDeletion: UUID?
    @ChargeState private var viewedSession: TestSession?
    // Keep export progress separate from immutable recordings. Absent entries predate tracking.
    @ChargeState private var csvProgress = UserDefaults.standard.dictionary(forKey: "sidebar.csvProgress") as? [String: [Int]] ?? [:]
    @ChargeState private var sessions: [HistoryEntry] = []
    @ChargeState private var alertRoute: AlertRoute?
    @AppStorage("appAppearance") private var appearance = XPinAppearance.system
    @StateObject private var links = PairingSession()
    @ChargeState private var toastMessage: String?
    @ChargeState private var toastIcon: String = "checkmark.circle.fill"
    @ChargeState private var toastShowsSpinner = false
    @ChargeState private var toastTask: Task<Void, Never>?
    @ChargeState private var exportMessage: String?
    @ChargeState private var isExporting = false
    @ChargeState private var loadingDraft = true
    @ChargeState private var isSaving = false
    @ChargeState private var completedSession: TestSession?
    @ChargeState private var unsavedDraftID: UUID?
    private var handlingFiles: Bool { isSaving || isExporting }
    @ChargeState private var focusedDevice: String?
    @ChargeState private var focusRequest = 0
    @ChargeState private var showHistory = false
    @StateObject private var analysis = AnalysisWorkspace(.charging)
    @ChargeState private var showAnalysis = false
    @ChargeState private var showWireless = false

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            if showAnalysis {
                AnalysisPane(analysis)
            } else if let session = viewedSession, let entry = sessions.first(where: { $0.id == session.id }) {
                historyPane(session, entry: entry).id(session.id)
            } else if monitoredDevices.isEmpty && completedSession == nil && engine.state != .running && engine.state != .paused {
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
            if let message = exportMessage ?? toastMessage {
                HStack(spacing: 8) {
                    if exportMessage != nil || toastShowsSpinner {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 14, height: 14)
                    } else {
                        Image(systemName: toastIcon)
                            .font(.system(size: 13))
                    }
                    Text(message)
                        .font(.system(size: 12, weight: .medium))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .xpinToast()
                .padding(.top, 18)
                .transition(.move(edge: .top).combined(with: .opacity))
                .allowsHitTesting(false)
            }
        }
        .motion(exportMessage ?? toastMessage, duration: 0.22)
        .task(id: previewID) { [id = previewID] in
            guard let id else { return }
            do {
                let session = try await SessionStore.shared.load(id)
                guard !Task.isCancelled, previewID == id else { return }
                viewedSession = session
            } catch {
                guard !Task.isCancelled, previewID == id else { return }
                notify("无法读取这份测试记录。\n\(error.localizedDescription)")
            }
            previewID = nil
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
        .task { await links.watchLocalLinks(engine) }
        .task { await links.guardUSB(engine) }
        .onChange(of: links.pauseReason) { reason in
            if let reason {
                if CaptureBackground.shared.hidden { CaptureBackground.shared.reopen() }
                notify(reason)
                links.pauseReason = nil
            }
        }
        .alert(item: $alertRoute) { route in
            alert(for: route)
        }
        .task {
            AppDelegate.cleanup = { [engine, links] in
                engine.pause()
                engine.thermal.stop(elapsed: engine.elapsedSeconds)
                engine.powerZ.retain([])
                SessionStore.shared.flushDraft()
                return links.beginShutdown(phone: engine.source(for: "libimobiledevice") as? LibimobiledeviceSource)
            }
#if DEBUG
            AutoTest.shared.startIfNeeded()
#endif
            AppDelegate.handlingFiles = { handlingFiles }
            let background = CaptureBackground.shared
            background.menu {
                ChargeMenu(engine: engine, links: links, devices: { monitoredDevices },
                           duration: formatDuration, resume: beginTest, finish: finishTest)
            }
            engine.onStateChange = { state in
                switch state {
                case .running: background.update(.running)
                case .paused: background.update(.paused)
                case .finished: background.update(.saving)
                case .idle: background.update(.idle)
                }
            }
            async let history = SessionStore.shared.loadHistory()
            await engine.refreshOnce()
            // 若上次测试未正常结束，提示恢复草稿数据
            let check = await Task.detached(priority: .utility) { try SessionStore.shared.inspectDraft() }.result
            sessions = await history
            loadingDraft = false
            let result: (draft: TestSession?, backup: URL?)
            do { result = try check.get() }
            catch {
                notify("无法整理草稿，原记录已保留。\n\(error.localizedDescription)")
                return
            }
            if let backup = result.backup { reportDraftCopy(backup) }
            if let draft = result.draft, draft.hasReadings || SessionStore.shared.thermal(draft.id) != nil {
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
        case .reset(let target):
            let next = engine.state == .paused ? "计时归零，保持暂停。" : "从 00:00:00 继续采集。"
            return Alert(
                title: Text("重置本次充电测试？"),
                message: Text("将清空本次测试的样本、热像和草稿，保留设备连接。\(next)\n重置不可撤销，已保存的历史记录和已导出的文件不受影响。"),
                primaryButton: .destructive(Text("重置")) {
                    guard !handlingFiles, !links.busy else { return }
                    do { try engine.resetRecording(target) }
                    catch { notify("无法清理草稿，未重置测试。\n\(error.localizedDescription)") }
                },
                secondaryButton: .cancel(Text("取消"))
            )
        case .openPort(let device):
            return Alert(
                title: Text("开启无线调试？"),
                message: Text("这会重启手机的调试服务，可能中断性能狗等工具。请先结束其他采集，或改用手动连接。"),
                primaryButton: .default(Text("开启并连接")) { prepare(device, confirmed: true) },
                secondaryButton: .cancel(Text("取消"))
            )
        case .draft(let session):
            let count = session.retainedSamples.count + session.retainedPower.count
            let duration = formatDuration(session.retainedDuration)
            let description = session.thermalNames.map { "，含 \($0.count) 个测温框的热像" } ?? ""
            return Alert(
                title: Text("发现未保存的测试数据"),
                message: Text("上次测试在退出前未正常结束（时长 \(duration)，共 \(count) 条样本\(description)）。\n是否恢复到历史记录？"),
                primaryButton: .default(Text("恢复")) { restoreDraft(session) },
                secondaryButton: .destructive(Text("丢弃")) {
                    do { try SessionStore.shared.abandonDraft(session.id) }
                    catch { notify("清理草稿失败。"+error.localizedDescription) }
                }
            )
        }
    }

    // MARK: - 左侧栏

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 44, height: 44)
                Text("XPin ChargeTest").font(.system(size: 23, weight: .bold, design: .rounded))
                    .lineLimit(1).minimumScaleFactor(0.86)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 15).padding(.top, 28).padding(.bottom, 14)
            deviceSections
            footer
        }
        .xpinSidebar()
    }

    private var deviceSections: some View {
        let devices = links.sidebarPending
        let visible = Array(links.active.values) + devices
        let joined = monitoredDevices
        let pending = devices.filter { $0.state != "device" }.count + joined.filter { isOffline($0) }.count
        let live = engine.state == .running ? joined : []
        let peers = ConnectionHistory.sidebarPeers(links.history, displayed: visible)
        let saved = sessions.map { entry in
            SidebarRecord(entry, id: entry.id, date: entry.startedAt,
                          devices: entry.filterNames, status: exportStatus(entry))
        }
        return DeviceSections(connected: joined.filter { !isOffline($0) }.count, checking: pending,
                              pending: devices.filter { $0.state == "device" }.count,
                              peers: peers, live: live.count, saved: saved, selection: selectedHistory,
                              message: links.status,
                              showHistory: $showHistory, onShowDevices: returnToTest,
                              showAnalysis: $showAnalysis,
                              analysis: AnalysisSidebar(analysis, records: sessions.map(\.analysisRecord))) {
            ForEach(joined) { device in
                deviceRow(device, among: visible).sidebarTransition()
            }
            discoveryRows(devices, among: visible)
        } peer: { peer in
            historyCard(peer, among: peers)
        } browser: {
            DeviceHistorySearch(peers: peers) { peer in historyCard(peer, among: peers) }
                .padding(16).frame(width: 360, height: 460)
        } monitoring: {
            ForEach(live) { device in
                Button {
                    focus(device.id)
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        DeviceCardTitle(cardName(device, among: visible))
                        HStack {
                            Image(systemName: "waveform")
                            if isOffline(device) && links.recoveringKey == device.id {
                                DeviceCheckIndicator()
                            } else {
                                Text(isOffline(device) ? "离线" : device.levelText)
                            }
                            Spacer()
                            Text(formatDuration(engine.powerZ.edits.duration(engine.elapsedSeconds, for: device.id))).monospacedDigit()
                        }.font(.caption).foregroundStyle(isOffline(device) ? XPin.warning : XPin.brand)
                    }.padding(.horizontal, 11).frame(minHeight: 58).contentShape(Rectangle())
                }.buttonStyle(.plain).sidebarHighlight(selected: focusedDevice == device.id).sidebarTransition()
            }
        } records: { entry in
            historyRow(entry)
        } tools: {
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
            .buttonStyle(XPinButton()).padding(.horizontal, 2)
        }
    }

    private func discoveryRows(_ devices: [TestDevice], among visible: [TestDevice]) -> some View {
        ForEach(devices, id: \.rowID) { device in
            PendingDeviceCard(device, among: visible, requiresWiFi: true,
                              otherStatus: links.localLinks.label(device),
                              disconnecting: links.disconnecting == device.rowID, connect: {
                if let peer = links.localLinks.candidate(device, in: links.sharedCandidates) {
                    Task {
                        do { prepare(try await links.reconnect(peer)) }
                        catch { notify(error.localizedDescription) }
                    }
                } else { prepare(device) }
            }) {
                if device.owned { ChargeDisconnect(device: device) { disconnect(device) } }
                if let id = ConnectionHistory.sidebarIdentity(device),
                   let peer = links.history.first(where: { $0.id == id }) ?? WirelessPeer.verified(device) {
                    ForgetDeviceButton(peer, title: device.cardName(among: visible), blocked: links.busy || links.scanning) {
                        links.refreshHistory(forgetting: [peer.id])
                    }
                }
            }
            .disabled(links.busy || links.scanning).sidebarTransition()
        }
    }

    private func historyCard(_ peer: WirelessPeer, among peers: [WirelessPeer]) -> some View {
        HistoryCard(peer, among: peers, status: links.availabilityFor(peer), usbStatus: links.localLinks.usbLabel(peer),
            blocked: links.scanning || links.busy,
            perform: { action in
                showHistory = false
                Task {
                    if !action.requestsConnection {
                        await links.recheck(peer, engine: engine)
                        if links.offlinePeers.contains(peer), links.availabilityFor(peer) != .reachable {
                            notify(peer.connectionGuide)
                        }
                        return
                    }
                    guard links.offlinePeers.contains(peer), links.availabilityFor(peer).action == action else { return }
                    do { prepare(try await links.reconnect(peer)) }
                    catch { notify(error.localizedDescription) }
                }
            }, forget: { links.refreshHistory(forgetting: [peer.id]) })
    }

    private var footer: some View {
        let empty = links.searched && !links.scanning && links.active.isEmpty &&
            !links.sidebarPending.contains { $0.state == "device" }
        return UpdateControls(engine: engine, handlingFiles: handlingFiles, noDevices: empty, diagnostics: links.diagnostics)
            .xpinSidebarTools()
    }

    private func exportStatus(_ entry: HistoryEntry) -> SidebarExport {
        guard entry.canExport else { return .pending }
        guard let progress = csvProgress[entry.id.uuidString] else { return .unknown }
        if progress.isEmpty { return .pending }
        return progress == [-1] ? .exported : .partial
    }

    private func saveProgress(_ id: UUID, _ value: [Int]?) {
        csvProgress[id.uuidString] = value
        UserDefaults.standard.set(csvProgress, forKey: "sidebar.csvProgress")
    }

    private func returnToTest() {
        previewID = nil
        viewedSession = nil
        pendingHeaderDeletion = nil
    }

    private func exportRecord(_ entry: HistoryEntry) {
        guard !recordBusy else { return }
        if let session = viewedSession, session.id == entry.id {
            export(session)
            return
        }
        loadingRecord = entry.id
        Task { @MainActor in
            defer { loadingRecord = nil }
            do {
                let session = try await SessionStore.shared.load(entry.id)
                export(session)
            } catch {
                notify("无法读取这份测试记录。\n\(error.localizedDescription)")
            }
        }
    }

    private func historyPane(_ session: TestSession, entry: HistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("充电测试").font(.system(size: 23, weight: .semibold))
                        Text("历史记录").font(.system(size: 11, weight: .medium))
                            .foregroundStyle(XPin.muted).padding(.horizontal, 9).frame(height: 22)
                            .background(XPin.muted.opacity(0.10), in: Capsule())
                    }
                    Label(session.startedAt.formatted(date: .numeric, time: .standard), systemImage: "clock")
                        .font(.system(size: 12)).foregroundStyle(XPin.muted).monospacedDigit()
                }
                Spacer()
                if let file = SessionStore.shared.thermal(session.id) {
                    ThermalHistoryButton(file)
                }
                Button(action: returnToTest) {
                    Label(engine.state == .running || engine.state == .paused ? "返回监控" : "返回测试",
                          systemImage: "arrow.left")
                }
                Button { pendingHeaderDeletion = entry.id } label: {
                    Label("删除记录", systemImage: "trash")
                }
                .disabled(recordBusy)
                .recordDeletionPopover(
                    pending: $pendingHeaderDeletion, id: entry.id, edge: .bottom,
                    title: entry.deviceNames, detail: "\(entry.sampleCount) 条采样 · \(formatDuration(entry.durationSeconds))",
                    date: entry.startedAt, status: exportStatus(entry),
                    consequence: "将永久删除这份记录的全部采样及关联热像。", enabled: !recordBusy, delete: deleteSession
                )
                Button { export(session) } label: {
                    Label("导出 CSV", systemImage: "square.and.arrow.up")
                }
                .keyboardShortcut("e", modifiers: .command)
                .buttonStyle(XPinButton(fill: XPin.brand))
                .disabled(recordBusy || !session.canExport)
            }.buttonStyle(XPinButton())
            BatteryCurveView(session: session, edit: recordBusy ? nil : { id, edit in
                editSaved(session, device: id, change: edit)
            })
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func historyRow(_ entry: HistoryEntry) -> some View {
        return SidebarRecordRow(title: entry.deviceNames, subtitle: entry.subtitle,
                                duration: formatDuration(entry.durationSeconds), date: entry.startedAt,
                                status: exportStatus(entry), selected: selectedHistory == entry.id,
                                loading: previewID == entry.id || loadingRecord == entry.id, select: {
            previewID = viewedSession?.id == entry.id ? nil : entry.id
        }) {
            RecordActions(format: "CSV", context: entry.deviceNames + " · " + entry.startedAt.formatted(),
                          canExport: entry.canExport, export: { exportRecord(entry) }) {
                pendingDeletion = entry.id
            }
            .disabled(recordBusy)
        }
        .recordDeletionPopover(
            pending: $pendingDeletion, id: entry.id,
            title: entry.deviceNames, detail: "\(entry.sampleCount) 条采样 · \(formatDuration(entry.durationSeconds))",
            date: entry.startedAt, status: exportStatus(entry),
            consequence: "将永久删除这份记录的全部采样及关联热像。", enabled: !recordBusy,
            delete: deleteSession
        )
    }

    private func focus(_ id: String) {
        focusedDevice = id
        focusRequest &+= 1
    }

    private func cardName(_ device: BatteryDevice, among visible: [TestDevice]) -> String {
        links.active[device.id]?.cardName(among: visible, displayName: device.deviceName) ?? device.deviceName
    }

    private func deviceRow(_ device: BatteryDevice, among visible: [TestDevice]) -> some View {
        let offline = isOffline(device)
        let checking = (offline && links.recoveringKey == device.id) || links.active[device.id].map(links.checkingLinks.contains) == true

        return HStack(spacing: 7) {
            Button { focus(device.id) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    DeviceCardTitle(cardName(device, among: visible), selected: focusedDevice == device.id)
                    if let target = links.active[device.id] { LocalConnectionNotice(links.localLinks.label(target), target.physicalID) }
                    HStack(spacing: 4) {
                        if engine.state == .running { Image(systemName: "waveform").foregroundStyle(XPin.brand) }
                        if let target = links.active[device.id] { if !offline { DeviceLinkLabel(target) } }
                        else { Text(sourceName(for: device.sourceID)) }
                        if checking {
                            DeviceCheckIndicator()
                        } else {
                            Text(offline ? "离线" : "· " + device.levelText)
                        }
                    }.font(.system(size: 11)).foregroundStyle(offline && !checking ? XPin.warning : XPin.muted).frame(height: 24)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            if offline && !checking && links.canRetry(device.id) {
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
        device.lastUpdate == nil || device.batteryLevel < 0 || links.active[device.id].map(links.missingLinks.contains) == true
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
                alertRoute = .openPort(device)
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

    private func deleteSession(_ id: UUID) {
        guard !recordBusy, sessions.contains(where: { $0.id == id }) else { return }
        do { try SessionStore.shared.delete(id) }
        catch {
            notify("删除失败，记录已保留。\n\(error.localizedDescription)")
            return
        }
        engine.forgetFinishedSession(id)
        if completedSession?.id == id { completedSession = nil }
        sessions.removeAll { $0.id == id }
        saveProgress(id, nil)
        if viewedSession?.id == id { returnToTest() }
        showToast("已删除该次测试记录", icon: "trash", duration: 2)
    }

#if DEBUG
    private func simulateSessionPairing(_ spec: String) async {
        await links.search()
        for item in spec.split(separator: ";") {
            let parts = item.split(separator: "|").map(String.init)
            guard parts.count >= 2, let device = links.devices.first(where: {
                $0.isWireless && $0.sourceID == parts[0] && $0.key == parts[1]
            }) else { continue }
            do { try await links.attach(links.wireless(device), engine: engine) }
            catch { AutoTest.log(error.localizedDescription) }
        }
    }
#endif

    private func reportDraftCopy(_ url: URL) {
        notify("这次测试已保存。内容不同的草稿已另存为副本，原记录未改动。\n\(url.path)")
    }

    /// 恢复异常退出前的草稿：写入历史记录并载入样本供查看/导出
    private func restoreDraft(_ session: TestSession) {
        // 编码/写盘放到后台，避免大会话草稿阻塞主线程
        isSaving = true
        Task {
            defer {
                isSaving = false
                CaptureBackground.shared.update(.idle)
            }
            do {
                let result = try await SessionStore.shared.restoreDraft(session)
                SessionStore.shared.clearDraft()
                sessions = await SessionStore.shared.loadHistory()
                switch result {
                case .alreadySaved(let backup):
                    if let backup { reportDraftCopy(backup) }
                    else { showToast("这次测试已保存，可在测试记录中查看") }
                    return
                case .restored:
                    saveProgress(session.id, [])
                    showToast("已恢复上次的测试数据（可在侧栏「测试记录」中重新导出）", icon: "checkmark.circle.fill", duration: 3)
                }
            } catch {
                // Allow CSV rescue, but never edit an unreadable history
                // file or mark it as exported through the in-memory draft.
                unsavedDraftID = session.id
                notify("草稿和原文件已保留，请先导出 CSV。\n\(error.localizedDescription)")
            }
            completedSession = session
            engine.restore(session)
        }
    }

    private func showToast(_ text: String, icon: String = "info.circle.fill", duration: Double = 2.5, loading: Bool = false) {
        toastTask?.cancel()
        toastIcon = icon
        toastShowsSpinner = loading
        withAnimation { toastMessage = text }
        toastTask = Task { @MainActor in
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
                Button {
                    if let target = engine.resetTarget { alertRoute = .reset(target) }
                } label: {
                    Label("重置", systemImage: "arrow.counterclockwise")
                }
                .disabled(handlingFiles || links.busy || engine.resetTarget == nil)
                Button(action: finishTest) {
                    Label(isSaving ? "保存中…" : "结束测试", systemImage: "stop.fill")
                }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .disabled(handlingFiles || (engine.state != .running && engine.state != .paused))
                Button {
                    if let session = completedSession { export(session) }
                } label: {
                    if isExporting {
                        ProgressView().controlSize(.small)
                        Text("导出中")
                    } else {
                        Label("导出 CSV", systemImage: "square.and.arrow.up")
                    }
                }
                .keyboardShortcut("e", modifiers: .command)
                .buttonStyle(XPinButton(fill: XPin.brand))
                .disabled(handlingFiles || engine.state != .finished || completedSession?.canExport != true)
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
                ThermalControl(engine.thermal, testing: engine.state == .running || engine.state == .paused)
                Spacer()
                stat("电量样本", String(engine.sampleCount))
                if engine.staleSampleCount > 0 {
                    stat("异常样本", String(engine.staleSampleCount), warn: true)
                }
            }.buttonStyle(XPinButton(fill: XPin.brand)).disabled(handlingFiles)
            ThermalReadouts(engine.thermal)
            GeometryReader { space in
                let displayed = monitoredDevices
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            if displayed.isEmpty {
                                Text("设备已移出，仍可结束测试并导出已采集的数据。")
                                    .foregroundStyle(XPin.muted).padding()
                            }
                            ForEach(displayed) { device in
                                ChargeDeviceCard(device: device, sourceName: sourceName(for: device.sourceID),
                                                 offline: isOffline(device), recent: engine.recentSamples(for: device.id),
                                                 monitor: engine.powerZ, state: engine.state, elapsed: engine.elapsedSeconds,
                                                 choose: { try engine.bindPowerZ($0, to: device.id) },
                                                 singleSize: displayed.count == 1 ? space.size : nil,
                                                 battery: engine.batteryCurve(for: device.id),
                                                 edit: cardEditAction(for: device.id))
                                    .id(device.id)
                            }
                        }.padding(1)
                    }
                    .onChange(of: focusRequest) { _ in
                        if let focusedDevice { reader.scrollTo(focusedDevice, anchor: .top) }
                    }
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

    private func sourceName(for id: String) -> String {
        switch id {
        case "libimobiledevice": return "iOS"
        case "adb": return "Android"
        case "hdc": return "鸿蒙"
        default: return id
        }
    }

    // MARK: - 行为

    private func cardEditAction(for id: String) -> ((ChargeEdit) -> Void)? {
        guard !recordBusy else { return nil }
        if engine.state == .finished, let unsavedDraftID, completedSession?.id == unsavedDraftID { return nil }
        let generation = engine.powerZ.generation
        let previous = engine.powerZ.edits.byDevice[id]
        return { change in
            guard !recordBusy, engine.powerZ.generation == generation,
                  engine.powerZ.edits.byDevice[id] == previous else { return }
            if engine.state == .finished, let session = completedSession {
                editSaved(session, device: id, change: change)
            } else if engine.state == .running || engine.state == .paused {
                engine.edit(change, for: id)
                editFeedback(change)
            }
        }
    }

    private func editFeedback(_ change: ChargeEdit) {
        switch change {
        case .remove: showToast("已剪掉选区内的电量与功率，可撤销删除", icon: "scissors", duration: 2)
        case .undo: showToast("已恢复这段电量与功率", icon: "arrow.uturn.backward", duration: 2)
        }
    }

    private func editSaved(_ session: TestSession, device id: String, change: ChargeEdit) {
        guard !recordBusy, session.id != unsavedDraftID,
              let current = [viewedSession, completedSession].compactMap({ $0 }).first(where: { $0.id == session.id }),
              current.edits == session.edits, let updated = current.applying(change, to: id) else { return }
        // Replace the file atomically before changing either visible copy.
        // A failed save leaves the chart, undo stack and export status intact.
        isSaving = true
        Task { @MainActor in
            defer { isSaving = false }
            switch await SessionStore.shared.saveAsync(updated) {
            case .success:
                if viewedSession?.id == session.id { viewedSession = updated }
                if completedSession?.id == session.id {
                    completedSession = updated
                    engine.didSaveEdits(updated, for: id)
                }
                saveProgress(session.id, [])
                sessions = await SessionStore.shared.loadHistory()
                editFeedback(change)
            case .failure(let error):
                notify("剪辑保存失败，原记录已保留。\n\(error.localizedDescription)")
            }
        }
    }

    private func finishTest() {
        guard !handlingFiles, let session = engine.stop() else { return }
        completedSession = session
        isSaving = true
        Task { @MainActor in
            defer {
                isSaving = false
                CaptureBackground.shared.update(.idle)
            }
            switch await SessionStore.shared.saveAsync(session) {
            case .success:
                saveProgress(session.id, [])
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
            var exported: [String] = []
            do {
                // 等待按钮事件结束后再打开保存面板。
                try await Task.sleep(nanoseconds: 180_000_000)
                let skipped = try await CSVExporter.shared.exportDevices(session) { message in
                    exportMessage = message
                } saved: { index, total, name, url in
                    if session.id != unsavedDraftID, csvProgress[session.id.uuidString] != [-1] {
                        // Files are saved in order. Old partial progress may
                        // include devices that are no longer exportable.
                        saveProgress(session.id, index + 1 == total ? [-1] : Array(0...index))
                    }
                    exported.append("\(name) → \(url.lastPathComponent)")
                }
                let note = skipped.isEmpty ? "" : "\n无有效读数，已跳过 " + skipped.joined(separator: "、")
                notify("已导出 \(exported.count) 个 CSV：\n" + exported.joined(separator: "\n") + note)
            } catch CSVExportError.cancelled {
                if !exported.isEmpty {
                    showToast("已保存 \(exported.count) 个 CSV，其余导出已取消")
                }
            } catch is CancellationError {
                return
            } catch {
                notify("导出失败：\(error.localizedDescription)")
            }
        }
    }

    private func finishToast() {
        toastTask?.cancel()
        toastTask = nil
        toastShowsSpinner = false
        withAnimation { toastMessage = nil }
    }

    private func beginTest() {
        guard !handlingFiles else { return }
        Task {
            do {
                try await links.begin(engine)
                completedSession = nil
                unsavedDraftID = nil
            } catch {
                if CaptureBackground.shared.hidden { CaptureBackground.shared.reopen() }
                notify(error.localizedDescription)
            }
        }
    }

    private func scanDevices() {
        Task { await links.search() }
    }

    private func notify(_ text: String) { alertRoute = .message(text) }
    private func formatDuration(_ seconds: Double) -> String {
        let t = Int(seconds)
        return String(format: "%02d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
    }
}

// MARK: - 弹窗路由

private enum AlertRoute: Identifiable {
    case message(String)
    case openPort(TestDevice)
    case draft(TestSession)
    case reset(UUID)

    var id: String {
        switch self {
        case .message(let text):
            return "message-\(text)"
        case .openPort(let device):
            return "openPort-\(device.rowID)"
        case .reset(let target):
            return "reset-\(target.uuidString)"
        case .draft(let session):
            return "draft-\(session.id.uuidString)"
        }
    }
}


private struct ChargeMenu: View {
    @ObservedObject var engine: SamplingEngine
    @ObservedObject var links: PairingSession
    let devices: () -> [BatteryDevice]
    let duration: (Double) -> String
    let resume: () -> Void
    let finish: () -> Void

    var body: some View {
        let rows = devices()
        VStack(spacing: 12) {
            Label(duration(engine.elapsedSeconds), systemImage: "timer")
                .monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
            ScrollView {
                VStack(spacing: 12) {
                    ForEach(rows) { device in
                        let offline = device.lastUpdate == nil || device.batteryLevel < 0
                        CaptureMenuRow(device.deviceName, detail: offline ? "离线" :
                            "\(device.levelText) · \(device.chargingState.rawValue)")
                    }
                }
            }.frame(height: CGFloat(min(5, rows.count)) * 60)
            HStack {
                if engine.state == .paused {
                    Button("继续测试") { if engine.state == .paused { resume() } }
                } else {
                    Button("暂停测试", action: engine.pause)
                }
                Spacer()
                Button("结束测试", action: finish)
            }
            .disabled(links.busy || AppDelegate.handlingFiles?() == true)
        }
    }
}
