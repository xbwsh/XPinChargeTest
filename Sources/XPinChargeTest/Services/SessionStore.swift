import Foundation

/// 加载历史时汇总一次，避免每秒刷新界面时反复遍历长测样本。
struct HistoryEntry: Identifiable {
    let session: TestSession
    let deviceNames: String
    var id: UUID { session.id }

    init(_ session: TestSession) {
        self.session = session
        var names: [String: String] = [:]
        // 结束前已断开的设备也应显示，因此从样本读取名称。
        for sample in session.samples where names[sample.deviceID] == nil {
            let name = sample.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty && name != sample.deviceID { names[sample.deviceID] = name }
        }
        let sorted = names.values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        deviceNames = sorted.isEmpty ? "未知设备" : sorted.joined(separator: "、")
    }
}

/// 会话本地持久化：停止测试后自动保存，可在历史列表中重新导出。
/// 运行中还会周期性写入草稿（draft.jsonl），异常退出后下次启动可恢复。
final class SessionStore {
    static let shared = SessionStore()

    private let directory: URL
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
            lock.lock(); defer { lock.unlock() }
            try data.write(to: url, options: .atomic)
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

    /// 加载历史会话。先按创建时间倒序取最新的若干个文件再解码，
    /// 避免长时间使用后会话数量/体积增长导致启动卡顿。
    func loadAll(limit: Int = 12) -> [TestSession] {
        lock.lock(); defer { lock.unlock() }
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let candidates = files
            .filter { $0.pathExtension == "json" && $0.lastPathComponent != draftURL.lastPathComponent }
            .compactMap { url -> (URL, Date)? in
                let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
                let date = values?.creationDate ?? values?.contentModificationDate ?? .distantPast
                return (url, date)
            }
            .sorted { $0.1 > $1.1 }
            .prefix(max(1, limit))

        let decoder = JSONDecoder()
        return candidates
            .compactMap { try? decoder.decode(TestSession.self, from: Data(contentsOf: $0.0)) }
            .sorted { $0.startedAt > $1.startedAt }
    }

    /// 后台线程加载历史会话，避免启动时解码大会话文件阻塞主线程
    func loadHistory(limit: Int = 12) async -> [HistoryEntry] {
        await Task.detached(priority: .utility) { [self] in
            loadAll(limit: limit).map(HistoryEntry.init)
        }.value
    }

    func delete(_ session: TestSession) throws {
        lock.lock(); defer { lock.unlock() }
        let url = directory.appendingPathComponent("\(session.id.uuidString).json")
        try FileManager.default.removeItem(at: url)
    }

    // MARK: - 运行中草稿

    // 每行一个完整批次。首批原子替换，后续只追加新增样本。
    func saveDraft(_ batch: TestSession) {
        drafts.async { [self] in
            let first = writingID != batch.id
            if first { pending.removeAll() }
            writingID = batch.id
            pending.append(contentsOf: batch.samples)
            do {
                var data = try JSONEncoder().encode(batch.withSamples(pending))
                data.append(10)
                if first || pending.first?.index == 0 {
                    try data.write(to: journalURL, options: .atomic)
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
            } catch {
                NSLog("草稿写入失败，下批重试 %@", error.localizedDescription)
            }
        }
    }

    func flushDraft() { drafts.sync {} }

    func loadDraft() -> TestSession? {
        drafts.sync {
            let decoder = JSONDecoder()
            if let data = try? Data(contentsOf: journalURL) {
                var last: TestSession?
                var samples: [BatterySample] = []
                for line in data.split(separator: 10) {
                    // 异常退出可能截断最后一行，前面已写完的批次仍可恢复。
                    guard let batch = try? decoder.decode(TestSession.self, from: line),
                          last == nil || last?.id == batch.id else { break }
                    samples.append(contentsOf: batch.samples)
                    last = batch
                }
                if let last { return last.withSamples(samples) }
            }
            guard let data = try? Data(contentsOf: draftURL) else { return nil }
            return try? decoder.decode(TestSession.self, from: data)
        }
    }

    func clearDraft() {
        drafts.sync {
            writingID = nil
            pending.removeAll()
            for url in [draftURL, journalURL] { try? FileManager.default.removeItem(at: url) }
        }
    }
}

private extension TestSession {
    func withSamples(_ rows: [BatterySample]) -> TestSession {
        TestSession(id: id, startedAt: startedAt, endedAt: endedAt, durationSeconds: durationSeconds,
                    sourceID: sourceID, deviceIDs: deviceIDs, samples: rows)
    }
}
