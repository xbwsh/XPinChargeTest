import Foundation
import XPinCore

/// 加载历史时汇总一次，避免每秒刷新界面时反复遍历长测样本。
struct HistoryEntry: Identifiable, Codable, Sendable {
    let id: UUID
    let startedAt: Date
    let durationSeconds: Double
    let sampleCount: Int
    let canExport: Bool
    let deviceNames: String
    let filterNames: [String]
    var thermalNames: [String]?

    var subtitle: String {
        let total = "\(sampleCount) 条采样"
        guard let thermalNames, !thermalNames.isEmpty else { return total }
        return total + " · 热像 \(thermalNames.count) 框"
    }

    init(_ session: TestSession) {
        id = session.id
        startedAt = session.startedAt
        thermalNames = session.thermalNames
        durationSeconds = thermalNames == nil ? session.retainedDuration : session.durationSeconds
        sampleCount = session.retainedSamples.count + session.retainedPower.count
        canExport = session.canExport
        var names: [String: String] = [:]
        // 结束前已断开的设备也应显示，因此从样本读取名称。
        for sample in session.samples where names[sample.deviceID] == nil {
            let name = sample.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty && name != sample.deviceID { names[sample.deviceID] = name }
        }
        let sorted = names.values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        filterNames = sorted.isEmpty ? [thermalNames == nil ? "未知设备" : "仅热像"] : sorted
        deviceNames = filterNames.joined(separator: "、")
    }
}

/// 会话本地持久化：停止测试后自动保存，可在历史列表中重新导出。
/// 运行中还会周期性写入草稿（draft.jsonl），异常退出后下次启动可恢复。
final class SessionStore {
    static let shared = SessionStore()

    let directory: URL
    func thermal(_ id: UUID) -> ThermalRecord? { ThermalRecord.load(in: directory, id: id) }

    func removeThermal(_ id: UUID) {
        do { try ThermalRecord.remove(in: directory, id: id) }
        catch { NSLog("未能清理充电热像 %@", error.localizedDescription) }
    }

    func abandonDraft(_ id: UUID) throws {
        try discardDraft()
        // A crash after committing the session can leave its draft behind.
        if !FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(id.uuidString).json").path) {
            removeThermal(id)
        }
    }
    private static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let current = base.appendingPathComponent("XPinChargeTest/sessions", isDirectory: true)
        let legacy = base.appendingPathComponent("ChargeTest/sessions", isDirectory: true)
        // 首次升级时复制旧版会话和草稿，保留原文件。
        let fm = FileManager.default
        if !fm.fileExists(atPath: current.path),
           let files = try? fm.contentsOfDirectory(atPath: legacy.path),
           files.contains(where: { $0.hasSuffix(".json") }) {
            let staging = current.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            do {
                try fm.createDirectory(at: current.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: legacy, to: staging)
                try fm.moveItem(at: staging, to: current)
            } catch {
                try? fm.removeItem(at: staging)
                if !fm.fileExists(atPath: current.path) { return legacy }
            }
        }
        return current
    }
    private let draftURL: URL
    private let lock = NSLock()

    private let journalURL: URL
    private let drafts = DispatchQueue(label: "com.xpin.chargetest.drafts", qos: .utility)
    private var writingID: UUID?
    private var pending: [BatterySample] = []
    private var pendingPower: [PowerZSample] = []
    private var journalStarted = false

    init(directory override: URL? = nil) {
        directory = override ?? Self.defaultDirectory()
        journalURL = directory.appendingPathComponent("draft.jsonl")
        draftURL = directory.appendingPathComponent("draft.json")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// 原子写入，避免写入过程中崩溃导致 JSON 损坏；编码在锁外进行，减少锁竞争
    @discardableResult
    func save(_ session: TestSession) -> Result<URL, Error> {
        let url = directory.appendingPathComponent("\(session.id.uuidString).json")
        do {
            let data = try JSONEncoder().encode(session)
            let entry = HistoryEntry(session)
            lock.lock(); defer { lock.unlock() }
            try data.write(to: url, options: .atomic)
            cache(entry, for: url)
            return .success(url)
        } catch {
            return .failure(error)
        }
    }

    /// 后台线程保存，避免大会话编码阻塞主线程
    func saveAsync(_ session: TestSession) async -> Result<URL, Error> {
        await Task.detached(priority: .utility) { [self] in
            save(session)
        }.value
    }

    // 原始 JSON 是唯一数据源。摘要可随时丢弃，无需改写旧记录。
    private struct Summary: Codable {
        let entry: HistoryEntry
        let modified: Date
        let size: Int
    }

    private func summaryURL(_ file: URL) -> URL {
        directory.appendingPathComponent("." + file.lastPathComponent + ".summary-v1")
    }

    private func cache(_ entry: HistoryEntry, for file: URL) {
        guard let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let modified = values.contentModificationDate, let size = values.fileSize else { return }
        let summary = Summary(entry: entry, modified: modified, size: size)
        try? JSONEncoder().encode(summary).write(to: summaryURL(file), options: .atomic)
    }

    private func read(_ file: URL, id: UUID) throws -> TestSession {
        let session = try JSONDecoder().decode(TestSession.self, from: Data(contentsOf: file))
        guard session.id == id else { throw CocoaError(.fileReadCorruptFile) }
        return session
    }

    private func header(_ file: URL) -> HistoryEntry? {
        guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { return nil }
        if let data = try? Data(contentsOf: summaryURL(file)),
           let summary = try? JSONDecoder().decode(Summary.self, from: data),
           summary.entry.id == id,
           let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
           summary.modified == values.contentModificationDate, summary.size == values.fileSize {
            return summary.entry
        }
        guard let session = try? read(file, id: id) else { return nil }
        let entry = HistoryEntry(session)
        cache(entry, for: file)
        return entry
    }

    private func headers() -> [HistoryEntry] {
        lock.lock(); defer { lock.unlock() }
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]) else { return [] }
        return files.compactMap { file in
            guard file.pathExtension == "json", file != draftURL else { return nil }
            return autoreleasepool { header(file) }
        }.sorted { $0.startedAt > $1.startedAt }
    }

    func loadHistory() async -> [HistoryEntry] {
        await Task.detached(priority: .utility) { [self] in headers() }.value
    }

    func load(_ id: UUID) async throws -> TestSession {
        try await Task.detached(priority: .userInitiated) { [self] in
            try read(directory.appendingPathComponent("\(id.uuidString).json"), id: id)
        }.value
    }

    func delete(_ id: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        let file = directory.appendingPathComponent("\(id.uuidString).json")
        try FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: summaryURL(file))
        removeThermal(id)
    }

    // MARK: - 运行中草稿

    // 每行一个完整批次。首批原子替换，后续只追加新增样本。
    func saveDraft(_ batch: TestSession) {
        drafts.async { [self] in
            let first = writingID != batch.id
            if first { pending.removeAll(); pendingPower.removeAll(); journalStarted = false }
            writingID = batch.id
            pending.append(contentsOf: batch.samples)
            if let power = batch.powerZ { pendingPower.append(contentsOf: power) }
            do {
                var data = try JSONEncoder().encode(batch.withSamples(pending, power: pendingPower))
                data.append(10)
                // Power can arrive before phone sample 0. Only replace the
                // journal on the first successful write for this session.
                if !journalStarted {
                    try data.write(to: journalURL, options: .atomic)
                    journalStarted = true
                } else {
                    let file = try FileHandle(forWritingTo: journalURL)
                    defer { try? file.close() }
                    let offset = try file.seekToEnd()
                    do {
                        try file.write(contentsOf: data)
                        try file.synchronize()
                    } catch {
                        try file.truncate(atOffset: offset)
                        throw error
                    }
                }
                pending.removeAll(keepingCapacity: true)
                pendingPower.removeAll(keepingCapacity: true)
            } catch {
                NSLog("草稿写入失败，下批重试 %@", error.localizedDescription)
            }
        }
    }

    func flushDraft() { drafts.sync {} }

    func loadDraft() -> TestSession? {
        try? inspectDraft().draft
    }

    // A crash can leave the journal after the complete session has been
    // committed. Never offer that journal for restoration over the history.
    func inspectDraft() throws -> (draft: TestSession?, backup: URL?) {
        try drafts.sync {
            guard let (draft, source) = readDraft() else { return (nil, nil) }
            let file = directory.appendingPathComponent("\(draft.id).json")
            lock.lock(); defer { lock.unlock() }
            guard let saved = try? read(file, id: draft.id) else { return (draft, nil) }
            let backup = try preserveDifference(draft, saved: saved)
            try FileManager.default.removeItem(at: source)
            if source == journalURL { journalStarted = false }
            return (nil, backup)
        }
    }

    private func preserveDifference(_ draft: TestSession, saved: TestSession) throws -> URL? {
        guard saved != draft else { return nil }
        // History only indexes UUID filenames. Keep a complete, decodable
        // copy of the intact batches, separate from the authoritative file.
        let copy = directory.appendingPathComponent("草稿副本-\(draft.id)-\(UUID()).json")
        try JSONEncoder().encode(draft).write(to: copy, options: .atomic)
        return copy
    }

    enum Restoration {
        case restored
        case alreadySaved(backup: URL?)
    }

    func restoreDraft(_ draft: TestSession) async throws -> Restoration {
        try await Task.detached(priority: .utility) { [self] in
            try commitDraft(draft)
        }.value
    }

    private func commitDraft(_ draft: TestSession) throws -> Restoration {
        let file = directory.appendingPathComponent("\(draft.id).json")
        let staging = directory.appendingPathComponent(".restore-\(UUID())")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: staging) }
        try JSONEncoder().encode(draft).write(to: staging)
        let entry = HistoryEntry(draft)
        lock.lock(); defer { lock.unlock() }
        do {
            // Publish the complete file only if the name is still free.
            // Another save may have finished while the alert was open.
            try fm.linkItem(at: staging, to: file)
        } catch CocoaError.fileWriteFileExists {
            let saved = try read(file, id: draft.id)
            return .alreadySaved(backup: try preserveDifference(draft, saved: saved))
        }
        cache(entry, for: file)
        return .restored
    }

    private func readDraft() -> (TestSession, URL)? {
        let decoder = JSONDecoder()
        if let data = try? Data(contentsOf: journalURL) {
            var last: TestSession?
            var samples: [BatterySample] = []
            var power: [PowerZSample] = []
            for line in data.split(separator: 10) {
                // 异常退出可能截断最后一行，前面已写完的批次仍可恢复。
                guard let batch = try? decoder.decode(TestSession.self, from: line),
                      last == nil || last?.id == batch.id else { break }
                samples.append(contentsOf: batch.samples)
                if let rows = batch.powerZ { power.append(contentsOf: rows) }
                last = batch
            }
            if let last { return (last.withSamples(samples, power: power), journalURL) }
        }
        guard let data = try? Data(contentsOf: draftURL),
              let session = try? decoder.decode(TestSession.self, from: data) else { return nil }
        return (session, draftURL)
    }

    func clearDraft() {
        do { try discardDraft() }
        catch { NSLog("草稿清理失败 %@", error.localizedDescription) }
    }

    func discardDraft() throws {
        // Drain queued batches before removing the previous recording.
        try drafts.sync {
            for url in [draftURL, journalURL] {
                do { try FileManager.default.removeItem(at: url) }
                catch CocoaError.fileNoSuchFile { continue }
            }
            writingID = nil
            journalStarted = false
            pending.removeAll()
            pendingPower.removeAll()
        }
    }
}

private extension TestSession {
    func withSamples(_ rows: [BatterySample], power: [PowerZSample]) -> TestSession {
        TestSession(id: id, startedAt: startedAt, endedAt: endedAt, durationSeconds: durationSeconds,
                    sourceID: sourceID, deviceIDs: deviceIDs, samples: rows, powerZ: power.isEmpty ? nil : power,
                    edits: edits, thermalNames: thermalNames)
    }
}
