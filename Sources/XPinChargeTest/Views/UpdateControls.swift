// Adapted from XPinPerfTest. See LICENSE-XPinPerfTest.txt.
import SwiftUI
import XPinCore
import AppKit
import UniformTypeIdentifiers

struct UpdateControls: View {
    @ObservedObject var engine: SamplingEngine
    let handlingFiles: Bool
    @Binding var appearance: XPinAppearance
    private var busy: Bool { handlingFiles || engine.state == .running || engine.state == .paused }

    @State private var checkingUpdate = false
    @State private var preparingUpdate = false
    @State private var preparingStage = ""
    @State private var updateProgress: Double?
    @State private var availableRelease: UpdateRelease?
    @State private var pendingPrepared: PreparedUpdate?
    @State private var updateNotice: UpdateNotice?
    @State private var updateCheckResult: UpdateCheckResult?
    @State private var showUpdatePopover = false

    var body: some View {
        HStack(spacing: 8) {
            VersionInfoButton(checking: checkingUpdate || preparingUpdate) {
                Task { await checkForUpdates(manual: true) }
            }
            Menu {
                Picker("外观", selection: $appearance) {
                    ForEach(XPinAppearance.allCases, id: \.self) { mode in
                        Label(mode.label, systemImage: mode.icon).tag(mode)
                    }
                }.pickerStyle(.inline)
            } label: {
                Image(systemName: appearance.icon).foregroundStyle(XPin.brand).frame(width: 20, height: 24)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .foregroundStyle(XPin.brand).tint(XPin.brand)
            .help("外观 · " + appearance.label).accessibilityLabel("外观")
            .accessibilityValue(appearance.label)
            Spacer(minLength: 2)
            Button {
                Task { await handleUpdateButton() }
            } label: {
                if preparingUpdate {
                    HStack(spacing: 5) {
                        if let progress = updateProgress {
                            ProgressView(value: progress)
                                .progressViewStyle(.linear)
                                .frame(minWidth: 24, maxWidth: 54)
                            Text("\(Int((progress * 100).rounded()))%")
                                .font(.system(.caption, design: .monospaced))
                        } else {
                            ProgressView().controlSize(.small)
                            Text("更新中").help(preparingStage)
                        }
                    }
                } else if checkingUpdate {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.small)
                        Text("检查中")
                    }
                } else if let prepared = pendingPrepared {
                    UpdateVersionLabel(action: "安装", version: prepared.release.version)
                } else if let release = availableRelease {
                    UpdateVersionLabel(action: "更新", version: release.version)
                } else {
                    Label("检查更新", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            .buttonStyle(.plain).foregroundStyle(XPin.brand).lineLimit(1)
            .font(.caption)
            .disabled(checkingUpdate || preparingUpdate)
            .help("检查 Gitee 和 GitHub 上的最新版本")
            .popover(isPresented: $showUpdatePopover, arrowEdge: .top) {
                updateResultPopover
            }
            Button {
                chooseLocalUpdate()
            } label: {
                Image(systemName: "folder").frame(width: 22, height: 24).contentShape(Rectangle())
                    .accessibilityLabel("从文件更新…")
            }
            .buttonStyle(.plain).foregroundStyle(XPin.brand).lineLimit(1)
            .font(.caption)
            .disabled(checkingUpdate || preparingUpdate)
            .help("选择已下载的更新 zip（同目录需有同名 .sig 签名文件）")
        }
        .task {
#if DEBUG
            guard !AutoTest.isEnabled else { return }
#endif
            await Task.detached(priority: .utility) { UpdateInstaller.pruneDownloads() }.value
            let log = UpdateTransaction.failureLog
            if let error = try? String(contentsOf: log, encoding: .utf8) {
                updateNotice = UpdateNotice(title: "上次更新未完成", message: error)
                try? FileManager.default.removeItem(at: log)
            }
            await checkForUpdates(manual: false)
        }
        .alert(item: $updateNotice) { notice in
            switch notice.action {
            case .install(let prepared):
                return Alert(
                    title: Text(notice.title),
                    message: Text(notice.message),
                    primaryButton: .default(Text("立即重启安装")) {
                        installPrepared(prepared)
                    },
                    secondaryButton: .cancel(Text("稍后"))
                )
            case .download(let release):
                return Alert(
                    title: Text(notice.title),
                    message: Text(notice.message),
                    primaryButton: .default(Text("下载并更新")) {
                        Task { await startUpdate(release) }
                    },
                    secondaryButton: .cancel(Text("稍后"))
                )
            case .open(let url):
                return Alert(
                    title: Text(notice.title),
                    message: Text(notice.message),
                    primaryButton: .default(Text("前往下载")) {
                        NSWorkspace.shared.open(url)
                    },
                    secondaryButton: .cancel(Text("稍后"))
                )
            case .none:
                return Alert(
                    title: Text(notice.title),
                    message: Text(notice.message),
                    dismissButton: .default(Text("好"))
                )
            }
        }
    }

    private var appVersion: String { UpdateService.appVersion() }

    private func checkForUpdates(manual: Bool) async {
        guard !checkingUpdate, !preparingUpdate else { return }
        checkingUpdate = true
        defer { checkingUpdate = false }
        let result = await UpdateService.checkForUpdates()
        updateCheckResult = result
        if let release = result.release {
            availableRelease = release
            if let prepared = pendingPrepared, prepared.release.version != release.version {
                pendingPrepared = nil
            }
        } else {
            availableRelease = nil
            pendingPrepared = nil
        }
        if manual { showUpdatePopover = true }
    }

    private var updateResultPopover: some View {
        let result = updateCheckResult
        let release = result?.release
        let bothFailed = result?.gitee.version == nil && result?.github.version == nil
        let title: String
        if let release {
            title = "发现新版本 v\(release.version)"
        } else if bothFailed {
            title = "检查更新失败"
        } else {
            title = "已是最新版本"
        }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: release != nil
                      ? "arrow.down.circle.fill"
                      : (bothFailed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"))
                    .foregroundStyle(release != nil ? XPin.brand : (bothFailed ? XPin.warning : Color.secondary))
                Text(title).font(.headline)
                Spacer()
                Text("当前 v\(appVersion)").font(.caption).foregroundStyle(.secondary)
            }
            VStack(spacing: 6) {
                updateChannelRow(name: "Gitee", result: result?.gitee)
                updateChannelRow(name: "GitHub", result: result?.github)
            }
            if let release {
                Divider()
                if !release.notes.isEmpty {
                    Text("更新内容").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ScrollView {
                        Text(release.notes)
                            .font(.caption)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 110)
                }
                HStack(spacing: 8) {
                    Text(release.supportsInAppUpdate
                        ? "下载源：\(release.archiveURL?.host?.lowercased().contains("gitee") == true ? "Gitee" : "GitHub")"
                        : "暂无适配本机的完整更新包")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("稍后") { showUpdatePopover = false }
                    if release.supportsInAppUpdate {
                        Button("下载并更新") {
                            showUpdatePopover = false
                            Task { await startUpdate(release) }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(XPin.brand)
                    } else {
                        Button("前往下载") {
                            showUpdatePopover = false
                            NSWorkspace.shared.open(release.pageURL)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(XPin.brand)
                    }
                }
            } else {
                HStack {
                    if !bothFailed {
                        Text("当前版本无需更新").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("重新检查") { Task { await checkForUpdates(manual: true) } }
                        .buttonStyle(.borderless)
                    Button("关闭") { showUpdatePopover = false }
                }
            }
        }
        .padding(16)
        .frame(width: 390)
    }

    private func updateChannelRow(name: String, result: UpdateChannelResult?) -> some View {
        let version = result?.version
        let icon: String
        let color: Color
        let state: String
        if let version {
            if UpdateService.isNewer(version, than: appVersion) {
                icon = "arrow.down.circle.fill"
                color = XPin.brand
                state = "有新版本"
            } else if UpdateService.isNewer(appVersion, than: version) {
                icon = "checkmark.circle.fill"
                color = .secondary
                state = "低于当前"
            } else {
                icon = "checkmark.circle.fill"
                color = .secondary
                state = "已是最新"
            }
        } else {
            icon = "exclamationmark.triangle.fill"
            color = XPin.warning
            state = result?.error ?? "检测失败"
        }
        return HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(color).font(.caption)
            Text(name).font(.callout.weight(.medium)).frame(width: 56, alignment: .leading)
            if let version {
                Text("v\(version)")
                    .font(.system(.callout, design: .monospaced).weight(.medium))
            }
            Text(state).font(.caption).foregroundStyle(color)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private func handleUpdateButton() async {
        if let prepared = pendingPrepared {
            presentInstallNotice(for: prepared)
            return
        }
        await checkForUpdates(manual: true)
    }

    private func presentInstallNotice(for prepared: PreparedUpdate) {
        updateNotice = UpdateNotice(
            title: "安装 v\(prepared.release.version)",
            message: "新版本已下载并校验完成。已保存的测试记录会保留，重启后需要重新配对设备。",
            action: .install(prepared)
        )
    }

    private func startUpdate(_ release: UpdateRelease) async {
        guard !preparingUpdate else { return }
        if busy {
            updateNotice = UpdateNotice(title: "当前无法更新",
                                        message: "请先结束充电测试并等待导出完成。",
                                        action: .none)
            return
        }
        if let reason = UpdateInstaller.installBlockReason() {
            updateNotice = UpdateNotice(title: "无法自动安装更新", message: reason,
                                        action: .open(release.pageURL))
            return
        }
        preparingUpdate = true
        preparingStage = "准备更新…"
        updateProgress = nil
        defer {
            preparingUpdate = false
            preparingStage = ""
            updateProgress = nil
        }
        do {
            let prepared = try await UpdateInstaller.prepare(release) { fraction, stage in
                updateProgress = fraction
                preparingStage = stage
            }
            pendingPrepared = prepared
            presentInstallNotice(for: prepared)
        } catch {
            let action: UpdateNoticeAction = release.supportsInAppUpdate ? .download(release) : .open(release.pageURL)
            let message = (error as? UpdateInstallError)?.localizedDescription ?? UpdateService.friendlyMessage(error)
            updateNotice = UpdateNotice(title: "更新失败",
                                        message: message,
                                        action: action)
        }
    }

    private func installPrepared(_ prepared: PreparedUpdate) {
        if busy {
            updateNotice = UpdateNotice(title: "当前无法更新",
                                        message: "请先结束充电测试并等待导出完成。",
                                        action: .none)
            return
        }
        do {
            try UpdateInstaller.install(prepared)
            NSApp.terminate(nil)
        } catch {
            updateNotice = UpdateNotice(title: "无法安装更新", message: error.localizedDescription)
        }
    }

    private func chooseLocalUpdate() {
        let panel = NSOpenPanel()
        panel.title = "选择 XPinChargeTest 更新包"
        panel.message = "请选择已下载的 XPinChargeTest-版本-架构.zip，并确保同目录下存在同名 .sig 签名文件"
        panel.prompt = "选择"
        panel.allowedContentTypes = [.zip]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await startLocalUpdate(url) }
    }

    private func startLocalUpdate(_ zipURL: URL) async {
        guard !preparingUpdate else { return }
        if busy {
            updateNotice = UpdateNotice(title: "当前无法更新",
                                        message: "请先结束充电测试并等待导出完成。",
                                        action: .none)
            return
        }
        if let reason = UpdateInstaller.installBlockReason() {
            updateNotice = UpdateNotice(title: "无法自动安装更新", message: reason, action: .none)
            return
        }
        let signatureURL = zipURL.appendingPathExtension("sig")
        guard FileManager.default.fileExists(atPath: signatureURL.path) else {
            updateNotice = UpdateNotice(
                title: "缺少签名文件",
                message: "请把 Release 中的 \(zipURL.lastPathComponent).sig 与 zip 放在同一目录后再选择。",
                action: .none
            )
            return
        }
        preparingUpdate = true
        preparingStage = "正在校验本地更新包…"
        updateProgress = nil
        defer {
            preparingUpdate = false
            preparingStage = ""
            updateProgress = nil
        }
        do {
            let prepared = try await UpdateInstaller.prepareLocal(zipURL: zipURL,
                                                                   signatureURL: signatureURL) { _, stage in
                preparingStage = stage
            }
            pendingPrepared = prepared
            presentInstallNotice(for: prepared)
        } catch {
            let message = (error as? UpdateInstallError)?.localizedDescription ?? UpdateService.friendlyMessage(error)
            updateNotice = UpdateNotice(title: "更新失败",
                                        message: message,
                                        action: .none)
        }
    }
}

private enum UpdateNoticeAction {
    case none
    case open(URL)
    case download(UpdateRelease)
    case install(PreparedUpdate)
}

private struct UpdateNotice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    var action: UpdateNoticeAction = .none
}
